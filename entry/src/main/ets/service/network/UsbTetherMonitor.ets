/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { socket } from '@kit.NetworkKit';
import { PreferencesUtil } from '../../utils/PreferencesUtil';
import { parseAddressAndPort } from '../../utils/NetHelper';
import { Logger } from '../../common/Logger';
import { SettingsKeys } from '../SettingsService';
import {
  UsbLinkState,
  getUsbSubnetGateway,
  isAddressInSubnet,
  normalizeUsbSubnet,
  parseStoredUsbSubnets
} from './ComputerNetworkPolicy';

const TAG = 'UsbTetherMonitor';

/** 内置候选网段：HarmonyOS「USB 共享网络」实测值（MatePad Pro 13.2 2025 / API 26） */
const DEFAULT_USB_SUBNETS: string[] = ['192.168.11.0/24'];
/** 默认网段之外最多保存的自定义网段数 */
const EXTRA_SUBNETS_LIMIT = 8;

/**
 * 链路复查间隔。tether 网卡不触发系统网络事件，开关共享网络只能靠轮询感知；
 * 仅当链路在线或有主机保存过 USB 地址时才启用。
 */
const LINK_RECHECK_PERIOD_MS = 15_000;
/** 自定义网段读取失败后的重试间隔：从复查间隔起逐次加倍，到此为止 */
const CONFIG_RETRY_MAX_MS = 60_000;

/**
 * USB 共享网络（RNDIS）链路探测器
 *
 * 平板开启「USB 共享网络」后持有网段内首个主机地址（如 192.168.11.1），PC 经 DHCP
 * 拿到同网段地址。该网卡对 getAllNets() 不可见，因此改为把 TCP socket bind 到该
 * 地址：成功 ⇔ 本机持有它 ⇔ 链路存在；失败立即返回，零网络副作用。
 *
 * 开关共享网络是系统 API，本类只感知链路、不做任何开启动作。
 */
export class UsbTetherMonitor {
  private link: UsbLinkState = { online: false, subnet: '' };
  /** 链路边沿计数：每次上线 / 下线 / 换网段递增，与列表页是否在轮询无关 */
  private linkEdgeSeq: number = 0;
  /** 默认网段之外的候选网段：由设置页写入并持久化 */
  private extraSubnets: string[] = [];
  private extraSubnetsLoaded: boolean = false;
  /** 每次换一份配置（保存、导入备份、还原默认设置）时递增：之前的读取不写回，之前开始的探测不发布 */
  private extraSubnetsGeneration: number = 0;
  /** 换配置之前已经在写入的那次网段保存；恢复值要排在它之后落盘 */
  private extraSubnetsSaveFlight: Promise<void> | null = null;
  /** 进行中的探测连同其后排队的补测；期间到达的调用共用它 */
  private probeFlight: Promise<void> | null = null;
  private reprobeRequested: boolean = false;
  private recheckTimerId: number = -1;
  /** 列表页的主机轮询是否在进行；读取失败后的重试只在此时安排 */
  private hostPollingActive: boolean = false;
  private configRetryTimerId: number = -1;
  private configRetryDelayMs: number = LINK_RECHECK_PERIOD_MS;
  /** 首次探测结果已写入日志；之后只在状态变化时记录 */
  private stateLogged: boolean = false;
  private listener: ((link: UsbLinkState) => void) | null = null;

  /** 内置默认网段 */
  static getDefaultSubnets(): string[] {
    return DEFAULT_USB_SUBNETS.slice();
  }

  /** 链路状态发生变化（上线/下线/网段切换）时回调一次 */
  setLinkListener(listener: ((link: UsbLinkState) => void) | null): void {
    this.listener = listener;
  }

  getLinkState(): UsbLinkState {
    return { online: this.link.online, subnet: this.link.subnet };
  }

  /**
   * 链路边沿计数。发现流程在开始时记下、提交前比对：期间变过就说明发生过边沿，
   * 哪怕链路下线后又回到同一个网段、代次与网段都和开始时一样。
   */
  getLinkEdgeSeq(): number {
    return this.linkEdgeSeq;
  }

  /** 地址（可带 :port）是否经由当前在线的 USB 链路 */
  isUsbTransport(address: string): boolean {
    if (!this.link.online) {
      return false;
    }
    const host = parseAddressAndPort(address).host;
    return host !== '' && isAddressInSubnet(host, this.link.subnet);
  }

  /** 地址（可带 :port）是否落在任一候选 USB 子网内，与链路当前是否在线无关 */
  isCandidateAddress(address: string): boolean {
    const host = parseAddressAndPort(address).host;
    if (!host) {
      return false;
    }
    for (const subnet of this.getCandidates()) {
      if (isAddressInSubnet(host, subnet)) {
        return true;
      }
    }
    return false;
  }

  /** 候选子网：用户自定义的在前，其次内置默认值 */
  getCandidates(): string[] {
    const candidates: string[] = [];
    for (const subnet of this.extraSubnets) {
      if (candidates.indexOf(subnet) === -1) {
        candidates.push(subnet);
      }
    }
    for (const subnet of DEFAULT_USB_SUBNETS) {
      if (candidates.indexOf(subnet) === -1) {
        candidates.push(subnet);
      }
    }
    return candidates;
  }

  /** 默认网段之外的自定义候选网段（已规范化） */
  getExtraSubnets(): string[] {
    return this.extraSubnets.slice();
  }

  /**
   * 覆盖保存自定义候选网段（设置页入口）：逐个校验规范化并去重，非法项丢弃。
   * 写入排队串行，写成功后才采用新列表，并立即重新探测——新网段可能正是当前链路所在的网段。
   * 写入失败时上抛，调用方据此提示；内存里不采用新列表，下一次探测按存储里现在的值重新读取。
   * 写入期间配置被导入备份 / 还原默认设置接管时，不采用新列表，等接管的写入落盘后重读，
   * 返回存储里现在生效的列表。
   */
  async setExtraSubnets(subnets: string[]): Promise<string[]> {
    const next: string[] = [];
    for (const subnet of subnets) {
      const normalized = normalizeUsbSubnet(subnet);
      if (normalized && next.indexOf(normalized) === -1 && next.length < EXTRA_SUBNETS_LIMIT) {
        next.push(normalized);
      }
    }
    // 调用时就记下代次、排进写入队列。等首次读取可能要一会儿，那段时间里到来的恢复
    //（导入备份、还原默认设置）因此排在这一笔之后，恢复值最后落盘；等完了才登记的话，
    // 恢复早已完成，这一笔会带着恢复后的代次落到恢复值之上
    const generation = this.extraSubnetsGeneration;
    const prev = this.extraSubnetsSaveFlight ?? Promise.resolve();
    const writing = prev.catch((): void => { }).then(async (): Promise<void> => {
      // 可能还有一次首次读取没回来：等它结束，免得它和下面的写入交错
      await this.loadExtraSubnets();
      await PreferencesUtil.put(SettingsKeys.USB_TETHER_SUBNETS, JSON.stringify(next));
    });
    this.extraSubnetsSaveFlight = writing;
    try {
      await writing;
    } catch (err) {
      // 存储里现在是哪个值并不确定（put 成功、flush 失败时偏好缓存里已是新值）：
      // 内存里的列表不再当作已加载，下一次探测重新读取
      this.extraSubnetsLoaded = false;
      await this.probe();
      throw err as Error;
    }
    let replaced = false;
    if (generation === this.extraSubnetsGeneration) {
      this.extraSubnets = next;
      this.extraSubnetsLoaded = true;
      // 带着旧列表开始的那一轮探测不再发布结果，由下面的探测按新列表重探
      this.extraSubnetsGeneration++;
    } else {
      // 写入期间配置被导入备份 / 还原默认设置接管：以存储里现在的值为准，重新读取。
      // 接管的写入排在这次保存之后，等它也落盘再重读，否则读到的是它落盘之前的值
      replaced = true;
      this.extraSubnetsLoaded = false;
      await (this.extraSubnetsSaveFlight ?? Promise.resolve()).catch((): void => { });
    }
    await this.probe();
    // 被接管时返回现在真正生效的列表，设置页显示的才与存储一致
    return (replaced ? this.getExtraSubnets() : next).slice();
  }

  /**
   * 整份清空或替换偏好（还原默认设置、导入备份）时调用：replace 是那一次的清空与写回。
   * replace 在网段写入队列里执行，与设置页的保存共用同一条队列。排在前面的保存先落盘，再被清空，
   * 不会落在清空之后把旧值写回来；replace 执行期间到来的保存排在它之后落盘（后来的操作生效）。
   * 只等在途保存、自己清空是不够的：等待结束之后开始的保存会落在清空之后，谁也管不到它。
   * 恢复值按存储里的原样传入，备份里没有这一项时传空串：空值不写入（偏好已被 replace 清空，
   * 键不在就是默认网段），多写一次空值只会多一种失败——还原默认设置会因此提示失败，
   * 导入没有这一项的旧备份会因此中断。
   * 调用时立即换配置代次：在途的保存不再采用自己写的列表，在途的读取与探测不写回、不发布。
   * 这一步结束之后作废一次内存里的列表并重新探测：等待期间开始的读取可能读到落盘之前的值。
   */
  async withSubnetsReplaced(replace: () => Promise<void>, storedValue: string): Promise<void> {
    this.extraSubnetsGeneration++;
    this.extraSubnetsLoaded = false;
    this.extraSubnets = [];
    const prev = this.extraSubnetsSaveFlight ?? Promise.resolve();
    this.extraSubnetsSaveFlight = prev.catch((): void => { }).then(async (): Promise<void> => {
      await replace();
      if (storedValue) {
        await PreferencesUtil.put(SettingsKeys.USB_TETHER_SUBNETS, storedValue);
      }
    });
    await this.extraSubnetsSaveFlight;
    this.extraSubnetsGeneration++;
    this.extraSubnetsLoaded = false;
    this.extraSubnets = [];
    await this.probe();
  }

  /**
   * 只恢复网段、不清空偏好（偏好已经清空过，或值来自别处）时用这个。整份清空或替换偏好要走
   * withSubnetsReplaced，否则清空与保存之间会留出空档。
   */
  async restoreSubnets(storedValue: string): Promise<void> {
    await this.withSubnetsReplaced(async (): Promise<void> => {
    }, storedValue);
  }

  /**
   * 确保自定义网段已读进内存，已读过则立即返回。返回候选列表是否完整：读取失败、或读取被备份恢复
   * 作废且尚未重读时为 false，此时自定义网段里的地址认不出是 USB 地址，下一次探测会重试读取。
   * 手动添加主机前调用，调用方要检查返回值。
   */
  async ensureExtraSubnetsLoaded(): Promise<boolean> {
    return this.loadExtraSubnets();
  }

  /**
   * 探测链路，状态变化时发出回调。
   * 探测进行中再次调用会排到其后：调用方 await 到的一定是开始于本次调用之后的探测结果
   *（多处要在探测返回后立即按链路状态行事）；期间的多次调用合并为一次补测。
   */
  probe(): Promise<void> {
    if (this.probeFlight) {
      this.reprobeRequested = true;
      return this.probeFlight;
    }
    this.probeFlight = this.probeLoop();
    return this.probeFlight;
  }

  private async probeLoop(): Promise<void> {
    try {
      do {
        this.reprobeRequested = false;
        await this.probeOnce();
      } while (this.reprobeRequested);
    } finally {
      this.probeFlight = null;
    }
  }

  /** 探测一轮：逐个把候选网段的网关地址 bind 一次，结果写入链路状态 */
  private async probeOnce(): Promise<void> {
    try {
      // 候选列表属于读到它的那一份配置。等待读取、以及 bind 期间配置被换掉（设置页保存、导入备份、
      // 还原默认设置）的话，这一轮是按旧网段探测的，结果不发布，交给排在后面的补测按新配置重新探测。
      // 代次要在等读取之前记下：等读取的那一小段里配置也可能被换掉（列表被清空，只剩内置网段可探），
      // 记晚了这一轮会带着新代次发布只凭内置网段得出的离线状态
      const generation = this.extraSubnetsGeneration;
      // 自定义网段还没读成功时候选是不完整的：只凭内置网段探测，会把自定义网段上的链路
      // 误判成离线。这一轮不更新链路状态，沿用上一次的结果，下一次探测重试读取
      if (!(await this.loadExtraSubnets())) {
        Logger.info(TAG, '自定义 USB 网段尚未读取成功，本轮探测不更新链路状态');
        this.scheduleConfigRetry();
        return;
      }
      this.cancelConfigRetry();
      let onlineSubnet = '';
      for (const subnet of this.getCandidates()) {
        if (await UsbTetherMonitor.canBindGateway(subnet)) {
          onlineSubnet = subnet;
          break;
        }
      }
      if (generation !== this.extraSubnetsGeneration) {
        Logger.info(TAG, '探测期间自定义 USB 网段已变化，本轮结果不发布');
        return;
      }
      this.applyState(onlineSubnet);
    } catch (err) {
      Logger.warn(TAG, `USB 链路探测异常: ${err}`);
    }
  }

  /**
   * 列表页的主机轮询开始 / 结束。结束时停掉复查，并取消还没到期的读取重试。
   */
  setHostPollingActive(active: boolean): void {
    this.hostPollingActive = active;
    if (!active) {
      this.setRecheckNeeded(false);
      this.cancelConfigRetry();
    }
  }

  /**
   * 自定义网段读取失败后的重试。只在没有别的途径会再触发探测时才需要：
   * 列表页轮询中、复查定时器没开（链路离线，也没有主机保存过 USB 地址）——
   * 这时每 5 秒的主机轮询不探测 USB，不重试的话即使偏好恢复过来也发现不了 USB 主机。
   * 间隔逐次加倍，读取成功即停。
   */
  private scheduleConfigRetry(): void {
    if (!this.hostPollingActive || this.recheckTimerId !== -1 || this.configRetryTimerId !== -1) {
      return;
    }
    const delay = this.configRetryDelayMs;
    this.configRetryDelayMs = Math.min(delay * 2, CONFIG_RETRY_MAX_MS);
    this.configRetryTimerId = setTimeout(() => {
      this.configRetryTimerId = -1;
      this.probe().catch((err: Error) => {
        Logger.warn(TAG, `USB 网段读取重试失败: ${err}`);
      });
    }, delay);
  }

  private cancelConfigRetry(): void {
    if (this.configRetryTimerId !== -1) {
      clearTimeout(this.configRetryTimerId);
      this.configRetryTimerId = -1;
    }
    this.configRetryDelayMs = LINK_RECHECK_PERIOD_MS;
  }

  /**
   * 按需开启低频复查。仅在 USB 相关时调用方才置 true，其余时间完全静默。
   */
  setRecheckNeeded(needed: boolean): void {
    if (!needed) {
      if (this.recheckTimerId !== -1) {
        clearInterval(this.recheckTimerId);
        this.recheckTimerId = -1;
      }
      // 复查本来会带来的下一次探测没有了。自定义网段还没读成功的话，把重试的责任交回给探测器，
      // 否则偏好恢复过来也没有途径发现 USB 主机（典型：移除最后一台缓存过 USB 地址的主机）
      if (!this.extraSubnetsLoaded) {
        this.scheduleConfigRetry();
      }
      return;
    }
    if (this.recheckTimerId === -1) {
      this.recheckTimerId = setInterval(() => {
        this.probe().catch((err: Error) => {
          Logger.warn(TAG, `USB 链路定时复查失败: ${err}`);
        });
      }, LINK_RECHECK_PERIOD_MS);
    }
  }

  private applyState(onlineSubnet: string): void {
    const next = normalizeUsbSubnet(onlineSubnet);
    const subnet = next === null ? '' : next;
    const online = subnet !== '';
    const changed = online !== this.link.online || subnet !== this.link.subnet;
    // 首次探测无论结果如何都记一行日志，便于在真机上确认探测确实执行过
    if (!changed && this.stateLogged) {
      return;
    }
    this.stateLogged = true;
    if (changed) {
      this.linkEdgeSeq++;
    }
    this.link = { online: online, subnet: subnet };
    Logger.info(TAG, `USB 共享网络链路${online ? '在线' : '离线'}${subnet ? ` (${subnet})` : ''}`);
    if (changed && this.listener) {
      this.listener(this.getLinkState());
    }
  }

  /**
   * 读取自定义网段。返回内存中的列表能否当作完整的候选：
   * 已加载，或本次读取成功时为 true；读取失败、或读取被备份恢复作废且尚未重读时为 false。
   */
  private async loadExtraSubnets(): Promise<boolean> {
    if (this.extraSubnetsLoaded) {
      return true;
    }
    const generation = this.extraSubnetsGeneration;
    let extraSubnets: string[] = [];
    try {
      // 用 getStrict：get 会把读取失败吞成默认值，失败的那一次就会被当成「没有自定义网段」缓存起来
      const saved = await PreferencesUtil.getStrict<string>(SettingsKeys.USB_TETHER_SUBNETS, '');
      extraSubnets = parseStoredUsbSubnets(saved);
    } catch (err) {
      // 不标记为已加载：下一次探测重试，否则自定义网段会一直缺失到重启
      Logger.warn(TAG, `读取自定义 USB 网段失败: ${err}`);
      return false;
    }
    // 等待期间设置页写入了新列表：内存里已经是更新的那份，迟到的旧结果不覆盖
    if (this.extraSubnetsLoaded) {
      return true;
    }
    // 等待期间备份恢复让这次读取作废：重置后的列表还没读回来
    if (generation !== this.extraSubnetsGeneration) {
      return false;
    }
    this.extraSubnets = extraSubnets;
    this.extraSubnetsLoaded = true;
    return true;
  }

  /** bind 网段网关地址成功 ⇔ 本机持有该地址 ⇔ tether 网卡存在 */
  private static async canBindGateway(subnet: string): Promise<boolean> {
    const gateway = getUsbSubnetGateway(subnet);
    if (!gateway) {
      return false;
    }
    const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
    try {
      await tcp.bind({ address: gateway, port: 0, family: 1 });
      return true;
    } catch (_e) {
      return false;
    } finally {
      try {
        tcp.close();
      } catch (_e) {
        // 关闭失败忽略：socket 可能未绑定成功
      }
    }
  }
}
