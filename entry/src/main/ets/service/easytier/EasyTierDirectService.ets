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
  DirectState,
  DirectStatus,
  EasyTierEnrollmentRecord
} from './EasyTierTypes';
import { SettingsKeys } from '../SettingsService';
import { PreferencesUtil } from '../../utils/PreferencesUtil';
import { StringUtil } from '../../utils/StringUtil';
import { XmlUtil } from '../../utils/XmlUtil';
import { Logger } from '../../common/Logger';

const TAG = '[EasyTierDirect]';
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
  peers?: PeerInfo[];
  routes?: RouteInfo[];
  error_msg?: string;
}

interface PeerInfo {
  conns?: ConnectionInfo[];
}

interface ConnectionInfo {
  is_closed?: boolean;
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
  peerConnected: boolean;
  hostRoute: boolean;
  directHostRoute: boolean;
  error?: string;
}

interface ActiveDirect {
  route: DirectRoute;
  record: EasyTierEnrollmentRecord;
  instance: string;
  leases: number;
  stopTimer: number;
  generation: number;
  retired: boolean;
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
  private service: EasyTierDirectService;
  private uuid: string;

  constructor(service: EasyTierDirectService, uuid: string) {
    this.service = service;
    this.uuid = uuid;
  }

  release(): void {
    this.service.release(this.uuid);
  }
}

export class EasyTierDirectService {
  private static instance: EasyTierDirectService | null = null;
  private active: ActiveDirect | null = null;
  private opening: Map<string, Promise<DirectRoute | null>> = new Map();
  private status: DirectStatus = { state: DirectState.IDLE, message: '', route: null };
  private listeners: Set<(status: DirectStatus) => void> = new Set();
  private cancelled: Set<string> = new Set();
  private generation: number = 0;

  static getInstance(): EasyTierDirectService {
    if (!EasyTierDirectService.instance) {
      EasyTierDirectService.instance = new EasyTierDirectService();
    }
    return EasyTierDirectService.instance;
  }

  static async isFeatureEnabled(): Promise<boolean> {
    return await PreferencesUtil.get<boolean>(SettingsKeys.EASYTIER_DIRECT_ENABLED, true);
  }

  getStatus(): DirectStatus {
    return this.status;
  }

  addStatusListener(listener: (status: DirectStatus) => void): void {
    this.listeners.add(listener);
  }

  removeStatusListener(listener: (status: DirectStatus) => void): void {
    this.listeners.delete(listener);
  }

  isDirectActive(uuid: string): boolean {
    return !!this.active && !this.active.retired && this.active.route.uuid === uuid;
  }

  getActiveRoute(uuid: string): DirectRoute | null {
    return this.active && !this.active.retired && this.active.route.uuid === uuid
      ? this.active.route : null;
  }

  /** 是否已为该主机开通异地直连（不解密私钥，适合 UI 判断）。 */
  async hasEnrollment(computer: ComputerInfo, context: common.Context): Promise<boolean> {
    if (!await EasyTierDirectService.isFeatureEnabled() || !EasyTierBridge.available()) {
      return false;
    }
    try {
      const clientCert = EasyTierEnrollmentStore.readClientCertPem(context);
      return await EasyTierEnrollmentStore.hasActiveRecord(computer.uuid, computer.serverCert, clientCert);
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
    onProgress?: (message: string) => void): Promise<DirectRoute> {
    if (!await EasyTierDirectService.isFeatureEnabled()) {
      throw new Error('异地直连已在设置中关闭');
    }
    if (!EasyTierBridge.available()) {
      throw new Error('当前安装包不包含 EasyTier 运行库');
    }
    this.cancelled.delete(computer.uuid);
    const current = this.active;
    if (current && !current.retired && current.route.uuid === computer.uuid) {
      if (this.status.state === DirectState.CONNECTED) {
        return current.route;
      }
      // 正在建立：复用同一个打开 Promise，避免并发启动两个实例。
      const pendingRoute = this.opening.get(computer.uuid);
      if (pendingRoute) {
        const route = await pendingRoute;
        if (!route) {
          throw new Error('异地直连建立失败');
        }
        return route;
      }
    }
    const pending = this.opening.get(computer.uuid);
    if (pending) {
      const route = await pending;
      if (!route) {
        throw new Error('异地直连建立失败');
      }
      return route;
    }

    const operation = this.openInternal(computer, context, onProgress);
    this.opening.set(computer.uuid, operation);
    try {
      const route = await operation;
      if (!route) {
        throw new Error('异地直连建立失败');
      }
      return route;
    } finally {
      this.opening.delete(computer.uuid);
    }
  }

  private async openInternal(computer: ComputerInfo, context: common.Context,
    onProgress?: (message: string) => void): Promise<DirectRoute | null> {
    const clientCertPem = EasyTierEnrollmentStore.readClientCertPem(context);
    const record = await EasyTierEnrollmentStore.getActiveRecord(computer.uuid,
      computer.serverCert, clientCertPem);
    if (!record) {
      throw new Error('尚未开通异地直连。请回到同一局域网，在主机在线时打开一次应用列表完成开通。');
    }
    this.throwIfCancelled(computer.uuid);

    // 同一时间只保留一条直连，切换主机时先停掉旧实例，避免回环端口冲突。
    if (this.active) {
      await this.stopActive('切换主机');
    }

    const instance = instanceName(computer.uuid);
    const trustedHostsPath = `${context.filesDir}/easytier_hosts_${instance}.json`;
    // 127.0.0.3 是 Android 严格直连的约定地址；个别系统/内核只允许绑定 127.0.0.1，
    // 启动失败时回退一次。端口转发与证书验证都使用实际选中的地址。
    const loopbacks: string[] = [EASYTIER_LOOPBACK, '127.0.0.1'];
    let lastError: Error | null = null;
    for (let i = 0; i < loopbacks.length; i++) {
      const loopback = loopbacks[i];
      try {
        return await this.startInstance(record, computer, context, instance, trustedHostsPath,
          loopback, onProgress);
      } catch (err) {
        lastError = err instanceof Error ? err : new Error(String(err));
        await this.stopActive('重试回环地址');
        if (!this.isLoopbackBindError(lastError) || i === loopbacks.length - 1) {
          throw lastError;
        }
        Logger.warn('EasyTierDirectService',
          `${TAG} ${loopback} 不可用，改用 127.0.0.1 重试: ${lastError.message}`);
      }
    }
    throw lastError ?? new Error('EasyTier 启动失败');
  }

  /** 启动单个回环地址的实例并完成路由与证书验证。 */
  private async startInstance(record: EasyTierEnrollmentRecord, computer: ComputerInfo,
    context: common.Context, instance: string, trustedHostsPath: string, loopback: string,
    onProgress?: (message: string) => void): Promise<DirectRoute> {
    const toml = renderEasyTierConfig(instance, record, record.devicePrivateKeyHex,
      trustedHostsPath, loopback);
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
      uuid: computer.uuid,
      address: `${loopback}:${record.configuration.httpPort}`,
      httpsPort: record.configuration.httpPort + EASYTIER_HTTPS_OFFSET,
      instance: instance
    };
    this.active = {
      route: route,
      record: record,
      instance: instance,
      leases: 0,
      stopTimer: -1,
      generation: ++this.generation,
      retired: false
    };
    this.setStatus(DirectState.CONNECTING, '正在建立 P2P 直连…', route);

    try {
      await this.waitForDirectRoute(record, onProgress);
      this.throwIfCancelled(computer.uuid);
      await this.verifyHostTls(record, computer, context, loopback, onProgress);
      this.throwIfCancelled(computer.uuid);
      const active = this.active;
      if (!active || active.retired || active.generation !== this.generation) {
        throw new Error('直连已被取消');
      }
      ComputerManager.getInstance().setDirectRoute(computer.uuid, route.address, route.httpsPort);
      this.setStatus(DirectState.CONNECTED, '异地直连已就绪', route);
      Logger.info('EasyTierDirectService',
        `${TAG} 直连就绪: ${computer.name} -> ${route.address} (https=${route.httpsPort})`);
      // 连接后若暂时没有页面持有 lease（例如从电脑卡片直接进入应用列表的跳转空档），
      // 也启动空闲计时；retain 会取消它。
      this.scheduleStop(active);
      return route;
    } catch (err) {
      await this.stopActive('连接失败');
      throw err instanceof Error ? err : new Error(String(err));
    }
  }

  private throwIfCancelled(uuid: string): void {
    if (this.cancelled.has(uuid)) {
      throw new Error('直连已取消');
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
  private async waitForDirectRoute(record: EasyTierEnrollmentRecord,
    onProgress?: (message: string) => void): Promise<void> {
    const deadline = Date.now() + CONNECT_TIMEOUT_MS;
    let lastProgressAt = 0;
    while (Date.now() < deadline) {
      const active = this.active;
      if (!active || active.retired) {
        throw new Error('直连已取消');
      }
      const observation = this.observeRoute(active.instance, record.configuration.hostVirtualIpv4);
      if (observation.error) {
        throw new Error(observation.error);
      }
      if (observation.directHostRoute) {
        if (onProgress) {
          onProgress('已建立直连路由，正在验证主机证书…');
        }
        return;
      }
      if (observation.hostRoute && Date.now() - lastProgressAt > 3000) {
        lastProgressAt = Date.now();
        if (onProgress) {
          onProgress('已连上 EasyTier 网络，正在打洞…');
        }
      }
      await sleep(ROUTE_POLL_INTERVAL_MS);
    }
    throw new Error('EasyTier 未在 65 秒内建立直连路由，请检查两端网络');
  }

  private observeRoute(instance: string, hostIpv4: string): RouteObservation {
    const empty: RouteObservation = {
      peerConnected: false,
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
          peerConnected: false,
          hostRoute: false,
          directHostRoute: false,
          error: info.error_msg
        };
      }
      let peerConnected = false;
      const peers = info.peers;
      if (peers) {
        for (const peer of peers) {
          const conns = peer.conns;
          if (!conns) {
            continue;
          }
          for (const conn of conns) {
            if (conn.is_closed !== true) {
              peerConnected = true;
            }
          }
        }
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
        peerConnected: peerConnected,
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
    context: common.Context, loopback: string,
    onProgress?: (message: string) => void): Promise<void> {
    const httpsPort = record.configuration.httpPort + EASYTIER_HTTPS_OFFSET;
    const url = `https://${loopback}:${httpsPort}/serverinfo?uniqueid=easytier-probe`;
    const security: rcp.SecurityConfiguration = {
      remoteValidation: (ctx: rcp.ValidationContext): boolean => {
        const expected = computer.serverCert.replace(/\s+/g, '');
        for (const pem of ctx.pemCerts) {
          if (typeof pem !== 'string') {
            continue;
          }
          const body = pem.replace(/-----(BEGIN|END) CERTIFICATE-----/g, '').replace(/\s+/g, '');
          if (body.length > 0 && body === expected) {
            return true;
          }
        }
        return false;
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
    for (let attempt = 0; attempt < TLS_PROBE_ATTEMPTS; attempt++) {
      const active = this.active;
      if (!active || active.retired) {
        throw new Error('直连已取消');
      }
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
        if (onProgress) {
          onProgress('主机证书验证通过');
        }
        return;
      } catch (err) {
        lastError = (err as Error).message;
        await sleep(TLS_PROBE_INTERVAL_MS);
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
    if (!active || active.retired || active.route.uuid !== uuid ||
      this.status.state !== DirectState.CONNECTED) {
      return null;
    }
    active.leases++;
    if (active.stopTimer !== -1) {
      clearTimeout(active.stopTimer);
      active.stopTimer = -1;
    }
    return new ServiceDirectLease(this, uuid);
  }

  release(uuid: string): void {
    const active = this.active;
    if (!active || active.route.uuid !== uuid) {
      return;
    }
    active.leases = Math.max(0, active.leases - 1);
    if (active.leases === 0) {
      this.scheduleStop(active);
    }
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
        this.stopActive('空闲超时').catch((err: Error) => {
          Logger.warn('EasyTierDirectService', `${TAG} 空闲停止失败: ${err.message}`);
        });
      }
    }, STOP_GRACE_MS);
  }

  /** 立即断开异地直连。 */
  async disconnect(uuid: string): Promise<void> {
    this.cancelled.add(uuid);
    const active = this.active;
    if (active && active.route.uuid === uuid) {
      await this.stopActive('用户断开');
    }
  }

  private async stopActive(reason: string): Promise<void> {
    const active = this.active;
    if (!active) {
      return;
    }
    active.retired = true;
    if (active.stopTimer !== -1) {
      clearTimeout(active.stopTimer);
      active.stopTimer = -1;
    }
    this.active = null;
    const result = EasyTierBridge.deleteInstance(active.instance);
    if (result !== 0) {
      Logger.warn('EasyTierDirectService',
        `${TAG} 停止实例失败 (${reason}): ${EasyTierBridge.lastError()}`);
    }
    ComputerManager.getInstance().clearDirectRoute(active.route.uuid);
    if (reason === '连接失败') {
      this.setStatus(DirectState.ERROR, '直连失败', null);
    } else {
      this.setStatus(DirectState.IDLE, '', null);
    }
    Logger.info('EasyTierDirectService', `${TAG} 已停止直连: ${reason}`);
  }

  private setStatus(state: DirectState, message: string, route: DirectRoute | null): void {
    this.status = { state: state, message: message, route: route };
    this.listeners.forEach((listener) => {
      try {
        listener(this.status);
      } catch (err) {
        Logger.warn('EasyTierDirectService', `${TAG} 状态回调异常`, err);
      }
    });
  }
}
