/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { NvHttp } from '../service/streaming/NvHttp';
import { WakeOnLan } from '../service/network/WakeOnLan';
import {
  AddressType,
  detectAddressType,
  formatAddressForUrl,
  getBestIpv6Address,
  isIPv4Address,
  isIPv6Global,
  isLanAddress,
  isPrivateIPv4,
  isPublicAddress,
  parseAddressAndPort,
  parseRtspSessionHost,
} from './NetHelper';
import { formatDisplayAddress, isUsbActiveConnection, selectBestAddress, AddressHolder } from '../model/ComputerInfo';
import {
  classifyPollAddressTier,
  collectKnownAddresses,
  getUsbSubnetGateway,
  isAddressInSubnet,
  isHigherPollTier,
  isUsbLinkAddress,
  listUsbScanTargets,
  mergeLocalAddress,
  normalizeUsbSubnet,
  parseStoredUsbSubnets,
  parseUsbSubnetList,
  PollResultTier,
  UsbLinkState
} from '../service/network/ComputerNetworkPolicy';
import { ConnectionPath, ConnectionPathService } from '../service/network/ConnectionPathService';
import { Logger } from '../common/Logger';

const TAG = 'NetworkSelfCheck';

/**
 * 网络契约自检
 *
 * 鸿蒙工程没有引入 ohosTest 框架，无法跑传统单元测试。
 * 本文件作为「启动期自检」替代方案，对网络层的纯函数契约做断言，
 * 挂表立即在日志看到。
 *
 * 覆盖范围：
 * - NvHttp.isTransientNetworkError：robust retry 是否触发
 * - NetHelper：地址分类、端口解析、URL 格式化
 * - WakeOnLan.isValidMacAddress：WOL 输入格式校验
 * - selectBestAddress：连接地址优先级模型
 * - USB 共享网络：子网匹配、传输守卫、轮询层级、扫描目标、网段配置解析、USB 活动判定
 *
 * 为什么优先测这些：
 * - 它直接决定 ServerInfo 等关键路径是否进入 robust retry 兜底
 * - 地址分类/选择错误会导致 LAN/WAN/IPv6 连接走错目标
 * - WOL MAC 格式错误会生成无效魔术包
 * - 漏判 → 用户看到偶发失败；误判 → 浪费 retry 配额（可接受）
 * - 所有用例均为纯函数，不触发真实 DNS/UDP/HTTP 请求
 *
 * 任何修改网络错误关键词、地址分类规则、地址优先级的人都应同步更新本文件，
 * 否则启动 hilog 会报告契约破坏。
 */
interface ClassifierCase {
  msg: string;
  expected: boolean;
  reason: string;
}

type Comparable = string | number | boolean | undefined;

interface BooleanCase {
  name: string;
  actual: boolean;
  expected: boolean;
  reason: string;
}

interface StringCase {
  name: string;
  actual: string | undefined;
  expected: string | undefined;
  reason: string;
}

interface NumberCase {
  name: string;
  actual: number;
  expected: number;
  reason: string;
}

interface AddressParseCase {
  input: string;
  expectedHost: string;
  expectedPort?: number;
  reason: string;
}

const TRANSIENT_CASES: ClassifierCase[] = [
  // 必须算瞬时（应 retry）
  { msg: 'Connection timeout', expected: true, reason: 'timeout 是典型瞬时错误' },
  { msg: 'request timed out', expected: true, reason: 'timeout 变体' },
  { msg: 'Error code: 1007900028', expected: true, reason: 'rcp Timeout 错误码' },
  { msg: 'Connection refused', expected: true, reason: 'TCP refused 是连接级瞬时' },
  { msg: 'Network unreachable', expected: true, reason: '网络层不可达' },
  { msg: 'Could not resolve host: example.com', expected: true, reason: 'DNS 失败' },
  { msg: 'getaddrinfo ENOTFOUND', expected: true, reason: 'DNS 失败变体' },
  { msg: 'connect failed', expected: true, reason: 'rcp connect 失败' },
  { msg: 'Connection reset by peer', expected: true, reason: 'TCP RST 应走 retry 自愈' },
  { msg: 'ECONNRESET', expected: true, reason: 'TCP RST 变体' },
  { msg: 'Request was canceled', expected: true, reason: '被 session.close() 级联取消' },
  { msg: 'Operation cancelled', expected: true, reason: '英式拼写变体' },
  { msg: 'Error code: 1007900003', expected: true, reason: 'rcp Canceled 错误码' },
  // 大小写边界
  { msg: 'TIMEOUT', expected: true, reason: '全大写应被 lowercase 后匹配' },

  // 必须不算瞬时（不应 retry，是真实业务错误）
  { msg: 'HTTP 401 Unauthorized', expected: false, reason: '认证失败不应静默重试' },
  { msg: 'HTTP 404 Not Found', expected: false, reason: '资源不存在' },
  { msg: 'HTTP 500 Internal Server Error', expected: false, reason: '服务端真实错误' },
  { msg: 'Certificate verification failed', expected: false, reason: '证书错误必须暴露' },
  { msg: 'Invalid response format', expected: false, reason: '协议层错误' },
  // 边界：空消息不应被算瞬时（避免无消息时疯狂重试）
  { msg: '', expected: false, reason: '空字符串不匹配任何关键词' },
];

/**
 * 已知的"子串歧义"用例：理论上业务消息含 timeout 等关键词会被误判瞬时。
 * 实际 Sunshine 错误消息把 HTTP 状态码独立返回，不会出现这类拼接，
 * 所以这里只断言"如果将来出现这种歧义消息，行为是被算作瞬时（重试 N 次后失败）"。
 * 用于显式记录 trade-off，避免未来误以为是 bug。
 */
const KNOWN_AMBIGUOUS_CASES: ClassifierCase[] = [
  { msg: '401 Auth token timeout', expected: true, reason: '子串歧义：timeout 触发瞬时（trade-off 接受）' },
];

export class NetworkErrorClassifierSelfCheck {
  /**
   * 启动时调用一次。失败仅日志告警，不阻断应用启动。
   * @returns 失败用例数（0 表示全部通过）
   */
  static run(): number {
    let failed = 0;
    failed += NetworkErrorClassifierSelfCheck.runTransientErrorCases();
    failed += NetworkErrorClassifierSelfCheck.runNetHelperCases();
    failed += NetworkErrorClassifierSelfCheck.runConnectionPathCases();
    failed += NetworkErrorClassifierSelfCheck.runWakeOnLanCases();
    failed += NetworkErrorClassifierSelfCheck.runAddressSelectionCases();
    failed += NetworkErrorClassifierSelfCheck.runDisplayAddressCases();
    failed += NetworkErrorClassifierSelfCheck.runUsbTetherCases();

    if (failed === 0) {
      Logger.info(TAG, 'network self-check passed');
    } else {
      Logger.error(TAG, 'network self-check FAILED:', failed, 'cases broken');
    }
    return failed;
  }

  private static runTransientErrorCases(): number {
    let failed = 0;
    for (const c of TRANSIENT_CASES) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual(
        'NvHttp.isTransientNetworkError',
        `message=${c.msg}`,
        NvHttp.isTransientNetworkError(c.msg),
        c.expected,
        c.reason);
    }
    for (const c of KNOWN_AMBIGUOUS_CASES) {
      const actual = NvHttp.isTransientNetworkError(c.msg);
      if (actual !== c.expected) {
        Logger.warn(TAG,
          `AMBIGUOUS CASE CHANGED: isTransientNetworkError(${c.msg}) = ${String(actual)}, was ${String(c.expected)} — review needed`);
      }
    }
    const errCase = new Error('Connection timeout');
    failed += NetworkErrorClassifierSelfCheck.expectEqual(
      'NvHttp.isTransientNetworkError',
      'Error vs string equivalence',
      NvHttp.isTransientNetworkError(errCase),
      NvHttp.isTransientNetworkError(errCase.message),
      '同一错误负载用 Error 或 string 传入应分类一致');

    if (failed === 0) {
      Logger.info(TAG,
        `transient error classifier self-check passed (${TRANSIENT_CASES.length} cases + equivalence)`);
    } else {
      Logger.error(TAG, 'transient error classifier self-check FAILED:', failed, 'cases broken');
    }
    return failed;
  }

  private static runNetHelperCases(): number {
    let failed = 0;

    const boolCases: BooleanCase[] = [
      { name: 'isIPv4Address 192.168.1.10', actual: isIPv4Address('192.168.1.10'), expected: true, reason: '标准 IPv4' },
      { name: 'isIPv4Address 256.1.1.1', actual: isIPv4Address('256.1.1.1'), expected: false, reason: 'IPv4 字节不能超过 255' },
      { name: 'isIPv4Address 01.2.3.4', actual: isIPv4Address('01.2.3.4'), expected: false, reason: '拒绝带前导零的歧义 IPv4' },
      { name: 'isPrivateIPv4 10/8', actual: isPrivateIPv4('10.2.3.4'), expected: true, reason: 'RFC1918 10/8' },
      { name: 'isPrivateIPv4 172.16/12 lower', actual: isPrivateIPv4('172.16.0.1'), expected: true, reason: 'RFC1918 172.16 起点' },
      { name: 'isPrivateIPv4 172.31/12 upper', actual: isPrivateIPv4('172.31.255.254'), expected: true, reason: 'RFC1918 172.31 终点' },
      { name: 'isPrivateIPv4 172.32 outside', actual: isPrivateIPv4('172.32.0.1'), expected: false, reason: '172.32 已是公网段' },
      { name: 'isPrivateIPv4 192.168/16', actual: isPrivateIPv4('192.168.50.2'), expected: true, reason: 'RFC1918 192.168/16' },
      { name: 'isLanAddress IPv4 with port', actual: isLanAddress('192.168.1.10:47989'), expected: true, reason: '解析 IPv4:port 后识别 LAN' },
      { name: 'isLanAddress IPv4 link-local', actual: isLanAddress('169.254.1.10'), expected: true, reason: 'IPv4 link-local 视为 LAN' },
      { name: 'isLanAddress bracket IPv6 link-local', actual: isLanAddress('[fe80::1%wlan0]:47989'), expected: true, reason: 'IPv6 link-local 带 scope/port' },
      { name: 'isLanAddress IPv6 ULA', actual: isLanAddress('fd00::1234'), expected: true, reason: 'IPv6 ULA 视为 LAN' },
      { name: 'isPublicAddress IPv4 WAN', actual: isPublicAddress('8.8.8.8'), expected: true, reason: '公网 IPv4' },
      { name: 'isPublicAddress private IPv4', actual: isPublicAddress('192.168.1.10'), expected: false, reason: '私网 IPv4 不应算 WAN' },
      { name: 'isPublicAddress IPv6 global', actual: isPublicAddress('2001:4860:4860::8888'), expected: true, reason: 'IPv6 全局单播' },
      { name: 'isPublicAddress IPv6 6to4 tunnel', actual: isPublicAddress('2002:c000:0201::1'), expected: false, reason: '6to4 隧道不作为优选公网 IPv6' },
      { name: 'isPublicAddress IPv6 Teredo tunnel', actual: isPublicAddress('2001:0:4136:e378:8000:63bf:3fff:fdd2'), expected: false, reason: 'Teredo 隧道不作为优选公网 IPv6' },
      { name: 'isIPv6Global global', actual: isIPv6Global('240e:1234::1'), expected: true, reason: '普通 IPv6 全局单播' },
      { name: 'isIPv6Global ULA', actual: isIPv6Global('fc00::1'), expected: false, reason: 'ULA 不是全局地址' },
    ];

    for (const c of boolCases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('NetHelper', c.name, c.actual, c.expected, c.reason);
    }

    const typeCases: StringCase[] = [
      { name: 'detectAddressType loopback IPv4', actual: detectAddressType('127.0.0.1'), expected: AddressType.LOOPBACK, reason: 'IPv4 loopback' },
      { name: 'detectAddressType LAN IPv4', actual: detectAddressType('10.0.0.5'), expected: AddressType.LAN_IPV4, reason: '私网 IPv4' },
      { name: 'detectAddressType WAN IPv4', actual: detectAddressType('1.1.1.1'), expected: AddressType.WAN, reason: '公网 IPv4' },
      { name: 'detectAddressType IPv6 loopback', actual: detectAddressType('::1'), expected: AddressType.LOOPBACK, reason: 'IPv6 loopback' },
      { name: 'detectAddressType IPv6 link-local', actual: detectAddressType('fe80::abcd'), expected: AddressType.IPV6_LINK_LOCAL, reason: 'IPv6 link-local' },
      { name: 'detectAddressType IPv6 ULA', actual: detectAddressType('fd12::1'), expected: AddressType.IPV6_ULA, reason: 'IPv6 ULA' },
      { name: 'detectAddressType IPv6 tunnel', actual: detectAddressType('2002:c000:0201::1'), expected: AddressType.IPV6_TUNNEL, reason: 'IPv6 6to4 隧道' },
      { name: 'detectAddressType IPv6 global', actual: detectAddressType('240e:1234::1'), expected: AddressType.IPV6_GLOBAL, reason: 'IPv6 全局地址' },
      { name: 'detectAddressType hostname', actual: detectAddressType('moonlight.example.com'), expected: AddressType.UNKNOWN, reason: '域名无法静态分类' },
      { name: 'getBestIpv6Address skips tunnels', actual: getBestIpv6Address(['fe80::1', '2002:c000:0201::1', '240e:1234::1']), expected: '240e:1234::1', reason: '优选全局 IPv6，跳过 link-local/tunnel' },
      { name: 'formatAddressForUrl IPv4', actual: formatAddressForUrl('192.168.1.10'), expected: '192.168.1.10', reason: 'IPv4 不加方括号' },
      { name: 'formatAddressForUrl IPv6', actual: formatAddressForUrl('fe80::1'), expected: '[fe80::1]', reason: 'URL 中 IPv6 必须加方括号' },
      { name: 'formatAddressForUrl bracket IPv6', actual: formatAddressForUrl('[::1]'), expected: '[::1]', reason: '已有方括号不重复添加' },
      { name: 'parseRtspSessionHost IPv4', actual: parseRtspSessionHost('rtsp://192.168.1.10:48010'), expected: '192.168.1.10', reason: '提取 Sunshine 返回的 IPv4 RTSP 主机' },
      { name: 'parseRtspSessionHost IPv6', actual: parseRtspSessionHost('rtspenc://[240e:1234::10]:48010'), expected: '240e:1234::10', reason: '提取 Sunshine 返回的带方括号 IPv6 RTSP 主机' },
      { name: 'parseRtspSessionHost rejects HTTP', actual: parseRtspSessionHost('https://sunshine.example.com:47984'), expected: '', reason: '只接受 RTSP 会话 URL' },
    ];

    for (const c of typeCases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('NetHelper', c.name, c.actual, c.expected, c.reason);
    }

    const parseCases: AddressParseCase[] = [
      { input: '192.168.1.10', expectedHost: '192.168.1.10', reason: '纯 IPv4' },
      { input: '192.168.1.10:47989', expectedHost: '192.168.1.10', expectedPort: 47989, reason: 'IPv4:port' },
      { input: 'sunshine.local:47989', expectedHost: 'sunshine.local', expectedPort: 47989, reason: 'hostname:port' },
      { input: '[::1]:47989', expectedHost: '::1', expectedPort: 47989, reason: '[IPv6]:port' },
      { input: '::1', expectedHost: '::1', reason: '裸 IPv6 不拆端口' },
      { input: 'sunshine.local:99999', expectedHost: 'sunshine.local:99999', reason: '非法端口保留为 host 原文' },
    ];

    for (const c of parseCases) {
      const actual = parseAddressAndPort(c.input);
      failed += NetworkErrorClassifierSelfCheck.expectEqual('NetHelper.parseAddressAndPort', `${c.input} host`, actual.host, c.expectedHost, c.reason);
      failed += NetworkErrorClassifierSelfCheck.expectEqual('NetHelper.parseAddressAndPort', `${c.input} port`, actual.port, c.expectedPort, c.reason);
    }

    NetworkErrorClassifierSelfCheck.logGroupResult('NetHelper', failed);
    return failed;
  }

  private static runWakeOnLanCases(): number {
    let failed = 0;
    const cases: BooleanCase[] = [
      { name: 'colon lowercase MAC', actual: WakeOnLan.isValidMacAddress('aa:bb:cc:dd:ee:ff'), expected: true, reason: '标准冒号分隔 MAC' },
      { name: 'hyphen uppercase MAC', actual: WakeOnLan.isValidMacAddress('AA-BB-CC-DD-EE-FF'), expected: true, reason: 'Windows 常见连字符格式' },
      { name: 'missing octet MAC', actual: WakeOnLan.isValidMacAddress('AA:BB:CC:DD:EE'), expected: false, reason: '必须 6 个字节' },
      { name: 'non-hex MAC', actual: WakeOnLan.isValidMacAddress('GG:BB:CC:DD:EE:FF'), expected: false, reason: '必须是十六进制' },
      { name: 'compact MAC unsupported', actual: WakeOnLan.isValidMacAddress('AABBCCDDEEFF'), expected: false, reason: '当前 UI/发送器要求显式分隔符' },
    ];
    for (const c of cases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('WakeOnLan.isValidMacAddress', c.name, c.actual, c.expected, c.reason);
    }
    NetworkErrorClassifierSelfCheck.logGroupResult('WakeOnLan', failed);
    return failed;
  }

  private static runConnectionPathCases(): number {
    let failed = 0;
    const cases: StringCase[] = [
      {
        name: 'VPN takes precedence over private target',
        actual: ConnectionPathService.classify(['192.168.50.10'], true),
        expected: ConnectionPath.VPN,
        reason: '组网 VPN 常使用私网地址，不能误判为物理 LAN'
      },
      {
        name: 'private target is LAN',
        actual: ConnectionPathService.classify(['10.0.0.8'], false),
        expected: ConnectionPath.LAN,
        reason: '无 VPN 时 RFC1918 地址使用局域网档位'
      },
      {
        name: 'public target is WAN',
        actual: ConnectionPathService.classify(['203.0.113.8'], false),
        expected: ConnectionPath.WAN,
        reason: '公网目标使用远程档位'
      },
      {
        name: 'mixed DNS targets are UNKNOWN',
        actual: ConnectionPathService.classify(['192.168.1.8', '203.0.113.8'], false),
        expected: ConnectionPath.UNKNOWN,
        reason: '无法确认实际选中地址时不能冒进使用 LAN 高码率档位'
      },
      {
        name: 'private target over cellular is UNKNOWN',
        actual: ConnectionPathService.classify(['10.0.0.8'], false, true),
        expected: ConnectionPath.UNKNOWN,
        reason: '蜂窝网络中的私网地址不能证明与 Sunshine 位于同一物理 LAN'
      },
      {
        name: 'unresolved target is UNKNOWN',
        actual: ConnectionPathService.classify([], false),
        expected: ConnectionPath.UNKNOWN,
        reason: '无法解析时交由调用方保守回退到 WAN 配置'
      }
    ];
    for (const c of cases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual(
        'ConnectionPathService', c.name, c.actual, c.expected, c.reason);
    }
    NetworkErrorClassifierSelfCheck.logGroupResult('ConnectionPathService', failed);
    return failed;
  }

  private static runAddressSelectionCases(): number {
    let failed = 0;
    const cases: StringCase[] = [
      {
        name: 'preferred address wins',
        actual: selectBestAddress({
          preferredAddress: 'preferred.example.com',
          address: 'active.example.com',
          localAddress: '192.168.1.20',
          remoteAddress: '203.0.113.20',
          manualAddress: 'manual.example.com',
          ipv6Address: 'fd00::20',
        }),
        expected: 'preferred.example.com',
        reason: '用户锁定地址应跳过竞速结果',
      },
      {
        name: 'active address wins',
        actual: selectBestAddress({
          address: 'active.example.com',
          localAddress: '192.168.1.20',
          remoteAddress: '203.0.113.20',
          manualAddress: 'manual.example.com',
          ipv6Address: 'fd00::20',
        }),
        expected: 'active.example.com',
        reason: '最近验证可达地址优先',
      },
      {
        name: 'manual fallback wins before LAN',
        actual: selectBestAddress({
          address: '',
          localAddress: '192.168.1.20',
          remoteAddress: '203.0.113.20',
          manualAddress: 'manual.example.com',
          ipv6Address: 'fd00::20',
        }),
        expected: 'manual.example.com',
        reason: '无活跃地址时尊重用户手动输入',
      },
      {
        name: 'LAN IPv4 before IPv6 and WAN',
        actual: selectBestAddress({
          address: '',
          localAddress: '192.168.1.20',
          remoteAddress: '203.0.113.20',
          ipv6Address: '240e:1234::20',
        }),
        expected: '192.168.1.20',
        reason: '首次添加/离线恢复优先 LAN IPv4',
      },
      {
        name: 'LAN IPv6 before non-LAN local',
        actual: selectBestAddress({
          address: '',
          localAddress: '203.0.113.20',
          remoteAddress: '198.51.100.20',
          ipv6Address: 'fd00::20',
        }),
        expected: 'fd00::20',
        reason: '非 LAN localAddress 不应压过局域网 IPv6',
      },
      {
        name: 'remote fallback',
        actual: selectBestAddress({
          address: '',
          localAddress: '',
          remoteAddress: '198.51.100.20',
        }),
        expected: '198.51.100.20',
        reason: '只剩 WAN 地址时返回 WAN',
      },
      {
        name: 'empty fallback',
        actual: selectBestAddress({
          address: '',
          localAddress: '',
          remoteAddress: '',
        }),
        expected: '',
        reason: '无任何地址时返回空字符串',
      },
    ];

    for (const c of cases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('selectBestAddress', c.name, c.actual, c.expected, c.reason);
    }
    NetworkErrorClassifierSelfCheck.logGroupResult('selectBestAddress', failed);
    return failed;
  }

  private static runDisplayAddressCases(): number {
    let failed = 0;
    const cases: StringCase[] = [
      {
        name: 'custom port appended to manual address',
        actual: formatDisplayAddress({
          address: '192.168.1.5',
          localAddress: '',
          remoteAddress: '',
          manualAddress: 'ddns.example.com',
          serverCert: '',
          httpPort: 47990,
        }),
        expected: 'ddns.example.com:47990',
        reason: '自定义端口必须可见，否则用户以为端口没生效',
      },
      {
        name: 'custom port appended to active address',
        actual: formatDisplayAddress({
          address: '192.168.1.5',
          localAddress: '',
          remoteAddress: '',
          manualAddress: '',
          serverCert: '',
          httpPort: 30000,
        }),
        expected: '192.168.1.5:30000',
        reason: '无手动地址时回落到活跃地址仍要带端口',
      },
      {
        name: 'default port omitted',
        actual: formatDisplayAddress({
          address: '192.168.1.5',
          localAddress: '',
          remoteAddress: '',
          manualAddress: '',
          serverCert: '',
          httpPort: 47989,
        }),
        expected: '192.168.1.5',
        reason: '默认端口不显示，避免噪音',
      },
      {
        name: 'no port',
        actual: formatDisplayAddress({
          address: 'sunshine.local',
          localAddress: '',
          remoteAddress: '',
          manualAddress: '',
          serverCert: '',
        }),
        expected: 'sunshine.local',
        reason: '自动发现的主机没有自定义端口',
      },
      {
        name: 'address embedded port wins over httpPort',
        actual: formatDisplayAddress({
          address: '192.168.1.5:30000',
          localAddress: '',
          remoteAddress: '',
          manualAddress: '',
          serverCert: '',
          httpPort: 47990,
        }),
        expected: '192.168.1.5:30000',
        reason: '对齐 NvHttp 构造器：地址内嵌端口优先，不重复拼接',
      },
      {
        name: 'bare IPv6 host bracketed when port appended',
        actual: formatDisplayAddress({
          address: 'fe80::1',
          localAddress: '',
          remoteAddress: '',
          manualAddress: '',
          serverCert: '',
          httpPort: 30000,
        }),
        expected: '[fe80::1]:30000',
        reason: '裸 IPv6 附端口必须加方括号，避免歧义',
      },
      {
        name: 'invalid port ignored',
        actual: formatDisplayAddress({
          address: '192.168.1.5',
          localAddress: '',
          remoteAddress: '',
          manualAddress: '',
          serverCert: '',
          httpPort: 99999,
        }),
        expected: '192.168.1.5',
        reason: '超出范围的端口不拼接',
      },
      {
        name: 'empty fallback',
        actual: formatDisplayAddress({
          address: '',
          localAddress: '',
          remoteAddress: '',
          manualAddress: '',
          serverCert: '',
        }),
        expected: '',
        reason: '无任何地址时返回空字符串',
      },
    ];

    for (const c of cases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('formatDisplayAddress', c.name, c.actual, c.expected, c.reason);
    }
    NetworkErrorClassifierSelfCheck.logGroupResult('formatDisplayAddress', failed);
    return failed;
  }

  private static runUsbTetherCases(): number {
    let failed = 0;
    const online: UsbLinkState = { online: true, subnet: '192.168.11.0/24' };
    const offline: UsbLinkState = { online: false, subnet: '' };
    const normalizeOrEmpty = (subnet: string): string => {
      const normalized = normalizeUsbSubnet(subnet);
      return normalized === null ? '' : normalized;
    };

    const booleanCases: BooleanCase[] = [
      // isAddressInSubnet
      {
        name: 'ipv4 host inside /24 subnet',
        actual: isAddressInSubnet('192.168.11.3', '192.168.11.0/24'),
        expected: true,
        reason: 'USB 主机地址必须被识别为链路内地址'
      },
      {
        name: 'ipv4 host outside /24 subnet',
        actual: isAddressInSubnet('192.168.12.3', '192.168.11.0/24'),
        expected: false,
        reason: '相邻网段不能被误判为 USB 链路'
      },
      {
        name: 'host inside /30 subnet',
        actual: isAddressInSubnet('192.168.11.3', '192.168.11.0/30'),
        expected: true,
        reason: '/30 子网内的地址属于该子网'
      },
      {
        name: 'host outside /30 subnet',
        actual: isAddressInSubnet('192.168.11.5', '192.168.11.0/30'),
        expected: false,
        reason: '/30 子网外的地址不属于该子网'
      },
      {
        name: 'host inside non octet aligned /26 subnet',
        actual: isAddressInSubnet('192.168.11.65', '192.168.11.64/26'),
        expected: true,
        reason: '前缀不是 8 的倍数时按位比较'
      },
      {
        name: 'host outside non octet aligned /26 subnet',
        actual: isAddressInSubnet('192.168.11.63', '192.168.11.64/26'),
        expected: false,
        reason: '前缀不是 8 的倍数时不能整字节比较'
      },
      {
        name: 'subnet without prefix is invalid',
        actual: isAddressInSubnet('192.168.11.3', '192.168.11.0'),
        expected: false,
        reason: '缺少前缀的子网视为非法'
      },
      {
        name: 'subnet prefix above 32 is invalid',
        actual: isAddressInSubnet('192.168.11.3', '192.168.11.0/33'),
        expected: false,
        reason: '前缀越界视为非法'
      },
      {
        name: 'ipv6 is never an ipv4 subnet member',
        actual: isAddressInSubnet('fe80::1', '192.168.11.0/24'),
        expected: false,
        reason: 'IPv6 地址不属于 IPv4 子网'
      },
      {
        name: 'octet above 255 is invalid',
        actual: isAddressInSubnet('192.168.11.256', '192.168.11.0/24'),
        expected: false,
        reason: '非法 IPv4 不能被当作子网成员'
      },
      {
        name: 'hostname is never a subnet member',
        actual: isAddressInSubnet('pc.local', '192.168.11.0/24'),
        expected: false,
        reason: '主机名不是 IP 地址'
      },
      // isUsbLinkAddress
      {
        name: 'usb address is usb transport when link online',
        actual: isUsbLinkAddress('192.168.11.3', online),
        expected: true,
        reason: '链路在线时网段内地址即 USB 传输'
      },
      {
        name: 'usb address with port is usb transport',
        actual: isUsbLinkAddress('192.168.11.3:47990', online),
        expected: true,
        reason: '地址内嵌端口不影响传输判定'
      },
      {
        name: 'usb subnet address is not usb transport when link offline',
        actual: isUsbLinkAddress('192.168.11.3', offline),
        expected: false,
        reason: '链路离线时同网段地址只是普通 LAN，守卫不得介入'
      },
      {
        name: 'other subnet is not usb transport',
        actual: isUsbLinkAddress('192.168.2.15', online),
        expected: false,
        reason: '链路在线不影响其他网段的合并规则'
      },
      // classifyPollAddressTier
      {
        name: 'usb address is top tier when link online',
        actual: classifyPollAddressTier('192.168.11.3', online) === PollResultTier.USB_TETHER,
        expected: true,
        reason: '有线链路地址应在轮询竞速中胜出'
      },
      {
        name: 'usb address is plain LAN when link offline',
        actual: classifyPollAddressTier('192.168.11.3', offline) === PollResultTier.LAN,
        expected: true,
        reason: '链路离线时该地址按普通 LAN 处理'
      },
      {
        name: 'lan address is LAN tier',
        actual: classifyPollAddressTier('192.168.2.15', online) === PollResultTier.LAN,
        expected: true,
        reason: 'Wi-Fi 局域网地址保持 LAN 层级'
      },
      {
        name: 'public address is OTHER tier',
        actual: classifyPollAddressTier('203.0.113.5', online) === PollResultTier.OTHER,
        expected: true,
        reason: '公网地址不属于 LAN'
      },
      {
        name: 'hostname is OTHER tier',
        actual: classifyPollAddressTier('ddns.example.com', online) === PollResultTier.OTHER,
        expected: true,
        reason: '域名不属于 LAN'
      },
      // isHigherPollTier
      {
        name: 'USB tier is higher than LAN',
        actual: isHigherPollTier(PollResultTier.USB_TETHER, PollResultTier.LAN),
        expected: true,
        reason: 'USB 成功必须能替换已暂存的 LAN 结果'
      },
      {
        name: 'LAN tier is not higher than USB',
        actual: isHigherPollTier(PollResultTier.LAN, PollResultTier.USB_TETHER),
        expected: false,
        reason: '后到的 LAN 结果不能顶替已暂存的 USB 结果'
      },
      {
        name: 'LAN tier is higher than OTHER',
        actual: isHigherPollTier(PollResultTier.LAN, PollResultTier.OTHER),
        expected: true,
        reason: 'USB 候选失败后应回落到 LAN 而不是先到的域名结果'
      },
      {
        name: 'same tier is not higher',
        actual: isHigherPollTier(PollResultTier.USB_TETHER, PollResultTier.USB_TETHER),
        expected: false,
        reason: '同层级保持先到的结果'
      },
      // isUsbActiveConnection
      {
        name: 'usb active when online and active address is the usb address',
        actual: isUsbActiveConnection(
          { address: '192.168.11.3', localAddress: '192.168.2.15', remoteAddress: '', usbAddress: '192.168.11.3' }, true),
        expected: true,
        reason: '卡片据此显示 USB 标记与 USB 活动地址'
      },
      {
        name: 'usb active requires the host to be online',
        actual: isUsbActiveConnection(
          { address: '192.168.11.3', localAddress: '192.168.2.15', remoteAddress: '', usbAddress: '192.168.11.3' }, false),
        expected: false,
        reason: '离线主机没有活动链路'
      },
      {
        name: 'usb active requires the active address to be the usb address',
        actual: isUsbActiveConnection(
          { address: '192.168.2.15', localAddress: '192.168.2.15', remoteAddress: '', usbAddress: '192.168.11.3' }, true),
        expected: false,
        reason: '链路离线后局域网地址重新胜出，标记必须消失'
      },
      {
        name: 'host without usb address is never usb active',
        actual: isUsbActiveConnection({ address: '192.168.2.15', localAddress: '192.168.2.15', remoteAddress: '' }, true),
        expected: false,
        reason: '从未使用过 USB 的主机不显示标记'
      },
      {
        name: 'lock on the usb address keeps usb active',
        actual: isUsbActiveConnection(
          {
            address: '192.168.11.3',
            localAddress: '192.168.2.15',
            remoteAddress: '',
            usbAddress: '192.168.11.3',
            preferredAddress: '192.168.11.3:47989'
          }, true),
        expected: true,
        reason: '锁定的是 USB 地址时串流仍走 USB，端口后缀不影响判定'
      },
      {
        name: 'lock on another address is not usb active',
        actual: isUsbActiveConnection(
          {
            address: '192.168.11.3',
            localAddress: '192.168.2.15',
            remoteAddress: '',
            usbAddress: '192.168.11.3',
            preferredAddress: '192.168.2.15'
          }, true),
        expected: false,
        reason: '锁定地址跳过竞速直接作为连接目标，串流不走 USB 时不能标 USB'
      },
    ];

    const holder: AddressHolder = {
      address: '192.168.2.15',
      localAddress: '192.168.2.15',
      remoteAddress: '',
      usbAddress: '192.168.11.3'
    };
    /** 扫描目标的首两个与最后一个，用于同时校验范围、顺序和网关跳过 */
    const scanEdges = (subnet: string): string => {
      const targets = listUsbScanTargets(subnet);
      if (targets.length <= 3) {
        return targets.join(',');
      }
      return targets[0] + ',' + targets[1] + ',' + targets[targets.length - 1];
    };

    const stringCases: StringCase[] = [
      // mergeLocalAddress
      {
        name: 'usb transport keeps LAN local address',
        actual: mergeLocalAddress('192.168.2.15', '192.168.11.3', '192.168.11.3', true),
        expected: '192.168.2.15',
        reason: 'USB 传输写入 LocalIP 会让 Wi-Fi 地址丢失，关闭共享网络后无法回退'
      },
      {
        name: 'usb transport leaves empty local address empty',
        actual: mergeLocalAddress('', '192.168.11.3', '192.168.11.3', true),
        expected: '',
        reason: 'USB 地址不得成为 localAddress 的来源'
      },
      {
        name: 'lan transport takes server local address',
        actual: mergeLocalAddress('192.168.2.15', '192.168.2.20', '192.168.2.20', false),
        expected: '192.168.2.20',
        reason: '非 USB 传输保持历史行为：服务器自报 LocalIP 覆盖'
      },
      {
        name: 'lan transport replaces legacy loopback local address',
        actual: mergeLocalAddress('127.0.0.1', '127.0.0.1', '192.168.2.20', false),
        expected: '192.168.2.20',
        reason: '遗留回环地址仍需清理为本次连接地址'
      },
      {
        name: 'lan transport ignores loopback server local address',
        actual: mergeLocalAddress('192.168.2.15', '127.0.0.1', '192.168.2.20', false),
        expected: '192.168.2.15',
        reason: '服务器自报的回环地址不得覆盖真实 LAN 地址'
      },
      // normalizeUsbSubnet
      {
        name: 'normalized subnet is unchanged',
        actual: normalizeOrEmpty('192.168.11.0/24'),
        expected: '192.168.11.0/24',
        reason: '已是网络地址形式的子网原样返回'
      },
      {
        name: 'host bits and spaces are normalized away',
        actual: normalizeOrEmpty(' 192.168.11.37/24 '),
        expected: '192.168.11.0/24',
        reason: '候选子网允许手工填写，主机位必须归零'
      },
      {
        name: '/16 subnet is normalized',
        actual: normalizeOrEmpty('192.168.12.0/16'),
        expected: '192.168.0.0/16',
        reason: '非 /24 前缀也要规范化为网络地址'
      },
      {
        name: '/32 subnet is rejected',
        actual: normalizeOrEmpty('192.168.11.0/32'),
        expected: '',
        reason: '过窄的子网没有可用的主机地址'
      },
      {
        name: '/4 subnet is rejected',
        actual: normalizeOrEmpty('192.168.0.0/4'),
        expected: '',
        reason: '过宽的子网会把普通局域网误判为 USB 链路'
      },
      {
        name: '/8 subnet is accepted',
        actual: normalizeOrEmpty('10.0.0.0/8'),
        expected: '10.0.0.0/8',
        reason: '/8 是允许的前缀下界'
      },
      {
        name: 'subnet without prefix is rejected',
        actual: normalizeOrEmpty('192.168.11.0'),
        expected: '',
        reason: '缺少前缀的候选子网无效'
      },
      {
        name: 'malformed prefix is rejected',
        actual: normalizeOrEmpty('192.168.11.0/24/1'),
        expected: '',
        reason: '前缀必须是纯数字'
      },
      // getUsbSubnetGateway
      {
        name: '/24 gateway is first host',
        actual: getUsbSubnetGateway('192.168.11.0/24'),
        expected: '192.168.11.1',
        reason: 'tether 场景下平板持有网段内首个主机地址'
      },
      {
        name: '/16 gateway is first host',
        actual: getUsbSubnetGateway('192.168.0.0/16'),
        expected: '192.168.0.1',
        reason: '网关地址按规范化后的网络地址推导'
      },
      {
        name: 'invalid subnet has no gateway',
        actual: getUsbSubnetGateway('bad'),
        expected: '',
        reason: '非法子网不得产出可 bind 的地址'
      },
      // collectKnownAddresses
      {
        name: 'usb address is excluded by default',
        actual: collectKnownAddresses(holder).join(','),
        expected: '192.168.2.15',
        reason: '链路离线时 USB 地址必然不可达，不应拖慢每次轮询'
      },
      {
        name: 'usb address is included on demand',
        actual: collectKnownAddresses(holder, { includeUsb: true }).join(','),
        expected: '192.168.2.15,192.168.11.3',
        reason: '链路在线时 USB 地址必须参与竞速才能胜出'
      },
      // listUsbScanTargets
      {
        name: '/24 scan covers .2 to .254 in ascending order',
        actual: scanEdges('192.168.11.0/24'),
        expected: '192.168.11.2,192.168.11.3,192.168.11.254',
        reason: '跳过网络地址与网关（平板自身），止于广播地址之前'
      },
      {
        name: '/25 scan stays inside its block',
        actual: scanEdges('192.168.11.128/25'),
        expected: '192.168.11.130,192.168.11.131,192.168.11.254',
        reason: '前缀长于 /24 时只扫该子网范围，不越过块边界'
      },
      {
        name: '/22 scan is limited to the gateway /24',
        actual: scanEdges('192.168.8.0/22'),
        expected: '192.168.8.2,192.168.8.3,192.168.8.254',
        reason: '前缀短于 /24 时主机过多，只扫网关所在的 /24'
      },
      {
        name: '/16 scan is limited to the gateway /24',
        actual: scanEdges('10.1.0.0/16'),
        expected: '10.1.0.2,10.1.0.3,10.1.0.254',
        reason: '大网段同样只扫网关所在的 /24'
      },
      {
        name: '/30 scan has a single target',
        actual: listUsbScanTargets('192.168.11.0/30').join(','),
        expected: '192.168.11.2',
        reason: '/30 只有两个主机地址，去掉网关剩一个'
      },
      // parseUsbSubnetList
      {
        name: 'comma separated subnets parse',
        actual: parseUsbSubnetList('192.168.11.0/24, 10.0.0.0/8').valid.join('|'),
        expected: '192.168.11.0/24|10.0.0.0/8',
        reason: '英文逗号与空格都是分隔符'
      },
      {
        name: 'chinese separators and host bits are accepted',
        actual: parseUsbSubnetList('192.168.11.37/24，10.0.0.0/8；abc').valid.join('|'),
        expected: '192.168.11.0/24|10.0.0.0/8',
        reason: '中文逗号、分号可作分隔符，主机位被规范化'
      },
      {
        name: 'unrecognized fragments are reported verbatim',
        actual: parseUsbSubnetList('192.168.11.37/24，10.0.0.0/8；abc').invalid.join('|'),
        expected: 'abc',
        reason: '无法识别的片段要原样回显给用户，不能静默丢弃'
      },
      {
        name: 'too narrow subnet is rejected',
        actual: parseUsbSubnetList('192.168.11.0/32').invalid.join('|'),
        expected: '192.168.11.0/32',
        reason: '/32 没有可用主机地址'
      },
      // parseStoredUsbSubnets
      {
        name: 'stored list is normalized and deduplicated',
        actual: parseStoredUsbSubnets('["192.168.11.37/24","bad","10.0.0.0/8","10.0.0.0/8"]').join('|'),
        expected: '192.168.11.0/24|10.0.0.0/8',
        reason: '持久化数据里的坏项被跳过，重复项合并'
      },
    ];

    const numberCases: NumberCase[] = [
      {
        name: '/24 scan target count',
        actual: listUsbScanTargets('192.168.11.0/24').length,
        expected: 253,
        reason: '/24 共 254 个主机地址，去掉网关剩 253 个'
      },
      {
        name: 'scan normalizes host bits first',
        actual: listUsbScanTargets('192.168.11.37/24').length,
        expected: 253,
        reason: '带主机位的子网必须先规范化再枚举'
      },
      {
        name: 'invalid subnet has no scan targets',
        actual: listUsbScanTargets('bad').length,
        expected: 0,
        reason: '非法子网不得产出扫描目标'
      },
      {
        name: 'duplicate subnets collapse',
        actual: parseUsbSubnetList('192.168.11.0/24, 192.168.11.5/24').valid.length,
        expected: 1,
        reason: '规范化后相同的网段只保留一个'
      },
      {
        name: 'empty input means default subnets',
        actual: parseUsbSubnetList('   ').valid.length + parseUsbSubnetList('   ').invalid.length,
        expected: 0,
        reason: '留空即恢复内置默认网段'
      },
      {
        name: 'corrupted stored list falls back to empty',
        actual: parseStoredUsbSubnets('not json').length,
        expected: 0,
        reason: '数据损坏时按空列表处理，交给默认网段兜底'
      },
    ];

    for (const c of booleanCases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('usbTether', c.name, c.actual, c.expected, c.reason);
    }
    for (const c of stringCases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('usbTether', c.name, c.actual, c.expected, c.reason);
    }
    for (const c of numberCases) {
      failed += NetworkErrorClassifierSelfCheck.expectEqual('usbTether', c.name, c.actual, c.expected, c.reason);
    }
    NetworkErrorClassifierSelfCheck.logGroupResult('usbTether', failed);
    return failed;
  }

  private static expectEqual(scope: string, name: string, actual: Comparable, expected: Comparable, reason: string): number {
    if (actual === expected) {
      return 0;
    }
    Logger.error(TAG,
      `CONTRACT BROKEN [${scope}] ${name} = ${String(actual)}, expected ${String(expected)} — ${reason}`);
    return 1;
  }

  private static logGroupResult(group: string, failed: number): void {
    if (failed === 0) {
      Logger.info(TAG, `${group} self-check passed`);
    } else {
      Logger.error(TAG, `${group} self-check FAILED: ${failed} cases broken`);
    }
  }
}
