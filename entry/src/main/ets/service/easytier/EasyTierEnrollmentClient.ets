/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * Sunshine 异地直连开通协议客户端。
 *
 * 协议（与 Android V+ / moonlight-qt 一致）：
 *   POST /api/v1/easytier-enrollment/challenge  "{}"
 *     -> {version:1, challenge:<64hex>, host_ephemeral_public_key:<64hex>}
 *   POST /api/v1/easytier-enrollment/complete
 *     {version:1, challenge, client_public_key, proof}
 *     -> {version:1, network_name, host_public_key, host_virtual_ipv4,
 *         client_virtual_ipv4, discovery_peers, client_public_key, client_private_key, http_port}
 *   旧主机返回 discovery_peer，沿用证明密钥。
 *
 * 两个请求都走已配对的 HTTPS：客户端证书证明 GameStream 身份，服务端证书
 * 必须与本地保存的 serverCert 完全一致（证书固定），防止公网/域名场景下
 * 被中间人替换主机公钥。
 */

import { rcp } from '@kit.RemoteCommunicationKit';
import { StringUtil } from '../../utils/StringUtil';
import { formatAddressForUrl } from '../../utils/NetHelper';
import { EasyTierBridge, EasyTierDeviceKey } from '../jni/EasyTierBridge';
import { EasyTierEnrollmentStore } from './EasyTierEnrollmentStore';
import { validateEasyTierConfiguration } from './EasyTierConfig';
import { EasyTierConfiguration, EasyTierEnrollmentRecord, EnrollmentMode } from './EasyTierTypes';
import { Logger } from '../../common/Logger';

const TAG = '[EasyTierEnroll]';
const MAX_RESPONSE_BYTES = 4096;
const CONNECT_TIMEOUT_MS = 5000;
const TRANSFER_TIMEOUT_MS = 5000;

export interface EnrollmentEnrolledResult {
  state: 'enrolled';
  record: EasyTierEnrollmentRecord;
}

export interface EnrollmentApprovalResult {
  state: 'approval';
  approvalCode: string;
}

export interface EnrollmentUnsupportedResult {
  state: 'unsupported' | 'refreshRejected' | 'revoked';
  message: string;
}

export interface EnrollmentFailedResult {
  state: 'failed';
  message: string;
}

export type EnrollmentProtocolResult =
  EnrollmentEnrolledResult | EnrollmentApprovalResult |
  EnrollmentUnsupportedResult | EnrollmentFailedResult;

interface ChallengeResponse {
  peerList: boolean;
  challenge: string;
  hostEphemeralPublicKey: string;
}

export interface CompleteResponse {
  issuedKey?: EasyTierDeviceKey;
  configuration: EasyTierConfiguration;
}

interface ChallengeResult {
  kind: 'challenge';
  approvalVersion: string;
  body: ChallengeResponse;
}

interface CompleteResult {
  kind: 'complete';
  body: CompleteResponse;
}

interface ApprovalResult {
  kind: 'approval';
  approvalCode: string;
}

interface UnsupportedResult {
  kind: 'unsupported';
  message: string;
  refreshFailure?: 'refreshRejected' | 'revoked';
}

interface FailedResult {
  kind: 'failed';
  message: string;
}

type EnrollmentPostResult =
  ChallengeResult | CompleteResult | ApprovalResult | UnsupportedResult | FailedResult;

interface ChallengeJson {
  peer_list_version?: number;
  version?: number | string;
  challenge?: string;
  host_ephemeral_public_key?: string;
}

interface CompleteJson {
  version?: number | string;
  network_name?: string;
  host_public_key?: string;
  host_virtual_ipv4?: string;
  client_virtual_ipv4?: string;
  discovery_peer?: string;
  discovery_peers?: string[];
  client_public_key?: string;
  client_private_key?: string;
  http_port?: number | string;
}

function enrolled(record: EasyTierEnrollmentRecord): EnrollmentEnrolledResult {
  return { state: 'enrolled', record: record };
}

function approval(approvalCode: string): EnrollmentApprovalResult {
  return { state: 'approval', approvalCode: approvalCode };
}

function unsupported(message: string): EnrollmentUnsupportedResult {
  return { state: 'unsupported', message: message };
}

function failed(message: string): EnrollmentFailedResult {
  return { state: 'failed', message: message };
}

function postChallenge(approvalVersion: string, body: ChallengeResponse): ChallengeResult {
  return { kind: 'challenge', approvalVersion: approvalVersion, body: body };
}

function postComplete(body: CompleteResponse): CompleteResult {
  return { kind: 'complete', body: body };
}

function postApproval(approvalCode: string): ApprovalResult {
  return { kind: 'approval', approvalCode: approvalCode };
}

function postUnsupported(message: string): UnsupportedResult {
  return { kind: 'unsupported', message: message };
}

function postFailed(message: string): FailedResult {
  return { kind: 'failed', message: message };
}

export class EasyTierEnrollmentClient {
  private constructor() {
  }

  /**
   * 执行一次开通。
   * @param lanAddress 已验证的局域网地址（主机名或 IP，不含端口）
   * @param httpsPort 已配对主机当前的 HTTPS 端口
   * @param mode 仅全新配对允许主机公钥变化。刷新只使用已激活的身份。
   */
  static async enroll(hostUuid: string, serverCertBase64: string, clientCertPem: string,
    clientCertPath: string, clientKeyPath: string, lanAddress: string, httpsPort: number,
    mode: EnrollmentMode, invitation?: EasyTierEnrollmentRecord,
    check?: () => void): Promise<EnrollmentProtocolResult> {
    if (!hostUuid || !serverCertBase64 || !lanAddress) {
      return failed('缺少主机身份');
    }
    if (!Number.isInteger(httpsPort) || httpsPort < 1 || httpsPort > 65535) {
      return failed('HTTPS 端口无效');
    }

    let identity: EasyTierEnrollmentRecord | null = null;
    try {
      if (mode === 'refresh') {
        identity = await EasyTierEnrollmentStore.getActiveRecord(hostUuid, serverCertBase64, clientCertPem);
        if (!identity) return { state: 'refreshRejected', message: '本机没有可刷新的异地直连授权。' };
      } else {
        identity = await EasyTierEnrollmentStore.prepareIdentity(hostUuid, serverCertBase64, clientCertPem);
      }
    } catch (err) {
      return failed(`设备身份创建失败: ${(err as Error).message}`);
    }
    if (!identity) {
      return failed('设备身份创建失败');
    }
    if (identity.revoked && mode === 'paired' && !invitation) {
      return { state: 'refreshRejected', message: '主机已撤销此设备的异地直连授权。' };
    }

    const session = EasyTierEnrollmentClient.createSession(serverCertBase64, clientCertPath, clientKeyPath);
    try {
      check?.();
      const baseUrl = `https://${formatAddressForUrl(lanAddress)}:${httpsPort}`;
      const challenge = await EasyTierEnrollmentClient.post(session, baseUrl, 'challenge', '{}');
      if (challenge.kind === 'approval') {
        return approval(challenge.approvalCode);
      }
      if (challenge.kind === 'unsupported') {
        return unsupported(challenge.message);
      }
      if (challenge.kind === 'failed') {
        return failed(challenge.message);
      }
      if (challenge.kind !== 'challenge') {
        return failed('开通挑战响应类型错误');
      }
      if (mode !== 'fresh' && challenge.approvalVersion !== '1') {
        // 老 Sunshine 不带审批版本头；非重新配对的场景不允许静默接受新主机公钥。
        return unsupported('主机 Sunshine 版本不支持异地直连，请升级 Sunshine');
      }

      check?.();
      const proof = EasyTierBridge.createProof(challenge.body.challenge,
        challenge.body.hostEphemeralPublicKey, identity.devicePrivateKeyHex,
        identity.clientPublicKeyHex);
      if (!proof) {
        return failed('开通证明计算失败');
      }
      const request = JSON.stringify({
        version: 1,
        challenge: challenge.body.challenge,
        client_public_key: identity.clientPublicKeyHex,
        proof: proof
      });
      const complete = await EasyTierEnrollmentClient.post(session, baseUrl, 'complete', request, mode === 'refresh');
      if (complete.kind === 'approval') {
        return approval(complete.approvalCode);
      }
      if (complete.kind === 'unsupported') {
        if (complete.refreshFailure === 'revoked' && !await EasyTierEnrollmentStore.revoke(identity)) {
          return failed('本地授权已变化，请重新刷新');
        }
        if (complete.refreshFailure) return { state: complete.refreshFailure, message: complete.message };
        return unsupported(complete.message);
      }
      if (complete.kind === 'failed') {
        return failed(complete.message);
      }
      if (complete.kind !== 'complete') {
        return failed('开通配置响应类型错误');
      }

      const config = complete.body.configuration;
      const issued = complete.body.issuedKey;
      if (invitation && (!issued || issued.publicKeyHex === invitation.clientPublicKeyHex ||
        config.hostPublicKeyHex !== invitation.configuration.hostPublicKeyHex)) {
        return failed('主机身份变化或未签发正式凭据');
      }
      if (challenge.body.peerList && !issued) {
        return failed('主机未返回完整的异地直连凭据');
      }
      // 原生证明函数会从私钥推导并核对公钥。这里只在本地验证，不发送第二份证明。
      if (issued && !EasyTierBridge.createProof(challenge.body.challenge, challenge.body.hostEphemeralPublicKey,
        issued.privateKeyHex, issued.publicKeyHex)) {
        return failed('主机签发的设备密钥无效');
      }
      if (mode !== 'fresh' && identity.configuration.hostPublicKeyHex &&
        config.hostPublicKeyHex !== identity.configuration.hostPublicKeyHex) {
        return failed('主机 EasyTier 身份已变化，请重新配对');
      }
      try {
        const tunnelKey: EasyTierDeviceKey = issued ?? {
          publicKeyHex: identity.clientPublicKeyHex,
          privateKeyHex: identity.devicePrivateKeyHex
        };
        check?.();
        const record = await EasyTierEnrollmentStore.activate(hostUuid, serverCertBase64,
          clientCertPem, identity.clientPublicKeyHex, tunnelKey, config, identity.revision);
        return enrolled(record);
      } catch (err) {
        return failed(`保存开通记录失败: ${(err as Error).message}`);
      }
    } catch (err) {
      Logger.error('EasyTierEnrollmentClient', `${TAG} 开通请求异常`, err);
      return failed((err as Error).message);
    } finally {
      try {
        session.close();
      } catch (_err) {
        // 忽略关闭异常
      }
    }
  }

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  private static createSession(serverCertBase64: string, certPath: string,
    keyPath: string): rcp.Session {
    const security: rcp.SecurityConfiguration = {
      remoteValidation: (context: rcp.ValidationContext): boolean => {
        return EasyTierEnrollmentClient.matchesPinnedCertificate(context.pemCerts,
          serverCertBase64);
      },
      certificate: {
        type: 'PEM',
        filePath: certPath,
        key: keyPath
      }
    };
    const config: rcp.SessionConfiguration = {
      requestConfiguration: {
        security: security,
        transfer: {
          timeout: {
            connectMs: CONNECT_TIMEOUT_MS,
            transferMs: TRANSFER_TIMEOUT_MS
          }
        }
      },
      connectionConfiguration: {
        maxConnectionsPerHost: 1,
        maxTotalConnections: 2
      }
    };
    return rcp.createSession(config);
  }

  /** 比对服务端叶子证书与本地保存的 serverCert（base64 DER）。 */
  static matchesPinnedCertificate(pemCerts: string[], serverCertBase64: string): boolean {
    if (!Array.isArray(pemCerts) || pemCerts.length === 0 || !serverCertBase64) {
      return false;
    }
    const expected = serverCertBase64.replace(/\s+/g, '');
    for (const pem of pemCerts) {
      if (typeof pem !== 'string') {
        continue;
      }
      const body = pem.replace(/-----(BEGIN|END) CERTIFICATE-----/g, '').replace(/\s+/g, '');
      if (body.length > 0 && body === expected) {
        return true;
      }
    }
    return false;
  }

  private static async post(session: rcp.Session, baseUrl: string, action: string,
    body: string, refreshOnly: boolean = false): Promise<EnrollmentPostResult> {
    const url = `${baseUrl}/api/v1/easytier-enrollment/${action}`;
    const headers: Record<string, string> = { 'Content-Type': 'application/json; charset=utf-8' };
    // Sunshine 只判断请求头是否存在，普通开通不能发送值为 0 的头。
    if (refreshOnly) headers['X-EasyTier-Refresh-Only'] = '1';
    const request = new rcp.Request(url, 'POST', headers, body);
    const response = await session.fetch(request);
    const text = response.body ? StringUtil.arrayBufferToString(response.body) : '';
    if (text.length > MAX_RESPONSE_BYTES) {
      return postFailed('开通响应过大');
    }
    if (response.statusCode === 409) {
      const code = EasyTierEnrollmentClient.headerValue(response.headers,
        'X-EasyTier-Approval-Code');
      if (/^[0-9a-f]{8}$/.test(code)) {
        return postApproval(code);
      }
      return postFailed('主机要求确认，但确认码无效');
    }
    if (response.statusCode === 403 || response.statusCode === 410) {
      if (refreshOnly) {
        try {
          const reason = JSON.parse(text) as Record<string, string>;
          if (response.statusCode === 410 && reason.error === 'enrollment_revoked') {
            return { kind: 'unsupported', refreshFailure: 'revoked', message: '主机已撤销此设备的异地直连授权。' };
          }
          if (response.statusCode === 403 && reason.error === 'enrollment_rejected') {
            return { kind: 'unsupported', refreshFailure: 'refreshRejected', message: '主机拒绝刷新。请先检查主机是否暂停了此设备的远程连接。' };
          }
        } catch (_) {
          // 旧主机可能不返回 JSON，保留通用拒绝提示。
        }
      }
      if (response.statusCode === 410) return postFailed('开通请求失败: HTTP 410');
      return postUnsupported('主机拒绝开通，请检查配对和设备授权');
    }
    if (response.statusCode === 404) {
      return postUnsupported('主机未开启或不支持异地直连');
    }
    if (response.statusCode === 503) {
      return postUnsupported('主机异地直连服务暂不可用，请检查运行状态和节点配置');
    }
    if (response.statusCode !== 200) {
      return postFailed(`开通请求失败: HTTP ${response.statusCode}`);
    }
    if (action === 'challenge') {
      const approvalVersion = EasyTierEnrollmentClient.headerValue(response.headers,
        'X-EasyTier-Enrollment-Approval');
      const parsed = EasyTierEnrollmentClient.parseChallenge(text);
      if (!parsed) {
        return postFailed('开通挑战响应无效');
      }
      return postChallenge(approvalVersion, parsed);
    }
    const parsed = EasyTierEnrollmentClient.parseComplete(text,
      EasyTierEnrollmentClient.headerValues(response.headers, 'X-EasyTier-Discovery-Peer'));
    if (!parsed) {
      return postFailed('开通配置响应无效');
    }
    return postComplete(parsed);
  }

  private static parseChallenge(text: string): ChallengeResponse | null {
    try {
      const parsed = JSON.parse(text) as ChallengeJson;
      if (Number(parsed.version) !== 1) {
        return null;
      }
      const challenge = parsed.challenge;
      const key = parsed.host_ephemeral_public_key;
      if (typeof challenge !== 'string' || typeof key !== 'string') {
        return null;
      }
      if (!/^[0-9a-f]{64}$/.test(challenge) || !/^[0-9a-f]{64}$/.test(key)) {
        return null;
      }
      if (challenge === '0'.repeat(64) || key === '0'.repeat(64)) {
        return null;
      }
      if (parsed.peer_list_version !== undefined && parsed.peer_list_version !== 1) {
        return null;
      }
      return { challenge: challenge, hostEphemeralPublicKey: key, peerList: parsed.peer_list_version === 1 };
    } catch (_err) {
      return null;
    }
  }

  /** 邀请内嵌配置与开通响应共用同一套节点、端口和密钥格式校验。 */
  static parseComplete(input: string | Object, backupPeers: string[]): CompleteResponse | null {
    try {
      const parsed = (typeof input === 'string' ? JSON.parse(input) : input) as CompleteJson;
      if (Number(parsed.version) !== 1) {
        return null;
      }
      const networkName = parsed.network_name;
      const hostKey = parsed.host_public_key;
      const hostIp = parsed.host_virtual_ipv4;
      const clientIp = parsed.client_virtual_ipv4;
      let peer = parsed.discovery_peer;
      let issuedKey: EasyTierDeviceKey | undefined = undefined;
      const peers = parsed.discovery_peers;
      const pub = parsed.client_public_key;
      const secret = parsed.client_private_key;
      if (peers !== undefined || pub !== undefined || secret !== undefined) {
        if (!Array.isArray(peers) || peers.length < 1 || peers.length > 3 ||
          typeof pub !== 'string' || typeof secret !== 'string' ||
          !/^[0-9a-f]{64}$/.test(pub) || !/^[0-9a-f]{64}$/.test(secret) ||
          pub === hostKey || pub === '0'.repeat(64) || secret === '0'.repeat(64)) {
          return null;
        }
        for (const address of peers) {
          if (typeof address !== 'string') {
            return null;
          }
        }
        peer = peers[0];
        issuedKey = { publicKeyHex: pub, privateKeyHex: secret };
      }
      const rawPort = parsed.http_port;
      if (typeof networkName !== 'string' || typeof hostKey !== 'string' ||
        typeof hostIp !== 'string' || typeof clientIp !== 'string' || typeof peer !== 'string') {
        return null;
      }
      let port = 0;
      if (typeof rawPort === 'number') {
        port = rawPort;
      } else if (typeof rawPort === 'string' && /^[1-9][0-9]{0,4}$/.test(rawPort)) {
        port = Number(rawPort);
      }
      const uniquePeers: string[] = [];
      for (const backup of backupPeers) {
        if (backup.length > 0 && uniquePeers.indexOf(backup) < 0 && uniquePeers.length < 2) {
          uniquePeers.push(backup);
        }
      }
      const configuration: EasyTierConfiguration = {
        networkName: networkName,
        hostPublicKeyHex: hostKey,
        hostVirtualIpv4: hostIp,
        clientVirtualIpv4: clientIp,
        discoveryPeer: peer,
        httpPort: port,
        discoveryBackupPeers: peers !== undefined ? peers.slice(1) : uniquePeers
      };
      if (!validateEasyTierConfiguration(configuration)) return null;
      return { configuration: configuration, issuedKey: issuedKey };
    } catch (_err) {
      return null;
    }
  }

  private static headerValue(headers: rcp.ResponseHeaders, name: string): string {
    const values = EasyTierEnrollmentClient.headerValues(headers, name);
    return values.length > 0 ? values[0] : '';
  }

  private static headerValues(headers: rcp.ResponseHeaders, name: string): string[] {
    const result: string[] = [];
    const keys = Object.keys(headers);
    for (const key of keys) {
      if (key.toLowerCase() !== name.toLowerCase()) {
        continue;
      }
      const value = headers[key];
      if (Array.isArray(value)) {
        for (const item of value) {
          for (const part of item.split(',')) {
            const trimmed = part.trim();
            if (trimmed.length > 0) {
              result.push(trimmed);
            }
          }
        }
      } else if (typeof value === 'string') {
        for (const part of value.split(',')) {
          const trimmed = part.trim();
          if (trimmed.length > 0) {
            result.push(trimmed);
          }
        }
      }
    }
    return result;
  }
}
