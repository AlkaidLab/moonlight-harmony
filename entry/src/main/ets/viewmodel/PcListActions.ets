/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

/**
 * PC 列表业务逻辑处理类
 *
 * 封装电脑相关的业务操作，如唤醒、配对、退出游戏等。
 * 通过回调接口与 UI 层解耦。
 */
import { promptAction } from '@kit.ArkUI';
import { AppNav } from '../common/AppNav';
import { AppListPageParams, StreamPageParams, serializeCmdList } from '../common/PageParams';
import { common } from '@kit.AbilityKit';
import { buffer } from '@kit.ArkTS';
import { ObservableComputer } from './ComputerViewModel';
import { ComputerManager } from '../service/ComputerManager';
import { PairingManager, PairState as PMPairState } from '../service/network/PairingManager';
import { NvHttp, ServerInfo } from '../service/streaming/NvHttp';
import { PairState, ComputerState, selectBestAddress, ComputerInfo } from '../model/ComputerInfo';
import {
  classifyServerIdentity,
  collectKnownAddresses,
  ServerIdentityDisposition
} from '../service/network/ComputerNetworkPolicy';
import { ConfirmDialogConfig, InfoDialogConfig } from '../components/dialogs/ConfirmDialog';
import { AppColors } from '../common/Theme';
import { isLoopbackIPv4 } from '../utils/NetHelper';
import { EasyTierDirectService } from '../service/easytier/EasyTierDirectService';
import { EasyTierEnrollmentService } from '../service/easytier/EasyTierEnrollmentService';
import { EasyTierEnrollmentStore } from '../service/easytier/EasyTierEnrollmentStore';
import { ToastQueue } from '../utils/ToastQueue';
import { UI } from '../common/UI';
import { Str } from '../common/Str';

/** 单地址网络测试结果 */
interface AddressTestResult {
  address: string;
  reachable: boolean;
  latencyMs: number;
  serverInfo: ServerInfo | null;
  error: string;
}

/**
 * UI 回调接口 — PcListActions 操作中需要触发 UI 变更时使用
 */
export interface PcListUICallbacks {
  showConfirmDialog: (config: ConfirmDialogConfig) => void;
  showInfoDialog: (config: InfoDialogConfig) => void;
  syncViewModel: () => void;
  showPinDialog: (pin: string, computerName: string) => void;
  hidePinDialog: () => void;
}

/**
 * 电脑操作业务逻辑
 */
export class PcListActions {
  private computerManager: ComputerManager;
  private ui: PcListUICallbacks;

  constructor(ui: PcListUICallbacks) {
    this.computerManager = ComputerManager.getInstance();
    this.ui = ui;
  }

  /** 处理电脑卡片点击 */
  handleComputerTap(computer: ObservableComputer): void {
    if (computer.isDirectActive) {
      AppNav.push('AppListPageV2', { computerId: computer.uuid } as AppListPageParams);
      return;
    }
    if (!computer.isOnline) {
      // 已配对但局域网离线：如果已经开通异地直连，直接尝试 P2P。
      if (computer.isPaired) {
        this.connectDirect(computer);
      }
      return; // 未配对的离线主机由调用方显示菜单
    }
    if (computer.isPaired) {
      AppNav.push('AppListPageV2', { computerId: computer.uuid } as AppListPageParams);
      return;
    }
    this.pairWithComputer(computer);
  }

  /** 尝试建立异地直连并进入应用列表。 */
  async connectDirect(computer: ObservableComputer): Promise<void> {
    const context = UI.get().getHostContext() as common.UIAbilityContext;
    const computerInfo = this.computerManager.getComputer(computer.uuid);
    if (!computerInfo) {
      return;
    }
    const enrolled = await EasyTierDirectService.getInstance().hasEnrollment(computerInfo, context);
    if (!enrolled) {
      const result = await EasyTierEnrollmentService.enrollPairedHost(computerInfo, context);
      if (result.state === 'approval' && result.approvalCode) {
        this.showEnrollmentApprovalDialog(result.approvalCode, () => {
          this.connectDirect(computer);
        });
        return;
      }
      if (result.state !== 'enrolled') {
        this.ui.showInfoDialog({
          title: Str.get($r('app.string.main_direct_enroll_unavailable')),
          content: result.message ?? Str.get($r('app.string.main_direct_enroll_check_host'))
        });
        return;
      }
    }
    ToastQueue.show({ message: Str.get($r('app.string.main_direct_connecting')), duration: 1500 });
    try {
      await EasyTierDirectService.getInstance().openDirect(computerInfo, context, (message) => {
        ToastQueue.show({ message: message, duration: 1200 });
      });
      ToastQueue.show({ message: Str.get($r('app.string.main_direct_ready')), duration: 1200 });
      AppNav.push('AppListPageV2', { computerId: computer.uuid } as AppListPageParams);
    } catch (err) {
      this.ui.showInfoDialog({
        title: Str.get($r('app.string.main_direct_connect_failed_title')),
        content: (err as Error).message
      });
    }
  }

  /** 断开当前异地直连（菜单入口）。 */
  async disconnectDirect(computer: ObservableComputer): Promise<void> {
    try {
      await EasyTierDirectService.getInstance().disconnect(computer.uuid);
      ToastQueue.show({ message: Str.get($r('app.string.main_direct_disconnected')) });
    } catch (err) {
      ToastQueue.show({ message: Str.get($r('app.string.main_direct_stop_failed')) });
    }
  }

  /** 快速串流 */
  async handleQuickStream(computer: ObservableComputer): Promise<void> {
    if (!computer.isOnline || !computer.isPaired) {
      ToastQueue.show({ message: Str.get($r('app.string.main_not_ready')) });
      return;
    }
    try {
      ToastQueue.show({ message: Str.get($r('app.string.main_preparing')), duration: 1000 });
      const computerInfo = this.computerManager.getComputer(computer.uuid);
      if (!computerInfo || computerInfo.pairState !== PairState.PAIRED) {
        ToastQueue.show({ message: Str.get($r('app.string.main_device_not_paired')) });
        return;
      }
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      const nvHttp = NvHttp.fromComputer(computerInfo, context);
      const apps = await nvHttp.getAppList();
      if (computer.runningGameId > 0) {
        const runningApp = apps.find(a => a.id === computer.runningGameId);
        const cmdList = runningApp?.cmdList;
        AppNav.push('StreamPage', {
          computerId: computer.uuid,
          appId: computer.runningGameId,
          appName: runningApp?.name || Str.get($r('app.string.main_running_now')),
          cmdList: serializeCmdList(cmdList),
          resume: true
        } as StreamPageParams);
        return;
      }
      if (apps.length === 0) {
        ToastQueue.show({ message: Str.get($r('app.string.main_apps_none')) });
        return;
      }
      const firstApp = apps[0];
      AppNav.push('StreamPage', {
        computerId: computer.uuid,
        appId: firstApp.id,
        appName: firstApp.name,
        cmdList: serializeCmdList(firstApp.cmdList),
        resume: false
      } as StreamPageParams);
    } catch (err) {
      ToastQueue.show({ message: Str.get($r('app.string.main_start_failed'), (err as Error).message) });
    }
  }

  /** 配对 */
  async pairWithComputer(computer: ObservableComputer): Promise<void> {
    if (!computer.isOnline) {
      ToastQueue.show({ message: Str.get($r('app.string.main_offline_no_pair')) });
      return;
    }
    const pin = PairingManager.generatePin();
    this.ui.showPinDialog(pin, computer.name);
    try {
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      const pairingManager = new PairingManager(selectBestAddress(computer), computer.uuid, context, computer.httpPort);
      const result = await pairingManager.pair(pin);
      this.ui.hidePinDialog();
      if (result.state === PMPairState.PAIRED) {
        let serverCertBase64 = '';
        if (result.serverCert) {
          const buf = buffer.from(result.serverCert);
          serverCertBase64 = buf.toString('base64');
        }
        await this.computerManager.updateComputer(computer.uuid, {
          pairState: PairState.PAIRED,
          serverCert: serverCertBase64,
          pairName: result.pairName || ''
        });
        this.ui.syncViewModel();
        ToastQueue.show({ message: Str.get($r('app.string.main_pair_ok')) });
        const latest = this.computerManager.getComputer(computer.uuid);
        if (latest) {
          await this.tryEnrollAfterPairing(latest);
        }
        AppNav.push('AppListPageV2', { computerId: computer.uuid } as AppListPageParams);
      } else if (result.state === PMPairState.PIN_WRONG) {
        ToastQueue.show({ message: Str.get($r('app.string.main_pin_wrong')) });
      } else if (result.state === PMPairState.ALREADY_IN_PROGRESS) {
        ToastQueue.show({ message: Str.get($r('app.string.main_pair_busy')) });
      } else {
        ToastQueue.show({ message: Str.get($r('app.string.main_pair_failed'), result.state) });
      }
    } catch (error) {
      this.ui.hidePinDialog();
      ToastQueue.show({ message: Str.get($r('app.string.main_pair_failed'), (error as Error).message) });
    }
  }

  /** 唤醒 */
  async wakeComputer(computer: ObservableComputer): Promise<void> {
    if (!computer.macAddress || computer.macAddress === '00:00:00:00:00:00') {
      ToastQueue.show({ message: Str.get($r('app.string.main_wol_no_mac')) });
      return;
    }
    try {
      await this.computerManager.wakeComputer(computer.uuid);
      ToastQueue.show({ message: Str.get($r('app.string.main_wol_sent')) });
    } catch (err) {
      ToastQueue.show({ message: Str.get($r('app.string.main_send_failed'), err instanceof Error ? err.message : String(err)) });
    }
  }

  /** 退出游戏 */
  quitGame(computer: ObservableComputer): void {
    if (!computer.isOnline) {
      ToastQueue.show({ message: Str.get($r('app.string.main_offline_no_quit')) });
      return;
    }
    if (!computer.isPaired) {
      ToastQueue.show({ message: Str.get($r('app.string.main_unpaired_no_quit')) });
      return;
    }
    if (!computer.runningGameId || computer.runningGameId <= 0) {
      ToastQueue.show({ message: Str.get($r('app.string.main_no_game')) });
      return;
    }
    this.ui.showConfirmDialog({
      title: Str.get($r('app.string.main_quit_game')),
      message: Str.get($r('app.string.main_quit_game_confirm')),
      confirmButton: {
        text: Str.get($r('app.string.main_quit')),
        color: AppColors.Error,
        onClick: async () => {
          try {
            ToastQueue.show({ message: Str.get($r('app.string.main_quitting_game')) });
            const context = UI.get().getHostContext() as common.UIAbilityContext;
            const nvHttp = NvHttp.fromComputer(computer, context);
            const success = await nvHttp.quitApp();
            if (success) {
              ToastQueue.show({ message: Str.get($r('app.string.main_game_quit')) });
              await this.computerManager.pollComputer(computer.toComputerInfo());
              this.ui.syncViewModel();
            } else {
              ToastQueue.show({ message: Str.get($r('app.string.main_quit_game_failed')) });
            }
          } catch (error) {
            ToastQueue.show({ message: Str.get($r('app.string.main_quit_game_failed_reason'), (error as Error).message) });
          }
        }
      }
    });
  }

  /** 休眠 */
  sleepComputer(computer: ObservableComputer): void {
    if (!computer.isOnline) {
      ToastQueue.show({ message: Str.get($r('app.string.main_offline_no_sleep')) });
      return;
    }
    if (!computer.isPaired) {
      ToastQueue.show({ message: Str.get($r('app.string.main_unpaired_no_sleep')) });
      return;
    }
    this.ui.showConfirmDialog({
      title: Str.get($r('app.string.main_sleep_pc')),
      message: Str.get($r('app.string.main_sleep_confirm'), computer.name),
      confirmButton: {
        text: Str.get($r('app.string.main_sleep')),
        onClick: async () => {
          try {
            ToastQueue.show({ message: Str.get($r('app.string.main_sleep_sending')) });
            const context = UI.get().getHostContext() as common.UIAbilityContext;
            const nvHttp = NvHttp.fromComputer(computer, context);
            const success = await nvHttp.pcSleep();
            if (success) {
              ToastQueue.show({ message: Str.get($r('app.string.main_sleep_sent')) });
              computer.state = ComputerState.OFFLINE;
              this.ui.syncViewModel();
            } else {
              ToastQueue.show({ message: Str.get($r('app.string.main_sleep_failed')) });
            }
          } catch (error) {
            ToastQueue.show({ message: Str.get($r('app.string.main_sleep_failed_reason'), (error as Error).message) });
          }
        }
      }
    });
  }

  /** 恢复游戏 */
  async resumeGame(computer: ObservableComputer): Promise<void> {
    // 获取应用列表以获取超级指令（cmdList）
    try {
      const computerInfo = this.computerManager.getComputer(computer.uuid);
      if (computerInfo) {
        const context = UI.get().getHostContext() as common.UIAbilityContext;
        const nvHttp = NvHttp.fromComputer(computerInfo, context);
        const apps = await nvHttp.getAppList();
        const runningApp = apps.find(a => a.id === computer.runningGameId);
        const cmdList = runningApp?.cmdList;
        AppNav.push('StreamPage', {
          computerId: computer.uuid,
          appId: computer.runningGameId,
          appName: runningApp?.name,
          cmdList: serializeCmdList(cmdList),
          resume: true
        } as StreamPageParams);
        return;
      }
    } catch {
      // 获取失败时仍然恢复游戏，只是没有超级指令
    }
    AppNav.push('StreamPage', { computerId: computer.uuid, appId: computer.runningGameId, resume: true } as StreamPageParams);
  }

  /** 取消配对 */
  unpairComputer(computer: ObservableComputer): void {
    this.ui.showConfirmDialog({
      title: Str.get($r('app.string.main_unpair')),
      message: Str.get($r('app.string.main_unpair_confirm'), computer.name),
      confirmButton: {
        text: Str.get($r('app.string.main_ok')),
        color: AppColors.Error,
        onClick: async () => {
          try {
            await EasyTierDirectService.getInstance().disconnect(computer.uuid);
            await EasyTierEnrollmentStore.removeByHost(computer.uuid);
            await this.computerManager.unpairComputer(computer.uuid);
            ToastQueue.show({ message: Str.get($r('app.string.main_unpaired')) });
            this.ui.syncViewModel();
          } catch (_e) {
            ToastQueue.show({ message: Str.get($r('app.string.main_operation_failed')) });
          }
        }
      }
    });
  }

  /** 删除电脑 */
  deleteComputer(computer: ObservableComputer): void {
    this.ui.showConfirmDialog({
      title: Str.get($r('app.string.main_delete_pc')),
      message: Str.get($r('app.string.main_delete_confirm'), computer.name),
      confirmButton: {
        text: Str.get($r('app.string.main_delete')),
        color: AppColors.Error,
        onClick: async () => {
          try {
            await EasyTierDirectService.getInstance().disconnect(computer.uuid);
            await EasyTierEnrollmentStore.removeByHost(computer.uuid);
            await this.computerManager.removeComputer(computer.uuid);
            ToastQueue.show({ message: Str.get($r('app.string.main_deleted')) });
            this.ui.syncViewModel();
          } catch (_e) {
            ToastQueue.show({ message: Str.get($r('app.string.main_delete_failed')) });
          }
        }
      }
    });
  }

  /** 配对成功后尝试开通异地直连；需要主机确认时弹出核对码。 */
  async tryEnrollAfterPairing(computer: ComputerInfo): Promise<void> {
    const context = UI.get().getHostContext() as common.UIAbilityContext;
    const result = await EasyTierEnrollmentService.enrollAfterPairing(computer, context);
    if (result.state === 'approval' && result.approvalCode) {
      this.showEnrollmentApprovalDialog(result.approvalCode, () => {
        this.tryEnrollAfterPairing(computer);
      });
      return;
    }
    if (result.state === 'enrolled') {
      ToastQueue.show({ message: Str.get($r('app.string.main_direct_enrolled')), duration: 2500 });
      return;
    }
    if (result.state === 'failed') {
      ToastQueue.show({
        message: Str.get($r('app.string.main_direct_enroll_failed_reason'), result.message ?? Str.get($r('app.string.main_unknown_error'))),
        duration: 2500
      });
    }
    // unsupported：老版本 Sunshine 不支持，保持普通同网串流，不打扰用户。
  }

  private showEnrollmentApprovalDialog(code: string, retry: () => void): void {
    this.ui.showConfirmDialog({
      title: Str.get($r('app.string.main_direct_approval_title')),
      message: Str.get($r('app.string.main_direct_approval_msg'), code),
      confirmButton: {
        text: Str.get($r('app.string.main_direct_approval_confirm')),
        onClick: retry
      },
      cancelButton: {
        text: Str.get($r('app.string.main_direct_approval_later')),
        onClick: () => {
        }
      }
    });
  }

  /** 测试网络 */
  async testNetwork(computer: ObservableComputer): Promise<void> {
    ToastQueue.show({ message: Str.get($r('app.string.main_net_testing')) });
    const computerInfo = computer.toComputerInfo();
    const context = UI.get().getHostContext() as common.UIAbilityContext;

    // 诊断包含锁定地址，但过滤服务器自报的 127.x 回环地址；
    // USB 链路在线时一并测试主机的 USB 地址（离线时必然不可达，测了只是白等超时）。
    const addresses = collectKnownAddresses(computerInfo, {
      includePreferred: true,
      excludeLoopbackIPv4: true,
      includeUsb: this.computerManager.isUsbLinkOnline()
    });
    const addressSet = new Set<string>(addresses);

    if (addresses.length === 0) {
      this.ui.showInfoDialog({ title: Str.get($r('app.string.main_net_test')), content: Str.get($r('app.string.main_net_no_address')) });
      return;
    }

    // 对每个地址分别测试延迟（3 轮取平均）
    const TEST_ROUNDS = 3;
    const results: AddressTestResult[] = [];

    for (const addr of addresses) {
      const roundLatencies: number[] = [];
      let lastServerInfo: ServerInfo | null = null;
      let lastError = '';

      for (let i = 0; i < TEST_ROUNDS; i++) {
        const startMs = Date.now();
        try {
          // 基础可达性使用 HTTP，避免把证书/HTTPS 故障误判成整个网络不可达。
          // 此处刻意不传 context：不配置客户端证书文件时 getServerInfo() 才走 HTTP。
          const nvHttp = NvHttp.fromAddress(addr, computerInfo);
          const info = await nvHttp.getServerInfo();
          const identity = classifyServerIdentity(computerInfo.uuid, info.uniqueId);
          if (identity === ServerIdentityDisposition.MISSING) {
            throw new Error(Str.get($r('app.string.main_net_no_uuid')));
          }
          if (identity === ServerIdentityDisposition.MISMATCH) {
            throw new Error(Str.get($r('app.string.main_net_identity_mismatch'), info.uniqueId));
          }
          const elapsed = Date.now() - startMs;
          roundLatencies.push(elapsed);
          lastServerInfo = info;
        } catch (err) {
          lastError = (err as Error).message || String(err);
          break; // 失败则不继续后续轮次
        }
      }

      const avgLatency = roundLatencies.length > 0
        ? roundLatencies.reduce((a, b) => a + b, 0) / roundLatencies.length
        : 0;

      results.push({
        address: addr,
        reachable: roundLatencies.length > 0,
        latencyMs: Math.round(avgLatency),
        serverInfo: lastServerInfo,
        error: lastError
      });
    }

    // 汇总结果
    const lines: string[] = [];
    const reachableResults = results.filter(r => r.reachable);
    const unreachableResults = results.filter(r => !r.reachable);

    const currentPreferred = computerInfo.preferredAddress;

    // 基础信息取延迟最低的可达地址；实际认证链路必须遵循用户锁定地址。
    let displayResult: AddressTestResult | undefined;
    for (const result of reachableResults) {
      if (!displayResult || result.latencyMs < displayResult.latencyMs) {
        displayResult = result;
      }
    }
    const connectionAddress = selectBestAddress(computerInfo);
    const connectionAddressTested = !!connectionAddress && addressSet.has(connectionAddress);
    const connectionAddressUntested = !!connectionAddress && !connectionAddressTested;
    const connectionResult = reachableResults.find(result => result.address === connectionAddress);
    const connectionAddressUnavailable = connectionAddressTested && !connectionResult;

    const serverInfo = displayResult?.serverInfo || undefined;
    let appListReachable: boolean | undefined;
    let appListError = '';
    if (computer.isPaired && connectionResult) {
      // serverinfo 可由 HTTP 回退成功，不能据此宣称配对链路完整可用。
      // 只验证真正会被 AppList/串流使用的地址，不用备用地址制造假阳性。
      try {
        const latestComputer = this.computerManager.getComputer(computer.uuid) || computerInfo;
        const nvHttp = NvHttp.fromAddress(connectionResult.address, latestComputer, context);
        await nvHttp.getAppList();
        appListReachable = true;
      } catch (err) {
        appListReachable = false;
        appListError = (err as Error).message || String(err);
      }
    }

    if (reachableResults.length > 0) {
      lines.push(Str.get($r('app.string.main_net_basic_ok')));
      if (computer.isPaired) {
        if (connectionAddressUntested) {
          const addressKind = currentPreferred ? Str.get($r('app.string.main_net_pinned_address')) : Str.get($r('app.string.main_net_current_address'));
          lines.push(Str.get($r('app.string.main_net_loopback'), addressKind));
        } else if (connectionAddressUnavailable) {
          const addressKind = currentPreferred ? Str.get($r('app.string.main_net_pinned_address')) : Str.get($r('app.string.main_net_current_address'));
          lines.push(Str.get($r('app.string.main_net_backup_only'), addressKind));
        } else if (appListReachable) {
          lines.push(Str.get($r('app.string.main_net_apps_ok')));
        } else {
          lines.push(Str.get($r('app.string.main_net_apps_failed')));
          if (appListError) {
            const shortAppError = appListError.length > 80 ? appListError.substring(0, 80) + '…' : appListError;
            lines.push(`    ${shortAppError}`);
          }
        }
      }
      lines.push('');

      // 地址延迟
      for (const r of reachableResults) {
        const label = this.getAddressLabel(r.address, computerInfo);
        const quality = r.latencyMs < 10 ? Str.get($r('app.string.main_net_excellent')) : r.latencyMs < 30 ? Str.get($r('app.string.main_net_good')) : r.latencyMs < 80 ? Str.get($r('app.string.main_net_fair')) : Str.get($r('app.string.main_net_high'));
        const pin = r.address === computerInfo.preferredAddress ? ' 📌' : '';
        lines.push(`${label}: ${r.latencyMs}ms (${quality})${pin}`);
      }

      // 服务器信息
      if (serverInfo) {
        lines.push('');
        lines.push(Str.get($r('app.string.main_net_hostname'), serverInfo.hostname));
        if (serverInfo.gpuType) lines.push(`GPU: ${serverInfo.gpuType}`);
        let pairText = Str.get($r('app.string.main_not_paired'));
        if (computer.isPaired) {
          if (appListReachable) {
            pairText = Str.get($r('app.string.main_net_paired_verified'));
          } else if (connectionAddressUntested) {
            pairText = Str.get($r('app.string.main_net_paired_untested'));
          } else if (connectionAddressUnavailable) {
            pairText = currentPreferred
              ? Str.get($r('app.string.main_net_paired_pinned_down'))
              : Str.get($r('app.string.main_net_paired_current_down'));
          } else {
            pairText = Str.get($r('app.string.main_net_paired_auth_failed'));
          }
        }
        lines.push(Str.get($r('app.string.main_net_pairing'), pairText));
        if (serverInfo.currentGame > 0) lines.push(Str.get($r('app.string.main_net_game_id'), serverInfo.currentGame));
      }
    } else {
      lines.push(Str.get($r('app.string.main_net_all_down')));
    }

    // 不可达地址
    if (unreachableResults.length > 0) {
      lines.push('');
      for (const r of unreachableResults) {
        const label = this.getAddressLabel(r.address, computerInfo);
        const shortErr = r.error.length > 120 ? r.error.substring(0, 120) + '…' : r.error;
        lines.push('[X] ' + label + ': ' + (shortErr || Str.get($r('app.string.main_timeout'))));
      }
    }

    // 当前锁定的地址
    if (currentPreferred) {
      lines.push('');
      lines.push(Str.get($r('app.string.main_net_pinned'), currentPreferred));
    }

    // USB 共享网络链路：在线时说明当前走的是有线网段
    const usbLink = this.computerManager.getUsbTetherMonitor().getLinkState();
    if (usbLink.online) {
      lines.push('');
      lines.push(Str.get($r('app.string.main_net_usb_online'), usbLink.subnet));
    }

    // 显示结果后提供锁定/解锁操作
    if (reachableResults.length > 0) {
      this.ui.showInfoDialog({
        title: Str.get($r('app.string.main_net_test_title'), computer.name),
        content: lines.join('\n'),
        closeButtonText: Str.get($r('app.string.main_close')),
        onClose: () => {
          this.showAddressPinMenu(computer, reachableResults, currentPreferred);
        }
      });
    } else {
      this.ui.showInfoDialog({ title: Str.get($r('app.string.main_net_test_title'), computer.name), content: lines.join('\n') });
    }
  }

  /** 显示地址锁定/解锁菜单 */
  private showAddressPinMenu(
    computer: ObservableComputer,
    reachableResults: AddressTestResult[],
    currentPreferred: string | undefined
  ): void {
    const computerInfo = computer.toComputerInfo();

    // 构建按钮列表（showDialog 最多 3 个按钮，我们用前几个可达地址 + 解锁）
    interface DialogBtn {
      text: string;
      color: string;
    }
    const dialogButtons: DialogBtn[] = [];
    // 记录每个按钮对应的动作
    const actions: string[] = []; // 'unlock' | address string

    // 如果已锁定，提供解锁选项
    if (currentPreferred) {
      dialogButtons.push({ text: Str.get($r('app.string.main_unpin')), color: '#E57373' });
      actions.push('unlock');
    }

    // 提供可达地址（最多填满到 3 个按钮）
    for (const r of reachableResults) {
      if (dialogButtons.length >= 3) break;
      const label = this.getAddressLabel(r.address, computerInfo);
      const pinned = r.address === currentPreferred ? ' ✓' : '';
      dialogButtons.push({ text: `${label}${pinned}`, color: '#4CAF50' });
      actions.push(r.address);
    }

    if (dialogButtons.length === 0) return;

    UI.get().getPromptAction().showDialog({
      title: Str.get($r('app.string.main_pin_address_title')),
      message: currentPreferred ? Str.get($r('app.string.main_pin_address_current'), currentPreferred) : Str.get($r('app.string.main_pin_address_choose')),
      buttons: dialogButtons
    }).then(async (result) => {
      const action = actions[result.index];
      if (!action) return;
      const nextAddress = action === 'unlock' ? '' : action;
      try {
        await this.computerManager.updateComputer(computer.uuid, { preferredAddress: nextAddress });
      } catch (err) {
        const message = (err as Error).message || String(err);
        ToastQueue.show({ message: Str.get($r('app.string.main_pin_address_failed'), message) });
        return;
      }
      computer.preferredAddress = nextAddress;
      this.ui.syncViewModel();
      ToastQueue.show({ message: nextAddress ? Str.get($r('app.string.main_pinned_toast'), nextAddress) : Str.get($r('app.string.main_unpinned_toast')) });
    }).catch(() => {
      // 用户取消
    });
  }

  /** 根据地址匹配返回易读标签 */
  private getAddressLabel(address: string, computerInfo: ComputerInfo): string {
    // 手动添加的 USB 地址同时是 manualAddress，优先按 USB 标注更能说明链路类型。
    // 其余网段内的地址只在链路在线时才算 USB：离线时它只是普通局域网地址（家用 Wi-Fi 可能与默认网段相同）
    const usbTetherMonitor = this.computerManager.getUsbTetherMonitor();
    if (address === computerInfo.usbAddress || usbTetherMonitor.isUsbTransport(address)) {
      return `USB (${address})`;
    }
    if (address === computerInfo.manualAddress) return Str.get($r('app.string.main_addr_manual'), address);
    if (address === computerInfo.localAddress) return Str.get($r('app.string.main_addr_lan'), address);
    if (address === computerInfo.remoteAddress) return Str.get($r('app.string.main_addr_remote'), address);
    if (address === computerInfo.ipv6Address) return `IPv6 (${address})`;
    return address;
  }

  /** 显示电脑详情 */
  showComputerDetails(computer: ObservableComputer): void {
    const stateText = computer.isOnline ? Str.get($r('app.string.main_online')) : Str.get($r('app.string.main_offline'));
    const pairText = computer.isPaired ? Str.get($r('app.string.main_paired')) : Str.get($r('app.string.main_not_paired'));
    const gamingText = computer.isGaming ? Str.get($r('app.string.main_in_game_id'), computer.runningGameId) : Str.get($r('app.string.main_idle'));

    const addressLines: string[] = [];
    const info = computer.toComputerInfo();
    const notLoopback = (a: string | undefined) => a && !isLoopbackIPv4(a);
    if (notLoopback(info.manualAddress)) { addressLines.push(Str.get($r('app.string.main_detail_manual_addr'), info.manualAddress)); }
    if (notLoopback(info.localAddress)) { addressLines.push(Str.get($r('app.string.main_detail_local_addr'), info.localAddress)); }
    if (info.usbAddress) { addressLines.push(Str.get($r('app.string.main_detail_usb_addr'), info.usbAddress)); }
    if (notLoopback(info.remoteAddress)) { addressLines.push(Str.get($r('app.string.main_detail_remote_addr'), info.remoteAddress)); }
    if (notLoopback(info.address) && info.address !== info.localAddress && info.address !== info.remoteAddress && info.address !== info.manualAddress) {
      addressLines.push(Str.get($r('app.string.main_detail_current_addr'), info.address));
    }
    if (addressLines.length === 0) { addressLines.push(Str.get($r('app.string.main_detail_addr_unknown'))); }

    const macText = computer.macAddress || Str.get($r('app.string.main_unknown'));
    const details = [
      Str.get($r('app.string.main_detail_name'), computer.name),
      Str.get($r('app.string.main_detail_state'), stateText),
      Str.get($r('app.string.main_net_pairing'), pairText),
      Str.get($r('app.string.main_detail_game'), gamingText),
      ``,
      `UUID: ${computer.uuid}`,
      ...addressLines,
      Str.get($r('app.string.main_detail_mac'), macText),
      Str.get($r('app.string.main_detail_https_port'), info.httpsPort || NvHttp.DEFAULT_HTTPS_PORT),
      Str.get($r('app.string.main_detail_http_port'), info.httpPort || NvHttp.DEFAULT_HTTP_PORT),
    ].join('\n');

    this.ui.showInfoDialog({ title: computer.name, content: details });
  }
}
