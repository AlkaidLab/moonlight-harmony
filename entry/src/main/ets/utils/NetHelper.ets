/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { Str } from '../common/Str';

/**
 * 网络地址分析工具类
 *
 * 移植自 Android Moonlight 的 NetHelper.java / ComputerDetails.java / MdnsDiscoveryAgent.java，
 * 提供 IP 地址类型判断（LAN / WAN / VPN / link-local）能力。
 */

/**
 * 地址类型枚举
 */
export enum AddressType {
  /** RFC 1918 私有 IPv4 (10.x / 172.16-31.x / 192.168.x) 或 IPv4 loopback */
  LAN_IPV4 = 'LAN_IPV4',
  /** IPv6 link-local (fe80::/10) */
  IPV6_LINK_LOCAL = 'IPV6_LINK_LOCAL',
  /** IPv6 site-local / ULA (fc00::/7 即 fc/fd 前缀) */
  IPV6_ULA = 'IPV6_ULA',
  /** IPv6 全局单播地址 (排除 6to4 / Teredo) */
  IPV6_GLOBAL = 'IPV6_GLOBAL',
  /** IPv6 6to4 (2002::/16) 或 Teredo (2001:0000::/32) — 性能差 */
  IPV6_TUNNEL = 'IPV6_TUNNEL',
  /** 公网 IPv4 地址 */
  WAN = 'WAN',
  /** 环回地址 (127.x 或 ::1) */
  LOOPBACK = 'LOOPBACK',
  /** 无法识别 */
  UNKNOWN = 'UNKNOWN',
}

// ─────────────────────── IPv4 工具 ───────────────────────

/**
 * 将点分十进制的 IPv4 地址字符串解析为 4 字节数组。
 * 返回 null 表示格式无效。
 * 导出给网段匹配（ComputerNetworkPolicy）共用：地址分类与 CIDR 匹配必须对同一输入给出一致结果。
 */
export function parseIPv4(address: string): number[] | null {
  const parts = address.split('.');
  if (parts.length !== 4) {
    return null;
  }
  const bytes: number[] = [];
  for (const part of parts) {
    const n = parseInt(part, 10);
    if (isNaN(n) || n < 0 || n > 255 || part !== n.toString()) {
      return null;
    }
    bytes.push(n);
  }
  return bytes;
}

/**
 * 判断是否为 IPv4 私有地址 (RFC 1918)
 *
 * - 10.0.0.0/8
 * - 172.16.0.0/12  (172.16.0.0 – 172.31.255.255)
 * - 192.168.0.0/16
 *
 * 对应 Android NetHelper.isPrivateAddress()
 */
export function isPrivateIPv4(address: string): boolean {
  const bytes = parseIPv4(address);
  if (!bytes) {
    return false;
  }
  // 10.0.0.0/8
  if (bytes[0] === 10) {
    return true;
  }
  // 172.16.0.0/12
  if (bytes[0] === 172 && bytes[1] >= 16 && bytes[1] <= 31) {
    return true;
  }
  // 192.168.0.0/16
  if (bytes[0] === 192 && bytes[1] === 168) {
    return true;
  }
  return false;
}

/**
 * 判断是否为 IPv4 环回地址 (127.0.0.0/8)
 */
export function isLoopbackIPv4(address: string): boolean {
  const bytes = parseIPv4(address);
  return bytes !== null && bytes[0] === 127;
}

/**
 * 判断是否为 IPv4 link-local 地址 (169.254.0.0/16)
 */
export function isLinkLocalIPv4(address: string): boolean {
  const bytes = parseIPv4(address);
  return bytes !== null && bytes[0] === 169 && bytes[1] === 254;
}

/**
 * 判断地址字符串是否为合法的 IPv4 格式
 */
export function isIPv4Address(address: string): boolean {
  return parseIPv4(address) !== null;
}

// ─────────────────────── IPv6 工具 ───────────────────────

/**
 * 标准化 IPv6 地址：去除可能的 [] 包裹和 %scopeId 后缀
 */
function normalizeIPv6(address: string): string {
  let addr = address;
  // 去 []
  if (addr.startsWith('[') && addr.includes(']')) {
    addr = addr.substring(1, addr.indexOf(']'));
  }
  // 去 %scopeId
  const pctIdx = addr.indexOf('%');
  if (pctIdx !== -1) {
    addr = addr.substring(0, pctIdx);
  }
  return addr.toLowerCase();
}

/**
 * 判断地址字符串是否为 IPv6 格式（包含至少 2 个冒号）
 */
export function isIPv6Address(address: string): boolean {
  if (!address) {
    return false;
  }
  let colonCount = 0;
  for (const c of address) {
    if (c === ':') {
      colonCount++;
    }
  }
  return colonCount >= 2;
}

/**
 * 判断是否为 IPv6 link-local 地址 (fe80::/10)
 *
 * 对应 Android InetAddress.isLinkLocalAddress()
 */
export function isIPv6LinkLocal(address: string): boolean {
  if (!isIPv6Address(address)) {
    return false;
  }
  const addr = normalizeIPv6(address);
  return addr.startsWith('fe80:') || addr.startsWith('fe80%') || addr === 'fe80' ||
    addr.startsWith('fe9') || addr.startsWith('fea') || addr.startsWith('feb');
}

/**
 * 判断是否为 IPv6 ULA 地址 (fc00::/7，即 fc 或 fd 开头)
 */
export function isIPv6ULA(address: string): boolean {
  if (!isIPv6Address(address)) {
    return false;
  }
  const addr = normalizeIPv6(address);
  return addr.startsWith('fc') || addr.startsWith('fd');
}

/**
 * 判断是否为 IPv6 site-local 地址 (fec0::/10，已弃用但仍需识别)
 *
 * 对应 Android InetAddress.isSiteLocalAddress()
 */
export function isIPv6SiteLocal(address: string): boolean {
  if (!isIPv6Address(address)) {
    return false;
  }
  const addr = normalizeIPv6(address);
  return addr.startsWith('fec') || addr.startsWith('fed') || addr.startsWith('fee') || addr.startsWith('fef');
}

/**
 * 判断是否为 IPv6 6to4 隧道地址 (2002::/16) — 性能差
 */
export function isIPv6_6to4(address: string): boolean {
  if (!isIPv6Address(address)) {
    return false;
  }
  const addr = normalizeIPv6(address);
  return addr.startsWith('2002:');
}

/**
 * 判断是否为 IPv6 Teredo 隧道地址 (2001:0000::/32) — 性能差
 */
export function isIPv6Teredo(address: string): boolean {
  if (!isIPv6Address(address)) {
    return false;
  }
  const addr = normalizeIPv6(address);
  // 2001:0000: 或 2001:0:
  return addr.startsWith('2001:0000:') || addr.startsWith('2001:0:');
}

/**
 * 判断是否为 IPv6 环回地址 (::1)
 */
export function isIPv6Loopback(address: string): boolean {
  if (!isIPv6Address(address)) {
    return false;
  }
  const addr = normalizeIPv6(address);
  return addr === '::1' || addr === '0000:0000:0000:0000:0000:0000:0000:0001';
}

// ─────────────────────── 综合判断 ───────────────────────

/**
 * 判断地址是否为 LAN 地址（私有 IPv4 / loopback / link-local IPv4）
 *
 * 等价于 Android NetHelper.isLanAddress():
 *   addr.isSiteLocalAddress() || addr.isLoopbackAddress() || isPrivateAddress(addr)
 */
export function isLanAddress(addressStr: string | undefined | null): boolean {
  if (!addressStr) {
    return false;
  }

  // 去掉端口号
  const address = stripPort(addressStr);

  if (isIPv4Address(address)) {
    return isPrivateIPv4(address) || isLoopbackIPv4(address) || isLinkLocalIPv4(address);
  }

  // IPv6: link-local / ULA / site-local 都视为 LAN
  if (isIPv6Address(address)) {
    return isIPv6LinkLocal(address) || isIPv6ULA(address) || isIPv6SiteLocal(address) || isIPv6Loopback(address);
  }

  return false;
}

/**
 * 判断地址是否为公网地址
 *
 * 等价于 Android ComputerDetails.isPublicAddress()
 */
export function isPublicAddress(addressStr: string | undefined | null): boolean {
  if (!addressStr) {
    return false;
  }
  const address = stripPort(addressStr);

  if (isIPv4Address(address)) {
    return !isPrivateIPv4(address) && !isLoopbackIPv4(address) && !isLinkLocalIPv4(address);
  }

  // 非 LAN 类型的 IPv6 全局地址（排除隧道）
  if (isIPv6Address(address)) {
    return !isIPv6LinkLocal(address) && !isIPv6ULA(address) && !isIPv6SiteLocal(address) &&
      !isIPv6Loopback(address) && !isIPv6_6to4(address) && !isIPv6Teredo(address);
  }

  return false;
}

/**
 * 判断 IPv4 地址是否为 LAN IPv4 地址
 *
 * 等价于 Android ComputerDetails.isLanIpv4Address()
 */
export function isLanIPv4Address(addressStr: string | undefined | null): boolean {
  if (!addressStr) {
    return false;
  }
  const address = stripPort(addressStr);
  if (!isIPv4Address(address)) {
    return false;
  }
  return isPrivateIPv4(address) || isLoopbackIPv4(address) || isLinkLocalIPv4(address);
}

/**
 * 检测地址类型
 */
export function detectAddressType(addressStr: string | undefined | null): AddressType {
  if (!addressStr) {
    return AddressType.UNKNOWN;
  }
  const address = stripPort(addressStr);

  // IPv4
  if (isIPv4Address(address)) {
    if (isLoopbackIPv4(address)) {
      return AddressType.LOOPBACK;
    }
    if (isPrivateIPv4(address) || isLinkLocalIPv4(address)) {
      return AddressType.LAN_IPV4;
    }
    return AddressType.WAN;
  }

  // IPv6
  if (isIPv6Address(address)) {
    if (isIPv6Loopback(address)) {
      return AddressType.LOOPBACK;
    }
    if (isIPv6LinkLocal(address)) {
      return AddressType.IPV6_LINK_LOCAL;
    }
    if (isIPv6ULA(address) || isIPv6SiteLocal(address)) {
      return AddressType.IPV6_ULA;
    }
    if (isIPv6_6to4(address) || isIPv6Teredo(address)) {
      return AddressType.IPV6_TUNNEL;
    }
    return AddressType.IPV6_GLOBAL;
  }

  return AddressType.UNKNOWN;
}

/**
 * 获取地址类型的中文描述（用于 UI 显示）
 */
export function getAddressTypeLabel(addressStr: string | undefined | null): string {
  const type = detectAddressType(addressStr);
  switch (type) {
    case AddressType.LAN_IPV4:
      return Str.get($r('app.string.misc_addr_lan'));
    case AddressType.IPV6_LINK_LOCAL:
      return Str.get($r('app.string.misc_addr_ipv6_link'));
    case AddressType.IPV6_ULA:
      return Str.get($r('app.string.misc_addr_ipv6_lan'));
    case AddressType.IPV6_GLOBAL:
      return Str.get($r('app.string.misc_addr_ipv6_public'));
    case AddressType.IPV6_TUNNEL:
      return Str.get($r('app.string.misc_addr_ipv6_tunnel'));
    case AddressType.WAN:
      return Str.get($r('app.string.misc_addr_remote'));
    case AddressType.LOOPBACK:
      return Str.get($r('app.string.misc_addr_loopback'));
    default:
      return Str.get($r('app.string.misc_unknown'));
  }
}

// ─────────────────────── 内部工具 ───────────────────────

/**
 * 从一组地址中选出最佳 IPv6 全局地址
 *
 * 移植自 Android MdnsDiscoveryAgent.getBestIpv6Address()
 *
 * 过滤规则：
 *   - 排除 link-local、site-local/ULA、loopback
 *   - 排除 6to4 (2002::/16) 和 Teredo (2001:0000::/32) 隧道地址
 *   - 优先选择 IPv6 全局单播地址
 *
 * @param addresses 地址字符串数组（纯 IP，无端口）
 * @returns 最佳 IPv6 全局地址，无则返回 undefined
 */
export function getBestIpv6Address(addresses: string[]): string | undefined {
  for (const addr of addresses) {
    if (!isIPv6Address(addr)) continue;
    const type = detectAddressType(addr);
    if (type === AddressType.IPV6_GLOBAL) {
      return addr;
    }
  }
  return undefined;
}

/**
 * 判断地址是否为 IPv6 全局单播地址（可用于 WAN 连接）
 */
export function isIPv6Global(address: string): boolean {
  return detectAddressType(address) === AddressType.IPV6_GLOBAL;
}

/**
 * 从地址字符串中去除端口号
 * 支持: "192.168.1.1:47989" -> "192.168.1.1"
 *       "[fe80::1]:47989"   -> "fe80::1"
 *       "fe80::1%eth0"      -> "fe80::1"
 */
function stripPort(addressStr: string): string {
  let addr = addressStr.trim();

  // [IPv6]:port 格式
  if (addr.startsWith('[')) {
    const closeBracket = addr.indexOf(']');
    if (closeBracket !== -1) {
      addr = addr.substring(1, closeBracket);
    }
  } else if (isIPv6Address(addr)) {
    // 纯 IPv6 无端口，直接返回
    return normalizeIPv6(addr);
  } else {
    // IPv4:port 或纯 IPv4
    const colonIdx = addr.lastIndexOf(':');
    if (colonIdx !== -1) {
      const possiblePort = addr.substring(colonIdx + 1);
      const portNum = parseInt(possiblePort, 10);
      if (!isNaN(portNum) && portNum > 0 && portNum <= 65535 && possiblePort === portNum.toString()) {
        addr = addr.substring(0, colonIdx);
      }
    }
  }

  // 去 %scopeId
  const pctIdx = addr.indexOf('%');
  if (pctIdx !== -1) {
    addr = addr.substring(0, pctIdx);
  }

  return addr;
}

// =============================================================================
// 地址解析与格式化
// =============================================================================

/**
 * 地址解析结果
 */
export interface AddressPort {
  host: string;
  port?: number;
}

/**
 * 解析地址字符串，提取主机和可选端口
 *
 * 支持格式：
 *   - "192.168.1.1"          → { host: "192.168.1.1" }
 *   - "192.168.1.1:47989"    → { host: "192.168.1.1", port: 47989 }
 *   - "::1"                  → { host: "::1" }
 *   - "[::1]:47989"          → { host: "::1", port: 47989 }
 *   - "hostname:47989"       → { host: "hostname", port: 47989 }
 */
export function parseAddressAndPort(input: string): AddressPort {
  const trimmed = input.trim();

  // [IPv6]:port 格式
  if (trimmed.startsWith('[')) {
    const closeBracket = trimmed.indexOf(']');
    if (closeBracket > 0) {
      const host = trimmed.substring(1, closeBracket);
      if (closeBracket < trimmed.length - 1 && trimmed.charAt(closeBracket + 1) === ':') {
        const port = parseInt(trimmed.substring(closeBracket + 2));
        if (port > 0 && port <= 65535) {
          const result: AddressPort = { host, port };
          return result;
        }
      }
      const result: AddressPort = { host };
      return result;
    }
  }

  // 裸 IPv6 地址（多个冒号），无法分离端口
  if (isIPv6Address(trimmed)) {
    const result: AddressPort = { host: trimmed };
    return result;
  }

  // IPv4 或主机名，最多一个冒号作为端口分隔符
  const colonIndex = trimmed.indexOf(':');
  if (colonIndex > 0 && trimmed.indexOf(':', colonIndex + 1) === -1) {
    const host = trimmed.substring(0, colonIndex);
    const port = parseInt(trimmed.substring(colonIndex + 1));
    if (port > 0 && port <= 65535) {
      const result: AddressPort = { host, port };
      return result;
    }
  }

  const result: AddressPort = { host: trimmed };
  return result;
}

/**
 * Extract the host advertised by Sunshine in sessionUrl0.
 *
 * The native Moonlight core still resolves SERVER_INFORMATION.address for
 * the RTSP socket. This host is therefore a fallback for cases where the
 * selected hostname can no longer be resolved after /launch or /resume.
 */
export function parseRtspSessionHost(sessionUrl: string): string {
  const match = /^(?:rtsp|rtspenc):\/\/([^/?#]+)/i.exec(sessionUrl.trim());
  if (!match || match.length < 2) {
    return '';
  }

  return parseAddressAndPort(match[1]).host;
}

/**
 * 格式化地址用于 URL：IPv6 地址需要加方括号
 *
 *   - "fe80::1"      → "[fe80::1]"
 *   - "192.168.1.1"  → "192.168.1.1"
 *   - "[::1]"        → "[::1]"  (已有方括号则不变)
 */
export function formatAddressForUrl(addr: string): string {
  if (addr.includes(':') && !addr.startsWith('[')) {
    return `[${addr}]`;
  }
  return addr;
}
