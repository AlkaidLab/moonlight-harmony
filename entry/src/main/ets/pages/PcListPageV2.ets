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
import { AppState, AppStateService } from '../service/AppStateService';
import { AppNav } from '../common/AppNav';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';
import { AppListPageParams, HostWebUiPageParams } from '../common/PageParams';
import { ComputerInfo, PairState, selectBestAddress } from '../model/ComputerInfo';
import { ComputerManager, UsbDiscoveryResult } from '../service/ComputerManager';
import { ComputerCard } from '../components/ComputerCard';
import { ComputerListViewModel, ObservableComputer, ComputerDataSource } from '../viewmodel/ComputerViewModel';
import { AppColors, AppSizes, AppSpacing } from '../common/Theme';
import { common } from '@kit.AbilityKit';
import { display } from '@kit.ArkUI';
import { buffer } from '@kit.ArkTS';
import { BackgroundImageUtil, BackgroundImageType } from '../utils/BackgroundImageUtil';
import { BackgroundImage } from '../components/BackgroundImage';
import { sensor } from '@kit.SensorServiceKit';
import { OptionPickerDialog, OptionPickerDialogConfig, OptionItem } from '../components/dialogs/OptionPickerDialog';
import { ConfirmDialog, ConfirmDialogConfig, InfoDialog, InfoDialogConfig } from '../components/dialogs/ConfirmDialog';
import { BusinessError } from '@kit.BasicServicesKit';
import { ComputerMenuHelper, ComputerMenuCallbacks } from '../viewmodel/ComputerMenuHelper';
import { PcListActions, PcListUICallbacks } from '../viewmodel/PcListActions';
import { PairingManager, PairState as PMPairState } from '../service/network/PairingManager';
import { QrShareService } from '../service/network/QrShareService';
import { CustomKeyStore } from '../service/customkey/CustomKeyStore';
import { PcListTitleBar, TitleBarConfig } from '../components/PcListTitleBar';
import { PinDialogView, AboutDialogView } from '../components/dialogs/PcListDialogs';
import { SettingsBackupService } from '../service/SettingsBackupService';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { ToastQueue } from '../utils/ToastQueue';
import { Logger } from '../common/Logger';
import { UI } from '../common/UI';
import { Str } from '../common/Str';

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
  @State viewModel: ComputerListViewModel = new ComputerListViewModel();
  @State isRefreshing: boolean = false;
  @State isScanning: boolean = false;
  @State isInitializing: boolean = true;
  @State showPinDialog: boolean = false;
  @State currentPin: string = '';
  @State pairingComputerName: string = '';
  @State backgroundImageUrl: string = '';
  @State isLandscape: boolean = false;  // 横屏检测
  @State screenWidth: number = 0;       // 屏幕宽度
  @State canScanQrCode: boolean = true; // 当前设备是否支持系统扫码

  // LazyForEach 数据源
  private computerDataSource: ComputerDataSource = new ComputerDataSource();

  private computerManager: ComputerManager = ComputerManager.getInstance();
  private backgroundUtil: BackgroundImageUtil = BackgroundImageUtil.getInstance();
  private backgroundLoadGeneration: number = 0;
  private backgroundPageVisible: boolean = true;
  private preflight: PcDirectPreflight = new PcDirectPreflight();
  private appStateChanged = (state: AppState): void => {
    if (state === AppState.BACKGROUND) {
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
  private confirmDialogConfig: ConfirmDialogConfig = {
    title: '',
    message: '',
    confirmButton: { text: '', onClick: () => {} }
  };
  private infoDialogConfig: InfoDialogConfig = {
    title: '',
    content: ''
  };

  // CustomDialogController 实例
  private optionPickerDialogController: CustomDialogController | null = null;
  private confirmDialogController: CustomDialogController | null = null;
  private infoDialogController: CustomDialogController | null = null;
  private aboutDialogController: CustomDialogController | null = null;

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
      backgroundColor: Color.Transparent,
      // Confirm dialogs require an explicit choice; a mask tap must not
      // silently dismiss the background disclaimer and wedge its state.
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
      showConfirmDialog: (config: ConfirmDialogConfig) => this.showConfirmDialog(config),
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
      title: Str.get($r('app.string.main_wallpaper_info_title')),
      message: this.backgroundUtil.getDisclaimerText(),
      cancelButton: {
        text: Str.get($r('app.string.main_wallpaper_turn_off')),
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
        text: Str.get($r('app.string.main_wallpaper_accept')),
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
    try {
      const prompted = await PreferencesUtil.get<boolean>('backup_restore_prompted', false);
      if (prompted) return;

      // 标记已提示（无论用户是否恢复）
      await PreferencesUtil.put('backup_restore_prompted', true);

      if (this.viewModel.computers.length > 0) return;

      this.showConfirmDialog({
        title: Str.get($r('app.string.main_restore_title')),
        message: Str.get($r('app.string.main_restore_msg')),
        confirmButton: {
          text: Str.get($r('app.string.main_restore_choose')),
          onClick: async () => {
            await SettingsBackupService.importFromFile();
          }
        },
        cancelButton: {
          text: Str.get($r('app.string.main_skip')),
          onClick: () => {}
        }
      });
    } catch (e) {
      // 静默忽略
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
      const epoch = this.computerManager.getProbeNetworkEpoch();
      const context = UI.get().getHostContext();
      if (epoch < 0) {
        this.preflight.stop(this.viewModel.computers);
      } else if (context && this.deferredPageRefreshTimer === -1) {
        this.preflight.update(this.viewModel.computers, context, epoch);
      }
    }
  }

  private cancelDeferredRefresh(): void {
    if (this.deferredPageRefreshTimer !== -1) {
      clearTimeout(this.deferredPageRefreshTimer);
      this.deferredPageRefreshTimer = -1;
    }
  }

  aboutToDisappear(): void {
    AppStateService.getInstance().removeListener(this.appStateChanged);
    this.backgroundPageVisible = false;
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

  onPageHide(): void {
    this.backgroundPageVisible = false;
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

      // PIN 对话框
      if (this.showPinDialog) {
        PinDialogView({
          pin: this.currentPin,
          computerName: this.pairingComputerName,
          onClose: () => { this.showPinDialog = false; }
        })
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((oldValue: Area, newValue: Area) => {
      // 检测屏幕尺寸变化（旋转屏幕时）
      const width = newValue.width as number;
      const height = newValue.height as number;
      this.screenWidth = width;
      this.isLandscape = width > height;
    })
    }
    .hideTitleBar(true)
    .onShown(() => this.onPageShow())
    .onHidden(() => this.onPageHide())
    .onBackPressed(() => {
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
      Text(Str.get($r('app.string.main_loading')))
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

        Text(Str.get($r('app.string.main_get_started')))
          .fontSize(AppSizes.FontHeadline)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)

        Text(Str.get($r('app.string.main_get_started_desc')))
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
              Text(Str.get($r('app.string.main_refresh')))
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
              Text(Str.get($r('app.string.main_add_manually')))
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
   * 横屏或宽屏时使用多列布局
   */
  private getGridColumns(): number {
    if (this.screenWidth >= 900) return 3;  // 大屏幕 3 列
    if (this.screenWidth >= 600 || this.isLandscape) return 2;  // 中等屏幕或横屏 2 列
    return 1;  // 竖屏单列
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
      ToastQueue.show({ message: Str.get($r('app.string.main_wallpaper_refreshing')) });
      await this.loadBackgroundImage(true);
      if (this.backgroundImageUrl) {
        ToastQueue.show({ message: Str.get($r('app.string.main_wallpaper_refreshed')) });
      } else {
        ToastQueue.show({ message: Str.get($r('app.string.main_refresh_failed')) });
      }
    } catch (err) {
      ToastQueue.show({ message: Str.get($r('app.string.main_wallpaper_refresh_failed')) });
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
      ToastQueue.show({ message: Str.get($r('app.string.main_save_permission_failed')) });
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

  /** 扫码：自动识别配对 URL 或按键配置 */
  private async scanAndImportKeys(): Promise<void> {
    if (!QrShareService.isScanQrCodeSupported()) {
      ToastQueue.show({
        message: Str.get($r('app.string.main_scan_unsupported_hint'), QrShareService.getScanUnsupportedMessage()),
        duration: 2500
      });
      this.canScanQrCode = false;
      return;
    }

    const result = await QrShareService.scanQrCode();
    if (!result) {
      ToastQueue.show({ message: Str.get($r('app.string.main_scan_canceled')), duration: 1500 });
      return;
    }

    // 检测 moonlight://pair URL（Sunshine QR 配对）
    const trimmed = result.trim();
    Logger.info('PcListPageV2', `[Scan] 扫码结果 (${trimmed.length}字符): ${trimmed.substring(0, 100)}`);
    if (trimmed.startsWith('moonlight://pair')) {
      await this.handleQrPairing(trimmed);
      return;
    }

    const parsed = await QrShareService.deserialize(trimmed);
    if (!parsed) {
      ToastQueue.show({ message: Str.get($r('app.string.main_scan_unknown')), duration: 2000 });
      return;
    }
    const name = parsed[0];
    const keys = parsed[1];
    this.optionPickerDialogConfig = {
      title: Str.get($r('app.string.main_import_keys_title'), name),
      subtitle: Str.get($r('app.string.main_import_keys_count'), keys.length),
      options: [
        { title: Str.get($r('app.string.main_import_replace')), value: 'replace' } as OptionItem,
        { title: Str.get($r('app.string.main_import_merge')), value: 'merge' } as OptionItem,
      ],
      selectedValue: '',
      onSelect: async (option: OptionItem) => {
        if (option.value === 'replace') {
          await CustomKeyStore.saveKeys(keys);
          ToastQueue.show({ message: Str.get($r('app.string.main_import_replaced'), name, keys.length), duration: 2000 });
        } else {
          const existing = await CustomKeyStore.getKeys();
          await CustomKeyStore.saveKeys(existing.concat(keys));
          ToastQueue.show({ message: Str.get($r('app.string.main_import_merged'), keys.length), duration: 2000 });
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
      ToastQueue.show({ message: Str.get($r('app.string.main_scan_incomplete')), duration: 2000 });
      return;
    }

    const address = portStr ? `${host}:${portStr}` : host;
    ToastQueue.show({ message: Str.get($r('app.string.main_connecting_to'), serverName), duration: 2000 });

    try {
      // 1. 添加电脑
      const computer = await this.computerManager.addComputer(address);
      this.syncViewModelFromManager();

      if (computer.pairState === PairState.PAIRED) {
        ToastQueue.show({ message: Str.get($r('app.string.main_already_paired'), serverName), duration: 2000 });
        return;
      }

      // 2. 使用 QR 码中的 PIN 自动配对（服务端已 preset，无需用户输入）
      ToastQueue.show({ message: Str.get($r('app.string.main_pairing_with'), serverName), duration: 2000 });
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      const pairingManager = new PairingManager(
        selectBestAddress(computer), computer.uuid, context, computer.httpPort
      );
      const result = await pairingManager.pair(pin);

      if (result.state === PMPairState.PAIRED) {
        let serverCertBase64 = '';
        if (result.serverCert) {
          serverCertBase64 = buffer.from(result.serverCert).toString('base64');
        }
        await this.computerManager.updateComputer(computer.uuid, {
          pairState: PairState.PAIRED,
          serverCert: serverCertBase64,
          pairName: result.pairName || ''
        });
        this.syncViewModelFromManager();
        ToastQueue.show({ message: Str.get($r('app.string.main_paired_with'), serverName) });
        const latest = this.computerManager.getComputer(computer.uuid);
        if (latest) {
          await this.actions?.tryEnrollAfterPairing(latest);
        }
        AppNav.push('AppListPageV2', { computerId: computer.uuid } as AppListPageParams);
      } else if (result.state === PMPairState.PIN_WRONG) {
        ToastQueue.show({ message: Str.get($r('app.string.main_scan_expired')), duration: 3000 });
      } else if (result.state === PMPairState.ALREADY_IN_PROGRESS) {
        ToastQueue.show({ message: Str.get($r('app.string.main_pair_busy')), duration: 2000 });
      } else {
        ToastQueue.show({ message: Str.get($r('app.string.main_pair_failed'), result.state), duration: 2000 });
      }
    } catch (error) {
      ToastQueue.show({ message: Str.get($r('app.string.main_connect_failed_reason'), (error as Error).message), duration: 3000 });
    }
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
      ToastQueue.show({ message: Str.get($r('app.string.main_refresh_failed')) });
    } finally {
      this.isScanning = false;
    }
  }

  /** 刷新结果提示：USB 链路在线但没扫到已添加的主机时，提示用户检查 PC 侧 */
  private describeRefreshResult(usb: UsbDiscoveryResult, noUsbHost: boolean): string {
    if (!usb.linkOnline) {
      return Str.get($r('app.string.main_refresh_done'));
    }
    if (usb.matched > 0) {
      // matched 是在 USB 网段内认出的已添加主机数；主机锁定了别的地址时实际连接并不走 USB
      return Str.get($r('app.string.main_refresh_done_usb'), usb.matched);
    }
    return noUsbHost
      ? Str.get($r('app.string.main_refresh_done_usb_none'))
      : Str.get($r('app.string.main_refresh_done'));
  }

  private showComputerMenu(computer: ObservableComputer): void {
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
      onDirectDisconnect: (c) => {
        this.actions!.disconnectDirect(c);
      },
      onSleep: (c) => this.actions!.sleepComputer(c),
      onTestNetwork: (c) => this.actions!.testNetwork(c),
      onShowDetails: (c) => this.actions!.showComputerDetails(c),
      onDelete: (c) => this.actions!.deleteComputer(c)
    };

    const menuResult = ComputerMenuHelper.generateMenu(computer, callbacks);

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
