/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * 异地直连开通流程编排（配对成功后调用）。
 *
 * 只在「已配对 + 同一局域网」时发起：
 * - 主机必须能通过局域网地址访问，否则无法证明当前网络与主机同网。
 * - 使用与配对相同的客户端证书，服务端据已保存的配对记录授权。
 * - 首次配对允许主机 EasyTier 公钥变化；
 *   重新打开已配对主机时则要求主机公钥保持不变。
 */

import { common } from '@kit.AbilityKit';
import { ComputerInfo, PairState } from '../../model/ComputerInfo';
import { NvHttp } from '../streaming/NvHttp';
import { EasyTierBridge } from '../jni/EasyTierBridge';
import { EasyTierDirectService } from './EasyTierDirectService';
import { EasyTierEnrollmentClient } from './EasyTierEnrollmentClient';
import { EasyTierEnrollmentStore } from './EasyTierEnrollmentStore';
import { EnrollmentMode, EnrollmentUiResult } from './EasyTierTypes';
import { isLanAddress, isIPv6Loopback, isLoopbackIPv4, parseAddressAndPort } from '../../utils/NetHelper';
import { Logger } from '../../common/Logger';

const TAG = '[EasyTierEnrollService]';

export class EasyTierEnrollmentService {
  private constructor() {
  }

  /**
   * 配对成功后尝试开通异地直连。
   *
   * @param computer 刚配对成功的主机（serverCert 已写入）
   */
  static async enrollAfterPairing(computer: ComputerInfo,
    context: common.UIAbilityContext): Promise<EnrollmentUiResult> {
    return await EasyTierEnrollmentService.enrollInternal(computer, context, 'fresh');
  }

  /**
   * 已配对主机在局域网内打开时尝试补开通（对应 Android enrollPairedHost）。
   * 与全新配对不同：不允许主机 EasyTier 公钥变化；老版本 Sunshine 不带
   * 审批版本头时直接放弃，避免把旧的 GameStream 配对静默升级。
   */
  static async enrollPairedHost(computer: ComputerInfo,
    context: common.UIAbilityContext, reapply: boolean = false): Promise<EnrollmentUiResult> {
    return await EasyTierEnrollmentService.enrollInternal(computer, context, reapply ? 'request' : 'paired');
  }

  static async refreshPairedHost(computer: ComputerInfo,
    context: common.UIAbilityContext): Promise<EnrollmentUiResult> {
    return await EasyTierEnrollmentService.enrollInternal(computer, context, 'refresh');
  }

  // 开通不走直连回环或公网；优先使用当前有效的局域网地址，再尝试已知 LAN 候选。
  private static selectLanHost(computer: ComputerInfo): string {
    const candidates = [computer.preferredAddress, computer.address, computer.localAddress,
      computer.manualAddress, computer.ipv6Address, computer.remoteAddress];
    for (const candidate of candidates) {
      if (!candidate) {
        continue;
      }
      const host = parseAddressAndPort(candidate).host;
      if (isLanAddress(host) && !isLoopbackIPv4(host) && !isIPv6Loopback(host)) {
        return host;
      }
    }
    return '';
  }

  private static async enrollInternal(computer: ComputerInfo, context: common.UIAbilityContext,
    mode: EnrollmentMode): Promise<EnrollmentUiResult> {
    if (!computer.uuid || computer.pairState !== PairState.PAIRED || !computer.serverCert) {
      return { state: 'failed', message: '主机尚未完成配对' };
    }
    if (!await EasyTierDirectService.isFeatureEnabled()) {
      return { state: 'unsupported', message: '异地直连已关闭' };
    }
    if (!EasyTierBridge.available()) {
      return { state: 'unsupported', message: '当前安装包不包含 EasyTier 运行库' };
    }

    const lanHost = EasyTierEnrollmentService.selectLanHost(computer);
    if (!lanHost) {
      return {
        state: 'unsupported',
        message: '只有与主机处于同一局域网时才能开通异地直连'
      };
    }

    let httpsPort = computer.httpsPort ?? 0;
    if (!httpsPort) {
      const httpPort = computer.httpPort ?? NvHttp.DEFAULT_HTTP_PORT;
      httpsPort = httpPort === NvHttp.DEFAULT_HTTP_PORT
        ? NvHttp.DEFAULT_HTTPS_PORT : httpPort - 5;
    }
    if (httpsPort < 1 || httpsPort > 65535) {
      return { state: 'failed', message: '主机 HTTPS 端口无效' };
    }

    try {
      const result = await EasyTierEnrollmentClient.enroll(
        computer.uuid,
        computer.serverCert,
        EasyTierEnrollmentStore.readClientCertPem(context),
        `${context.filesDir}/client_cert.pem`,
        `${context.filesDir}/client_key.pem`,
        lanHost,
        httpsPort,
        mode
      );
      if (result.state === 'revoked') {
        await EasyTierDirectService.getInstance().disconnect(computer.uuid, false);
        return { state: 'refreshRejected', message: result.message };
      }
      if (result.state === 'enrolled') {
        return { state: 'enrolled' };
      }
      if (result.state === 'approval') {
        return { state: 'approval', approvalCode: result.approvalCode };
      }
      return { state: result.state, message: result.message };
    } catch (err) {
      Logger.error('EasyTierEnrollmentService', `${TAG} 开通异常`, err);
      return { state: 'failed', message: (err as Error).message };
    }
  }
}
