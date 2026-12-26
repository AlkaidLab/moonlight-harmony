/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { AppNav } from '../common/AppNav';
import { AppListPageParams, StreamPageParams } from '../common/PageParams';
import { display } from '@kit.ArkUI';
import { ComputerManager } from '../service/ComputerManager';
import { NvHttp, AppEntry, DisplayInfo } from '../service/streaming/NvHttp';
import { AppCard } from '../components/AppCard';
import { AppListItem } from '../components/AppListItem';
import { AppListViewModel, ObservableApp } from '../viewmodel/AppViewModel';
import { AppColors, AppSizes, AppSpacing, AppAnimation, AppShadows } from '../common/Theme';
import { common } from '@kit.AbilityKit';
import { ComputerInfo, PairState, selectBestAddress } from '../model/ComputerInfo';
import { OptionPickerDialog, OptionPickerDialogConfig, OptionItem } from '../components/dialogs/OptionPickerDialog';
import { ConfirmDialog, ConfirmDialogConfig } from '../components/dialogs/ConfirmDialog';
import { ToastQueue } from '../utils/ToastQueue';
import { UiSettings, SettingsService } from '../service/SettingsService';
import { StreamingSession } from '../service/streaming/StreamingSession';
import { BandwidthProbeService } from '../service/network/BandwidthProbeService';
import { Logger } from '../common/Logger';
import { UI } from '../common/UI';
import { Str } from '../common/Str';
import { EasyTierDirectService } from '../service/easytier/EasyTierDirectService';
import { EasyTierEnrollmentService } from '../service/easytier/EasyTierEnrollmentService';
import { EasyTierEnrollmentStore } from '../service/easytier/EasyTierEnrollmentStore';
import { DirectLease } from '../service/easytier/EasyTierTypes';


/**
 * 应用列表页面 (现代化版本)
 */
// 竖屏时，app数量小于等于此阈值时使用1行
const VERTICAL_SINGLE_ROW_THRESHOLD = 5;
// 默认行数
const DEFAULT_VERTICAL_ROW_COUNT = 2;
const DEFAULT_HORIZONTAL_ROW_COUNT = 1;

@Component
struct AppListPageV2 {
  @StorageProp('topSafeHeight') topSafeHeight: number = 56;  // 动态状态栏安全区高度
  @State viewModel: AppListViewModel = new AppListViewModel();
  @State computerName: string = '';
  @State isLoading: boolean = true;
  @State isRefreshing: boolean = false;
  @State searchText: string = '';
  @State showSearch: boolean = false;
  @State backgroundImageUrl: string = '';
  @State backgroundOpacity: number = 0; // 背景透明度（用于淡入动画）
  @State rowCount: number = DEFAULT_HORIZONTAL_ROW_COUNT;
  @State isLandscape: boolean = true;
  // 显示器选择相关
  @State availableDisplays: DisplayInfo[] = [];
  @State selectedDisplayIndex: number = -1; // -1 表示使用默认显示器
  @State useVirtualDisplay: boolean = false; // 是否使用虚拟显示器
  @State supportsDisplayApi: boolean = false; // 服务器是否支持 displays API
  @StorageProp('bottomSafeHeight') bottomSafeHeight: number = 0; // 底部安全区（导航手势区）
  // 串流屏幕选择：系统半模态面板（HarmonyOS 设计规范），形态跟随设备
  @State showDisplaySheet: boolean = false;
  @StorageLink('smallIconMode') smallIconMode: boolean = false; // UI偏好：小图标/列表模式
  // 加载失败 - 错误态
  @State loadError: string = '';
  @State retryCountdown: number = 0;
  
  private computerId: string = '';
  private computerManager: ComputerManager = ComputerManager.getInstance();
  private nvHttp: NvHttp | null = null;
  private bandwidthProbeTimer: number = -1;
  private preserveBandwidthProbeForLaunch: boolean = false;
  private searchDebounceTimer: number = -1; // 搜索防抖定时器
  private iconPollIntervalId: number = -1; // 图标轮询定时器ID
  private retryTimerId: number = -1; // 自动重试定时器
  private loadAttempt: number = 0; // 当前加载尝试次数
  private runningPollTimerId: number = -1; // 退游戏后运行状态轮询定时器
  private runningPollAttempt: number = 0;
  private refreshInFlight: Promise<void> | null = null; // 进行中的刷新，用于合并重复请求
  private directLease: DirectLease | null = null;
  private directAttempted: boolean = false;
  private loadGeneration: number = 0;
  private pageActive: boolean = true;
  private enrollPrompted: boolean = false;

  // 空列表重试常量（匹配 Android EMPTY_LIST_THRESHOLD）
  private static readonly EMPTY_LIST_THRESHOLD = 3;
  private static readonly EMPTY_LIST_RETRY_DELAY_MS = 2000;
  // 自动重试常量
  private static readonly MAX_AUTO_RETRY = 2;
  private static readonly RETRY_COUNTDOWN_SEC = 3;

  // 退游戏后运行状态收敛轮询：游戏进程优雅退出可能耗时不定（存档/收尾/UE 关闭），
  // 本地渐进轮询直到 currentGame=0 或封顶。不依赖 ComputerManager 轮询（它会更新
  // computer.runningGameId 但不会重新 markRunningApps）。
  // 间隔递增：1s, 2s, 3s, 5s, 5s, ... 封顶 5s；总轮询次数 12 次总时间约 50s。
  private static readonly RUNNING_POLL_MAX_ATTEMPTS = 12;
  private static readonly RUNNING_POLL_INTERVALS_MS: readonly number[] = [1000, 2000, 3000, 5000];

  /**
   * 带重试的应用列表获取（服务端可能因瞬时原因返回空列表）
   */
  private async getAppListWithRetry(label: string): Promise<AppEntry[]> {
    let apps: AppEntry[] = [];
    for (let attempt = 0; attempt < AppListPageV2.EMPTY_LIST_THRESHOLD; attempt++) {
      apps = await this.nvHttp!.getAppList();
      if (apps.length > 0) break;
      Logger.warn('AppListPageV2', `AppListPageV2: ${label}收到空列表 (${attempt + 1}/${AppListPageV2.EMPTY_LIST_THRESHOLD})`);
      if (attempt < AppListPageV2.EMPTY_LIST_THRESHOLD - 1) {
        await new Promise<void>(resolve => setTimeout(resolve, AppListPageV2.EMPTY_LIST_RETRY_DELAY_MS));
      }
    }
    return apps;
  }

  /**
   * 标记正在运行的应用
   */
  private markRunningApps(apps: AppEntry[], runningGameId: number): void {
    for (const app of apps) {
      app.isRunning = runningGameId > 0 && app.id === runningGameId;
    }
  }
  
  // CustomDialogController 配置
  private optionPickerDialogConfig: OptionPickerDialogConfig = {
    title: '',
    options: [],
    onSelect: () => {}
  };
  private confirmDialogConfig: ConfirmDialogConfig = {
    title: '',
    message: '',
    confirmButton: { text: '', onClick: () => {} }
  };
  
  // CustomDialogController 实例
  private optionPickerDialogController: CustomDialogController | null = null;
  private confirmDialogController: CustomDialogController | null = null;

  /**
   * 显示确认弹窗
   */
  private showConfirmDialog(config: ConfirmDialogConfig): void {
    this.confirmDialogConfig = config;
    this.confirmDialogController = new CustomDialogController({
      builder: ConfirmDialog({
        config: this.confirmDialogConfig
      }),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.confirmDialogController.open();
  }

  aboutToAppear(): void {
    this.pageActive = true;
    this.preserveBandwidthProbeForLaunch = false;
    this.directAttempted = false;
    this.enrollPrompted = false;
    this.updateLayoutConfig();
    
    const params = AppNav.topParams<AppListPageParams>();
    if (params?.computerId) {
      this.computerId = params.computerId;
      this.loadApps();
    } else if (this.isLoading) {
      this.isLoading = false;
    }

    // 进入应用列表 = 用户即将开始串流，提前预热"启动链路"上的高开销资源：
    //   1) Native lib (.so) 加载 + NAPI 注册（首次冷启动 100-500ms）
    //   2) 解码器能力查询（StreamingSession 启动时会调用 2 次）
    //   3) 流配置 / 输入设置 / 显示设置（首次读取走 Preferences I/O，后续在内存中）
    // 全部失败兜底：忽略，正常路径在 startStreaming 里会重新触发。
    this.preheatStreamResources();
  }

  /**
   * 预热串流启动链路上的高开销资源（native + 设置）。
   * 不阻塞 UI；任何失败都仅打日志，启动链路会重新走完整路径。
   */
  private preheatStreamResources(): void {
    try {
      const caps = StreamingSession.getDecoderCapabilities();
      Logger.info('AppListPageV2', `AppListPage: native 预热完成, H264=${caps.supportsH264}, HEVC=${caps.supportsHEVC}, AV1=${caps.supportsAV1}`);
    } catch (err) {
      Logger.warn('AppListPageV2', `AppListPage: native 预热失败: ${(err as Error).message}`);
    }
    const settings = SettingsService.getInstance();
    settings.getStreamConfig().catch((err: Error) => {
      Logger.warn('AppListPageV2', `AppListPage: stream 配置预热失败: ${err.message}`);
    });
    settings.getInputSettings().catch((err: Error) => {
      Logger.warn('AppListPageV2', `AppListPage: input 配置预热失败: ${err.message}`);
    });
    settings.getDisplaySettings().catch((err: Error) => {
      Logger.warn('AppListPageV2', `AppListPage: display 配置预热失败: ${err.message}`);
    });
  }

  aboutToDisappear(): void {
    this.pageActive = false;
    this.loadGeneration++;
    this.releaseDirectLease();
    this.viewModel.cancelIconLoading();
    this.clearBandwidthProbeTimer();
    if (!this.preserveBandwidthProbeForLaunch) {
      BandwidthProbeService.getInstance().cancel();
    }
    // 清理图标轮询定时器
    if (this.iconPollIntervalId !== -1) {
      clearInterval(this.iconPollIntervalId);
      this.iconPollIntervalId = -1;
    }
    // 清理搜索防抖定时器
    if (this.searchDebounceTimer !== -1) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = -1;
    }
    // 清理自动重试定时器
    this.cancelRetryTimer();
    // 清理运行状态轮询
    this.cancelRunningStatePolling();
  }

  /**
   * 页面重新显示时刷新应用列表状态
   */
  onPageShow(): void {
    this.updateLayoutConfig();
    
    if (!this.nvHttp && this.computerId) {
      this.loadApps();
      return;
    }
    
    if (this.isLoading && this.nvHttp) {
      this.isLoading = false;
    }
    
    // 页面重新展示时的自动刷新使用静默模式，不弹 toast
    // （退出串流或唤醒主机时 GFE 可能还未就绪，短暂失败是正常的）
    this.refreshApps(true).then(() => {
      // 刷新后仍有在运行的游戏 → 可能是刚 quit 还没收敛，启动进程退出轮询
      if (this.viewModel.hasRunningApp) {
        this.startRunningStatePolling();
      }
    });
  }

  /**
   * 更新布局配置（根据屏幕方向和app数量）
   */
  private updateLayoutConfig(): void {
    try {
      const displayInfo = display.getDefaultDisplaySync();
      this.isLandscape = displayInfo.width > displayInfo.height;
      this.calculateOptimalRowCount();
    } catch (err) {
      this.isLandscape = true;
      this.rowCount = DEFAULT_HORIZONTAL_ROW_COUNT;
    }
  }

  /**
   * 计算最优行数（参考Android项目的逻辑）
   */
  private calculateOptimalRowCount(): void {
    if (this.isLandscape) {
      // 横屏：固定1行
      this.rowCount = DEFAULT_HORIZONTAL_ROW_COUNT;
    } else {
      // 竖屏：根据app数量判断
      const appCount = this.viewModel.filteredApps.length;
      if (appCount === 0) {
        this.rowCount = DEFAULT_VERTICAL_ROW_COUNT;
      } else if (appCount <= VERTICAL_SINGLE_ROW_THRESHOLD) {
        this.rowCount = DEFAULT_HORIZONTAL_ROW_COUNT;
      } else {
        this.rowCount = DEFAULT_VERTICAL_ROW_COUNT;
      }
    }
  }

  private async loadApps(): Promise<void> {
    const generation = ++this.loadGeneration;
    const isCurrent = (): boolean => this.pageActive && generation === this.loadGeneration;
    this.isLoading = true;
    this.loadError = '';
    this.cancelRetryTimer();
    
    try {
      const computer = this.computerManager.getComputer(this.computerId);
      if (!computer) {
        ToastQueue.show({ message: Str.get($r('app.string.main_pc_not_found')) });
        AppNav.pop();
        return;
      }
      
      if (computer.pairState !== PairState.PAIRED) {
        ToastQueue.show({ message: Str.get($r('app.string.main_pair_again')) });
        AppNav.pop();
        return;
      }
      
      this.computerName = computer.name;
      
      // loadApps 会被 aboutToAppear 同步进入，此时组件未挂载，走全局 UI 载体取 context
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      this.releaseDirectLease();
      if (computer.directAddress) {
        this.directLease = EasyTierDirectService.getInstance().retain(computer.uuid);
        if (!this.pageActive && this.directLease) {
          this.directLease.release();
          this.directLease = null;
        }
      }
      this.nvHttp = NvHttp.fromComputer(computer, context);

      let apps: AppEntry[] = [];
      try {
        apps = await this.getAppListWithRetry('加载');
      } catch (lanErr) {
        if (!isCurrent()) { return; }
        // 局域网路径失败且尚未尝试过直连：若主机已开通异地直连，自动切到 P2P。
        if (computer.directAddress || this.directAttempted) {
          throw lanErr instanceof Error ? lanErr : new Error(String(lanErr));
        }
        this.directAttempted = true;
        const enrolled = await EasyTierDirectService.getInstance().hasEnrollment(computer, context);
        if (!isCurrent()) { return; }
        if (!enrolled) {
          throw lanErr instanceof Error ? lanErr : new Error(String(lanErr));
        }
        ToastQueue.show({ message: Str.get($r('app.string.main_direct_lan_fallback')), duration: 1500 });
        await EasyTierDirectService.getInstance().openDirect(computer, context, (message) => {
          ToastQueue.show({ message: message, duration: 1200 });
        }, isCurrent);
        if (!isCurrent()) { return; }
        const latest = this.computerManager.getComputer(this.computerId) ?? computer;
        this.nvHttp = NvHttp.fromComputer(latest, context);
        this.directLease = EasyTierDirectService.getInstance().retain(latest.uuid);
        if (!this.pageActive && this.directLease) {
          this.directLease.release();
          this.directLease = null;
        }
        apps = await this.getAppListWithRetry('加载');
      }

      if (!isCurrent()) { return; }
      // 标记正在运行的应用
      this.markRunningApps(apps, computer.runningGameId);

      this.viewModel.setApps(apps, this.nvHttp);
      // 已配对但未开通异地直连：在局域网内打开应用列表时尝试补开通（不阻塞 UI）。
      if (!computer.directAddress) {
        void this.tryEnrollExistingPairing(computer, context);
      }
      this.calculateOptimalRowCount();
      this.loadDisplays();
      this.waitForFirstAppIcon();
      this.scheduleBandwidthProbe();
      // 成功 → 重置计数
      this.loadAttempt = 0;
    } catch (err) {
      if (!isCurrent()) { return; }
      const errMsg = (err as Error).message || Str.get($r('app.string.main_unknown_error'));
      this.loadError = this.diagnoseError(errMsg);
      this.loadAttempt++;
      // 自动重试（最多 MAX_AUTO_RETRY 次）
      if (this.loadAttempt <= AppListPageV2.MAX_AUTO_RETRY) {
        this.startRetryCountdown();
      }
    } finally {
      if (isCurrent()) { this.isLoading = false; }
    }
  }

  /** 已配对主机在局域网内打开时补开通异地直连。 */
  private async tryEnrollExistingPairing(computer: ComputerInfo,
    context: common.UIAbilityContext): Promise<void> {
    if (this.enrollPrompted) {
      return;
    }
    this.enrollPrompted = true;
    try {
      const clientCert = EasyTierEnrollmentStore.readClientCertPem(context);
      if (await EasyTierEnrollmentStore.hasActiveRecord(computer.uuid, computer.serverCert, clientCert)) {
        return;
      }
      const result = await EasyTierEnrollmentService.enrollPairedHost(computer, context);
      if (result.state === 'enrolled') {
        ToastQueue.show({ message: Str.get($r('app.string.main_direct_enrolled')), duration: 2500 });
      } else if (result.state === 'approval' && result.approvalCode) {
        this.showConfirmDialog({
          title: Str.get($r('app.string.main_direct_approval_title')),
          message: Str.get($r('app.string.main_direct_approval_msg'), result.approvalCode),
          confirmButton: {
            text: Str.get($r('app.string.main_direct_approval_confirm')),
            onClick: () => {
              this.retryEnrollExistingPairing(computer, context);
            }
          },
          cancelButton: {
            text: Str.get($r('app.string.main_direct_approval_later')),
            onClick: () => {
            }
          }
        });
      }
      // unsupported：老版本 Sunshine 不支持，保持普通同网串流，不打扰用户。
    } catch (err) {
      Logger.warn('AppListPageV2', `AppListPageV2: 补开通异地直连失败: ${(err as Error).message}`);
    }
  }

  private async retryEnrollExistingPairing(computer: ComputerInfo,
    context: common.UIAbilityContext): Promise<void> {
    const result = await EasyTierEnrollmentService.enrollPairedHost(computer, context);
    if (result.state === 'enrolled') {
      ToastQueue.show({ message: Str.get($r('app.string.main_direct_enrolled')), duration: 2500 });
      return;
    }
    if (result.state === 'approval' && result.approvalCode) {
      ToastQueue.show({ message: Str.get($r('app.string.main_direct_approval_toast'), result.approvalCode), duration: 3000 });
      return;
    }
    ToastQueue.show({ message: result.message ?? Str.get($r('app.string.main_direct_enroll_failed')), duration: 2500 });
  }

  private releaseDirectLease(): void {
    if (this.directLease) {
      this.directLease.release();
      this.directLease = null;
    }
  }

  /**
   * 诊断错误类型，返回用户友好的描述
   */
  private diagnoseError(errMsg: string): string {
    const lower = errMsg.toLowerCase();
    if (lower.includes('timeout') || lower.includes('timed out')) {
      return Str.get($r('app.string.main_apps_timeout'));
    }
    if (lower.includes('refused') || lower.includes('unreachable')) {
      return Str.get($r('app.string.main_apps_refused'));
    }
    if (lower.includes('401') || lower.includes('not authorized') || lower.includes('certificate')) {
      return Str.get($r('app.string.main_apps_unpaired_back'));
    }
    if (lower.includes('dns') || lower.includes('getaddrinfo')) {
      return Str.get($r('app.string.main_apps_dns'));
    }
    return Str.get($r('app.string.main_load_failed'), errMsg);
  }

  /**
   * 启动自动重试倒计时
   */
  private startRetryCountdown(): void {
    this.retryCountdown = AppListPageV2.RETRY_COUNTDOWN_SEC;
    this.retryTimerId = setInterval(() => {
      this.retryCountdown--;
      if (this.retryCountdown <= 0) {
        this.cancelRetryTimer();
        this.loadApps();
      }
    }, 1000);
  }

  /**
   * 取消自动重试定时器
   */
  private cancelRetryTimer(): void {
    if (this.retryTimerId !== -1) {
      clearInterval(this.retryTimerId);
      this.retryTimerId = -1;
    }
    this.retryCountdown = 0;
  }

  /**
   * 启动「运行中游戏」状态收敛轮询。
   * 触发时机：onPageShow 后发现仍有 hasRunningApp（典型为刚 quitGame 返回）。
   * 行为：按渐进间隔反复 refreshApps(true)，直到 hasRunningApp 变为 false 或达到上限。
   * 之所以不复用 ComputerManager 的 5s 轮询：它只更新 computer.runningGameId，
   * 不会重新调用 markRunningApps，AppCard 上的 isRunning 不会自动同步。
   */
  private startRunningStatePolling(): void {
    this.cancelRunningStatePolling();
    this.runningPollAttempt = 0;
    this.scheduleNextRunningPoll();
  }

  private cancelRunningStatePolling(): void {
    if (this.runningPollTimerId !== -1) {
      clearTimeout(this.runningPollTimerId);
      this.runningPollTimerId = -1;
    }
    this.runningPollAttempt = 0;
  }

  private scheduleNextRunningPoll(): void {
    if (this.runningPollAttempt >= AppListPageV2.RUNNING_POLL_MAX_ATTEMPTS) {
      // 上限到，仍有运行中游戏：可能游戏真的没退出（用户取消了退出 / 进程卡住）
      Logger.info('AppListPageV2', 'AppListPageV2: 运行状态轮询达上限，停止');
      this.cancelRunningStatePolling();
      return;
    }
    const intervals = AppListPageV2.RUNNING_POLL_INTERVALS_MS;
    const delay = intervals[Math.min(this.runningPollAttempt, intervals.length - 1)];
    this.runningPollTimerId = setTimeout(async () => {
      this.runningPollTimerId = -1;
      this.runningPollAttempt++;
      try {
        await this.refreshApps(true);
      } catch (_) {
        // refreshApps 内部已处理；这里仅防止异步抛出
      }
      // refreshApps 后状态可能变化：若已无 running app，停止；否则继续等
      if (!this.viewModel.hasRunningApp) {
        Logger.info('AppListPageV2', `AppListPageV2: 运行状态收敛（第 ${this.runningPollAttempt} 次轮询后）`);
        this.cancelRunningStatePolling();
        return;
      }
      this.scheduleNextRunningPoll();
    }, delay);
  }
  
  /**
   * 等待第一个 app 图标加载完成后设置背景
   */
  private waitForFirstAppIcon(): void {
    // 先清理之前的定时器
    if (this.iconPollIntervalId !== -1) {
      clearInterval(this.iconPollIntervalId);
      this.iconPollIntervalId = -1;
    }
    
    if (this.viewModel.filteredApps.length === 0) return;
    
    const firstApp = this.viewModel.filteredApps[0];
    
    const setBackground = () => {
      if (firstApp.iconLoaded && firstApp.localIconPath) {
        this.backgroundImageUrl = `file://${firstApp.localIconPath}`;
        setTimeout(() => {
          this.getUIContext().animateTo({ duration: 500, curve: Curve.EaseOut }, () => {
            this.backgroundOpacity = 0.7;
          });
        }, 50);
        return true;
      }
      return false;
    };
    
    if (setBackground()) return;
    
    // 轮询等待（最多3秒）
    let attempts = 0;
    this.iconPollIntervalId = setInterval(() => {
      if (setBackground() || ++attempts >= 30) {
        if (this.iconPollIntervalId !== -1) {
          clearInterval(this.iconPollIntervalId);
          this.iconPollIntervalId = -1;
        }
      }
    }, 100);
  }

  /**
   * 更新背景图
   */
  private updateBackgroundForApp(app: ObservableApp): void {
    if (!app.localIconPath || !app.iconLoaded) return;
    
    const newUrl = `file://${app.localIconPath}`;
    if (this.backgroundImageUrl !== newUrl) {
      this.getUIContext().animateTo({ duration: 300, curve: Curve.EaseOut }, () => {
        this.backgroundImageUrl = newUrl;
      });
    }
  }

  /**
   * 刷新应用列表
   *
   * 同一时刻只允许一次实际请求：连点刷新按钮、或后台轮询与手动刷新撞车时，
   * 后来者搭上进行中的那次，而不是并发打多份 getServerInfo / getAppList。
   * 后来者若是手动刷新，仍会显示下拉指示条并等到请求结束。
   */
  private async refreshApps(silent: boolean = false): Promise<void> {
    // 静默刷新不驱动 Refresh 组件：否则后台轮询每一轮都会让下拉指示条
    // 展开又收起，列表被顶下去再弹回来
    if (!silent) {
      this.isRefreshing = true;
    }

    let pending: Promise<void>;
    if (this.refreshInFlight) {
      pending = this.refreshInFlight;
    } else {
      pending = this.doRefreshApps(silent);
      this.refreshInFlight = pending;
    }

    try {
      await pending;
    } finally {
      if (this.refreshInFlight === pending) {
        this.refreshInFlight = null;
      }
      if (!silent) {
        this.isRefreshing = false;
      }
    }
  }

  /** refreshApps 的实际实现，不要直接调用——走 refreshApps 才有防重入 */
  private async doRefreshApps(silent: boolean): Promise<void> {
    try {
      const computer = this.computerManager.getComputer(this.computerId);
      if (computer && computer.pairState !== PairState.PAIRED) {
        ToastQueue.show({ message: Str.get($r('app.string.main_apps_unpaired')) });
        AppNav.pop();
        return;
      }
      
      if (this.nvHttp) {
        // 获取最新的服务器状态
        try {
          const serverInfo = await this.nvHttp.getServerInfo();
          if (computer) {
            computer.runningGameId = serverInfo.currentGame;
          }
          // 写入 ServerInfo 缓存：用户随后点击应用进入串流时可省一次 HTTPS round-trip
          this.computerManager.cacheServerInfo(this.computerId, serverInfo);
        } catch {
          // 忽略服务器状态获取失败
        }
        
        const apps = await this.getAppListWithRetry('刷新');

        // 静默刷新拿到空列表多半是服务端瞬时故障，保留现有列表，
        // 否则后台轮询会把整页闪成"没有可用的应用"。
        // 但运行状态要按刚拿到的 serverInfo 同步——否则退游戏后的收敛轮询
        // 靠 hasRunningApp 判断，会一直等不到收敛。
        if (apps.length === 0 && silent && this.viewModel.appCount > 0) {
          Logger.warn('AppListPageV2', 'AppListPageV2: 静默刷新返回空列表，保留现有数据');
          this.viewModel.syncRunningState(computer?.runningGameId || 0);
          return;
        }

        // 标记正在运行的应用
        this.markRunningApps(apps, computer?.runningGameId || 0);

        this.viewModel.setApps(apps, this.nvHttp);
        this.calculateOptimalRowCount();
      }
    } catch (err) {
      const errMsg = (err as Error).message || '';
      if (errMsg.includes('401') || errMsg.includes('not authorized') || errMsg.includes('Certificate verification')) {
        ToastQueue.show({ message: Str.get($r('app.string.main_apps_unpaired')) });
        AppNav.pop();
        return;
      }
      // 静默刷新（如 onPageShow 自动触发的后台刷新）不弹 toast
      // 已有数据时也不弹——用户仍能看到之前的列表
      if (!silent && this.viewModel.appCount === 0) {
        ToastQueue.show({ message: Str.get($r('app.string.main_refresh_failed')) });
      } else {
        Logger.warn('AppListPageV2', 'AppListPageV2: 刷新失败（静默）:', errMsg);
      }
    }
  }

  build() {
    NavDestination() {
    Stack() {
      // 纯色基础背景
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(AppColors.Background)
      
      // 背景图层（使用 app 封面，带淡入动画）
      if (this.backgroundImageUrl.length > 0) {
        Image(this.backgroundImageUrl)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .opacity(this.backgroundOpacity)
        
        // 渐变叠加层
        Column()
          .width('100%')
          .height('100%')
          .linearGradient({
            angle: 180,
            colors: [
              [AppColors.Background, 0.0],
              ['rgba(0,0,0,0)', 0.4],
              [AppColors.Background, 1.0]
            ]
          })
          .opacity(this.backgroundOpacity > 0 ? 1 : 0)
      }
      
      // 主内容
      Column() {
        // 标题栏
        this.TitleBar()
        
        // 内容区域
        Stack() {
          if (this.isLoading) {
            this.LoadingState()
          } else if (this.loadError.length > 0 && this.viewModel.isEmpty) {
            this.ErrorState()
          } else if (this.viewModel.isEmpty) {
            this.EmptyState()
          } else {
            Column() {
              // 搜索栏 (放在内容区域顶部，紧贴 AppGrid)
              if (this.showSearch) {
                this.SearchBar()
              }
              
              if (this.smallIconMode) {
                this.AppList()
              } else {
                this.AppGrid()
              }
            }
            .width('100%')
            .height('100%')
          }
        }
        .layoutWeight(1)
        
        // 显示器选择栏（底部，服务器支持 displays API 时显示）
        if (this.supportsDisplayApi) {
          this.DisplaySelector()
        }
      }
      .width('100%')
      .height('100%')
      .defaultFocus(true)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Transparent)
    }
    .hideTitleBar(true)
    .onShown(() => this.onPageShow())
  }

  @Builder
  TitleBar() {
    Row() {
      // 返回按钮 - 霓虹风格
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.ic_back'))
          .width(AppSizes.IconMedium)
          .height(AppSizes.IconMedium)
          .fillColor(AppColors.Primary)
      }
      .width(40)
      .height(40)
      .backgroundColor(AppColors.Surface)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)
      .onClick(() => AppNav.pop())

      // 标题
      Column() {
        Text(this.computerName || Str.get($r('app.string.main_apps')))
          .fontSize(AppSizes.FontTitle)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.Primary)

        if (!this.isLoading) {
          Row() {
            Image($r('app.media.ic_game_controller'))
              .width(12)
              .height(12)
              .fillColor(AppColors.TextSecondary)
              .margin({ right: 4 })
            Text(Str.get($r('app.string.main_apps_count'), this.viewModel.filteredCount))
              .fontSize(AppSizes.FontCaption)
              .fontColor(AppColors.TextSecondary)
          }
          .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ left: AppSpacing.Medium })

      Blank()

      // 搜索按钮 - 霓虹风格
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r('sys.symbol.magnifyingglass'))
          .fontSize(20)
          .fontColor([this.showSearch ? AppColors.TextOnPrimary : AppColors.Accent])
      }
      .width(40)
      .height(40)
      .backgroundColor(this.showSearch ? AppColors.Accent : AppColors.Surface)
      .borderWidth(1)
      .borderColor(this.showSearch ? AppColors.Accent : AppColors.CardBorder)
      .onClick(() => {
        this.getUIContext().animateTo({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut }, () => {
          this.showSearch = !this.showSearch;
          if (!this.showSearch) {
            this.searchText = '';
            this.viewModel.setSearchKeyword('');
          }
        });
      })
      
      // 布局切换按钮（网格 / 列表）
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph($r(this.smallIconMode ? 'sys.symbol.list_bullet' : 'sys.symbol.square_grid_2x2'))
          .fontSize(20)
          .fontColor([AppColors.Accent])
      }
      .width(40)
      .height(40)
      .backgroundColor(AppColors.Surface)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)
      .margin({ left: AppSpacing.Small })
      .onClick(() => {
        this.getUIContext().animateTo({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut }, () => {
          UiSettings.toggleSmallIconMode();
        });
      })

      // 刷新按钮 - 霓虹风格
      Button({ type: ButtonType.Circle }) {
        if (this.isRefreshing) {
          LoadingProgress()
            .width(20)
            .height(20)
            .color(AppColors.Primary)
        } else {
          Image($r('app.media.ic_refresh'))
            .width(AppSizes.IconMedium)
            .height(AppSizes.IconMedium)
            .fillColor(AppColors.Primary)
        }
      }
      .width(40)
      .height(40)
      .backgroundColor(AppColors.Surface)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)
      .margin({ left: AppSpacing.Small })
      .onClick(() => this.refreshApps())
    }
    .width('100%')
    .padding({
      left: AppSpacing.Large,
      right: AppSpacing.Large,
      top: this.topSafeHeight,
      bottom: AppSpacing.Medium
    })
  }

  @Builder
  SearchBar() {
    Row() {
      Row() {
        // 搜索图标
        SymbolGlyph($r('sys.symbol.magnifyingglass'))
          .fontSize(16)
          .fontColor([AppColors.TextTertiary])
          .margin({ right: 8 })

        TextInput({ placeholder: Str.get($r('app.string.main_apps_search')), text: this.searchText })
          .layoutWeight(1)
          .height(32)
          .fontSize(14)
          .fontColor(AppColors.TextPrimary)
          .placeholderColor(AppColors.TextTertiary)
          .caretColor(AppColors.Primary)
          .backgroundColor(Color.Transparent)
          .onChange((value: string) => {
            this.searchText = value;
            // 防抖：300ms 内不重复触发搜索
            if (this.searchDebounceTimer !== -1) {
              clearTimeout(this.searchDebounceTimer);
            }
            this.searchDebounceTimer = setTimeout(() => {
              this.viewModel.setSearchKeyword(this.searchText);
              this.searchDebounceTimer = -1;
            }, 300);
          })

        // 清空按钮
        if (this.searchText.length > 0) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph($r('sys.symbol.xmark'))
              .fontSize(10)
              .fontColor([AppColors.TextTertiary])
          }
          .width(24)
          .height(24)
          .backgroundColor(AppColors.Surface)
          .onClick(() => {
            // 清除防抖定时器
            if (this.searchDebounceTimer !== -1) {
              clearTimeout(this.searchDebounceTimer);
              this.searchDebounceTimer = -1;
            }
            this.searchText = '';
            this.viewModel.setSearchKeyword('');
          })
        }
      }
      .height(40)
      .padding({ left: 14, right: 10 })
      .backgroundColor(AppColors.CardBackground)
      .borderRadius(20)
      .borderWidth(1)
      .borderColor(this.searchText.length > 0 ? AppColors.Primary : AppColors.CardBorder)
      .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 24, right: 24, bottom: 8 })
    .justifyContent(FlexAlign.Center)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal }))
  }

  @Builder
  DisplaySelector() {
    Column() {
      Row() {
        SymbolGlyph($r('sys.symbol.display'))
          .fontSize(18)
          .fontColor([AppColors.TextSecondary])

        Text(Str.get($r('app.string.main_stream_display')))
          .fontSize(13)
          .fontColor(AppColors.TextSecondary)
          .margin({ left: 6 })

        // 当前选择直接显示在胶囊上，无需展开即可确认
        Text(this.getSelectedDisplayLabel())
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColors.Primary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .margin({ left: 8 })

        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(14)
          .fontColor([AppColors.TextTertiary])
      }
      .width('100%')
      .height(40)
      .padding({ left: 14, right: 14 })
      .backgroundColor(AppColors.Surface)
      .borderRadius(20)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.showDisplaySheet = true;
      })
      // 平板 / 横屏不要拉成通栏细条
      .constraintSize({ maxWidth: 720 })
      // HarmonyOS 半模态面板：系统提供标题区、关闭按钮、拖拽条与遮罩；
      // 不指定 preferType，由系统按设备选择形态（手机底部 / 平板居中 / PC 跟手）
      .bindSheet($$this.showDisplaySheet, this.DisplaySheetContent(), {
        height: SheetSize.FIT_CONTENT,
        // 沉浸光感：半透明底 + 系统模糊（规范建议带标题栏的半模态使用）
        backgroundColor: AppColors.CardBackground,
        blurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
        title: {
          title: Str.get($r('app.string.main_select_display')),
          subtitle: Str.get($r('app.string.main_foundation_features'))
        }
      })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .padding({
      left: AppSpacing.Large,
      right: AppSpacing.Large,
      top: AppSpacing.Small,
      // 避开底部导航手势热区
      bottom: Math.max(this.bottomSafeHeight, AppSpacing.Medium)
    })
  }

  @Builder
  LoadingState() {
    Column() {
      // 加载动画容器
      Column() {
        LoadingProgress()
          .width(48)
          .height(48)
          .color(AppColors.Primary)
      }
      .width(80)
      .height(80)
      .justifyContent(FlexAlign.Center)
      .borderRadius(40)
      .backgroundColor(AppColors.CardBackground)
      .borderWidth(2)
      .borderColor(AppColors.Primary)
      .shadow({ radius: 20, color: AppColors.GlowGreen, offsetX: 0, offsetY: 0 })

      Text(Str.get($r('app.string.main_apps_loading')))
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.Primary)
        .margin({ top: AppSpacing.Large })

      Text(Str.get($r('app.string.main_please_wait')))
        .fontSize(AppSizes.FontCaption)
        .fontColor(AppColors.TextTertiary)
        .margin({ top: AppSpacing.Small })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  EmptyState() {
    Column() {
      Image(this.viewModel.isSearchEmpty ? $r('app.media.ic_magnifying_glass') : $r('app.media.ic_game_controller'))
        .width(40)
        .height(40)
        .fillColor(AppColors.TextSecondary)
        .margin({ bottom: AppSpacing.Medium })

      Text(this.viewModel.isSearchEmpty ? Str.get($r('app.string.main_apps_no_match')) : Str.get($r('app.string.main_apps_none')))
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextSecondary)

      if (!this.viewModel.isSearchEmpty) {
        Text(Str.get($r('app.string.main_refresh')))
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.Accent)
          .margin({ top: AppSpacing.Medium })
          .onClick(() => this.refreshApps())
      }
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  ErrorState() {
    Column() {
      // 错误图标
      Column() {
        Image($r('app.media.ic_error'))
          .width(36)
          .height(36)
          .fillColor(AppColors.TextSecondary)
      }
      .width(72)
      .height(72)
      .justifyContent(FlexAlign.Center)
      .borderRadius(36)
      .backgroundColor(AppColors.CardBackground)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)

      // 错误描述
      Text(this.loadError)
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextSecondary)
        .textAlign(TextAlign.Center)
        .maxLines(3)
        .margin({ top: AppSpacing.Large })
        .padding({ left: AppSpacing.XLarge, right: AppSpacing.XLarge })

      // 自动重试倒计时
      if (this.retryCountdown > 0) {
        Text(Str.get($r('app.string.main_retry_in'), this.retryCountdown))
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.TextTertiary)
          .margin({ top: AppSpacing.Small })
      }

      // 操作按钮
      Row({ space: AppSpacing.Medium }) {
        Button(Str.get($r('app.string.main_retry')))
          .type(ButtonType.Normal)
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.Primary)
          .backgroundColor(AppColors.Surface)
          .borderWidth(1)
          .borderColor(AppColors.Primary)
          .borderRadius(AppSizes.RadiusSmall)
          .height(36)
          .onClick(() => {
            this.loadAttempt = 0;
            this.directAttempted = false;
            this.loadApps();
          })

        Button(Str.get($r('app.string.main_back')))
          .type(ButtonType.Normal)
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.TextSecondary)
          .backgroundColor(AppColors.Surface)
          .borderWidth(1)
          .borderColor(AppColors.CardBorder)
          .borderRadius(AppSizes.RadiusSmall)
          .height(36)
          .onClick(() => AppNav.pop())
      }
      .margin({ top: AppSpacing.Large })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  AppList() {
    Refresh({ refreshing: $$this.isRefreshing }) {
      List({ space: AppSpacing.Small }) {
        ForEach(this.viewModel.filteredApps, (app: ObservableApp) => {
          ListItem() {
            AppListItem({
              app: app,
              onTap: () => {
                this.updateBackgroundForApp(app);
                this.launchApp(app);
              },
              onLongPress: () => this.openAppMenu(app),
              onPrimaryAction: () => {
                if (app.isRunning) {
                  this.quitApp();
                } else {
                  this.updateBackgroundForApp(app);
                  this.launchApp(app);
                }
              },
              onMoreAction: () => this.openAppMenu(app)
            })
          }
          // key 只用 id：isRunning / iconLoaded 变化由 @ObjectLink 就地更新，
          // 放进 key 会让每次状态变化都销毁重建列表项，表现为刷新时整列跳动
        }, (app: ObservableApp) => `${app.id}`)
      }
      .width('100%')
      .height('100%')
      .padding({
        left: AppSpacing.Large,
        right: AppSpacing.Large,
        top: AppSpacing.Small,
        bottom: AppSpacing.XLarge
      })
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
    }
    .onRefreshing(() => this.refreshApps())
  }

  @Builder
  AppGrid() {
    Refresh({ refreshing: $$this.isRefreshing }) {
      // 横向滚动的布局（参考Android项目的布局方式）
      Scroll() {
        // 使用Column布局，支持多行横向排列
        Column() {
          ForEach(this.generateRows(), (rowApps: ObservableApp[], rowIndex: number) => {
            Row({ space: AppSpacing.Medium }) {
              ForEach(rowApps, (app: ObservableApp) => {
                AppCard({
                  app: app,
                  onTap: () => this.launchApp(app),
                  onLongPress: () => this.openAppMenu(app),
                  onSelect: () => {
                    this.updateBackgroundForApp(app);
                  }
                })
              }, (app: ObservableApp) => `${app.id}`)
            }
            .margin({ bottom: rowIndex < this.rowCount - 1 ? AppSpacing.Medium : 0 })
          }, (rowApps: ObservableApp[], rowIndex: number) => {
            // 行 key 只反映"这一行有哪些应用"，不含 isRunning 等易变状态
            const appIds = rowApps.map(a => a.id).join(',');
            return `row_${rowIndex}_apps_${appIds}`;
          })
        }
        .padding({
          left: AppSpacing.Large,
          right: AppSpacing.Large,
          top: AppSpacing.Small,
          bottom: AppSpacing.XLarge
        })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Start)
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .width('100%')
      .height('100%')
      .align(Alignment.Center)
    }
    .onRefreshing(() => this.refreshApps())
  }

  /**
   * 将应用列表按行分组
   */
  private generateRows(): ObservableApp[][] {
    const apps = this.viewModel.filteredApps;
    const rows: ObservableApp[][] = [];
    
    if (apps.length === 0 || this.rowCount === 0) {
      return rows;
    }
    
    // 计算每行的应用数量
    const appsPerRow = Math.ceil(apps.length / this.rowCount);
    
    // 按行分组
    for (let i = 0; i < this.rowCount; i++) {
      const rowApps: ObservableApp[] = [];
      for (let j = 0; j < appsPerRow; j++) {
        const index = j * this.rowCount + i;
        if (index < apps.length) {
          rowApps.push(apps[index]);
        }
      }
      if (rowApps.length > 0) {
        rows.push(rowApps);
      }
    }
    
    return rows;
  }

  /**
   * 加载可用的显示器列表 (Sunshine 功能)
   */
  private async loadDisplays(): Promise<void> {
    if (!this.nvHttp) return;
    
    try {
      this.availableDisplays = await this.nvHttp.getDisplays();
      this.supportsDisplayApi = true;
    } catch {
      this.availableDisplays = [];
      this.supportsDisplayApi = false;
    }
  }

  /**
   * 当前串流屏幕选择对应的选项值（与 DisplaySheetOption 的 value 对应）
   */
  private getDisplaySelectionValue(): string {
    if (this.useVirtualDisplay) {
      return 'virtual';
    }
    if (this.selectedDisplayIndex >= 0 && this.selectedDisplayIndex < this.availableDisplays.length) {
      return `display_${this.selectedDisplayIndex}`;
    }
    return 'default';
  }

  /**
   * 串流屏幕选择面板内容（系统 bindSheet 的内容区）
   * 行式选项与 OptionPickerDialog 一致：标题 + 副标题，选中项加粗 + ✓ + 通栏色带
   */
  @Builder
  DisplaySheetContent() {
    Column() {
      // 默认：不指定显示器，由服务端决定
      this.DisplaySheetOption(Str.get($r('app.string.main_default')), Str.get($r('app.string.main_display_default_desc')), 'default')
      ForEach(this.availableDisplays, (disp: DisplayInfo, index: number) => {
        this.DisplaySheetOption(disp.name, Str.get($r('app.string.main_display_physical')), `display_${index}`)
      }, (disp: DisplayInfo) => `display_${disp.index}`)
      this.DisplaySheetOption(Str.get($r('app.string.main_virtual_display')), Str.get($r('app.string.main_display_virtual_desc')), 'virtual')
    }
    .width('100%')
    .padding({ top: AppSpacing.XSmall, bottom: AppSpacing.Medium })
  }

  @Builder
  DisplaySheetOption(label: string, subtitle: string, value: string) {
    Row() {
      Column() {
        Text(label)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextPrimary)
          .fontWeight(this.getDisplaySelectionValue() === value ? FontWeight.Bold : FontWeight.Normal)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(subtitle)
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.TextSecondary)
          .margin({ top: 2 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.getDisplaySelectionValue() === value) {
        Image($r('sys.media.ohos_ic_public_ok'))
          .width(24)
          .height(24)
          .fillColor(AppColors.Primary)
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    // 与系统标题区的 16vp 页边距对齐
    .padding({ left: AppSpacing.Large, right: AppSpacing.Large, top: 10, bottom: 10 })
    .backgroundColor(this.getDisplaySelectionValue() === value ? AppColors.Surface : Color.Transparent)
    .onClick(() => {
      this.selectDisplayOption(value);
      this.showDisplaySheet = false;
    })
  }

  private selectDisplayOption(value: string): void {
    if (value === 'virtual') {
      this.useVirtualDisplay = true;
      this.selectedDisplayIndex = -1;
      return;
    }
    this.useVirtualDisplay = false;
    this.selectedDisplayIndex = value.startsWith('display_') ? Number(value.substring('display_'.length)) : -1;
  }

  /**
   * 底部胶囊上显示的当前串流屏幕名称
   */
  private getSelectedDisplayLabel(): string {
    if (this.useVirtualDisplay) {
      return Str.get($r('app.string.main_virtual_display'));
    }
    if (this.selectedDisplayIndex >= 0 && this.selectedDisplayIndex < this.availableDisplays.length) {
      return this.availableDisplays[this.selectedDisplayIndex].name;
    }
    return Str.get($r('app.string.main_default'));
  }

  /**
   * 获取当前选择的显示器 GUID
   */
  private getSelectedDisplayGuid(): string {
    if (this.useVirtualDisplay) {
      return ''; // 虚拟显示器不需要 GUID
    }
    if (this.selectedDisplayIndex >= 0 && this.selectedDisplayIndex < this.availableDisplays.length) {
      const display = this.availableDisplays[this.selectedDisplayIndex];
      return display.guid || display.name;
    }
    return ''; // 使用默认显示器
  }

  private async launchApp(app: ObservableApp): Promise<void> {
    // 如果有正在运行的应用
    if (this.viewModel.hasRunningApp && this.viewModel.runningApp?.id !== app.id) {
      this.showConfirmDialog({
        title: Str.get($r('app.string.main_confirm')),
        message: Str.get($r('app.string.main_quit_and_start_msg'), this.viewModel.runningApp?.name, app.name),
        confirmButton: {
          text: Str.get($r('app.string.main_continue')),
          onClick: () => {
            this.doLaunchApp(app);
          }
        }
      });
    } else {
      this.doLaunchApp(app);
    }
  }

  private doLaunchApp(app: ObservableApp): void {
    this.preserveBandwidthProbeForLaunch = true;
    const displayGuid = this.getSelectedDisplayGuid();
    // 把当前 app 的本地海报路径传给 StreamPage，作为 ConnectingOverlay 的背景，
    // 让等待 launchApp / 首帧的几秒钟不再是纯黑屏。
    const posterPath = (app.localIconPath && app.iconLoaded) ? app.localIconPath : '';
    AppNav.push('StreamPage', {
      computerId: this.computerId,
      appId: app.id,
      appName: app.name,
      cmdList: app.cmdList.length > 0 ? JSON.stringify(app.cmdList) : undefined,
      resume: app.isRunning,
      displayGuid: displayGuid,
      useVdd: this.useVirtualDisplay,
      posterPath: posterPath
    } as StreamPageParams);
  }

  private scheduleBandwidthProbe(): void {
    if (this.bandwidthProbeTimer !== -1) {
      clearTimeout(this.bandwidthProbeTimer);
    }
    this.bandwidthProbeTimer = setTimeout(() => {
      this.bandwidthProbeTimer = -1;
      const computer = this.computerManager.getComputer(this.computerId);
      const nvHttp = this.nvHttp;
      if (!computer || !nvHttp) {
        return;
      }
      const endpoint = selectBestAddress(computer);
      if (!endpoint) {
        return;
      }
      BandwidthProbeService.getInstance().preheat(this.computerId, endpoint, nvHttp).catch((err: Error) => {
        Logger.info('AppListPageV2', 'AppListPage: 带宽预探测已跳过: ' + err.message);
      });
    }, 300);
  }

  private cancelBandwidthProbe(): void {
    this.clearBandwidthProbeTimer();
    BandwidthProbeService.getInstance().cancel();
  }

  private clearBandwidthProbeTimer(): void {
    if (this.bandwidthProbeTimer !== -1) {
      clearTimeout(this.bandwidthProbeTimer);
      this.bandwidthProbeTimer = -1;
    }
  }

  private openAppMenu(app: ObservableApp): void {
    // 长按时更新背景图
    this.updateBackgroundForApp(app);
    
    const options: OptionItem[] = [];
    const actionMap = new Map<string, () => void>();
    let actionIndex = 0;
    
    const hasOtherRunningApp = this.viewModel.hasRunningApp && this.viewModel.runningApp?.id !== app.id;
    
    if (app.isRunning) {
      // 当前应用正在运行
      const resumeKey = `action_${actionIndex++}`;
      actionMap.set(resumeKey, () => this.doLaunchApp(app));
      options.push({
        title: Str.get($r('app.string.main_resume')),
        subtitle: Str.get($r('app.string.main_resume_desc')),
        value: resumeKey
      });
      
      const quitKey = `action_${actionIndex++}`;
      actionMap.set(quitKey, () => this.quitApp());
      options.push({
        title: Str.get($r('app.string.main_quit')),
        subtitle: Str.get($r('app.string.main_quit_desc')),
        value: quitKey
      });
    } else if (hasOtherRunningApp) {
      // 其他应用正在运行，显示"退出并启动"选项
      const quitAndStartKey = `action_${actionIndex++}`;
      actionMap.set(quitAndStartKey, () => this.quitAndStartApp(app));
      options.push({
        title: Str.get($r('app.string.main_quit_and_start')),
        subtitle: Str.get($r('app.string.main_quit_and_start_desc'), this.viewModel.runningApp?.name),
        value: quitAndStartKey
      });
    } else {
      // 没有应用在运行
      const launchKey = `action_${actionIndex++}`;
      actionMap.set(launchKey, () => this.launchApp(app));
      options.push({
        title: Str.get($r('app.string.main_start')),
        subtitle: Str.get($r('app.string.main_start_desc')),
        value: launchKey
      });
    }
    
    // 查看详情
    const detailsKey = `action_${actionIndex++}`;
    actionMap.set(detailsKey, () => this.showAppDetails(app));
    options.push({
      title: Str.get($r('app.string.main_details')),
      subtitle: Str.get($r('app.string.main_details_app_desc')),
      value: detailsKey
    });

    // 状态副标题
    let subtitle = '';
    if (app.isRunning) {
      subtitle = Str.get($r('app.string.main_running_now'));
    } else if (app.isHdrSupported) {
      subtitle = Str.get($r('app.string.main_hdr_supported'));
    }

    this.optionPickerDialogConfig = {
      title: app.name,
      subtitle: subtitle,
      options: options,
      selectedValue: '',
      onSelect: (option: OptionItem) => {
        const action = actionMap.get(option.value as string);
        if (action) {
          action();
        }
      }
    };
    
    // 创建并打开弹窗
    this.optionPickerDialogController = new CustomDialogController({
      builder: OptionPickerDialog({
        config: this.optionPickerDialogConfig
      }),
      alignment: DialogAlignment.Bottom,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.optionPickerDialogController.open();
  }

  /**
   * 退出当前应用并启动新应用
   */
  private async quitAndStartApp(app: ObservableApp): Promise<void> {
    if (!this.nvHttp) return;
    
    try {
      if (await this.nvHttp.quitApp()) {
        ToastQueue.show({ message: Str.get($r('app.string.main_starting_new_app')) });
        setTimeout(() => this.doLaunchApp(app), 500);
      } else {
        ToastQueue.show({ message: Str.get($r('app.string.main_quit_failed')) });
      }
    } catch {
      ToastQueue.show({ message: Str.get($r('app.string.main_quit_failed')) });
    }
  }

  /**
   * 显示应用详情
   */
  private showAppDetails(app: ObservableApp): void {
    const hdrText = app.isHdrSupported ? Str.get($r('app.string.main_yes')) : Str.get($r('app.string.main_no'));
    const stateText = app.isRunning ? Str.get($r('app.string.main_running_badge')) : Str.get($r('app.string.main_not_running'));
    const lines: string[] = [
      Str.get($r('app.string.main_app_name'), app.name),
      Str.get($r('app.string.main_app_id'), app.id),
      Str.get($r('app.string.main_app_hdr'), hdrText),
      Str.get($r('app.string.main_app_state'), stateText)
    ];
    
    // 如果有超级指令，显示在详情中
    if (app.cmdList && app.cmdList.length > 0) {
      lines.push('');
      lines.push(Str.get($r('app.string.main_server_commands')));
      for (const cmd of app.cmdList) {
        lines.push(`  • ${cmd.name} (${cmd.id})`);
      }
    }
    
    const details = lines.join('\n');
    
    this.confirmDialogConfig = {
      title: Str.get($r('app.string.main_app_details')),
      message: details,
      confirmButton: {
        text: Str.get($r('app.string.main_ok')),
        onClick: () => {}
      }
    };
    
    this.confirmDialogController = new CustomDialogController({
      builder: ConfirmDialog({
        config: this.confirmDialogConfig
      }),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.confirmDialogController.open();
  }

  private async quitApp(): Promise<void> {
    if (!this.nvHttp) return;
    
    try {
      if (await this.nvHttp.quitApp()) {
        ToastQueue.show({ message: Str.get($r('app.string.main_app_quit')) });
        await this.refreshApps();
      } else {
        ToastQueue.show({ message: Str.get($r('app.string.main_quit_failed')) });
      }
    } catch {
      ToastQueue.show({ message: Str.get($r('app.string.main_quit_failed')) });
    }
  }
}


@Builder
export function AppListPageV2Builder() {
  AppListPageV2()
}