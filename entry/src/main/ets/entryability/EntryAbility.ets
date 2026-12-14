/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { AbilityConstant, ApplicationStateChangeCallback, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window, display } from '@kit.ArkUI';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { AppStateService } from '../service/AppStateService';
import { UiSettings } from '../service/SettingsService';
import { SettingsMigration } from '../service/SettingsMigration';
import { RcpSessionPool } from '../utils/RcpSessionPool';
import { NetworkErrorClassifierSelfCheck } from '../utils/NetworkErrorClassifierSelfCheck';
import { UI } from '../common/UI';
import { Logger } from '../common/Logger';
import { Str } from '../common/Str';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';

const TAG = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private isDarkMode: boolean = false;
  private appStateCallback: ApplicationStateChangeCallback | null = null;
  private mainWindow: window.Window | null = null;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    Logger.info(TAG, 'Ability onCreate');

    // 文案取值依赖资源管理器，先于其他初始化
    Str.init(this.context);

    // 初始化 PreferencesUtil
    PreferencesUtil.init(this.context);

    // 迁移历史设置值（中文显示文字 -> ASCII ID），必须尽早执行。
    // 读取路径本身也会做归一化，因此这里无需阻塞启动等待其完成。
    SettingsMigration.run().catch((e: Error) => {
      Logger.error(TAG, 'SettingsMigration failed:', e);
    });

    // 预加载 UI 偏好到 AppStorage（供 @StorageLink('smallIconMode') 使用）
    UiSettings.init();

    // 将当前颜色模式写入 AppStorage，供全局 @StorageProp('colorMode') 使用
    AppStorage.setOrCreate('colorMode', this.context.config.colorMode);
    Logger.info(TAG, 'AppStorage colorMode set to:', this.context.config.colorMode);

    // 获取初始深色模式状态
    this.isDarkMode = this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    Logger.info(TAG, 'Initial color mode:', this.isDarkMode ? 'dark' : 'light');

    // 注册应用前后台状态变化监听
    this.registerAppStateCallback();

    // 网络契约自检（纯函数，零开销，仅日志）
    NetworkErrorClassifierSelfCheck.run();
  }

  onDestroy(): void {
    Logger.info(TAG, 'Ability onDestroy');

    // 取消应用状态监听
    this.unregisterAppStateCallback();

    // 关闭 rcp Session 池，显式释放底层 socket/TLS 资源
    try {
      RcpSessionPool.disposeAll();
    } catch (e) {
      Logger.warn(TAG, 'RcpSessionPool.disposeAll failed:', e);
    }
  }

  /**
   * 注册应用前后台状态变化监听
   */
  private registerAppStateCallback(): void {
    const applicationContext = this.context.getApplicationContext();
    this.appStateCallback = {
      onApplicationForeground: () => {
        Logger.info(TAG, 'Application onForeground');
        AppStateService.getInstance().onForeground();
      },
      onApplicationBackground: () => {
        Logger.info(TAG, 'Application onBackground');
        AppStateService.getInstance().onBackground();
      }
    };
    try {
      applicationContext.on('applicationStateChange', this.appStateCallback);
      Logger.info(TAG, 'App state callback registered');
    } catch (err) {
      Logger.error(TAG, 'Failed to register app state callback:', err);
    }
  }

  /**
   * 取消应用状态监听
   */
  private unregisterAppStateCallback(): void {
    if (this.appStateCallback) {
      try {
        const applicationContext = this.context.getApplicationContext();
        applicationContext.off('applicationStateChange', this.appStateCallback);
        Logger.info(TAG, 'App state callback unregistered');
      } catch (err) {
        Logger.error(TAG, 'Failed to unregister app state callback:', err);
      }
      this.appStateCallback = null;
    }
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    Logger.info(TAG, 'Configuration updated:', JSON.stringify(newConfig));

    // 检测深色模式变化
    const newIsDarkMode = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    // 同步到 AppStorage，触发所有 @StorageProp('colorMode') 更新
    AppStorage.setOrCreate('colorMode', newConfig.colorMode);
    if (this.isDarkMode !== newIsDarkMode) {
      this.isDarkMode = newIsDarkMode;
      Logger.info(TAG, 'Color mode changed to:', this.isDarkMode ? 'dark' : 'light');

      // 更新状态栏颜色
      this.updateSystemBarColors();
    }
  }

  @SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
  private updateSystemBarColors(): void {
    // 获取主窗口并更新状态栏颜色
    const windowStage = this.context.windowStage;
    if (windowStage) {
      let mainWindowPromise: Promise<window.Window>;
      try {
        mainWindowPromise = windowStage.getMainWindow();
      } catch (err) {
        // 获取主窗口失败：状态栏颜色留待下次配置变化时重试
        Logger.warn(TAG, 'Failed to get main window:', err);
        return;
      }
      mainWindowPromise.then((win) => {
        const statusBarContentColor = this.isDarkMode ? '#F5F0EB' : '#1A3A4A';
        const barProperties: window.SystemBarProperties = {
          statusBarColor: '#00000000',
          navigationBarColor: '#00000000',
          statusBarContentColor: statusBarContentColor,
          navigationBarContentColor: statusBarContentColor
        };
        try {
          win.setWindowSystemBarProperties(barProperties);
        } catch (e) {
          Logger.warn(TAG, 'Failed to set system bar properties:', e);
        }
      }).catch((err: Error): void => {
        // 异步获取主窗口失败：状态栏颜色留待下次配置变化时重试
        Logger.warn(TAG, 'Failed to get main window:', err);
      });
    }
  }

  @SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
  onWindowStageCreate(windowStage: window.WindowStage): void {
    Logger.info(TAG, 'Ability onWindowStageCreate');

    // 注入全局 UIContext（供 service 等非组件代码使用作用域 API，替代全局 px2vp/animateTo）。
    // 部分设备/模拟器（实测 API 24 模拟器）此时窗口 UIContent 尚未就绪，getUIContext()
    // 会抛 "Uicontent is nullptr"，失败则等待 loadContent 完成后在回调里重试。
    try {
      UI.init(windowStage.getMainWindowSync().getUIContext());
    } catch (e) {
      Logger.warn(TAG, 'Early UI.init unavailable, will retry after loadContent:', e);
    }

    // 加载主页面
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        Logger.error(TAG, 'Failed to load content. Cause:', JSON.stringify(err));
        return;
      }
      Logger.info(TAG, 'Succeeded in loading content.');
      // 无条件重新注入：窗口重建时 UI.isReady() 可能命中的是旧窗口残留实例，
      // 不能作为跳过条件；UI.init 幂等，重复调用安全
      try {
        UI.init(windowStage.getMainWindowSync().getUIContext());
        Logger.info(TAG, 'UI.init ready after loadContent');
      } catch (e) {
        Logger.error(TAG, 'UI.init failed after loadContent:', e);
      }
    });

    // 设置窗口属性
    let mainWindowPromise: Promise<window.Window>;
    try {
      mainWindowPromise = windowStage.getMainWindow();
    } catch (err) {
      // 获取主窗口失败：避让区域保持各页面 @StorageProp 默认值
      Logger.error(TAG, 'Failed to get main window:', err);
      return;
    }
    mainWindowPromise.then((win) => {
      this.mainWindow = win;
      // 设置全屏布局（内容延伸到系统栏区域）
      win.setWindowLayoutFullScreen(true);

      // 动态获取系统避让区域高度，供所有页面使用
      // 2in1 设备有窗口装饰栏时，状态栏高度可能为 0，避免硬编码浪费空间
      // 但保留最小间距 16vp，确保 2in1 设备上内容不紧贴装饰栏
      const MIN_TOP_SAFE_HEIGHT = 16;
      try {
        const avoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
        const displayInfo = display.getDefaultDisplaySync();
        const density = displayInfo.densityPixels;
        // 将像素转换为 vp，并保证最小值
        const topSafeHeight = Math.max(avoidArea.topRect.height / density, MIN_TOP_SAFE_HEIGHT);
        const bottomSafeHeight = avoidArea.bottomRect.height / density;
        AppStorage.setOrCreate('topSafeHeight', topSafeHeight);
        AppStorage.setOrCreate('bottomSafeHeight', bottomSafeHeight);
        Logger.info(TAG, 'Safe area: top=', topSafeHeight, 'vp, bottom=', bottomSafeHeight, 'vp');

        // 监听避让区域变化（窗口模式切换、装饰栏显隐时动态更新）
        win.on('avoidAreaChange', (data) => {
          if (data.type === window.AvoidAreaType.TYPE_SYSTEM) {
            const newTopHeight = Math.max(data.area.topRect.height / density, MIN_TOP_SAFE_HEIGHT);
            const newBottomHeight = data.area.bottomRect.height / density;
            AppStorage.setOrCreate('topSafeHeight', newTopHeight);
            AppStorage.setOrCreate('bottomSafeHeight', newBottomHeight);
            Logger.info(TAG, 'Safe area updated: top=', newTopHeight, 'vp, bottom=', newBottomHeight, 'vp');
          }
        });
      } catch (e) {
        // 获取失败时使用默认值 56（适用于手机）
        AppStorage.setOrCreate('topSafeHeight', 56);
        AppStorage.setOrCreate('bottomSafeHeight', 0);
        Logger.warn(TAG, 'Failed to get avoid area, using default:', e);
      }

      // 主界面保留窗口装饰栏（2in1/平板设备可拖拽、缩放、最小化），串流时再隐藏
      // 隐藏底部导航指示器（白色横线），避免遮挡沉浸式 UI
      try {
        win.setSpecificSystemBarEnabled('navigationIndicator', false);
      } catch (e) {
        Logger.info(TAG, 'setSpecificSystemBarEnabled(navigationIndicator) not available');
      }
      // 根据当前深色模式设置状态栏和导航栏颜色
      const contentColor = this.isDarkMode ? '#F5F0EB' : '#1A3A4A';
      const barProperties: window.SystemBarProperties = {
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: contentColor,
        navigationBarContentColor: contentColor
      };
      try {
        win.setWindowSystemBarProperties(barProperties);
      } catch (e) {
        Logger.warn(TAG, 'Failed to set system bar properties:', e);
      }
    }).catch((err: Error): void => {
      // 异步获取主窗口失败：避让区域保持各页面 @StorageProp 默认值
      Logger.error(TAG, 'Failed to get main window:', err);
    });
  }

  onWindowStageDestroy(): void {
    Logger.info(TAG, 'Ability onWindowStageDestroy');
    // 清掉全局 UIContext（指向即将销毁的窗口），下次窗口重建时强制重新注入
    UI.reset();
    // 注销 avoidAreaChange 监听，避免内存泄漏
    if (this.mainWindow) {
      try {
        this.mainWindow.off('avoidAreaChange');
      } catch (e) {
        Logger.warn(TAG, 'Failed to unregister avoidAreaChange:', e);
      }
      this.mainWindow = null;
    }
  }

  onForeground(): void {
    Logger.info(TAG, 'Ability onForeground');
  }

  onBackground(): void {
    Logger.info(TAG, 'Ability onBackground');
  }
}
