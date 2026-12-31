/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * 异地直连运行时服务。
 *
 * 职责：
 * - 为已开通的主机启动一个进程内 EasyTier 严格直连实例（no_tun）。
 * - 轮询 EasyTier 路由，直到主机的虚拟 IPv4 出现直连下一跳。
 * - 通过 127.0.0.3 的 HTTPS 端口做一次主机证书固定验证，确认回环端点确实
 *   通向已配对的那台 Sunshine。
 * - 把 127.0.0.3:<httpPort> 写入 ComputerManager 的瞬态 directAddress，
 *   让 selectBestAddress、NvHttp 和原生串流自动走这条路径。
 * - 引用计数：应用列表与串流页各持有一个 lease，全部释放后延迟 30 秒停止，
 *   避免页面跳转的空档把实例拆掉。
 */

import { common } from '@kit.AbilityKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { ComputerInfo } from '../../model/ComputerInfo';
import { ComputerManager } from '../ComputerManager';
import { EasyTierBridge } from '../jni/EasyTierBridge';
import { EasyTierEnrollmentClient } from './EasyTierEnrollmentClient';
import { EasyTierEnrollmentStore } from './EasyTierEnrollmentStore';
import {
  EASYTIER_HTTPS_OFFSET,
  EASYTIER_LOOPBACK,
  instanceName,
  renderEasyTierConfig,
  writeTrustedHosts
} from './EasyTierConfig';
import {
  DirectLease,
  DirectRoute,
  EasyTierEnrollmentRecord
} from './EasyTierTypes';
import { SettingsKeys } from '../SettingsService';
import { PreferencesUtil } from '../../utils/PreferencesUtil';
import { StringUtil } from '../../utils/StringUtil';
import { XmlUtil } from '../../utils/XmlUtil';
import { Logger } from '../../common/Logger';

const TAG = '[EasyTierDirect]';
const PREFLIGHT_TIMEOUT_MS = 20000;
const CONNECT_TIMEOUT_MS = 65000;
const ROUTE_POLL_INTERVAL_MS = 300;
const TLS_PROBE_ATTEMPTS = 10;
const TLS_PROBE_INTERVAL_MS = 500;
const STOP_GRACE_MS = 30000;

/** collect_network_infos 的最小解析模型。 */
interface NetworkInfoRoot {
  map: Record<string, NetworkInfo>;
}

interface NetworkInfo {
  routes?: RouteInfo[];
  error_msg?: string;
}

interface Ipv4AddressJson {
  address?: Ipv4NumberJson;
}

interface Ipv4NumberJson {
  addr?: number;
}

interface RouteInfo {
  ipv4_addr?: Ipv4AddressJson;
  peer_id?: number;
  next_hop_peer_id?: number;
}

interface RouteObservation {
  hostRoute: boolean;
  directHostRoute: boolean;
  error?: string;
}

interface Opening {
  uuid: string;
  operation: Promise<DirectRoute>;
  current?: () => boolean;
}

interface Probe {
  uuid: string;
  certificate: string;
  started: number;
  joined: boolean;
}

interface ActiveDirect {
  temporary?: boolean;
  probe?: Probe;
  loopback: string;
  route: DirectRoute;
  record: EasyTierEnrollmentRecord;
  instance: string;
  leases: number;
  stopTimer: number;
  state: 'connecting' | 'connected' | 'retired';
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve) => {
    setTimeout(() => resolve(), ms);
  });
}

function ipv4ToNumber(value: string): number {
  const parts = value.split('.');
  if (parts.length !== 4) {
    return 0;
  }
  return ((Number(parts[0]) << 24) | (Number(parts[1]) << 16) |
    (Number(parts[2]) << 8) | Number(parts[3])) >>> 0;
}

/** 引用计数句柄实现。 */
class ServiceDirectLease implements DirectLease {
  private onRelease: (() => void) | null;

  constructor(onRelease: () => void) {
    this.onRelease = onRelease;
  }

  release(): void {
    this.onRelease?.();
    this.onRelease = null;
  }
}

export class EasyTierDirectService {
  private static instance: EasyTierDirectService | null = null;
  private active: ActiveDirect | null = null;
  private opening: Opening | null = null;
  private probe: Probe | null = null;
  private generation: number = 0;
  private inviting: boolean = false;

  static getInstance(): EasyTierDirectService {
    if (!EasyTierDirectService.instance) {
      EasyTierDirectService.instance = new EasyTierDirectService();
    }
    return EasyTierDirectService.instance;
  }

  static async isFeatureEnabled(): Promise<boolean> {
    return await PreferencesUtil.get<boolean>(SettingsKeys.EASYTIER_DIRECT_ENABLED, true);
  }

  /** 是否已为该主机开通异地直连（不解密私钥，适合 UI 判断）。 */
  async hasEnrollment(computer: ComputerInfo, context: common.Context): Promise<boolean> {
    if (!await EasyTierDirectService.isFeatureEnabled() || !EasyTierBridge.available()) {
      return false;
    }
    try {
      const clientCert = EasyTierEnrollmentStore.readClientCertPem(context);
      return await EasyTierEnrollmentStore.getGrantState(computer.uuid, computer.serverCert, clientCert) === 'active';
    } catch (err) {
      Logger.warn('EasyTierDirectService', `${TAG} 检查开通状态失败`, err);
      return false;
    }
  }

  /**
   * 打开异地直连。已存在同一主机的活跃路由时直接复用。
   * @returns 失败时抛出异常，调用方负责提示。
   */
  async openDirect(computer: ComputerInfo, context: common.Context,
    onProgress?: (message: string) => void, isCurrent?: () => boolean): Promise<DirectRoute> {
    if (this.inviting) throw new Error('请先完成远程邀请配对');
    const probe = this.probe;
    if (probe && (probe.uuid !== computer.uuid || probe.certificate !== computer.serverCert)) {
      this.cancelPreflight();
    }
    this.discardStaleOpening();
    if (this.opening?.uuid === computer.uuid) {
      if (this.probe) this.probe.joined = true;
      return this.opening.operation;
    }
    return this.beginOpen(computer, context, onProgress, isCurrent);
  }

  /** 预探测不抢占前台连接，也不向普通轮询发布回环地址。 */
  canPreflight(): boolean {
    return !this.active && !this.opening && !this.inviting;
  }

  /** 临时凭据仅用于配对，绝不向 ComputerManager 发布可串流的路由。 */
  async withInvitation(record: EasyTierEnrollmentRecord, context: common.Context, expiresAt: number,
    isCurrent: () => boolean, run: (route: DirectRoute, check: () => void) => Promise<void>): Promise<void> {
    if (Date.now() >= expiresAt) throw new Error('邀请已过期，请重新生成');
    if (this.inviting) throw new Error('已有邀请正在处理');
    this.cancelPreflight();
    this.discardStaleOpening();
    if (this.opening || (this.active && this.active.leases > 0)) throw new Error('请先结束当前直连');
    if (this.active) this.stopActive('切换到临时配对');
    this.inviting = true;
    const generation = ++this.generation;
    const check = (): void => {
      if (Date.now() >= expiresAt) throw new Error('邀请已过期，请重新生成');
      if (generation !== this.generation || !isCurrent()) throw new Error('邀请已取消');
    };
    const instance = instanceName(record.hostUuid) + '-invite';
    const path = `${context.filesDir}/easytier_hosts_invite.json`;
    const timer = setTimeout(() => this.cancelInvitation(), Math.max(0, expiresAt - Date.now()));
    try {
      if (!await EasyTierDirectService.isFeatureEnabled() || !EasyTierBridge.available()) {
        throw new Error('请先在设置中开启异地直连，并确认安装包支持 EasyTier');
      }
      const route = await this.startWithLoopbackFallback(record, null, context, instance, path, check);
      check();
      await run(route, check);
      check();
    } finally {
      clearTimeout(timer);
      this.inviting = false;
      if (this.active?.temporary) this.stopActive('临时配对结束');
    }
  }

  cancelInvitation(): void {
    if (!this.inviting) return;
    this.generation++;
    if (this.active?.temporary) {
      try {
        this.stopActive('临时配对取消');
      } catch (_) {
        // withInvitation 的 finally 会重试清理。
        Logger.warn('EasyTierDirectService', '临时隧道停止失败，将重试');
      }
    }
  }

  async preflight(computer: ComputerInfo, context: common.Context, isCurrent: () => boolean): Promise<boolean> {
    if (!this.canPreflight() || !isCurrent()) return false;
    const probe: Probe = {
      uuid: computer.uuid, certificate: computer.serverCert, started: Date.now(), joined: false
    };
    this.probe = probe;
    try {
      await this.beginOpen(computer, context, undefined, isCurrent, probe);
      return this.probe === probe && this.active?.probe === probe;
    } catch (err) {
      if (this.probe === probe) this.probe = null;
      throw err instanceof Error ? err : new Error(String(err));
    }
  }

  cancelPreflight(): void {
    const probe = this.probe;
    if (!probe) return;
    this.probe = null;
    this.cancelOpening(probe.uuid);
    if (this.active?.probe === probe) this.stopActive('结束列表预探测');
  }

  async checkPreflight(computer: ComputerInfo, context: common.Context): Promise<boolean> {
    const active = this.active;
    const probe = this.probe;
    if (!active || !probe || active.probe !== probe || active.state !== 'connected' ||
      probe.uuid !== computer.uuid || probe.certificate !== computer.serverCert) return false;
    const check = (): void => {
      if (this.probe !== probe || this.active !== active) throw new Error('预探测已结束');
    };
    if (!this.observeRoute(active.instance, active.record.configuration.hostVirtualIpv4).directHostRoute) return false;
    await this.verifyHostTls(active.record, computer, context, active.loopback, check, undefined, 1);
    return this.probe === probe && this.active === active;
  }

  /** 旧页面任务可能仍在等待网络回调，不能让新请求复用它或阻塞邀请。 */
  private discardStaleOpening(): void {
    const opening = this.opening;
    if (opening?.current && !opening.current()) this.cancelOpening(opening.uuid);
  }

  private cancelOpening(uuid?: string): void {
    if (uuid !== undefined && this.opening?.uuid !== uuid) return;
    this.generation++;
    this.opening = null;
  }

  private async beginOpen(computer: ComputerInfo, context: common.Context,
    onProgress?: (message: string) => void, isCurrent?: () => boolean, probe?: Probe): Promise<DirectRoute> {
    const generation = ++this.generation;
    const check = (): void => {
      if (probe && !probe.joined && Date.now() - probe.started >= PREFLIGHT_TIMEOUT_MS) {
        throw new Error('预探测超时');
      }
      if (generation !== this.generation || (isCurrent && !isCurrent())) {
        throw new Error('直连已取消');
      }
    };
    const operation = this.openInternal(computer, context, check, onProgress, probe);
    this.opening = { uuid: computer.uuid, operation: operation, current: probe ? undefined : isCurrent };
    try {
      return await operation;
    } finally {
      if (this.opening?.operation === operation) {
        this.opening = null;
      }
    }
  }

  private async openInternal(computer: ComputerInfo, context: common.Context, check: () => void,
    onProgress?: (message: string) => void, probe?: Probe): Promise<DirectRoute> {
    if (!await EasyTierDirectService.isFeatureEnabled()) {
      throw new Error('异地直连已在设置中关闭');
    }
    check();
    if (!EasyTierBridge.available()) {
      throw new Error('当前安装包不包含 EasyTier 运行库');
    }
    const current = this.active;
    if (current && current.state === 'connected' && current.route.uuid === computer.uuid) {
      if (current.probe) {
        if (current.probe.certificate !== computer.serverCert || this.probe !== current.probe) {
          throw new Error('预探测身份已失效');
        }
        current.probe = undefined;
        this.probe = null;
        this.scheduleStop(current);
      }
      ComputerManager.getInstance().setDirectRoute(computer.uuid, current.route.address, current.route.httpsPort);
      return current.route;
    }
    const clientCertPem = EasyTierEnrollmentStore.readClientCertPem(context);
    const record = await EasyTierEnrollmentStore.getActiveRecord(computer.uuid,
      computer.serverCert, clientCertPem);
    if (!record) {
      throw new Error('尚未开通异地直连。请回到同一局域网，在主机在线时打开一次应用列表完成开通。');
    }
    check();

    // 同一时间只保留一条直连，切换主机时先停掉旧实例，避免回环端口冲突。
    if (this.active) {
      this.stopActive('切换主机');
    }

    const instance = instanceName(computer.uuid);
    const trustedHostsPath = `${context.filesDir}/easytier_hosts_${instance}.json`;
    return this.startWithLoopbackFallback(record, computer, context, instance, trustedHostsPath, check, onProgress, probe);
  }

  /** 只在回环地址绑定失败且旧实例已清理时回退，证书或路由错误直接上报。 */
  private async startWithLoopbackFallback(record: EasyTierEnrollmentRecord, computer: ComputerInfo | null,
    context: common.Context, instance: string, trustedHostsPath: string, check: () => void,
    onProgress?: (message: string) => void, probe?: Probe): Promise<DirectRoute> {
    check();
    try {
      return await this.startInstance(record, computer, context, instance, trustedHostsPath,
        EASYTIER_LOOPBACK, check, onProgress, probe);
    } catch (err) {
      check();
      const error = err instanceof Error ? err : new Error(String(err));
      if (this.active || !this.isLoopbackBindError(error)) throw error;
      Logger.warn('EasyTierDirectService', `${TAG} 回环地址不可用，改用 127.0.0.1 重试: ${error.message}`);
      return this.startInstance(record, computer, context, instance, trustedHostsPath,
        '127.0.0.1', check, onProgress, probe);
    }
  }

  /** 启动单个回环地址的实例并完成路由与证书验证。 */
  private async startInstance(record: EasyTierEnrollmentRecord, computer: ComputerInfo | null,
    context: common.Context, instance: string, trustedHostsPath: string, loopback: string, check: () => void,
    onProgress?: (message: string) => void, probe?: Probe): Promise<DirectRoute> {
    const toml = renderEasyTierConfig(instance, record, record.devicePrivateKeyHex,
      trustedHostsPath, loopback, computer === null);
    const parseResult = EasyTierBridge.parseConfig(toml);
    if (parseResult !== 0) {
      throw new Error(`EasyTier 配置无效: ${EasyTierBridge.lastError()}`);
    }
    writeTrustedHosts(trustedHostsPath, record.configuration.hostPublicKeyHex);

    const runResult = EasyTierBridge.runInstance(toml);
    if (runResult !== 0) {
      throw new Error(`EasyTier 启动失败: ${EasyTierBridge.lastError()}`);
    }

    const route: DirectRoute = {
      uuid: computer?.uuid ?? record.hostUuid,
      address: `${loopback}:${record.configuration.httpPort}`,
      httpsPort: record.configuration.httpPort + EASYTIER_HTTPS_OFFSET,
      instance: instance
    };
    const active: ActiveDirect = {
      temporary: computer === null,
      probe: probe,
      loopback: loopback,
      route: route,
      record: record,
      instance: instance,
      leases: 0,
      stopTimer: -1,
      state: 'connecting'
    };
    this.active = active;

    try {
      await this.waitForDirectRoute(active, check, onProgress);
      check();
      if (!computer) return route;
      await this.verifyHostTls(record, computer, context, loopback, check, onProgress);
      check();
      if (this.active !== active || active.state === 'retired') {
        throw new Error('直连已被取消');
      }
      active.state = 'connected';
      if (probe && !probe.joined) return route;
      active.probe = undefined;
      this.probe = null;
      ComputerManager.getInstance().setDirectRoute(computer.uuid, route.address, route.httpsPort);
      Logger.info('EasyTierDirectService',
        `${TAG} 直连就绪: ${computer.name} -> ${route.address} (https=${route.httpsPort})`);
      // 连接后若暂时没有页面持有 lease（例如从电脑卡片直接进入应用列表的跳转空档），
      // 也启动空闲计时；retain 会取消它。
      this.scheduleStop(active);
      return route;
    } catch (err) {
      if (this.active === active && active.state !== 'retired') {
        this.stopActive('连接失败');
      }
      throw err instanceof Error ? err : new Error(String(err));
    }
  }

  /** 判断是否为回环地址绑定失败（可改用 127.0.0.1 重试）。 */
  private isLoopbackBindError(err: Error): boolean {
    const text = err.message.toLowerCase();
    return text.includes('assign requested address') || text.includes('cannot assign') ||
      text.includes("can't assign") || text.includes('address already in use') ||
      text.includes('address not available') || text.includes('eaddrnotavail');
  }

  /** 轮询 EasyTier 路由，直到主机虚拟地址出现直连下一跳。 */
  private async waitForDirectRoute(active: ActiveDirect, check: () => void,
    onProgress?: (message: string) => void): Promise<void> {
    const deadline = Date.now() + CONNECT_TIMEOUT_MS;
    let sawHostRoute = false;
    let lastProgressAt = 0;
    while (Date.now() < deadline) {
      check();
      const observation = this.observeRoute(active.instance, active.record.configuration.hostVirtualIpv4);
      if (observation.error) {
        throw new Error(observation.error);
      }
      if (observation.directHostRoute) {
        if (onProgress) {
          onProgress('已建立直连路由，正在验证主机证书…');
        }
        return;
      }
      if (observation.hostRoute) sawHostRoute = true;
      if (observation.hostRoute && Date.now() - lastProgressAt > 3000) {
        lastProgressAt = Date.now();
        if (onProgress) {
          onProgress('已连上 EasyTier 网络，正在打洞…');
        }
      }
      await sleep(ROUTE_POLL_INTERVAL_MS);
    }
    const hint = sawHostRoute ?
      '已发现主机，但未能建立点对点连接。请检查两端的防火墙和 NAT 设置，或切换网络后重试。' :
      '请在 Sunshine「远程连接」确认服务已启动、绑定节点已连接，并检查两端网络。再到「客户端配对」检查此设备的远程授权是否已暂停或移除。';
    throw new Error(`异地直连超时（${CONNECT_TIMEOUT_MS / 1000} 秒）。${hint}`);
  }

  private observeRoute(instance: string, hostIpv4: string): RouteObservation {
    const empty: RouteObservation = {
      hostRoute: false,
      directHostRoute: false
    };
    const raw = EasyTierBridge.collectNetworkInfo(8);
    if (!raw) {
      return empty;
    }
    try {
      const root = JSON.parse(raw) as NetworkInfoRoot;
      const info = root.map[instance];
      if (!info) {
        return empty;
      }
      if (info.error_msg) {
        return {
          hostRoute: false,
          directHostRoute: false,
          error: info.error_msg
        };
      }
      let hostRoute = false;
      let directHostRoute = false;
      const hostNumber = ipv4ToNumber(hostIpv4);
      const routes = info.routes;
      if (routes) {
        for (const route of routes) {
          const addr = route.ipv4_addr?.address?.addr;
          if (addr === undefined) {
            continue;
          }
          if ((addr >>> 0) === hostNumber && Number(route.peer_id) > 0) {
            hostRoute = true;
            if (Number(route.peer_id) === Number(route.next_hop_peer_id)) {
              directHostRoute = true;
            }
          }
        }
      }
      return {
        hostRoute: hostRoute,
        directHostRoute: directHostRoute
      };
    } catch (err) {
      Logger.warn('EasyTierDirectService', `${TAG} 解析网络信息失败`, err);
      return empty;
    }
  }

  /** 通过回环 HTTPS 端口做一次证书固定的 serverinfo 探测。 */
  private async verifyHostTls(record: EasyTierEnrollmentRecord, computer: ComputerInfo,
    context: common.Context, loopback: string, check: () => void,
    onProgress?: (message: string) => void, attempts: number = TLS_PROBE_ATTEMPTS): Promise<void> {
    const httpsPort = record.configuration.httpPort + EASYTIER_HTTPS_OFFSET;
    const url = `https://${loopback}:${httpsPort}/serverinfo?uniqueid=easytier-probe`;
    const security: rcp.SecurityConfiguration = {
      remoteValidation: (ctx: rcp.ValidationContext): boolean => {
        return EasyTierEnrollmentClient.matchesPinnedCertificate(ctx.pemCerts, computer.serverCert);
      },
      certificate: {
        type: 'PEM',
        filePath: `${context.filesDir}/client_cert.pem`,
        key: `${context.filesDir}/client_key.pem`
      }
    };
    const config: rcp.SessionConfiguration = {
      requestConfiguration: {
        security: security,
        transfer: {
          timeout: {
            connectMs: 2000,
            transferMs: 2000
          }
        }
      },
      connectionConfiguration: {
        maxConnectionsPerHost: 1,
        maxTotalConnections: 1
      }
    };

    let lastError = '';
    for (let attempt = 0; attempt < attempts; attempt++) {
      check();
      const session = rcp.createSession(config);
      try {
        const response = await session.fetch(new rcp.Request(url, 'GET'));
        if (response.statusCode !== 200 || !response.body) {
          throw new Error(`HTTP ${response.statusCode}`);
        }
        const xml = StringUtil.arrayBufferToString(response.body);
        const uniqueId = XmlUtil.getValue(xml, 'uniqueid');
        if (uniqueId !== computer.uuid) {
          throw new Error('主机身份不匹配');
        }
        check();
        if (onProgress) {
          onProgress('主机证书验证通过');
        }
        return;
      } catch (err) {
        lastError = (err as Error).message;
        if (attempt + 1 < attempts) await sleep(TLS_PROBE_INTERVAL_MS);
      } finally {
        try {
          session.close();
        } catch (_err) {
          // 忽略
        }
      }
    }
    throw new Error(`主机证书验证失败: ${lastError}`);
  }

  /**
   * 取得一个引用计数句柄。只有直连已 CONNECTED 时才返回；否则返回 null。
   */
  retain(uuid: string): DirectLease | null {
    const active = this.active;
    if (!active || active.probe || active.state !== 'connected' || active.route.uuid !== uuid) {
      return null;
    }
    active.leases++;
    if (active.stopTimer !== -1) {
      clearTimeout(active.stopTimer);
      active.stopTimer = -1;
    }
    return new ServiceDirectLease(() => {
      if (this.active !== active || active.state === 'retired') { return; }
      active.leases--;
      if (active.leases === 0) {
        this.scheduleStop(active);
      }
    });
  }

  /** 空闲计时：没有 lease 时延迟 STOP_GRACE_MS 停止实例。 */
  private scheduleStop(active: ActiveDirect): void {
    if (active.stopTimer !== -1) {
      return;
    }
    active.stopTimer = setTimeout(() => {
      active.stopTimer = -1;
      // 只停止自己所属的那条活跃路由；切换主机后旧定时器不得误伤新实例。
      if (this.active === active && active.leases === 0) {
        try {
          this.stopActive('空闲超时');
        } catch (err) {
          Logger.warn('EasyTierDirectService', TAG + ' 空闲停止失败', err);
        }
      }
    }, STOP_GRACE_MS);
  }

  /** 立即断开异地直连。 */
  async disconnect(uuid: string, includeInvitation: boolean = true): Promise<void> {
    if (this.active?.temporary && this.active.route.uuid === uuid) {
      if (includeInvitation) this.cancelInvitation();
      return;
    }
    this.cancelOpening(uuid);
    const active = this.active;
    if (active && active.route.uuid === uuid) {
      this.stopActive('用户断开');
    }
  }

  disable(): void {
    this.cancelOpening();
    this.stopActive('设置关闭');
  }

  private stopActive(reason: string): void {
    const active = this.active;
    if (!active) {
      return;
    }
    active.state = 'retired';
    if (active.stopTimer !== -1) {
      clearTimeout(active.stopTimer);
      active.stopTimer = -1;
    }
    if (active.probe) {
      if (this.probe === active.probe) this.probe = null;
    } else if (!active.temporary) {
      ComputerManager.getInstance().clearDirectRoute(active.route.uuid);
    }
    if (EasyTierBridge.deleteInstance(active.instance) !== 0) {
      // 保留已撤销的实例，下次断开或连接时重试清理。
      throw new Error('停止直连失败: ' + EasyTierBridge.lastError());
    }
    this.active = null;
    Logger.info('EasyTierDirectService', `${TAG} 已停止直连: ${reason}`);
  }
}
