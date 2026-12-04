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
  /** 默认网段之外的候选网段：由设置页写入并持久化 */
  private extraSubnets: string[] = [];
  private extraSubnetsLoaded: boolean = false;
  /** 每次备份恢复重置时递增，使重置前发起的读取结果不再写回 */
  private extraSubnetsGeneration: number = 0;
  /** 进行中的探测连同其后排队的补测；期间到达的调用共用它 */
  private probeFlight: Promise<void> | null = null;
  private reprobeRequested: boolean = false;
  private recheckTimerId: number = -1;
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
   * 保存后立即重新探测——新网段可能正是当前链路所在的网段。
   * 持久化失败时上抛，调用方据此提示；内存中的列表已更新。
   */
  async setExtraSubnets(subnets: string[]): Promise<string[]> {
    await this.loadExtraSubnets();
    const next: string[] = [];
    for (const subnet of subnets) {
      const normalized = normalizeUsbSubnet(subnet);
      if (normalized && next.indexOf(normalized) === -1 && next.length < EXTRA_SUBNETS_LIMIT) {
        next.push(normalized);
      }
    }
    this.extraSubnets = next;
    this.extraSubnetsLoaded = true;
    await PreferencesUtil.put(SettingsKeys.USB_TETHER_SUBNETS, JSON.stringify(next));
    await this.probe();
    return next.slice();
  }

  /**
   * 备份恢复后重新读取自定义网段并立即重新探测：
   * 内存中的列表否则会一直沿用到重启。
   */
  async reloadExtraSubnets(): Promise<void> {
    this.extraSubnetsGeneration++;
    this.extraSubnetsLoaded = false;
    this.extraSubnets = [];
    await this.probe();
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
      // 自定义网段还没读成功时候选是不完整的：只凭内置网段探测，会把自定义网段上的链路
      // 误判成离线。这一轮不更新链路状态，沿用上一次的结果，下一次探测重试读取
      if (!(await this.loadExtraSubnets())) {
        Logger.info(TAG, '自定义 USB 网段尚未读取成功，本轮探测不更新链路状态');
        return;
      }
      let onlineSubnet = '';
      for (const subnet of this.getCandidates()) {
        if (await UsbTetherMonitor.canBindGateway(subnet)) {
          onlineSubnet = subnet;
          break;
        }
      }
      this.applyState(onlineSubnet);
    } catch (err) {
      Logger.warn(TAG, `USB 链路探测异常: ${err}`);
    }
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
