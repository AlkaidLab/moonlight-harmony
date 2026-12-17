/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { AddressHolder } from '../../model/ComputerInfo';
import { isLanAddress, isLanIPv4Address, isLoopbackIPv4, parseAddressAndPort, parseIPv4 } from '../../utils/NetHelper';

export enum ServerIdentityDisposition {
  MATCH = 0,
  RECONCILE_DISCOVERED = 1,
  MISSING = 2,
  MISMATCH = 3
}

export interface AddressCollectionOptions {
  includePreferred?: boolean;
  excludeLoopbackIPv4?: boolean;
  /** 仅 USB 共享网络链路在线时置 true：usbAddress 只有此时才可能可达 */
  includeUsb?: boolean;
}

/** 对服务器返回的 UUID 做无副作用分类。 */
export function classifyServerIdentity(
  computerUuid: string,
  serverUniqueId: string | undefined | null
): ServerIdentityDisposition {
  if (!serverUniqueId) {
    return ServerIdentityDisposition.MISSING;
  }
  if (computerUuid === serverUniqueId) {
    return ServerIdentityDisposition.MATCH;
  }
  if (computerUuid.startsWith('discovered-')) {
    return ServerIdentityDisposition.RECONCILE_DISCOVERED;
  }
  return ServerIdentityDisposition.MISMATCH;
}

/**
 * 收集电脑的已知地址并保持稳定顺序。
 * 状态轮询使用默认选项；诊断可额外包含锁定地址并过滤回环 IPv4。
 */
export function collectKnownAddresses(
  computer: AddressHolder,
  options?: AddressCollectionOptions
): string[] {
  const addresses = new Set<string>();
  const add = (address: string | undefined): void => {
    if (!address) return;
    if (options?.excludeLoopbackIPv4 && isLoopbackIPv4(address)) return;
    addresses.add(address);
  };

  if (options?.includePreferred) {
    add(computer.preferredAddress);
  }
  add(computer.manualAddress);
  if (computer.manualAddresses) {
    for (const address of computer.manualAddresses) {
      add(address);
    }
  }
  add(computer.address);
  add(computer.localAddress);
  add(computer.remoteAddress);
  add(computer.ipv6Address);
  if (options?.includeUsb) {
    add(computer.usbAddress);
  }
  return Array.from(addresses);
}

// ═══════════════════════════════════════════════════════════
// USB 共享网络（tether）传输策略
//
// 平板开启「USB 共享网络」后，平板持有网段内首个主机地址，PC 经 DHCP
// 拿到同网段地址。该网卡对 getAllNets() 不可见，链路状态由
// UsbTetherMonitor 探测并以下面的 UsbLinkState 交给纯函数判定。
// ═══════════════════════════════════════════════════════════

/** USB 共享网络链路状态；subnet 为规范化的 IPv4 CIDR（如 192.168.11.0/24），离线时为空串 */
export interface UsbLinkState {
  online: boolean;
  subnet: string;
}

/** 解析十进制数字串，非数字或超过 3 位返回 -1（用于 CIDR 前缀；地址部分统一走 NetHelper.parseIPv4） */
function parseDigits(text: string): number {
  if (text.length === 0 || text.length > 3) {
    return -1;
  }
  let value = 0;
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code < 48 || code > 57) {
      return -1;
    }
    value = value * 10 + (code - 48);
  }
  return value;
}

/**
 * 判断 IPv4 地址是否落在 CIDR 子网内。
 * 任一参数非法（非 IPv4、缺 `/`、前缀不在 0–32）一律返回 false。
 */
export function isAddressInSubnet(address: string, subnet: string): boolean {
  const slash = subnet.indexOf('/');
  if (slash <= 0) {
    return false;
  }
  const base = parseIPv4(subnet.substring(0, slash));
  const prefix = parseDigits(subnet.substring(slash + 1));
  const target = parseIPv4(address);
  if (!base || !target || prefix < 0 || prefix > 32) {
    return false;
  }
  const fullOctets = Math.floor(prefix / 8);
  const restBits = prefix % 8;
  for (let i = 0; i < fullOctets; i++) {
    if (target[i] !== base[i]) {
      return false;
    }
  }
  if (restBits === 0) {
    return true;
  }
  const mask = (0xFF << (8 - restBits)) & 0xFF;
  return (target[fullOctets] & mask) === (base[fullOctets] & mask);
}

/**
 * 校验并规范化候选 USB 子网：必须是 IPv4 CIDR 且前缀在 8–30 之间，
 * 返回网络地址形式的 CIDR；非法返回 null。
 * 过宽会把普通局域网误判成 USB 链路，过窄则没有可用的主机地址。
 */
export function normalizeUsbSubnet(subnet: string): string | null {
  const text = subnet.trim();
  const slash = text.indexOf('/');
  if (slash <= 0) {
    return null;
  }
  const base = parseIPv4(text.substring(0, slash));
  const prefix = parseDigits(text.substring(slash + 1));
  if (!base || prefix < 8 || prefix > 30) {
    return null;
  }
  const network = base.slice();
  const fullOctets = Math.floor(prefix / 8);
  const restBits = prefix % 8;
  // 前缀未占满的八位组属于主机位：部分占用的按掩码保留，完全未占用的清零
  const firstHostOctet = restBits === 0 ? fullOctets : fullOctets + 1;
  if (restBits !== 0) {
    const mask = (0xFF << (8 - restBits)) & 0xFF;
    network[fullOctets] = base[fullOctets] & mask;
  }
  for (let i = firstHostOctet; i < 4; i++) {
    network[i] = 0;
  }
  return `${network[0]}.${network[1]}.${network[2]}.${network[3]}/${prefix}`;
}

/**
 * 网段内的首个主机地址：tether 场景下由开启共享网络的平板持有
 * （如 192.168.11.0/24 → 192.168.11.1），bind 它成功即说明链路存在。
 */
export function getUsbSubnetGateway(subnet: string): string {
  const normalized = normalizeUsbSubnet(subnet);
  if (!normalized) {
    return '';
  }
  const base = parseIPv4(normalized.substring(0, normalized.indexOf('/')));
  if (!base) {
    return '';
  }
  return `${base[0]}.${base[1]}.${base[2]}.${base[3] + 1}`;
}

/** 地址（可带 :port）是否经由当前在线的 USB 共享网络链路 */
export function isUsbLinkAddress(address: string, link: UsbLinkState): boolean {
  if (!link.online || !link.subnet) {
    return false;
  }
  const host = parseAddressAndPort(address).host;
  return host !== '' && isAddressInSubnet(host, link.subnet);
}

/**
 * 计算 mergeServerInfo 应写入的 localAddress。
 *
 * USB 传输时 Sunshine 自报的 LocalIP 是 PC 的 USB 网卡地址，写入会让
 * Wi-Fi 局域网地址丢失、关闭共享网络后无地址可回退，因此保持原值。
 * 其余规则与历史行为一致：过滤 127.x 回环，并清理遗留的回环值。
 */
export function mergeLocalAddress(
  current: string,
  serverLocal: string,
  connectedAddress: string,
  isUsbTransport: boolean,
  preserveExistingLan: boolean = false
): string {
  if (isUsbTransport) {
    return current;
  }
  if (serverLocal && !isLoopbackIPv4(serverLocal)) {
    // Sunshine's LocalIP is the server-side socket address for this request.
    // A manual/VPN address can therefore be reported here even when the saved
    // LAN address is still needed as the fallback candidate.
    if (preserveExistingLan && isLanIPv4Address(current)) {
      return current;
    }
    return serverLocal;
  }
  if (current && isLoopbackIPv4(current)) {
    return connectedAddress;
  }
  return current;
}

/** 保留同一主机已有的手动地址，最新验证地址由 address 字段承载。 */
export function mergeManualAddress(current: string, requested: string): string {
  if (current && current !== requested) {
    return current;
  }
  return requested;
}

/** 轮询成功结果的优先层级，数值越小越优先 */
export enum PollResultTier {
  USB_TETHER = 0,
  LAN = 1,
  OTHER = 2,
}

/** 对轮询候选地址分层：在线 USB 链路上的地址 > 局域网地址 > 其他（域名/公网） */
export function classifyPollAddressTier(address: string, link: UsbLinkState): PollResultTier {
  if (isUsbLinkAddress(address, link)) {
    return PollResultTier.USB_TETHER;
  }
  if (isLanAddress(address)) {
    return PollResultTier.LAN;
  }
  return PollResultTier.OTHER;
}

/** 轮询层级 a 是否高于 b（USB 链路 > LAN > 其他） */
export function isHigherPollTier(a: PollResultTier, b: PollResultTier): boolean {
  return a !== b && (a === PollResultTier.USB_TETHER || b === PollResultTier.OTHER);
}

// ═══════════════════════════════════════════════════════════
// USB 主机发现（网段扫描）与网段配置
// ═══════════════════════════════════════════════════════════

/** 扫描范围上限：前缀短于 /24 的网段主机过多，只扫网关所在的 /24 */
const USB_SCAN_PREFIX_LIMIT = 24;

/**
 * 列出 USB 子网内需要探测的主机地址，按地址升序。
 * 跳过网络地址、网关（平板自身）和广播地址；非法子网返回空列表。
 * 前缀短于 /24 时只扫网关所在的 /24——tether 的 DHCP 地址与网关同段。
 */
export function listUsbScanTargets(subnet: string): string[] {
  const targets: string[] = [];
  const normalized = normalizeUsbSubnet(subnet);
  if (!normalized) {
    return targets;
  }
  const slash = normalized.indexOf('/');
  const network = parseIPv4(normalized.substring(0, slash));
  const prefix = parseDigits(normalized.substring(slash + 1));
  if (!network || prefix < 0) {
    return targets;
  }
  const effectivePrefix = Math.max(prefix, USB_SCAN_PREFIX_LIMIT);
  const networkValue = ((network[0] * 256 + network[1]) * 256 + network[2]) * 256 + network[3];
  const blockSize = Math.pow(2, 32 - effectivePrefix);
  // 网络地址 +1 是网关，+2 起才是可能分配给主机的水位；块尾 -1 是广播地址
  const firstHost = networkValue + 2;
  const lastHost = networkValue + blockSize - 2;
  for (let value = firstHost; value <= lastHost; value++) {
    targets.push(`${Math.floor(value / 16777216)}.${Math.floor(value / 65536) % 256}.${Math.floor(value / 256) % 256}.${value % 256}`);
  }
  return targets;
}

/** USB 子网文本的解析结果：valid 为规范化后的网段，invalid 为无法识别的片段 */
export interface UsbSubnetListParseResult {
  valid: string[];
  invalid: string[];
}

/**
 * 解析用户输入的 USB 子网列表：支持中英文逗号、分号和空白分隔。
 * 每段规范化为网络地址形式的 CIDR；无法识别的片段原样放进 invalid。
 */
export function parseUsbSubnetList(text: string): UsbSubnetListParseResult {
  const result: UsbSubnetListParseResult = { valid: [], invalid: [] };
  const parts = text.split(/[,，;；\s]+/);
  for (const part of parts) {
    const trimmed = part.trim();
    if (!trimmed) {
      continue;
    }
    const normalized = normalizeUsbSubnet(trimmed);
    if (!normalized) {
      result.invalid.push(trimmed);
    } else if (result.valid.indexOf(normalized) === -1) {
      result.valid.push(normalized);
    }
  }
  return result;
}

/** 解析持久化的 USB 子网列表（JSON 字符串数组）；数据损坏时返回空列表 */
export function parseStoredUsbSubnets(json: string): string[] {
  const result: string[] = [];
  if (!json) {
    return result;
  }
  try {
    const items = JSON.parse(json) as string[];
    for (const item of items) {
      const normalized = normalizeUsbSubnet(item);
      if (normalized && result.indexOf(normalized) === -1) {
        result.push(normalized);
      }
    }
  } catch (_e) {
    // 数据损坏按空列表处理，交给默认网段兜底
  }
  return result;
}
