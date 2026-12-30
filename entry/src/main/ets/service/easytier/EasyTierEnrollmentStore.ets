/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * 异地直连开通记录存储。
 *
 * 记录按「主机 UUID + 主机证书 SHA-256 + 客户端证书 SHA-256」绑定：
 * 重新配对（客户端证书变化）或主机更换证书后，旧记录自动失效，必须重新开通。
 * 设备 X25519 私钥用 HUKS AES-256-GCM 包装后落盘；HUKS 密钥与设备绑定，
 * 卸载重装后旧记录无法解密，按未开通处理。
 */

import { huks } from '@kit.UniversalKeystoreKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { CryptoUtil } from '../../utils/CryptoUtil';
import { PreferencesUtil } from '../../utils/PreferencesUtil';
import { EasyTierBridge, EasyTierDeviceKey } from '../jni/EasyTierBridge';
import { Logger } from '../../common/Logger';
import {
  EasyTierConfiguration,
  EasyTierEnrollmentRecord,
  StoredEasyTierRecord
} from './EasyTierTypes';
import { normalizeEasyTierConfiguration } from './EasyTierConfig';

const TAG = '[EasyTierStore]';
const STORAGE_KEY = 'easytier_enrollments_v1';
const HUKS_ALIAS = 'moonlight_easytier_device_key_v1';
const BINDING_LABEL = 'MOONLIGHT-HARMONY-EASYTIER-V1';
const GCM_NONCE_SIZE = 12;
const GCM_TAG_SIZE = 16;

export class EasyTierEnrollmentStore {
  // ---------------------------------------------------------------------------
  // 指纹与绑定
  // ---------------------------------------------------------------------------

  /** base64 DER 证书的 SHA-256（小写十六进制）。 */
  static async certSha256FromBase64(base64Der: string): Promise<string> {
    const bytes = EasyTierEnrollmentStore.base64ToBytes(base64Der);
    return await EasyTierEnrollmentStore.sha256Hex(bytes);
  }

  /** PEM 证书的 SHA-256（小写十六进制）。 */
  static async pemSha256(pem: string): Promise<string> {
    const bytes = EasyTierEnrollmentStore.pemToBytes(pem);
    return await EasyTierEnrollmentStore.sha256Hex(bytes);
  }

  /** 读取应用已配对的客户端证书 PEM。 */
  static readClientCertPem(context: common.Context): string {
    const path = `${context.filesDir}/client_cert.pem`;
    try {
      return fileIo.readTextSync(path);
    } catch (err) {
      Logger.error('EasyTierEnrollmentStore', `${TAG} 读取客户端证书失败: ${path}`, err);
      throw new Error('客户端配对证书不存在，请重新配对');
    }
  }

  private static async binding(hostUuid: string, hostHash: string, clientHash: string): Promise<string> {
    const encoder = new util.TextEncoder();
    const text = `${BINDING_LABEL}\u0000${hostUuid}\u0000${hostHash}\u0000${clientHash}`;
    return await EasyTierEnrollmentStore.sha256Hex(encoder.encodeInto(text));
  }

  private static base64ToBytes(base64: string): Uint8Array {
    const helper = new util.Base64Helper();
    return helper.decodeSync(base64);
  }

  private static pemToBytes(pem: string): Uint8Array {
    const body = pem.replace(/-----(BEGIN|END) CERTIFICATE-----/g, '').replace(/\s+/g, '');
    if (body.length === 0) {
      throw new Error('证书内容为空');
    }
    return EasyTierEnrollmentStore.base64ToBytes(body);
  }

  private static async sha256Hex(data: Uint8Array): Promise<string> {
    const digest = await CryptoUtil.sha256(data);
    if (digest.length === 0) {
      throw new Error('SHA-256 计算失败');
    }
    return CryptoUtil.bytesToHex(digest).toLowerCase();
  }

  // ---------------------------------------------------------------------------
  // 记录读写
  // ---------------------------------------------------------------------------

  // 所有主机共用一个 Preferences 键，只串行化本地读改写，不等待网络审批。
  private static writeTail: Promise<void> = Promise.resolve();

  private static mutate<T>(operation: () => Promise<T>): Promise<T> {
    const result = EasyTierEnrollmentStore.writeTail.then(operation);
    EasyTierEnrollmentStore.writeTail = result.then(() => {}, () => {});
    return result;
  }

  private static async readAll(): Promise<Record<string, StoredEasyTierRecord>> {
    const raw = await PreferencesUtil.getStrict<string>(STORAGE_KEY, '{}');
    const records = JSON.parse(raw) as Record<string, StoredEasyTierRecord>;
    if (!records || typeof records !== 'object' || Array.isArray(records)) {
      throw new Error('异地直连开通记录格式错误');
    }
    return records;
  }

  private static async writeAll(records: Record<string, StoredEasyTierRecord>): Promise<void> {
    await PreferencesUtil.put(STORAGE_KEY, JSON.stringify(records));
  }

  /**
   * 读取已激活的开通记录。
   * @param serverCertBase64 ComputerInfo.serverCert（base64 DER）
   * @param clientCertPem 客户端配对证书 PEM
   */
  static async getActiveRecord(hostUuid: string, serverCertBase64: string,
    clientCertPem: string): Promise<EasyTierEnrollmentRecord | null> {
    if (!hostUuid || !serverCertBase64 || !clientCertPem) {
      return null;
    }
    const hostHash = await EasyTierEnrollmentStore.certSha256FromBase64(serverCertBase64);
    const clientHash = await EasyTierEnrollmentStore.pemSha256(clientCertPem);
    const key = await EasyTierEnrollmentStore.binding(hostUuid, hostHash, clientHash);
    const records = await EasyTierEnrollmentStore.readAll();
    const stored = records[key];
    if (!stored || stored.state !== 'active' || !stored.configuration) {
      return null;
    }
    const privateKeyHex = await EasyTierEnrollmentStore.decryptDeviceKey(stored.deviceKeyEncrypted);
    return {
      hostUuid: stored.hostUuid,
      revision: stored.revision ?? 0,
      hostCertSha256: stored.hostCertSha256,
      clientCertSha256: stored.clientCertSha256,
      clientPublicKeyHex: stored.clientPublicKeyHex,
      devicePrivateKeyHex: privateKeyHex,
      configuration: normalizeEasyTierConfiguration(stored.configuration)
    };
  }

  /** 只判断是否存在已激活记录，不解密私钥（用于 UI 快速判断）。 */
  static async hasActiveRecord(hostUuid: string, serverCertBase64: string,
    clientCertPem: string): Promise<boolean> {
    if (!hostUuid || !serverCertBase64 || !clientCertPem) {
      return false;
    }
    try {
      const hostHash = await EasyTierEnrollmentStore.certSha256FromBase64(serverCertBase64);
      const clientHash = await EasyTierEnrollmentStore.pemSha256(clientCertPem);
      const key = await EasyTierEnrollmentStore.binding(hostUuid, hostHash, clientHash);
      const records = await EasyTierEnrollmentStore.readAll();
      const stored = records[key];
      return !!stored && stored.state === 'active' && !!stored.configuration;
    } catch (err) {
      Logger.warn('EasyTierEnrollmentStore', `${TAG} 检查开通记录失败`, err);
      return false;
    }
  }

  /**
   * 取得本次开通使用的设备身份；不存在时生成新密钥并以 pending 状态落盘。
   * 已有 pending 记录时复用同一身份，避免主机确认期间反复更换公钥。
   */
  static async prepareIdentity(hostUuid: string, serverCertBase64: string,
    clientCertPem: string): Promise<EasyTierEnrollmentRecord | null> {
    return EasyTierEnrollmentStore.mutate(() => EasyTierEnrollmentStore.prepareIdentityLocked(hostUuid, serverCertBase64, clientCertPem));
  }

  private static async prepareIdentityLocked(hostUuid: string, serverCertBase64: string,
    clientCertPem: string): Promise<EasyTierEnrollmentRecord | null> {
    if (!hostUuid || !serverCertBase64 || !clientCertPem) {
      return null;
    }
    const hostHash = await EasyTierEnrollmentStore.certSha256FromBase64(serverCertBase64);
    const clientHash = await EasyTierEnrollmentStore.pemSha256(clientCertPem);
    const key = await EasyTierEnrollmentStore.binding(hostUuid, hostHash, clientHash);
    const records = await EasyTierEnrollmentStore.readAll();
    const existing = records[key];
    if (existing && (existing.state === 'active' || existing.state === 'revoked') && existing.configuration) {
      const existingKey = await EasyTierEnrollmentStore.decryptDeviceKey(existing.deviceKeyEncrypted);
      return {
        hostUuid: existing.hostUuid,
        revision: existing.revision ?? 0,
        revoked: existing.state === 'revoked',
        hostCertSha256: existing.hostCertSha256,
        clientCertSha256: existing.clientCertSha256,
        clientPublicKeyHex: existing.clientPublicKeyHex,
        devicePrivateKeyHex: existingKey,
        configuration: normalizeEasyTierConfiguration(existing.configuration)
      };
    }
    if (existing && existing.state === 'pending') {
      const pendingKey = await EasyTierEnrollmentStore.decryptDeviceKey(existing.deviceKeyEncrypted);
      return {
        hostUuid: existing.hostUuid,
        hostCertSha256: existing.hostCertSha256,
        clientCertSha256: existing.clientCertSha256,
        clientPublicKeyHex: existing.clientPublicKeyHex,
        devicePrivateKeyHex: pendingKey,
        configuration: {
          networkName: '',
          hostPublicKeyHex: '',
          hostVirtualIpv4: '',
          clientVirtualIpv4: '',
          discoveryPeer: '',
          httpPort: 0,
          discoveryBackupPeers: []
        }
      };
    }

    const generated = EasyTierBridge.generateDeviceKey();
    if (!generated) {
      throw new Error('生成 EasyTier 设备密钥失败');
    }
    const encrypted = await EasyTierEnrollmentStore.encryptDeviceKey(generated.privateKeyHex);
    const pending: StoredEasyTierRecord = {
      version: 1,
      state: 'pending',
      hostUuid: hostUuid,
      hostCertSha256: hostHash,
      clientCertSha256: clientHash,
      clientPublicKeyHex: generated.publicKeyHex,
      deviceKeyEncrypted: encrypted,
      createdAt: Date.now()
    };
    records[key] = pending;
    await EasyTierEnrollmentStore.writeAll(records);
    return {
      hostUuid: hostUuid,
      hostCertSha256: hostHash,
      clientCertSha256: clientHash,
      clientPublicKeyHex: generated.publicKeyHex,
      devicePrivateKeyHex: generated.privateKeyHex,
      configuration: {
        networkName: '',
        hostPublicKeyHex: '',
        hostVirtualIpv4: '',
        clientVirtualIpv4: '',
        discoveryPeer: '',
        httpPort: 0,
        discoveryBackupPeers: []
      }
    };
  }

  /** 仅停用本次刷新使用的授权，保留设备身份及主机公钥供显式重新申请。 */
  static async revoke(identity: EasyTierEnrollmentRecord): Promise<boolean> {
    return EasyTierEnrollmentStore.mutate(async (): Promise<boolean> => {
      const key = await EasyTierEnrollmentStore.binding(identity.hostUuid, identity.hostCertSha256,
        identity.clientCertSha256);
      const records = await EasyTierEnrollmentStore.readAll();
      const stored = records[key];
      if (!stored || stored.state !== 'active' || stored.clientPublicKeyHex !== identity.clientPublicKeyHex ||
        (stored.revision ?? 0) !== identity.revision) return false;
      stored.state = 'revoked';
      stored.revision = (stored.revision ?? 0) + 1;
      await EasyTierEnrollmentStore.writeAll(records);
      return true;
    });
  }

  /** 主机确认 /complete 成功后提交激活记录。 */
  static async activate(hostUuid: string, serverCertBase64: string, clientCertPem: string,
    proofPublicKey: string, tunnelKey: EasyTierDeviceKey,
    configuration: EasyTierConfiguration, revision: number = 0): Promise<EasyTierEnrollmentRecord> {
    return EasyTierEnrollmentStore.mutate(() => EasyTierEnrollmentStore.activateLocked(hostUuid, serverCertBase64, clientCertPem,
      proofPublicKey, tunnelKey, configuration, revision));
  }

  private static async activateLocked(hostUuid: string, serverCertBase64: string, clientCertPem: string,
    proofPublicKey: string, tunnelKey: EasyTierDeviceKey,
    configuration: EasyTierConfiguration, revision: number): Promise<EasyTierEnrollmentRecord> {
    const hostHash = await EasyTierEnrollmentStore.certSha256FromBase64(serverCertBase64);
    const clientHash = await EasyTierEnrollmentStore.pemSha256(clientCertPem);
    const key = await EasyTierEnrollmentStore.binding(hostUuid, hostHash, clientHash);
    const records = await EasyTierEnrollmentStore.readAll();
    // /complete 等待期间可能已经取消配对，或重新生成了设备密钥。
    if (!records[key] || records[key].clientPublicKeyHex !== proofPublicKey ||
      (records[key].revision ?? 0) !== revision) {
      throw new Error('开通身份已失效，请重新开通');
    }
    const encrypted = await EasyTierEnrollmentStore.encryptDeviceKey(tunnelKey.privateKeyHex);
    const stored: StoredEasyTierRecord = {
      version: 1,
      state: 'active',
      revision: revision + 1,
      hostUuid: hostUuid,
      hostCertSha256: hostHash,
      clientCertSha256: clientHash,
      clientPublicKeyHex: tunnelKey.publicKeyHex,
      deviceKeyEncrypted: encrypted,
      configuration: configuration,
      createdAt: records[key]?.createdAt ?? Date.now()
    };
    records[key] = stored;
    await EasyTierEnrollmentStore.writeAll(records);
    return {
      revision: stored.revision,
      hostUuid: hostUuid,
      hostCertSha256: hostHash,
      clientCertSha256: clientHash,
      clientPublicKeyHex: tunnelKey.publicKeyHex,
      devicePrivateKeyHex: tunnelKey.privateKeyHex,
      configuration: configuration
    };
  }

  /** 删除某台主机的全部开通记录（取消配对 / 删除主机时调用）。 */
  static async removeByHost(hostUuid: string): Promise<void> {
    return EasyTierEnrollmentStore.mutate(() => EasyTierEnrollmentStore.removeByHostLocked(hostUuid));
  }

  private static async removeByHostLocked(hostUuid: string): Promise<void> {
    if (!hostUuid) {
      return;
    }
    const records = await EasyTierEnrollmentStore.readAll();
    const remaining: Record<string, StoredEasyTierRecord> = {};
    let changed = false;
    const keys = Object.keys(records);
    for (const key of keys) {
      const record = records[key];
      if (record.hostUuid === hostUuid) {
        changed = true;
      } else {
        remaining[key] = record;
      }
    }
    if (changed) {
      await EasyTierEnrollmentStore.writeAll(remaining);
    }
  }

  // ---------------------------------------------------------------------------
  // HUKS 私钥保护
  // ---------------------------------------------------------------------------

  private static async ensureHuksKey(): Promise<void> {
    if (!canIUse('SystemCapability.Security.Huks.Extension')) {
      throw new Error('当前设备不支持 HUKS，无法安全保存异地直连凭据');
    }
    try {
      const exists = await huks.isKeyItemExist(HUKS_ALIAS, { properties: [] });
      if (exists) {
        return;
      }
    } catch (err) {
      Logger.warn('EasyTierEnrollmentStore', `${TAG} 检查 HUKS 密钥失败`, err);
    }
    const properties: huks.HuksParam[] = [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      {
        tag: huks.HuksTag.HUKS_TAG_PURPOSE,
        value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT |
          huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT
      }
    ];
    await huks.generateKeyItem(HUKS_ALIAS, { properties });
  }

  /** 加密设备私钥，返回 nonce || ciphertext || tag 的十六进制。 */
  private static async encryptDeviceKey(privateKeyHex: string): Promise<string> {
    await EasyTierEnrollmentStore.ensureHuksKey();
    const plain = CryptoUtil.hexToBytes(privateKeyHex);
    const nonce = CryptoUtil.generateRandomBytes(GCM_NONCE_SIZE);
    if (nonce.length !== GCM_NONCE_SIZE) {
      throw new Error('生成随机数失败');
    }
    const properties: huks.HuksParam[] = [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      { tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT },
      { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
      { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
      { tag: huks.HuksTag.HUKS_TAG_NONCE, value: nonce }
    ];
    const initResult = await huks.initSession(HUKS_ALIAS, { properties });
    const finishResult = await huks.finishSession(initResult.handle, { properties, inData: plain });
    let out = finishResult.outData as Uint8Array;
    if (out.length === plain.length) {
      // 某些 HUKS 实现把 GCM tag 放在返回属性里而不是追加到 outData。
      let tag: Uint8Array | null = null;
      if (finishResult.properties) {
        for (const param of finishResult.properties) {
          if (param.tag === huks.HuksTag.HUKS_TAG_AE_TAG) {
            tag = param.value as Uint8Array;
          }
        }
      }
      if (tag === null) {
        throw new Error('HUKS 未返回 GCM 认证标签');
      }
      const combined = new Uint8Array(out.length + tag.length);
      combined.set(out, 0);
      combined.set(tag, out.length);
      out = combined;
    }
    if (out.length !== plain.length + GCM_TAG_SIZE) {
      throw new Error('HUKS 加密结果长度异常');
    }
    const result = new Uint8Array(nonce.length + out.length);
    result.set(nonce, 0);
    result.set(out, nonce.length);
    return CryptoUtil.bytesToHex(result).toLowerCase();
  }

  /** 解密 deviceKeyEncrypted，返回原始私钥十六进制。 */
  private static async decryptDeviceKey(encryptedHex: string): Promise<string> {
    await EasyTierEnrollmentStore.ensureHuksKey();
    const blob = CryptoUtil.hexToBytes(encryptedHex);
    if (blob.length < GCM_NONCE_SIZE + GCM_TAG_SIZE + 1) {
      throw new Error('异地直连凭据损坏');
    }
    const nonce = blob.slice(0, GCM_NONCE_SIZE);
    const cipherWithTag = blob.slice(GCM_NONCE_SIZE);
    const ciphertext = cipherWithTag.slice(0, cipherWithTag.length - GCM_TAG_SIZE);
    const authTag = cipherWithTag.slice(cipherWithTag.length - GCM_TAG_SIZE);
    const properties: huks.HuksParam[] = [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      { tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT },
      { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
      { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
      { tag: huks.HuksTag.HUKS_TAG_NONCE, value: nonce },
      { tag: huks.HuksTag.HUKS_TAG_AE_TAG, value: authTag }
    ];
    const initResult = await huks.initSession(HUKS_ALIAS, { properties });
    const finishResult = await huks.finishSession(initResult.handle, { properties, inData: ciphertext });
    const plain = finishResult.outData as Uint8Array;
    if (plain.length !== 32) {
      throw new Error('异地直连凭据解密失败');
    }
    return CryptoUtil.bytesToHex(plain).toLowerCase();
  }
}
