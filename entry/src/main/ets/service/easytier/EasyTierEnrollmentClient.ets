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
 *         client_virtual_ipv4, discovery_peer, http_port}
 *
 * 两个请求都走已配对的 HTTPS：客户端证书证明 GameStream 身份，服务端证书
 * 必须与本地保存的 serverCert 完全一致（证书固定），防止公网/域名场景下
 * 被中间人替换主机公钥。
 */

import { rcp } from '@kit.RemoteCommunicationKit';
import { StringUtil } from '../../utils/StringUtil';
import { formatAddressForUrl } from '../../utils/NetHelper';
import { EasyTierBridge } from '../jni/EasyTierBridge';
import { EasyTierEnrollmentStore } from './EasyTierEnrollmentStore';
import { validateEasyTierConfiguration } from './EasyTierConfig';
import { EasyTierConfiguration, EasyTierEnrollmentRecord } from './EasyTierTypes';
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
  state: 'unsupported';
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
  challenge: string;
  hostEphemeralPublicKey: string;
}

interface CompleteResponse {
  networkName: string;
  hostPublicKeyHex: string;
  hostVirtualIpv4: string;
  clientVirtualIpv4: string;
  discoveryPeer: string;
  httpPort: number;
  backupPeers: string[];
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
}

interface FailedResult {
  kind: 'failed';
  message: string;
}

type EnrollmentPostResult =
  ChallengeResult | CompleteResult | ApprovalResult | UnsupportedResult | FailedResult;

interface ChallengeJson {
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
   * @param allowHostKeyChange 重新配对后的首次开通允许主机 EasyTier 公钥变化
   */
  static async enroll(hostUuid: string, serverCertBase64: string, clientCertPem: string,
    clientCertPath: string, clientKeyPath: string, lanAddress: string, httpsPort: number,
    allowHostKeyChange: boolean): Promise<EnrollmentProtocolResult> {
    if (!hostUuid || !serverCertBase64 || !lanAddress) {
      return failed('缺少主机身份');
    }
    if (!Number.isInteger(httpsPort) || httpsPort < 1 || httpsPort > 65535) {
      return failed('HTTPS 端口无效');
    }

    let identity: EasyTierEnrollmentRecord | null = null;
    try {
      identity = await EasyTierEnrollmentStore.prepareIdentity(hostUuid, serverCertBase64, clientCertPem);
    } catch (err) {
      return failed(`设备身份创建失败: ${(err as Error).message}`);
    }
    if (!identity) {
      return failed('设备身份创建失败');
    }

    const session = EasyTierEnrollmentClient.createSession(serverCertBase64, clientCertPath, clientKeyPath);
    try {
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
      if (!allowHostKeyChange && challenge.approvalVersion !== '1') {
        // 老 Sunshine 不带审批版本头；非重新配对的场景不允许静默接受新主机公钥。
        return unsupported('主机 Sunshine 版本不支持异地直连，请升级 Sunshine');
      }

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
      const complete = await EasyTierEnrollmentClient.post(session, baseUrl, 'complete', request);
      if (complete.kind === 'approval') {
        return approval(complete.approvalCode);
      }
      if (complete.kind === 'unsupported') {
        return unsupported(complete.message);
      }
      if (complete.kind === 'failed') {
        return failed(complete.message);
      }
      if (complete.kind !== 'complete') {
        return failed('开通配置响应类型错误');
      }

      const config: EasyTierConfiguration = {
        networkName: complete.body.networkName,
        hostPublicKeyHex: complete.body.hostPublicKeyHex,
        hostVirtualIpv4: complete.body.hostVirtualIpv4,
        clientVirtualIpv4: complete.body.clientVirtualIpv4,
        discoveryPeer: complete.body.discoveryPeer,
        httpPort: complete.body.httpPort,
        discoveryBackupPeers: complete.body.backupPeers
      };
      if (!validateEasyTierConfiguration(config)) {
        return failed('主机下发的 EasyTier 配置无效');
      }
      if (!allowHostKeyChange && identity.configuration.hostPublicKeyHex &&
        complete.body.hostPublicKeyHex !== identity.configuration.hostPublicKeyHex) {
        return failed('主机 EasyTier 身份已变化，请重新配对');
      }
      try {
        const record = await EasyTierEnrollmentStore.activate(hostUuid, serverCertBase64,
          clientCertPem, identity.clientPublicKeyHex, identity.devicePrivateKeyHex, config);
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
  private static matchesPinnedCertificate(pemCerts: string[], serverCertBase64: string): boolean {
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
    body: string): Promise<EnrollmentPostResult> {
    const url = `${baseUrl}/api/v1/easytier-enrollment/${action}`;
    const request = new rcp.Request(url, 'POST',
      { 'Content-Type': 'application/json; charset=utf-8' }, body);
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
    if (response.statusCode === 403 || response.statusCode === 404 ||
      response.statusCode === 503) {
      return postUnsupported('主机不支持异地直连或已拒绝开通');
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
      return { challenge: challenge, hostEphemeralPublicKey: key };
    } catch (_err) {
      return null;
    }
  }

  private static parseComplete(text: string, backupPeers: string[]): CompleteResponse | null {
    try {
      const parsed = JSON.parse(text) as CompleteJson;
      if (Number(parsed.version) !== 1) {
        return null;
      }
      const networkName = parsed.network_name;
      const hostKey = parsed.host_public_key;
      const hostIp = parsed.host_virtual_ipv4;
      const clientIp = parsed.client_virtual_ipv4;
      const peer = parsed.discovery_peer;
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
      return {
        networkName: networkName,
        hostPublicKeyHex: hostKey,
        hostVirtualIpv4: hostIp,
        clientVirtualIpv4: clientIp,
        discoveryPeer: peer,
        httpPort: port,
        backupPeers: uniquePeers
      };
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
