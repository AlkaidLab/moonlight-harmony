/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { PcDirectPreflight } from '../viewmodel/PcDirectPreflight';
import { deviceInfo } from '@kit.BasicServicesKit';
import { AppState, AppStateService } from '../service/AppStateService';
import { AppNav } from '../common/AppNav';
import { INVITE_PREFIX, RemoteInviteInbox } from '../common/RemoteInviteInbox';
import { RemoteInviteService, RemoteInvite } from '../service/easytier/RemoteInviteService';
import { EasyTierEnrollmentStore } from '../service/easytier/EasyTierEnrollmentStore';
import { EasyTierDirectService } from '../service/easytier/EasyTierDirectService';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';
import { AppListPageParams, HostWebUiPageParams } from '../common/PageParams';
import { ComputerInfo } from '../model/ComputerInfo';
import { ComputerManager, UsbDiscoveryResult } from '../service/ComputerManager';
import { ComputerCard } from '../components/ComputerCard';
import { ComputerListViewModel, ObservableComputer, ComputerDataSource } from '../viewmodel/ComputerViewModel';
import { AppColors, AppSizes, AppSpacing } from '../common/Theme';
import { common } from '@kit.AbilityKit';
import { display, promptAction } from '@kit.ArkUI';
import { BackgroundImageUtil, BackgroundImageType } from '../utils/BackgroundImageUtil';
import { BackgroundImage } from '../components/BackgroundImage';
import { sensor } from '@kit.SensorServiceKit';
import { OptionPickerDialog, OptionPickerDialogConfig, OptionItem } from '../components/dialogs/OptionPickerDialog';
import { ConfirmDialog, ConfirmDialogConfig, InfoDialog, InfoDialogConfig } from '../components/dialogs/ConfirmDialog';
import { BusinessError } from '@kit.BasicServicesKit';
import { ComputerMenuHelper, ComputerMenuCallbacks } from '../viewmodel/ComputerMenuHelper';
import { PcListActions, PcListUICallbacks } from '../viewmodel/PcListActions';
import { QrShareService } from '../service/network/QrShareService';
import { CustomKeyStore } from '../service/customkey/CustomKeyStore';
import { PcListTitleBar, TitleBarConfig } from '../components/PcListTitleBar';
import { PinDialogView, AboutDialogView } from '../components/dialogs/PcListDialogs';
import { SettingsBackupService } from '../service/SettingsBackupService';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { ToastQueue } from '../utils/ToastQueue';
import { Logger } from '../common/Logger';
import { UI } from '../common/UI';

/**
 * 电脑列表页面 (现代化版本)
 *
 * 功能:
 * - 显示已添加的电脑列表
 * - 支持下拉刷新
 * - 支持 mDNS 自动发现
 * - 支持 WOL 唤醒
 * - 支持配对/取消配对
 */
@Component
struct PcListPageV2 {
  @StorageProp('remoteInviteRevision') @Watch('receiveInvite') inviteRevision: number = 0;
  @State inviteMessage: string = '';
  @State inviteCode: string = '';
  @State inviteRunning: boolean = false;
  private inviteAnswer: ((accepted: boolean) => void) | null = null;
  private inviteTimer: number = -1;
  private invite: RemoteInvite | null = null;
  private restoreCheckPending: boolean = false;
  private restoreCheckInFlight: boolean = false;
  @State viewModel: ComputerListViewModel = new ComputerListViewModel();
  @State isRefreshing: boolean = false;
  @State isScanning: boolean = false;
  @State isInitializing: boolean = true;
  @State showPinDialog: boolean = false;
  @State currentPin: string = '';
  @State pairingComputerName: string = '';
  @State backgroundImageUrl: string = '';
  @State screenWidth: number = 0;       // 屏幕宽度
  @State canScanQrCode: boolean = true; // 当前设备是否支持系统扫码

  // LazyForEach 数据源
  private computerDataSource: ComputerDataSource = new ComputerDataSource();

  private computerManager: ComputerManager = ComputerManager.getInstance();
  private backgroundUtil: BackgroundImageUtil = BackgroundImageUtil.getInstance();
  private backgroundLoadGeneration: number = 0;
  private backgroundPageVisible: boolean = true;
  private preflight: PcDirectPreflight = new PcDirectPreflight();
  private preloadTimer: number = -1;
  private settingsRequested: boolean = false;
  private appsRequested: boolean = false;
  private appStateChanged = (state: AppState): void => {
    if (state === AppState.BACKGROUND) {
      this.cancelPreload();
      this.preflight.stop(this.viewModel.computers);
    } else if (this.backgroundPageVisible) {
      this.syncViewModelFromManager();
    }
  };
  private deferredPageRefreshTimer: number = -1;
  private disclaimerDialogShowing: boolean = false;
  private displayChangeListener = (displayId: number): void => {
    if (this.backgroundPageVisible) this.reloadBackgroundImage();
  };
  private actions: PcListActions | null = null;

  // 摇一摇相关
  private lastShakeTime: number = 0;
  private shakeThreshold: number = 15; // 加速度阈值
  private shakeCooldown: number = 2000; // 2秒冷却时间

  // CustomDialogController 配置
  private optionPickerDialogConfig: OptionPickerDialogConfig = {
    title: '',
    options: [],
    onSelect: () => {}
  };
  private infoDialogConfig: InfoDialogConfig = {
    title: '',
    content: ''
  };

  // CustomDialogController 实例
  private menuGeneration: number = 0;
  private optionPickerDialogController: CustomDialogController | null = null;
  private confirmDialogController: CustomDialogController | null = null;
  private inviteDialogController: CustomDialogController | null = null;
  private infoDialogController: CustomDialogController | null = null;
  private aboutDialogController: CustomDialogController | null = null;

  /**
   * 显示确认弹窗
   */
  private showConfirmDialog(config: ConfirmDialogConfig, onCancel?: () => void): void {
    // ArkUI 从组件字段赋值生成 setController，不能在工厂方法中直接返回构造表达式。
    this.confirmDialogController = new CustomDialogController({
      builder: ConfirmDialog({
        config: config
      }),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent,
      // 系统返回与遮罩点击分开处理。只有明确指定的操作才映射到返回键。
      cancel: () => { onCancel?.(); },
      autoCancel: false
    });
    this.confirmDialogController.open();
  }

  /**
   * 显示信息弹窗
   */
  private showInfoDialog(config: InfoDialogConfig): void {
    this.infoDialogConfig = config;
    this.infoDialogController = new CustomDialogController({
      builder: InfoDialog({
        config: this.infoDialogConfig
      }),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.infoDialogController.open();
  }

  /**
   * 显示关于弹窗
   */
  private showAboutDialog(): void {
    this.aboutDialogController = new CustomDialogController({
      builder: AboutDialogView(),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.aboutDialogController.open();
  }

  aboutToAppear(): void {
    AppStateService.getInstance().addListener(this.appStateChanged);
    this.backgroundPageVisible = true;
    // 先设置 context 以便后续使用本地缓存（aboutToAppear 期间组件未挂载，走全局 UI 载体取 context）
    const context = UI.get().getHostContext() as common.UIAbilityContext;
    this.backgroundUtil.setContext(context);
    try {
      display.on('change', this.displayChangeListener);
    } catch (e) {
      Logger.warn('PcListPageV2', '屏幕方向监听不可用', e);
    }
    this.canScanQrCode = QrShareService.isScanQrCodeSupported();

    // 初始化业务逻辑处理类
    this.actions = new PcListActions({
      showConfirmDialog: (config: ConfirmDialogConfig) => this.showConfirmDialog(config, config.cancelButton?.onClick),
      showInfoDialog: (config: InfoDialogConfig) => this.showInfoDialog(config),
      syncViewModel: () => { this.syncViewModelFromManager(); },
      showPinDialog: (pin: string, computerName: string) => {
        this.currentPin = pin;
        this.pairingComputerName = computerName;
        this.showPinDialog = true;
      },
      hidePinDialog: () => { this.showPinDialog = false; }
    } as PcListUICallbacks);

    this.initializeAsync();
    this.loadBackgroundImage();
    this.startShakeDetection();
  }

  private setBackgroundImage(value: string): void {
    this.backgroundImageUrl = value;
    AppStorage.setOrCreate<string>('globalBackgroundImageUrl', value);
  }

  private async loadBackgroundImage(forceRefresh: boolean = false): Promise<void> {
    const generation = ++this.backgroundLoadGeneration;
    try {
      // 先检查背景图类型，如果是 NONE 则不加载
      const bgType = await this.backgroundUtil.getBackgroundImageType();
      if (generation !== this.backgroundLoadGeneration) return;
      if (bgType === BackgroundImageType.NONE) {
        this.setBackgroundImage('');
        return;
      }

      // 首次使用检查免责声明
      const disclaimerAccepted = await this.backgroundUtil.isDisclaimerAccepted();
      if (generation !== this.backgroundLoadGeneration) return;
      if (!disclaimerAccepted) {
        // 显示免责声明弹窗
        this.showBackgroundDisclaimerDialog();
        return;
      }

      const value = await this.backgroundUtil.loadBackgroundImageUrl(forceRefresh);
      // Keep the current background until a verified replacement is ready;
      // a failed refresh must not blank the screen or the stream mask.
      if (generation === this.backgroundLoadGeneration && value) this.setBackgroundImage(value);
    } catch (err) {
      // 忽略错误
    }
  }

  /**
   * 页面返回时重新加载背景图设置
   * 用户可能在设置页面更改了背景图类型
   */
  private async reloadBackgroundImage(): Promise<void> {
    const generation = this.backgroundLoadGeneration;
    try {
      // 检查类型是否发生变化
      const typeChanged = await this.backgroundUtil.reload();
      if (!this.backgroundPageVisible || generation !== this.backgroundLoadGeneration) return;
      const currentType = await this.backgroundUtil.getBackgroundImageType();
      if (!this.backgroundPageVisible || generation !== this.backgroundLoadGeneration) return;
      if (currentType === BackgroundImageType.NONE) {
        this.backgroundLoadGeneration++;
        this.setBackgroundImage('');
      } else if (typeChanged) {
        await this.loadBackgroundImage();
      }
    } catch (err) {
      // 忽略错误
    }
  }

  /**
   * 显示背景图免责声明弹窗
   */
  private showBackgroundDisclaimerDialog(): void {
    if (this.disclaimerDialogShowing) return;
    this.disclaimerDialogShowing = true;
    const config: ConfirmDialogConfig = {
      title: '背景壁纸功能说明',
      message: this.backgroundUtil.getDisclaimerText(),
      cancelButton: {
        text: '关闭壁纸',
        onClick: async () => {
          this.disclaimerDialogShowing = false;
          // 用户选择关闭壁纸，设置为 NONE
          await this.backgroundUtil.setDisclaimerAccepted();
          await this.backgroundUtil.disableBackgroundImage();
          this.backgroundLoadGeneration++;
          this.setBackgroundImage('');
        }
      },
      confirmButton: {
        text: '知悉并继续',
        onClick: async () => {
          this.disclaimerDialogShowing = false;
          // 用户同意，保存状态并加载壁纸
          await this.backgroundUtil.setDisclaimerAccepted();
          this.loadBackgroundImageAfterDisclaimer();
        }
      }
    };
    this.showConfirmDialog(config);
  }

  /**
   * 免责声明确认后加载背景图
   */
  private async loadBackgroundImageAfterDisclaimer(): Promise<void> {
    await this.loadBackgroundImage();
  }

  private async initializeAsync(): Promise<void> {
    try {
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      await this.computerManager.init(context);

      this.computerManager.setOnComputerListChangedListener(() => {
        this.syncViewModelFromManager();
      });

      this.syncViewModelFromManager();
      this.computerManager.startBackgroundScan();

      this.isInitializing = false;

      // 首次安装检测：提示从备份恢复
      this.restoreCheckPending = true;
      this.receiveInvite();
      this.checkFirstLaunchRestore();

      // 异步刷新状态
      this.computerManager.refreshAllComputers().then(() => {
        this.syncViewModelFromManager();
        // 启动轮询
        this.computerManager.startPolling();
      }).catch((err: Error) => {
        Logger.error('PcListPageV2', '[MOONLIGHT] PcListPage: 刷新失败', err);
        // 启动轮询
        this.computerManager.startPolling();
      });
    } catch (err) {
      Logger.error('PcListPageV2', 'PcListPage: 初始化失败', err);
      this.isInitializing = false;
    }
  }

  /**
   * 首次安装检测：如果电脑列表为空且未提示过，弹窗询问是否从备份恢复
   */
  private async checkFirstLaunchRestore(): Promise<void> {
    if (!this.restoreCheckPending || !this.backgroundPageVisible || this.invite || this.restoreCheckInFlight) return;
    this.restoreCheckPending = false;
    this.restoreCheckInFlight = true;
    try {
      const prompted = await PreferencesUtil.get<boolean>('backup_restore_prompted', false);
      if (prompted) return;

      // 邀请可能刚保存主机，列表视图尚未同步。
      const computers = await this.computerManager.getComputers();
      if (computers.length > 0) {
        try {
          await PreferencesUtil.put('backup_restore_prompted', true);
        } catch (e) {
          Logger.warn('PcListPageV2', '记录恢复提示状态失败');
        }
        return;
      }

      // getComputers 之后可能收到邀请或切到后台，状态检查必须紧邻弹窗调用。
      if (!this.backgroundPageVisible || this.invite) {
        this.restoreCheckPending = true;
        return;
      }
      let result: promptAction.ShowDialogSuccessResponse | undefined;
      try {
        result = await this.getUIContext().getPromptAction().showDialog({
          title: '恢复设置',
          message: '检测到首次使用，是否从备份文件恢复设置？',
          buttons: [
            { text: '选择备份文件', color: AppColors.Primary },
            { text: '跳过', color: AppColors.TextSecondary }
          ]
        });
      } catch (e) {
        // 系统弹窗被遮罩取消时可能 reject。它仍然算作已提示，避免下次启动重复弹出。
        Logger.info('PcListPageV2', '恢复提示已取消');
      }
      // 弹窗展示或被取消后都记录状态，写入失败不能阻止后续流程。
      try {
        await PreferencesUtil.put('backup_restore_prompted', true);
      } catch (e) {
        Logger.warn('PcListPageV2', '记录恢复提示状态失败');
      }
      if (result?.index === 0 && this.backgroundPageVisible) {
        await SettingsBackupService.importFromFile();
      }
    } catch (e) {
      // 静默忽略
    } finally {
      this.restoreCheckInFlight = false;
    }
  }

  private async syncViewModelFromManager(): Promise<void> {
    const computers = await this.computerManager.getComputers();

    // 创建 UUID 到电脑信息的映射
    const computerMap = new Map<string, ComputerInfo>();
    for (const c of computers) {
      computerMap.set(c.uuid, c);
    }

    // 获取现有的 ObservableComputer 列表
    const existingMap = new Map<string, ObservableComputer>();
    for (const oc of this.viewModel.computers) {
      existingMap.set(oc.uuid, oc);
    }

    // 构建新的列表，复用现有对象以避免重新渲染
    const newList: ObservableComputer[] = [];
    let hasChanges = false;
    let shouldRefreshComputerList = false;

    for (const c of computers) {
      const existing = existingMap.get(c.uuid);
      if (existing) {
        const previousOnlineTransitionVersion = existing.onlineTransitionVersion;
        // 更新现有对象的属性（@Observed 会处理响应式更新）
        existing.updateFrom(c);
        if (existing.onlineTransitionVersion !== previousOnlineTransitionVersion) {
          shouldRefreshComputerList = true;
        }
        newList.push(existing);
        existingMap.delete(c.uuid);
      } else {
        // 新电脑，创建新对象
        newList.push(new ObservableComputer(c));
        hasChanges = true;
      }
    }

    // 如果有电脑被删除
    if (existingMap.size > 0) {
      hasChanges = true;
    }

    // 电脑数量、排序或上线动效事件变化时才替换数组
    if (hasChanges || this.viewModel.computers.length !== newList.length || shouldRefreshComputerList) {
      // 排序：在线已配对 > 在线未配对 > 离线，同优先级按名称排序
      newList.sort((a, b) => {
        const getPriority = (c: ObservableComputer): number => {
          if (c.isOnline && c.isPaired) return 0;  // 在线已配对
          if (c.isOnline) return 1;                  // 在线未配对
          return 2;                                   // 离线
        };
        const pa = getPriority(a);
        const pb = getPriority(b);
        if (pa !== pb) {
          return pa - pb;
        }
        return a.name.localeCompare(b.name);
      });
      this.viewModel.computers = newList;
      // 同步更新 LazyForEach 数据源
      this.computerDataSource.reloadData(newList);
    }

    // 更新缓存的统计值，确保 UI 显示正确
    this.viewModel.computerCount = newList.length;
    this.viewModel.onlineCount = newList.filter(c => c.isOnline).length;
    if (this.backgroundPageVisible && AppStateService.getInstance().getCurrentState() === AppState.FOREGROUND) {
      this.schedulePreload();
      const epoch = this.computerManager.getProbeNetworkEpoch();
      const context = UI.get().getHostContext();
      if (epoch < 0) {
        this.preflight.stop(this.viewModel.computers);
      } else if (context && this.deferredPageRefreshTimer === -1) {
        this.preflight.update(this.viewModel.computers, context, epoch);
      }
    }
  }

  private cancelPreload(): void {
    if (this.preloadTimer !== -1) clearTimeout(this.preloadTimer);
    this.preloadTimer = -1;
  }

  private schedulePreload(): void {
    if (this.preloadTimer !== -1 || this.isInitializing || !this.backgroundPageVisible ||
      (this.settingsRequested && this.appsRequested)) return;
    if (this.settingsRequested && !this.viewModel.computers.some(c => c.isOnline && c.isPaired)) return;
    this.preloadTimer = setTimeout(() => {
      this.preloadTimer = -1;
      if (!this.backgroundPageVisible || AppStateService.getInstance().getCurrentState() !== AppState.FOREGROUND ||
        AppNav.stack.getAllPathName().pop() !== 'PcListPageV2') return;
      const host = this.viewModel.computers.find(c => c.isOnline && c.isPaired);
      if (host && !this.appsRequested) {
        this.appsRequested = true;
        AppNav.preload('AppListPageV2', host.uuid);
        this.schedulePreload();
      } else if (!this.settingsRequested) {
        this.settingsRequested = true;
        AppNav.preload('SettingsPageV2');
      }
    }, 1000);
  }

  private cancelDeferredRefresh(): void {
    if (this.deferredPageRefreshTimer !== -1) {
      clearTimeout(this.deferredPageRefreshTimer);
      this.deferredPageRefreshTimer = -1;
    }
  }

  aboutToDisappear(): void {
    this.leaveConnectionPage();
    AppStateService.getInstance().removeListener(this.appStateChanged);
    this.cancelPreload();
    this.preflight.stop(this.viewModel.computers);
    this.cancelDeferredRefresh();
    try { display.off('change', this.displayChangeListener); } catch (e) {}
    this.backgroundLoadGeneration++;
    this.backgroundUtil.cancelPendingLoad();
    this.computerManager.stopBackgroundScan();
    this.computerManager.stopPolling();
    this.stopShakeDetection();
  }

  onPageShow(): void {
    this.backgroundPageVisible = true;
    this.receiveInvite();
    this.checkFirstLaunchRestore();
    this.settingsRequested = false;
    this.appsRequested = false;
    this.schedulePreload();
    if (!this.isInitializing) {
      // 首次加载由 initializeAsync 负责，返回时先展示缓存，避免刷新与转场争用主线程。
      this.cancelDeferredRefresh();
      this.deferredPageRefreshTimer = setTimeout(() => {
        this.deferredPageRefreshTimer = -1;
        if (!this.backgroundPageVisible) return;
        this.syncViewModelFromManager();
        // startPolling 会执行首轮刷新。延迟到转场完成后，避免首轮刷新与返回动画争用主线程。
        this.computerManager.startPolling();
        this.reloadBackgroundImage();
      }, 500);
    }
    this.startShakeDetection();
  }

  onPageHide(reason?: VisibilityChangeReason): void {
    // API 21 以前没有隐藏原因，退到后台时电脑列表仍在栈顶。
    let background: boolean;
    if (deviceInfo.sdkApiVersion >= 21) {
      background = reason === VisibilityChangeReason.APP_STATE;
    } else {
      background = AppNav.stack.getAllPathName().pop() === 'PcListPageV2';
    }
    this.leaveConnectionPage(background);
    this.cancelPreload();
    this.preflight.stop(this.viewModel.computers);
    this.cancelDeferredRefresh();
    // 页面隐藏时停止轮询（节省资源）
    this.computerManager.stopPolling();
    // 停止摇一摇检测
    this.stopShakeDetection();
  }

  // 启动摇一摇检测
  private startShakeDetection(): void {
    try {
      sensor.on(sensor.SensorId.ACCELEROMETER, (data) => {
        const x = data.x;
        const y = data.y;
        const z = data.z;
        const acceleration = Math.sqrt(x * x + y * y + z * z);

        // 检测是否超过阈值（摇一摇动作）
        // 正常重力加速度约为9.8，需要减去
        const shakeForce = Math.abs(acceleration - 9.8);

        if (shakeForce > this.shakeThreshold) {
          const now = Date.now();
          // 冷却时间检查，防止连续触发
          if (now - this.lastShakeTime > this.shakeCooldown) {
            this.lastShakeTime = now;
            this.refreshWallpaper();
          }
        }
      }, { interval: 100000000 }); // 100ms 采样间隔
    } catch (err) {
      // 某些设备可能不支持加速度传感器
    }
  }

  // 停止摇一摇检测
  private stopShakeDetection(): void {
    try {
      sensor.off(sensor.SensorId.ACCELEROMETER);
    } catch (err) {
      // 忽略错误
    }
  }

  // moveAbilityToBackground 在 2in1/早期 tablet 上不可用，返回键兜底由系统默认行为接管
  @SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
  private moveSelfToBackground(): void {
    try {
      // Promise 拒绝单独兜底（try-catch 只覆盖同步异常）；失败保持前台，
      // 返回键语义不变（return true 拦截系统默认退出）
      (UI.get().getHostContext() as common.UIAbilityContext).moveAbilityToBackground()
        .catch((err: Error) => {
          Logger.warn('PcListPageV2', `moveAbilityToBackground failed: ${err.message}`);
        });
    } catch (err) {
      // 退后台失败时保持前台，系统返回键行为不受影响
      Logger.warn('PcListPageV2', `moveAbilityToBackground failed: ${JSON.stringify(err)}`);
    }
  }

  build() {
    NavDestination() {
    Stack() {
      // 背景图层
      BackgroundImage({ imageUrl: this.backgroundImageUrl, imageOpacity: 0.7 })

      // 主内容
      Column() {
        // 标题栏
        PcListTitleBar({
          config: {
            onlineCount: this.viewModel.onlineCount,
            totalCount: this.viewModel.computerCount,
            showScanImport: this.canScanQrCode,
            onAboutClick: () => { this.showAboutDialog(); },
            onScanImport: () => { this.scanAndImportKeys(); },
            onSettingsClick: () => { AppNav.push('SettingsPageV2'); }
          } as TitleBarConfig
        })

        // 电脑列表或空状态
        if (this.isInitializing) {
          this.LoadingState()
        } else if (this.viewModel.computers.length === 0) {
          this.EmptyState()
        } else {
          this.ComputerList()
        }

        // 底部操作栏 (有电脑时显示，空状态由 EmptyState 自带按钮)
        if (!this.isInitializing && this.viewModel.computers.length > 0) {
          this.BottomBar()
        }
      }
      .width('100%')
      .height('100%')
      .defaultFocus(true)
      .enabled(!this.inviteRunning)

      if (this.inviteRunning) {
        Column({ space: 16 }) {
          if (!this.inviteCode) {
            LoadingProgress().width(36).height(36).color(AppColors.Primary)
          }
          Text(this.inviteMessage).fontColor(AppColors.TextPrimary).textAlign(TextAlign.Center)
          if (this.inviteCode) {
            Text(this.inviteCode).fontSize(28).fontWeight(FontWeight.Bold).fontColor(AppColors.Primary)
            Button('我已完成授权').onClick(() => this.inviteAnswer?.(true))
          }
          Button('取消').onClick(() => this.cancelInvite())
        }
        .padding(24).width('100%').height('100%').justifyContent(FlexAlign.Center)
        .backgroundColor(AppColors.Background)
      }
      // PIN 对话框
      if (this.showPinDialog) {
        PinDialogView({
          pin: this.currentPin,
          remoteInvite: this.inviteRunning,
          computerName: this.pairingComputerName,
          onClose: () => {
            if (this.inviteRunning) this.cancelInvite();
            this.showPinDialog = false;
          }
        })
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((oldValue: Area, newValue: Area) => {
      this.screenWidth = newValue.width as number;
    })
    }
    .hideTitleBar(true)
    .onShown(() => this.onPageShow())
    .onHidden((reason) => this.onPageHide(reason))
    .onBackPressed(() => {
      if (this.invite) {
        this.cancelInvite();
        return true;
      }
      // 根页面：返回键退到后台（router 时代首页按返回的系统默认行为，进程保活可秒恢复）
      if (AppNav.stack.size() <= 1) {
        this.moveSelfToBackground();
        return true;
      }
      return false;
    })
  }

  @Builder
  LoadingState() {
    Column() {
      LoadingProgress()
        .width(48)
        .height(48)
        .color(AppColors.Primary)
      Text('正在加载...')
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextSecondary)
        .margin({ top: AppSpacing.Large })
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  EmptyState() {
    Scroll() {
      Column({ space: AppSpacing.Small }) {
        Image($r('app.media.ic_game_controller'))
          .width(64)
          .height(64)
          .padding(AppSpacing.Medium)
          .borderRadius(20)
          .backgroundColor(AppColors.BackgroundDark)
          .fillColor(AppColors.Primary)
          .margin({ bottom: AppSpacing.Small })

        Text('连接电脑')
          .fontSize(AppSizes.FontHeadline)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)

        Text('在同一局域网的电脑上启动 Sunshine，等待自动发现，或输入 IP 地址手动添加。')
          .fontSize(AppSizes.FontBody)
          .lineHeight(22)
          .fontColor(AppColors.TextSecondary)
          .textAlign(TextAlign.Center)

        Row({ space: AppSpacing.Medium }) {
          Button({ type: ButtonType.Capsule }) {
            Row({ space: AppSpacing.XSmall }) {
              if (this.isScanning) {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color(AppColors.Primary)
              } else {
                Image($r('app.media.ic_refresh'))
                  .width(18)
                  .height(18)
                  .fillColor(AppColors.Primary)
              }
              Text('刷新')
                .fontSize(AppSizes.FontBody)
                .fontColor(AppColors.Primary)
            }
          }
          .height(AppSizes.ButtonMedium)
          .padding(0)
          .backgroundColor(AppColors.BackgroundDark)
          .layoutWeight(2)
          .enabled(!this.isScanning)
          .onClick(() => this.refreshKnownHosts())

          Button({ type: ButtonType.Capsule }) {
            Row({ space: AppSpacing.XSmall }) {
              Image($r('app.media.ic_add'))
                .width(18)
                .height(18)
                .fillColor(AppColors.TextOnPrimary)
              Text('手动添加')
                .fontSize(AppSizes.FontBody)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppColors.TextOnPrimary)
            }
          }
          .height(AppSizes.ButtonMedium)
          .padding(0)
          .backgroundColor(AppColors.Primary)
          .layoutWeight(3)
          .onClick(() => AppNav.push('AddPcPageV2'))
        }
        .width('100%')
        .margin({ top: AppSpacing.Medium })
      }
      .width('100%')
      .constraintSize({ maxWidth: 376 })
      .padding({ top: 28, bottom: 24, left: 20, right: 20 })
      .borderRadius(24)
      .backgroundColor(AppColors.CardBackground)
      .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
      .border({ width: 1, color: AppColors.CardBorder })
    }
    .align(Alignment.Center)
    .width('100%')
    .padding({ left: AppSpacing.Large, right: AppSpacing.Large, bottom: AppSpacing.Large })
    .layoutWeight(1)
    .scrollBar(BarState.Off)
  }

  /**
   * 计算网格列数
   * 按窗口宽度分列，分屏和自由窗口下也为每张卡片留出足够宽度。
   */
  private getGridColumns(): number {
    if (this.screenWidth >= 900) return 3;  // 大屏幕 3 列
    if (this.screenWidth >= 600) return 2;
    return 1;
  }

  @Builder
  ComputerList() {
    Refresh({ refreshing: $$this.isRefreshing }) {
      if (this.getGridColumns() > 1) {
        // 横屏/宽屏：使用 Grid 布局
        Grid() {
          ForEach(this.viewModel.computers, (computer: ObservableComputer, index: number) => {
            GridItem() {
              ComputerCard({
                computer: computer,
                onlineTransitionVersion: computer.onlineTransitionVersion,
                onTap: () => {
                  if (!computer.isOnline) {
                    if (computer.isPaired) {
                      // 局域网离线但已配对：尝试 EasyTier 异地直连。
                      this.actions!.connectDirect(computer);
                    } else {
                      this.showComputerMenu(computer);
                    }
                  } else {
                    this.actions!.handleComputerTap(computer);
                  }
                },
                onLongPress: () => this.showComputerMenu(computer),
                onQuickStream: () => this.actions!.handleQuickStream(computer)
              })
            }
          }, (computer: ObservableComputer) => computer.uuid)
        }
        .columnsTemplate(this.getGridColumns() === 3 ? '1fr 1fr 1fr' : '1fr 1fr')
        .columnsGap(AppSpacing.Medium)
        .rowsGap(AppSpacing.Medium)
        .width('100%')
        .padding({ left: AppSpacing.Large, right: AppSpacing.Large })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      } else {
        // 竖屏：使用 List 布局
        List({ space: AppSpacing.Medium }) {
          LazyForEach(this.computerDataSource, (computer: ObservableComputer, index: number) => {
            ListItem() {
              ComputerCard({
                computer: computer,
                onlineTransitionVersion: computer.onlineTransitionVersion,
                onTap: () => {
                  if (!computer.isOnline) {
                    if (computer.isPaired) {
                      // 局域网离线但已配对：尝试 EasyTier 异地直连。
                      this.actions!.connectDirect(computer);
                    } else {
                      this.showComputerMenu(computer);
                    }
                  } else {
                    this.actions!.handleComputerTap(computer);
                  }
                },
                onLongPress: () => this.showComputerMenu(computer),
                onQuickStream: () => this.actions!.handleQuickStream(computer)
              })
            }
          }, (computer: ObservableComputer) => computer.uuid)
        }
        .width('100%')
        .padding({ left: AppSpacing.Large, right: AppSpacing.Large })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .cachedCount(5)
      }
    }
    .layoutWeight(1)
    .onRefreshing(() => {
      this.refreshComputers();
    })
  }

  @SuppressWarnings({ rules: [SuppressWarningsType.COMPATIBILITY] })
  @Builder
  BottomBar() {
    Row() {
      // 刷新按钮 - 重新轮询已知主机状态
      Button({ type: ButtonType.Circle }) {
        if (this.isScanning) {
          LoadingProgress()
            .width(22)
            .height(22)
            .color(AppColors.TextSecondary)
        } else {
          Image($r('app.media.ic_refresh'))
            .width(22)
            .height(22)
            .fillColor(AppColors.TextSecondary)
        }
      }
      .width(44)
      .height(44)
      .backgroundColor(0x1A000000)  // 与 SaveButton 保持一致的半透明背景
      .enabled(!this.isScanning)
      .onClick(() => this.refreshKnownHosts())

      // 添加按钮 - 突出显示的中央大按钮
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.ic_add'))
          .width(28)
          .height(28)
          .fillColor(Color.White)
      }
      .width(56)
      .height(56)
      .backgroundColor(AppColors.Primary)
      .shadow({
        radius: 12,
        color: AppColors.PrimaryGlow,
        offsetX: 0,
        offsetY: 4
      })
      .margin({ left: AppSpacing.XLarge, right: AppSpacing.XLarge })
      .onClick(() => AppNav.push('AddPcPageV2'))

      // 下载壁纸到相册 - 使用 SaveButton 安全控件
      // 注意：SaveButton 作为安全控件，背景色透明度有最低限制 (α >= 0x1A)
      SaveButton({
        icon: SaveIconStyle.FULL_FILLED,
        buttonType: ButtonType.Circle
      })
        .width(44)
        .height(44)
        .iconSize(22)
        .iconColor(AppColors.TextSecondary)
        .backgroundColor(0x1A000000)  // 最低透明度的黑色背景
        .onClick(this.handleSaveWallpaperClick)
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .padding({
      left: AppSpacing.Large,
      right: AppSpacing.Large,
      top: AppSpacing.Small,
      bottom: AppSpacing.Medium
    })
  }

  // 刷新壁纸（获取新的随机图片）- 由摇一摇触发
  private async refreshWallpaper(): Promise<void> {
    try {
      ToastQueue.show({ message: '正在刷新壁纸...' });
      await this.loadBackgroundImage(true);
      if (this.backgroundImageUrl) {
        ToastQueue.show({ message: '壁纸已刷新' });
      } else {
        ToastQueue.show({ message: '刷新失败' });
      }
    } catch (err) {
      ToastQueue.show({ message: '刷新壁纸失败' });
    }
  }

  /**
   * SaveButton 保存壁纸点击回调
   * 使用安全控件授权后保存图片到相册
   */
  @SuppressWarnings({ rules: [SuppressWarningsType.PERMISSION] })
  handleSaveWallpaperClick: SaveButtonCallback = async (
    event: ClickEvent,
    result: SaveButtonOnClickResult,
    error?: BusinessError
  ) => {
    if (result === SaveButtonOnClickResult.SUCCESS) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await this.backgroundUtil.saveImageToGallery(this.backgroundImageUrl, context);
    } else if (result === SaveButtonOnClickResult.TEMPORARY_AUTHORIZATION_FAILED) {
      Logger.error('PcListPageV2', '保存授权失败', error);
      ToastQueue.show({ message: '保存授权失败' });
    }
  };

  // ==================== 业务逻辑 ====================

  private async refreshComputers(): Promise<void> {
    this.preflight.retry(this.viewModel.computers);
    this.isRefreshing = true;
    try {
      await this.computerManager.refreshAllComputers();
      this.syncViewModelFromManager();
    } catch (err) {
      Logger.error('PcListPageV2', '刷新失败', err);
    } finally {
      this.isRefreshing = false;
    }
  }

  /** 等主机列表就绪并可见后，统一确认扫码、粘贴或系统唤起的邀请。 */
  private receiveInvite(): void {
    if (this.isInitializing || !this.backgroundPageVisible) return;
    const uri = RemoteInviteInbox.take();
    if (!uri) return;
    this.menuGeneration++;
    if (this.invite || this.showPinDialog) {
      ToastQueue.show({ message: '请先完成当前配对' });
      return;
    }
    const invite = RemoteInviteService.parse(uri);
    if (!invite || invite === 'expired') {
      const message = invite === 'expired' ? '远程邀请已过期，请在主机控制面板重新生成' :
        '远程邀请无效，请重新扫码或复制完整的邀请链接';
      ToastQueue.show({ message: message, duration: 3500 });
      return;
    }
    this.actions?.invalidateConnectionTasks();
    this.invite = invite;
    const uuid = invite.record.hostUuid;
    const name = this.computerManager.getComputer(uuid)?.name ?? '新主机';
    const timer = setTimeout(() => {
      if (this.invite !== invite || this.inviteTimer !== timer) return;
      this.cancelInvite();
      ToastQueue.show({ message: '远程邀请已过期，请在主机控制面板重新生成', duration: 3500 });
    }, Math.max(0, invite.expiresAt - Date.now()));
    this.inviteTimer = timer;
    const nodes = [invite.record.configuration.discoveryPeer].concat(invite.record.configuration.discoveryBackupPeers);
    const dismiss = (): void => {
      if (this.invite !== invite || this.inviteRunning) return;
      this.inviteDialogController = null;
      this.cancelInvite();
    };
    const config: ConfirmDialogConfig = {
      title: '接受远程配对邀请？',
      message: `${name}\n${uuid}\n${nodes.join('\n')}\n请只接受可信主机发来的邀请。`,
      // ConfirmDialog closes itself after either button callback.
      confirmButton: { text: '连接主机', onClick: () => {
        if (this.invite !== invite || this.inviteRunning) return;
        this.inviteDialogController = null;
        this.acceptInvite();
      } },
      cancelButton: { text: '取消', onClick: dismiss }
    };
    this.inviteDialogController = new CustomDialogController({
      cancel: dismiss,
      builder: ConfirmDialog({ config: config }),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent,
      autoCancel: false
    });
    this.inviteDialogController.open();
  }

  private leaveConnectionPage(background: boolean = false): void {
    this.menuGeneration++;
    this.backgroundPageVisible = false;
    this.actions?.invalidateConnectionTasks(background);
    this.showPinDialog = false;
    this.currentPin = '';
    this.cancelInvite();
  }

  private clearInviteTimer(): void {
    clearTimeout(this.inviteTimer);
    this.inviteTimer = -1;
  }

  private cancelInvite(): void {
    this.clearInviteTimer();
    this.invite = null;
    this.inviteDialogController?.close();
    this.inviteDialogController = null;
    if (this.inviteRunning) {
      this.inviteRunning = false;
      this.inviteAnswer?.(false);
      this.inviteMessage = '';
      this.inviteCode = '';
      this.showPinDialog = false;
      this.currentPin = '';
      EasyTierDirectService.getInstance().cancelInvitation();
    }
    this.checkFirstLaunchRestore();
  }

  private async acceptInvite(): Promise<void> {
    const invite = this.invite;
    if (!invite || this.inviteRunning) return;
    this.inviteRunning = true;
    this.preflight.stop(this.viewModel.computers);
    // 从确认到正式连接都持有同一个邀请对象，取消后旧回调立即失效。
    const current = (): boolean => this.invite === invite && this.backgroundPageVisible;
    try {
      await RemoteInviteService.connect(invite, UI.get().getHostContext() as common.UIAbilityContext, {
        current: current,
        granted: () => {
          if (current()) this.clearInviteTimer();
        },
        progress: (message: string) => {
          if (!current()) return;
          this.showPinDialog = false;
          this.currentPin = '';
          this.inviteMessage = message;
        },
        pin: (pin: string, name: string) => {
          if (!current()) return;
          this.currentPin = pin;
          this.pairingComputerName = name;
          this.showPinDialog = true;
        },
        approve: (code: string, name: string): Promise<boolean> => {
          if (!current()) return Promise.resolve(false);
          this.inviteMessage = `请在 ${name} 的 Sunshine 本地面板核对设备和短码并批准`;
          this.inviteCode = code;
          return new Promise<boolean>((resolve) => {
            this.inviteAnswer = (accepted: boolean): void => {
              this.inviteAnswer = null;
              this.inviteCode = '';
              resolve(accepted);
            };
          });
        }
      });
      if (current()) {
        this.syncViewModelFromManager();
        AppNav.push('AppListPageV2', { computerId: invite.record.hostUuid } as AppListPageParams);
      }
    } catch (err) {
      if (current()) this.showInfoDialog({ title: '远程连接失败', content: (err as Error).message });
    } finally {
      if (this.invite === invite) this.cancelInvite();
    }
  }

  private async scanAndImportKeys(): Promise<void> {
    if (!QrShareService.isScanQrCodeSupported()) {
      ToastQueue.show({
        message: QrShareService.getScanUnsupportedMessage() + '，请使用刷新或手动添加',
        duration: 2500
      });
      this.canScanQrCode = false;
      return;
    }

    const result = await QrShareService.scanQrCode();
    if (!result) {
      ToastQueue.show({ message: '扫码取消或失败', duration: 1500 });
      return;
    }

    // 检测 moonlight://pair URL（Sunshine QR 配对）
    const trimmed = result.trim();
    if (trimmed.startsWith(INVITE_PREFIX)) {
      RemoteInviteInbox.offer(trimmed);
      return;
    }
    if (trimmed.startsWith('moonlight://pair')) {
      await this.handleQrPairing(trimmed);
      return;
    }

    const parsed = await QrShareService.deserialize(trimmed);
    if (!parsed) {
      ToastQueue.show({ message: '无法识别的二维码内容', duration: 2000 });
      return;
    }
    const name = parsed[0];
    const keys = parsed[1];
    this.optionPickerDialogConfig = {
      title: `导入配置: ${name}`,
      subtitle: `包含 ${keys.length} 个按键`,
      options: [
        { title: '替换导入', value: 'replace' } as OptionItem,
        { title: '合并导入', value: 'merge' } as OptionItem,
      ],
      selectedValue: '',
      onSelect: async (option: OptionItem) => {
        if (option.value === 'replace') {
          await CustomKeyStore.saveKeys(keys);
          ToastQueue.show({ message: `已导入 "${name}" (${keys.length} 个按键)`, duration: 2000 });
        } else {
          const existing = await CustomKeyStore.getKeys();
          await CustomKeyStore.saveKeys(existing.concat(keys));
          ToastQueue.show({ message: `已合并 ${keys.length} 个按键`, duration: 2000 });
        }
      }
    };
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

  /** 处理 Sunshine QR 配对 URL */
  private async handleQrPairing(url: string): Promise<void> {
    // 解析 moonlight://pair?host=...&port=...&pin=...&name=...
    const paramStr = url.substring(url.indexOf('?') + 1);
    const params = new Map<string, string>();
    for (const part of paramStr.split('&')) {
      const eq = part.indexOf('=');
      if (eq > 0) {
        params.set(part.substring(0, eq), decodeURIComponent(part.substring(eq + 1)));
      }
    }

    const host = params.get('host') ?? '';
    const portStr = params.get('port') ?? '';
    const pin = params.get('pin') ?? '';
    const serverName = params.get('name') ?? host;

    if (!host || !pin) {
      ToastQueue.show({ message: '二维码缺少必要信息', duration: 2000 });
      return;
    }

    const actions = this.actions;
    if (!actions || this.invite || this.showPinDialog) {
      ToastQueue.show({ message: '请先完成当前配对' });
      return;
    }
    const address = portStr ? `${host}:${portStr}` : host;
    await actions.pairFromQr(address, pin, serverName);
  }

  /**
   * 手动刷新：USB 共享网络在线时先在网段内发现主机，再重新轮询所有已知主机的在线状态。
   * 局域网内的新主机由 startBackgroundScan 持续自动发现；
   * 这里若改调 mdnsDiscovery.discover() 会反过来 stopDiscovery() 把后台扫描杀掉
   * （见 MdnsDiscovery.discover 的实现），因此按钮只做状态刷新。
   */
  private async refreshKnownHosts(): Promise<void> {
    if (this.isScanning) {
      return;
    }

    this.preflight.retry(this.viewModel.computers);
    this.isScanning = true;
    try {
      const usb = await this.computerManager.refreshAllComputersWithUsbDiscovery();
      this.syncViewModelFromManager();
      // 一台主机都没添加时不存在「未发现已添加的主机」
      const noUsbHost = usb.linkOnline && usb.matched === 0 && this.viewModel.computers.length > 0;
      ToastQueue.show({
        message: this.describeRefreshResult(usb, noUsbHost),
        duration: noUsbHost ? 3500 : 2000
      });
    } catch (err) {
      Logger.error('PcListPageV2', '刷新失败', err);
      ToastQueue.show({ message: '刷新失败' });
    } finally {
      this.isScanning = false;
    }
  }

  /** 刷新结果提示：USB 链路在线但没扫到已添加的主机时，提示用户检查 PC 侧 */
  private describeRefreshResult(usb: UsbDiscoveryResult, noUsbHost: boolean): string {
    if (!usb.linkOnline) {
      return '刷新完成';
    }
    if (usb.matched > 0) {
      // matched 是在 USB 网段内认出的已添加主机数；主机锁定了别的地址时实际连接并不走 USB
      return `刷新完成，USB 链路上发现 ${usb.matched} 台已添加的主机`;
    }
    return noUsbHost
      ? '刷新完成。USB 共享网络已开启，但未发现已添加的主机，请确认电脑已连接并运行 Sunshine'
      : '刷新完成';
  }

  private async showComputerMenu(computer: ObservableComputer): Promise<void> {
    const generation = ++this.menuGeneration;
    let revoked = false;
    const cert = this.computerManager.getComputer(computer.uuid)?.serverCert;
    if (computer.isOnline && computer.isPaired && !computer.isDirectActive && cert) {
      try {
        const context = UI.get().getHostContext() as common.UIAbilityContext;
        const clientCert = EasyTierEnrollmentStore.readClientCertPem(context);
        revoked = await EasyTierEnrollmentStore.getGrantState(computer.uuid, cert, clientCert) === 'revoked';
      } catch (err) {
        Logger.warn('PcListPageV2', '读取异地直连授权状态失败', err);
      }
      if (generation !== this.menuGeneration || !this.backgroundPageVisible || this.invite || this.showPinDialog ||
        this.computerManager.getComputer(computer.uuid)?.serverCert !== cert) return;
    }

    // 使用 ComputerMenuHelper 生成菜单
    const callbacks: ComputerMenuCallbacks = {
      onWake: (c) => this.actions!.wakeComputer(c),
      onPair: (c) => this.actions!.pairWithComputer(c),
      onResumeGame: (c) => this.actions!.resumeGame(c),
      onQuitGame: (c) => this.actions!.quitGame(c),
      onAppList: (c) => AppNav.push('AppListPageV2', { computerId: c.uuid } as AppListPageParams),
      onHostWebUi: (c) => AppNav.push('HostWebUiPage', { computerId: c.uuid } as HostWebUiPageParams),
      onUnpair: (c) => this.actions!.unpairComputer(c),
      onDirectConnect: (c) => {
        this.actions!.connectDirect(c);
      },
      onDirectAuthorization: (c, action) => {
        this.actions!.connectDirect(c, action);
      },
      onDirectDisconnect: (c) => {
        this.actions!.disconnectDirect(c);
      },
      onSleep: (c) => this.actions!.sleepComputer(c),
      onTestNetwork: (c) => this.actions!.testNetwork(c),
      onShowDetails: (c) => this.actions!.showComputerDetails(c),
      onDelete: (c) => this.actions!.deleteComputer(c)
    };

    const menuResult = ComputerMenuHelper.generateMenu(computer, callbacks, revoked);

    // 设置配置
    this.optionPickerDialogConfig = {
      title: computer.name,
      subtitle: computer.statusText,
      options: menuResult.options,
      selectedValue: '',
      onSelect: (option: OptionItem) => {
        const action = menuResult.actionMap.get(option.value as string);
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
}


@Builder
export function PcListPageV2Builder() {
  PcListPageV2()
}
