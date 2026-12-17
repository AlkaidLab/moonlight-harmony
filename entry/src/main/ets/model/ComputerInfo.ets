/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { DEFAULT_HTTP_PORT, MAX_PORT } from '../common/NetworkConstants';
import { isLanIPv4Address, isLanAddress, isIPv6Address, isPublicAddress, detectAddressType, AddressType, getAddressTypeLabel, parseAddressAndPort, formatAddressForUrl } from '../utils/NetHelper';

/**
 * 电脑信息模型
 */
export enum ComputerState {
  UNKNOWN = 0,
  ONLINE = 1,
  OFFLINE = 2,
  PAIRING = 3
}

export enum PairState {
  NOT_PAIRED = 0,
  PAIRED = 1,
  PIN_WRONG = 2,
  FAILED = 3
}

export interface Resolution {
  width: number;
  height: number;
}

/**
 * selectBestAddress 所需的最小地址字段集
 * ComputerInfo 和 ObservableComputer 均满足此接口
 */
export interface AddressHolder {
  address: string;
  localAddress: string;
  remoteAddress: string;
  manualAddress?: string;
  manualAddresses?: string[];
  ipv6Address?: string;
  preferredAddress?: string;
  /**
   * 主机在 USB 共享网络网段上的地址。
   * 仅在 USB 链路在线时作为轮询候选参与竞速，不进入 selectBestAddress 回退链——
   * 连接目标始终是竞速验证过的 address。
   */
  usbAddress?: string;
  /**
   * 异地直连（EasyTier 严格直连）激活时使用的本地回环端点，例如 127.0.0.3:47989。
   * 仅在直连实例运行且已通过主机证书验证时存在；不写入持久化。
   * selectBestAddress 优先返回它，因此应用列表、配对和串流都会走 P2P 直连。
   */
  directAddress?: string;
}

/**
 * NvHttp 连接所需的最小主机信息
 * ComputerInfo 和 ObservableComputer 均满足此接口
 */
export interface NvHttpHost extends AddressHolder {
  serverCert: string;
  /** 自定义 HTTP 端口（默认 47989） */
  httpPort?: number;
  /** 缓存的 HTTPS 端口（轮询/连接时从 serverinfo 获取） */
  httpsPort?: number;
  /** 异地直连端点对应的 HTTPS 端口（等于直连 HTTP 基准端口 - 5） */
  directHttpsPort?: number;
}

export interface ComputerInfo extends NvHttpHost {
  uuid: string;
  name: string;
  macAddress: string;
  state: ComputerState;
  pairState: PairState;
  runningGameId: number;
  pairName: string;  // 配对时服务器返回的名称
  gpuType: string;
  maxSupportedResolution: Resolution;
  isNvidiaSoftware: boolean;
  // 主机头像 - 第一个应用的 boxArt URL
  boxArtUrl?: string;
}

/**
 * 选择最佳连接地址
 *
 * 核心原则：**已验证可达的地址 > 未验证的地址**
 *
 * `address` 字段由轮询竞速胜出者设置（raceForFirstSuccess），
 * 代表最近一次成功连接的地址，因此是已验证可达的。
 *
 * 旧逻辑无条件优先返回 localAddress（服务器自报的 LAN IP），即使用户
 * 在外网也会返回不可达的内网地址 → 导致 WAN 配对/连接失败。
 *
 * 修正后的优先级:
 *   1. 活跃地址（轮询胜出，已验证可达）
 *   2. 回退链（无活跃地址时，如首次添加/离线）
 */
export function selectBestAddress(computer: AddressHolder): string {
  // 0. 异地直连回环端点 — 只在 EasyTier 实例运行且主机证书验证通过后设置，
  //    优先级高于用户锁定地址，确保应用列表与串流都走同一条已验证的 P2P 路径。
  if (computer.directAddress) {
    return computer.directAddress;
  }

  // 1. 用户锁定的优先地址 — 跳过竞速，直接使用
  if (computer.preferredAddress) {
    return computer.preferredAddress;
  }

  // 2. 活跃地址存在 → 直接返回（已被最近一次轮询验证为可达）
  //    - LAN IP 胜出：低延迟 + 可达 ✓
  //    - 域名/WAN IP 胜出：可达 ✓（不假设 localAddress 也可达）
  if (computer.address) {
    return computer.address;
  }

  // — 以下为无活跃地址时的回退（首次添加后未轮询、离线恢复等） —

  // 3. 用户手动输入的地址（域名/IP，用户意图明确）
  if (computer.manualAddress) return computer.manualAddress;

  // 4. LAN IPv4（服务器自报，可能可达可能不可达）
  if (computer.localAddress && isLanIPv4Address(computer.localAddress)) {
    return computer.localAddress;
  }

  // 5. IPv6 LAN 地址
  if (computer.ipv6Address && isLanAddress(computer.ipv6Address)) {
    return computer.ipv6Address;
  }

  // 6. localAddress（非 LAN 类型）
  if (computer.localAddress) return computer.localAddress;

  // 7. IPv6 全局单播
  if (computer.ipv6Address) return computer.ipv6Address;

  // 8. WAN 外网地址
  if (computer.remoteAddress) return computer.remoteAddress;

  return '';
}

/**
 * 获取地址的网络类型描述
 */
export function getAddressNetworkLabel(address: string | undefined): string {
  return getAddressTypeLabel(address);
}

/**
 * 展示用地址：自定义 HTTP 端口时附加 :port，默认端口（47989）不附加
 * 端口实际存储在 httpPort 字段，地址字段只存主机名，直接展示会让用户
 * 以为自定义端口没生效
 */
export function formatDisplayAddress(computer: NvHttpHost): string {
  const selected = parseAddressAndPort(computer.directAddress || computer.manualAddress || computer.address);
  if (!selected.host) {
    return '';
  }
  // 与 NvHttp 构造器同一优先级：地址内嵌端口优先，其次 httpPort 字段
  const port = selected.port || computer.httpPort;
  if (port && port !== DEFAULT_HTTP_PORT && port > 0 && port <= MAX_PORT) {
    // 裸 IPv6 附端口前必须加方括号，否则 "fe80::1:30000" 有歧义
    return `${formatAddressForUrl(selected.host)}:${port}`;
  }
  return selected.host;
}

/**
 * 主机当前是否经 USB 共享网络地址连接：在线、活动地址就是 USB 地址，且没有把连接
 * 锁定到其他地址（锁定地址会跳过竞速直接作为连接目标，此时串流不走 USB）。
 *
 * 先读完全部字段再判定：界面按渲染时实际读取的属性建立依赖，若按某一条件提前短路，
 * 条件其余部分之后变化时不会触发刷新。
 */
export function isUsbActiveConnection(computer: AddressHolder, online: boolean): boolean {
  const usbAddress = computer.usbAddress ?? '';
  const address = computer.address;
  const preferred = parseAddressAndPort(computer.preferredAddress ?? '').host;
  return online && usbAddress !== '' && address === usbAddress &&
    (preferred === '' || preferred === usbAddress);
}

/**
 * 判断计算机是否有可用的 LAN 地址
 */
export function hasLanAddress(computer: ComputerInfo): boolean {
  return isLanAddress(computer.localAddress) ||
    isLanAddress(computer.address) ||
    isLanAddress(computer.manualAddress);
}

export class ComputerInfoBuilder {
  private info: ComputerInfo;

  constructor() {
    this.info = {
      uuid: '',
      name: '',
      address: '',
      localAddress: '',
      remoteAddress: '',
      manualAddress: undefined,
      manualAddresses: undefined,
      ipv6Address: undefined,
      preferredAddress: undefined,
      usbAddress: undefined,
      macAddress: '',
      state: ComputerState.UNKNOWN,
      pairState: PairState.NOT_PAIRED,
      runningGameId: 0,
      serverCert: '',
      pairName: '',
      gpuType: '',
      maxSupportedResolution: { width: 1920, height: 1080 },
      isNvidiaSoftware: false,
      boxArtUrl: '',
      httpPort: undefined,
      httpsPort: undefined,
      directAddress: undefined,
      directHttpsPort: undefined
    };
  }

  setUuid(uuid: string): ComputerInfoBuilder {
    this.info.uuid = uuid;
    return this;
  }

  setName(name: string): ComputerInfoBuilder {
    this.info.name = name;
    return this;
  }

  setAddress(address: string): ComputerInfoBuilder {
    this.info.address = address;
    return this;
  }

  setLocalAddress(localAddress: string): ComputerInfoBuilder {
    this.info.localAddress = localAddress;
    return this;
  }

  setRemoteAddress(remoteAddress: string): ComputerInfoBuilder {
    this.info.remoteAddress = remoteAddress;
    return this;
  }

  setManualAddress(manualAddress: string | undefined): ComputerInfoBuilder {
    this.info.manualAddress = manualAddress;
    return this;
  }

  setManualAddresses(manualAddresses: string[] | undefined): ComputerInfoBuilder {
    this.info.manualAddresses = manualAddresses;
    return this;
  }

  setIpv6Address(ipv6Address: string | undefined): ComputerInfoBuilder {
    this.info.ipv6Address = ipv6Address;
    return this;
  }

  setPreferredAddress(preferredAddress: string | undefined): ComputerInfoBuilder {
    this.info.preferredAddress = preferredAddress;
    return this;
  }

  setUsbAddress(usbAddress: string | undefined): ComputerInfoBuilder {
    this.info.usbAddress = usbAddress;
    return this;
  }

  setMacAddress(macAddress: string): ComputerInfoBuilder {
    this.info.macAddress = macAddress;
    return this;
  }

  setState(state: ComputerState): ComputerInfoBuilder {
    this.info.state = state;
    return this;
  }

  setPairState(pairState: PairState): ComputerInfoBuilder {
    this.info.pairState = pairState;
    return this;
  }

  setRunningGameId(gameId: number): ComputerInfoBuilder {
    this.info.runningGameId = gameId;
    return this;
  }

  setServerCert(cert: string): ComputerInfoBuilder {
    this.info.serverCert = cert;
    return this;
  }

  setPairName(pairName: string): ComputerInfoBuilder {
    this.info.pairName = pairName;
    return this;
  }

  setGpuType(gpuType: string): ComputerInfoBuilder {
    this.info.gpuType = gpuType;
    return this;
  }

  setMaxSupportedResolution(res: Resolution): ComputerInfoBuilder {
    this.info.maxSupportedResolution = res;
    return this;
  }

  setIsNvidiaSoftware(isNvidia: boolean): ComputerInfoBuilder {
    this.info.isNvidiaSoftware = isNvidia;
    return this;
  }

  setBoxArtUrl(url: string): ComputerInfoBuilder {
    this.info.boxArtUrl = url;
    return this;
  }

  setHttpPort(port: number | undefined): ComputerInfoBuilder {
    this.info.httpPort = port;
    return this;
  }

  setHttpsPort(port: number | undefined): ComputerInfoBuilder {
    this.info.httpsPort = port;
    return this;
  }

  build(): ComputerInfo {
    const result: ComputerInfo = {
      uuid: this.info.uuid,
      name: this.info.name,
      address: this.info.address,
      localAddress: this.info.localAddress,
      remoteAddress: this.info.remoteAddress,
      manualAddress: this.info.manualAddress,
      manualAddresses: this.info.manualAddresses,
      ipv6Address: this.info.ipv6Address,
      preferredAddress: this.info.preferredAddress,
      usbAddress: this.info.usbAddress,
      macAddress: this.info.macAddress,
      state: this.info.state,
      pairState: this.info.pairState,
      runningGameId: this.info.runningGameId,
      serverCert: this.info.serverCert,
      pairName: this.info.pairName,
      gpuType: this.info.gpuType,
      maxSupportedResolution: {
        width: this.info.maxSupportedResolution.width,
        height: this.info.maxSupportedResolution.height
      },
      isNvidiaSoftware: this.info.isNvidiaSoftware,
      boxArtUrl: this.info.boxArtUrl,
      httpPort: this.info.httpPort,
      httpsPort: this.info.httpsPort,
      directAddress: this.info.directAddress,
      directHttpsPort: this.info.directHttpsPort
    };
    return result;
  }
}
