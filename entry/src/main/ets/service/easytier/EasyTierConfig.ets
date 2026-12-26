/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * EasyTier 严格直连配置渲染。
 *
 * 与 Android V+ 的 LanDirectConfig 保持同一份参数：
 * - no_tun + p2p_only + enable_encryption + disable_relay_data
 * - 在 127.0.0.3 上监听 HTTP/HTTPS/RTSP 与视频/控制/音频 UDP 端口，
 *   转发到主机的 EasyTier 虚拟 IPv4。
 * - expected_peer_keys 绑定主机公钥，确保加密数据只发给已开通的主机。
 */

import { fileIo } from '@kit.CoreFileKit';
import { CryptoUtil } from '../../utils/CryptoUtil';
import { Logger } from '../../common/Logger';
import { Str } from '../../common/Str';
import { EasyTierConfiguration, EasyTierEnrollmentRecord } from './EasyTierTypes';

/** Android V+ 使用的回环地址；127.0.0.3 避开 127.0.0.1 上可能的本地服务。 */
export const EASYTIER_LOOPBACK = '127.0.0.3';
/** Sunshine HTTPS 端口 = HTTP 端口 - 5。 */
export const EASYTIER_HTTPS_OFFSET = -5;
const TCP_OFFSETS: number[] = [-5, 0, 21];
const UDP_OFFSETS: number[] = [9, 10, 11, 12];
const MAX_PORT = 65535;

function tomlQuote(value: string): string {
  return JSON.stringify(value);
}

function base64OfHex(hex: string): string {
  const bytes = CryptoUtil.hexToBytes(hex);
  return bufferBase64(bytes);
}

function bufferBase64(bytes: Uint8Array): string {
  // 手写 base64，避免在配置渲染路径上依赖 ArkTS buffer 的类型推断。
  const table = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  let result = '';
  for (let i = 0; i < bytes.length; i += 3) {
    const b0 = bytes[i];
    const b1 = i + 1 < bytes.length ? bytes[i + 1] : 0;
    const b2 = i + 2 < bytes.length ? bytes[i + 2] : 0;
    result += table.charAt((b0 >> 2) & 0x3f);
    result += table.charAt(((b0 & 0x03) << 4) | ((b1 >> 4) & 0x0f));
    result += i + 1 < bytes.length ? table.charAt(((b1 & 0x0f) << 2) | ((b2 >> 6) & 0x03)) : '=';
    result += i + 2 < bytes.length ? table.charAt(b2 & 0x3f) : '=';
  }
  return result;
}

/** 解析严格 IPv4，返回 4 个八位组；非法返回 null。 */
function ipv4Parts(value: string): number[] | null {
  const parts = value.split('.');
  if (parts.length !== 4) {
    return null;
  }
  const result: number[] = [];
  for (const part of parts) {
    if (!/^(0|[1-9][0-9]{0,2})$/.test(part)) {
      return null;
    }
    const parsed = Number(part);
    if (!Number.isInteger(parsed) || parsed < 0 || parsed > 255) {
      return null;
    }
    result.push(parsed);
  }
  return result;
}

function isUsablePublicKey(hex: string): boolean {
  return /^[0-9a-f]{64}$/.test(hex) && hex !== '0'.repeat(64);
}

function isPrintableNetworkName(name: string): boolean {
  if (name.length < 1 || name.length > 128) {
    return false;
  }
  for (let i = 0; i < name.length; i++) {
    const code = name.charCodeAt(i);
    if (code < 0x21 || code > 0x7e) {
      return false;
    }
  }
  return true;
}

/**
 * 校验 discovery peer URI。
 * @param allowTcp 备用 peer 允许 tcp://，主 peer 只允许 udp://。
 */
function isDiscoveryPeer(value: string, allowTcp: boolean): boolean {
  if (value.length < 1 || value.length > 512) {
    return false;
  }
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 0x21 || code > 0x7e) {
      return false;
    }
  }
  const match = value.match(/^(udp|tcp):\/\/(\[[0-9A-Fa-f:.%]+\]|[^:/?#]+):([0-9]{1,5})$/);
  if (!match) {
    return false;
  }
  if (match[1] === 'tcp' && !allowTcp) {
    return false;
  }
  const port = Number(match[3]);
  return Number.isInteger(port) && port >= 1 && port <= MAX_PORT;
}

/** 补齐旧记录可能缺失的可选字段，返回独立副本。 */
export function normalizeEasyTierConfiguration(config: EasyTierConfiguration): EasyTierConfiguration {
  const backups = config.discoveryBackupPeers ?? [];
  const normalized: EasyTierConfiguration = {
    networkName: config.networkName,
    hostPublicKeyHex: config.hostPublicKeyHex,
    hostVirtualIpv4: config.hostVirtualIpv4,
    clientVirtualIpv4: config.clientVirtualIpv4,
    discoveryPeer: config.discoveryPeer,
    httpPort: config.httpPort,
    discoveryBackupPeers: backups
  };
  return normalized;
}

/** 校验 Sunshine 下发的配置；任何一项不合法都拒绝开通。 */
export function validateEasyTierConfiguration(config: EasyTierConfiguration): boolean {
  if (!isPrintableNetworkName(config.networkName)) {
    return false;
  }
  if (!isUsablePublicKey(config.hostPublicKeyHex)) {
    return false;
  }
  const host = ipv4Parts(config.hostVirtualIpv4);
  const client = ipv4Parts(config.clientVirtualIpv4);
  if (!host || !client) {
    return false;
  }
  if (host[0] < 1 || host[0] > 223 || host[0] === 127 || host[3] < 1 || host[3] > 254) {
    return false;
  }
  if (client[3] < 1 || client[3] > 254) {
    return false;
  }
  if (host[0] !== client[0] || host[1] !== client[1] || host[2] !== client[2]) {
    return false;
  }
  if (host[3] === client[3]) {
    return false;
  }
  if (!Number.isInteger(config.httpPort) || config.httpPort < 6 || config.httpPort > 65514) {
    return false;
  }
  if (!isDiscoveryPeer(config.discoveryPeer, false)) {
    return false;
  }
  const backups = config.discoveryBackupPeers ?? [];
  if (backups.length > 2) {
    return false;
  }
  const seen = new Set<string>();
  seen.add(config.discoveryPeer);
  for (const peer of backups) {
    if (!isDiscoveryPeer(peer, true) || seen.has(peer)) {
      return false;
    }
    seen.add(peer);
  }
  return true;
}

/** EasyTier 信任主机文件中的单条主机记录。 */
interface TrustedHostEntry {
  pubkey: string;
  groups: string[];
  allow_relay: boolean;
  allowed_proxy_cidrs: string[];
  reusable: boolean;
  expiry_unix: number;
  created_at_unix: number;
}

/** EasyTier 信任主机文件：只信任已开通主机的公钥，禁止中继与代理网段。 */
export function trustedHostsJson(hostPublicKeyHex: string): string {
  if (!isUsablePublicKey(hostPublicKeyHex)) {
    throw new Error(Str.get($r('app.string.main_et_host_pubkey_invalid')));
  }
  const entry: TrustedHostEntry = {
    pubkey: base64OfHex(hostPublicKeyHex),
    groups: [],
    allow_relay: false,
    allowed_proxy_cidrs: [],
    reusable: true,
    expiry_unix: 4102444800,
    created_at_unix: Math.floor(Date.now() / 1000)
  };
  const root: Record<string, TrustedHostEntry> = {};
  root[hostPublicKeyHex] = entry;
  return JSON.stringify(root, null, 2);
}

/** 写信任主机文件。文件位于应用沙箱，EasyTier 进程内读取。 */
export function writeTrustedHosts(path: string, hostPublicKeyHex: string): void {
  const content = trustedHostsJson(hostPublicKeyHex);
  const file = fileIo.openSync(path,
    fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
  try {
    fileIo.writeSync(file.fd, content);
  } finally {
    fileIo.closeSync(file);
  }
}

/** 生成稳定的实例名：ml-direct-<uuid 去分隔符>。 */
export function instanceName(hostUuid: string): string {
  const cleaned = hostUuid.replace(/[^a-zA-Z0-9]/g, '').toLowerCase();
  const suffix = cleaned.length > 0 ? cleaned : 'host';
  return `ml-direct-${suffix.slice(0, 48)}`;
}

/** 渲染 EasyTier TOML。loopback 默认 127.0.0.3；系统不允许绑定 127.0.0.3 时回退 127.0.0.1。 */
export function renderEasyTierConfig(instance: string, record: EasyTierEnrollmentRecord,
  privateKeyHex: string, trustedHostsPath: string,
  loopback: string = EASYTIER_LOOPBACK): string {
  const config = record.configuration;
  if (!validateEasyTierConfiguration(config)) {
    throw new Error(Str.get($r('app.string.main_et_config_verify_failed')));
  }
  if (!/^[0-9a-f]{64}$/.test(privateKeyHex) || privateKeyHex === '0'.repeat(64)) {
    throw new Error(Str.get($r('app.string.main_et_device_privkey_invalid')));
  }
  if (!isUsablePublicKey(record.clientPublicKeyHex)) {
    throw new Error(Str.get($r('app.string.main_et_device_pubkey_invalid')));
  }
  if (trustedHostsPath.trim().length === 0) {
    throw new Error(Str.get($r('app.string.main_et_trusted_hosts_path_empty')));
  }

  const lines: string[] = [];
  lines.push(`instance_name = ${tomlQuote(instance)}`);
  lines.push(`hostname = ${tomlQuote('MoonlightHarmony')}`);
  lines.push(`ipv4 = ${tomlQuote(`${config.clientVirtualIpv4}/24`)}`);
  lines.push(`credential_file = ${tomlQuote(trustedHostsPath)}`);
  lines.push('dhcp = false');
  lines.push('listeners = ["udp://0.0.0.0:0", "tcp://0.0.0.0:0"]');
  lines.push('[network_identity]');
  lines.push(`network_name = ${tomlQuote(config.networkName)}`);
  lines.push('[secure_mode]');
  lines.push('enabled = true');
  lines.push(`local_private_key = ${tomlQuote(base64OfHex(privateKeyHex))}`);
  lines.push(`local_public_key = ${tomlQuote(base64OfHex(record.clientPublicKeyHex))}`);

  const peers = [config.discoveryPeer].concat(config.discoveryBackupPeers ?? []);
  for (const peer of peers) {
    lines.push('[[peer]]');
    lines.push(`uri = ${tomlQuote(peer)}`);
  }

  const forward = (protocol: string, offset: number): void => {
    const port = config.httpPort + offset;
    if (port < 1 || port > MAX_PORT) {
      return;
    }
    lines.push('[[port_forward]]');
    lines.push(`proto = ${tomlQuote(protocol)}`);
    lines.push(`bind_addr = ${tomlQuote(`${loopback}:${port}`)}`);
    lines.push(`dst_addr = ${tomlQuote(`${config.hostVirtualIpv4}:${port}`)}`);
  };
  for (const offset of TCP_OFFSETS) {
    forward('tcp', offset);
  }
  for (const offset of UDP_OFFSETS) {
    forward('udp', offset);
  }

  lines.push('[flags]');
  lines.push('no_tun = true');
  lines.push('p2p_only = true');
  lines.push('enable_encryption = true');
  lines.push('disable_relay_data = true');
  lines.push('bind_device = false');
  lines.push('disable_upnp = true');
  lines.push('latency_first = false');
  lines.push('enable_ipv6 = true');
  lines.push('enable_exit_node = false');
  lines.push('proxy_forward_by_system = false');
  lines.push('enable_kcp_proxy = false');
  lines.push('disable_kcp_input = true');
  lines.push('enable_quic_proxy = false');
  lines.push('disable_quic_input = true');
  lines.push('[experimental_strict_data]');
  lines.push('advertise_v1 = true');
  lines.push('require_v1 = true');
  lines.push(`expected_peer_keys = [${tomlQuote(`0:${config.hostPublicKeyHex}`)}]`);

  return lines.join('\n') + '\n';
}
