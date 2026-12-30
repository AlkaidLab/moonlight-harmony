import { buffer } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { INVITE_PREFIX } from '../../common/RemoteInviteInbox';
import { PairState } from '../../model/ComputerInfo';
import { ComputerManager } from '../ComputerManager';
import { NvHttp } from '../streaming/NvHttp';
import { PairingManager, PairState as PinState } from '../network/PairingManager';
import { EasyTierBridge } from '../jni/EasyTierBridge';
import { EasyTierEnrollmentRecord, DirectRoute } from './EasyTierTypes';
import { EasyTierDirectService } from './EasyTierDirectService';
import { EasyTierEnrollmentClient } from './EasyTierEnrollmentClient';
import { EasyTierEnrollmentStore } from './EasyTierEnrollmentStore';

interface Envelope {
  host_uuid: string;
  expires_at: number;
  config: Object;
}

export interface RemoteInvite {
  expiresAt: number;
  record: EasyTierEnrollmentRecord;
}

export interface InviteUi {
  current: () => boolean;
  progress: (message: string) => void;
  granted: () => void;
  pin: (pin: string, name: string) => void;
  approve: (code: string, name: string) => Promise<boolean>;
}

export class RemoteInviteService {
  static parse(uri: string): RemoteInvite | 'expired' | null {
    if (!uri.startsWith(INVITE_PREFIX) || uri.length > 8192) return null;
    const encoded = uri.slice(INVITE_PREFIX.length);
    if (!/^[A-Za-z0-9_-]+={0,2}$/.test(encoded) || encoded.length % 4 === 1) return null;
    try {
      const base64 = encoded.replace(/-/g, '+').replace(/_/g, '/');
      const raw = buffer.from(base64 + '='.repeat((4 - base64.length % 4) % 4), 'base64').toString('utf8');
      const data = JSON.parse(raw) as Envelope;
      const now = Date.now();
      const expiresAt = data.expires_at * 1000;
      if (!Number.isSafeInteger(data.expires_at) || data.expires_at <= 0 || expiresAt > now + 330000 ||
        typeof data.host_uuid !== 'string' ||
        !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(data.host_uuid)) return null;
      if (!data.config || typeof data.config !== 'object') return null;
      const grant = EasyTierEnrollmentClient.parseComplete(data.config, []);
      if (!grant || !grant.issuedKey) return null;
      // 复用原生 X25519 公私钥一致性检查，结果只用于本地校验。
      if (!EasyTierBridge.createProof('01'.repeat(32), grant.configuration.hostPublicKeyHex,
        grant.issuedKey.privateKeyHex, grant.issuedKey.publicKeyHex)) return null;
      if (expiresAt <= now) return 'expired';
      const record: EasyTierEnrollmentRecord = {
        hostUuid: data.host_uuid, hostCertSha256: '', clientCertSha256: '',
        clientPublicKeyHex: grant.issuedKey.publicKeyHex, devicePrivateKeyHex: grant.issuedKey.privateKeyHex,
        configuration: grant.configuration
      };
      return { record: record, expiresAt: expiresAt };
    } catch (_) {
      return null;
    }
  }

  static async connect(invite: RemoteInvite, context: common.UIAbilityContext, ui: InviteUi): Promise<void> {
    const direct = EasyTierDirectService.getInstance();
    const manager = ComputerManager.getInstance();
    const record = invite.record;
    const uuid = record.hostUuid;
    const port = record.configuration.httpPort;
    ui.progress('正在建立临时直连…');
    await direct.withInvitation(record, context, invite.expiresAt, ui.current,
      async (route: DirectRoute, check: () => void) => {
        const host = route.address.split(':')[0];
        const info = await new NvHttp(route.address, null, context, port).getServerInfo();
        check();
        if (info.uniqueId !== uuid) throw new Error('邀请与主机身份不一致');
        const name = info.hostname || uuid;
        const existing = manager.getComputer(uuid);
        let cert = existing?.serverCert ?? '';
        const fresh = !cert;
        if (fresh) {
          const pin = PairingManager.generatePin();
          ui.pin(pin, name);
          const pairing = new PairingManager(route.address, uuid, context, port, route.httpsPort, check);
          const result = await pairing.pair(pin);
          check();
          if (result.state !== PinState.PAIRED || !result.serverCert) throw new Error('PIN 配对失败，请核对主机和 PIN');
          cert = buffer.from(result.serverCert).toString('base64');
          await manager.saveInvitedPair(uuid, name, port, cert, result.pairName ?? '');
        }
        const checkPair = (): void => {
          check();
          const saved = manager.getComputer(uuid);
          if (saved?.serverCert !== cert) throw new Error('配对已变更，请重新接受邀请');
        };
        while (true) {
          checkPair();
          ui.progress('正在申请远程授权…');
          const result = await EasyTierEnrollmentClient.enroll(uuid, cert,
            EasyTierEnrollmentStore.readClientCertPem(context), context.filesDir + '/client_cert.pem',
            context.filesDir + '/client_key.pem', host, route.httpsPort, fresh ? 'fresh' : 'paired', record, checkPair);
          checkPair();
          if (result.state === 'enrolled') return;
          if (result.state !== 'approval') throw new Error(result.message);
          if (!await ui.approve(result.approvalCode, name)) throw new Error('已取消远程授权');
        }
      });
    if (!ui.current()) return;
    const paired = manager.getComputer(uuid);
    if (!paired || paired.pairState !== PairState.PAIRED) throw new Error('未找到配对记录');
    ui.granted();
    ui.progress('授权成功，正在建立正式直连…');
    await direct.openDirect(paired, context, ui.progress, ui.current);
  }
}
