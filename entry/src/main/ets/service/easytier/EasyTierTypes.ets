/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * 异地直连（EasyTier 严格直连）公共类型。
 *
 * 术语与 Android V+ 保持一致：
 * - 开通（enrollment）：在同一局域网内，用已经完成 GameStream 配对的 TLS 身份，
 *   向 Sunshine 申请一个 EasyTier 虚拟网络身份。
 * - 异地直连：开通后在外网直接点主机，客户端启动一个进程内的 EasyTier 实例
 *   （no_tun + 端口转发到 127.0.0.3），所有 Sunshine 流量经 P2P 加密隧道到达主机。
 */

/** Sunshine 在 /complete 响应中下发的 EasyTier 网络配置。 */
export interface EasyTierConfiguration {
  networkName: string;
  hostPublicKeyHex: string;
  hostVirtualIpv4: string;
  clientVirtualIpv4: string;
  discoveryPeer: string;
  httpPort: number;
  discoveryBackupPeers: string[];
}

/** 已激活的开通记录（内存态，privateKeyHex 只在运行期短暂出现）。 */
export interface EasyTierEnrollmentRecord {
  hostUuid: string;
  hostCertSha256: string;
  clientCertSha256: string;
  clientPublicKeyHex: string;
  devicePrivateKeyHex: string;
  configuration: EasyTierConfiguration;
}

/** Preferences 中持久化的记录。deviceKeyEncrypted 由 HUKS AES-256-GCM 保护。 */
export interface StoredEasyTierRecord {
  version: number;
  state: 'pending' | 'active';
  hostUuid: string;
  hostCertSha256: string;
  clientCertSha256: string;
  clientPublicKeyHex: string;
  deviceKeyEncrypted: string;
  configuration?: EasyTierConfiguration;
  createdAt: number;
}

/** 异地直连激活后暴露给连接层的回环端点。 */
export interface DirectRoute {
  uuid: string;
  /** 127.0.0.3:<httpPort> */
  address: string;
  /** httpPort - 5 */
  httpsPort: number;
  instance: string;
}

/** 引用计数句柄：应用列表、串流页各持有一个，全部释放后延迟停止实例。 */
export interface DirectLease {
  release(): void;
}

export enum DirectState {
  IDLE = 'idle',
  CONNECTING = 'connecting',
  CONNECTED = 'connected',
  ERROR = 'error'
}

export interface DirectStatus {
  state: DirectState;
  message: string;
  route: DirectRoute | null;
}

export type EnrollmentUiState = 'enrolled' | 'approval' | 'unsupported' | 'failed';

export interface EnrollmentUiResult {
  state: EnrollmentUiState;
  approvalCode?: string;
  message?: string;
}
