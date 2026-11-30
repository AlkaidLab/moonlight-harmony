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
 * 串流菜单管理器
 * 
 * 负责管理串流页面的菜单配置和业务逻辑
 * 与 Android GameMenu 功能对齐
 */
import { StreamingSession } from '../service/streaming/StreamingSession';
import { StreamViewModel } from '../viewmodel/StreamViewModel';
import { OptionPickerDialogConfig, OptionItem } from './dialogs/OptionPickerDialog';
import { Logger } from '../common/Logger';
import { ToastQueue } from '../utils/ToastQueue';
import { UsbForwardingService } from '../service/usbdriver/UsbForwardingService';
import { getTouchModeMenuTitle, TOUCH_MODE_MENU_OPTIONS } from './TouchModeMenuOptions';

// VirtualKey 统一定义在 CustomKeyTypes 中，此处 re-export 保持向后兼容
import { VirtualKey } from '../service/customkey/CustomKeyTypes';
export { VirtualKey } from '../service/customkey/CustomKeyTypes';

/**
 * 菜单操作回调
 */
export interface StreamMenuCallbacks {
  onResume: () => void;
  onDisconnect: () => void;
  onQuitGame: () => void;
  onTouchModeChanged: (mode: string) => void;
  onShowTouchModeMenu: () => void;
  onShowUsbForwardingMenu: () => void;
}

/**
 * 串流菜单管理器
 */
export class StreamMenuManager {
  private viewModel: StreamViewModel;
  private callbacks: StreamMenuCallbacks;

  constructor(viewModel: StreamViewModel, callbacks: StreamMenuCallbacks) {
    this.viewModel = viewModel;
    this.callbacks = callbacks;
  }

  /**
   * 获取串流会话
   */
  private getSession(): StreamingSession | null {
    return this.viewModel.getSession();
  }

  /**
   * 显示 Toast 提示
   */
  private showToast(message: string): void {
    try {
      ToastQueue.show({
        message: message,
        duration: 1500
      });
    } catch (e) {
      Logger.warn('StreamMenuManager', 'showToast failed:', e);
    }
  }

  /**
   * 获取触摸模式的中文名称
   */
  getTouchModeName(): string {
    return getTouchModeMenuTitle(this.viewModel.touchMode);
  }

  /**
   * 获取性能覆盖层状态描述
   */
  getPerformanceOverlayStatus(): string {
    if (!this.viewModel.showOverlay) {
      return '当前: 关闭';
    } else if (this.viewModel.overlayState.config.isLocked) {
      return '当前: 固定显示';
    } else {
      return '当前: 悬浮显示';
    }
  }

  /**
   * 获取 USB 直通状态行（串流菜单展示）
   */
  getUsbForwardingStatusLine(): string {
    const status = UsbForwardingService.getInstance().getStatus();
    switch (status.phase) {
      case 'disabled':
        return '手柄自动直通已关闭，可手动选择设备';
      case 'no-device':
        return '请选择 USB 设备';
      case 'starting':
        return `连接中: ${status.deviceName}`;
      case 'ready':
        return `已直通: ${status.deviceName}`;
      case 'error': {
        const brief = status.message.length > 36
          ? `${status.message.substring(0, 36)}…` : status.message;
        return `失败: ${brief}`;
      }
      default:
        return '请选择 USB 设备';
    }
  }

  getUsbForwardingMenuConfig(): OptionPickerDialogConfig {
    const service = UsbForwardingService.getInstance();
    const phase = service.getStatus().phase;
    const options: OptionItem[] = [];
    let subtitle = this.getUsbForwardingStatusLine();
    if (phase === 'ready' || phase === 'starting') {
      options.push({
        title: '停止直通',
        subtitle: '使用 U 盘时，请先在主机上安全弹出',
        value: 'stop'
      });
    } else {
      for (const item of service.listAvailableDevices()) {
        const device = item.device;
        const vid = device.vendorId.toString(16).padStart(4, '0');
        const pid = device.productId.toString(16).padStart(4, '0');
        options.push({
          title: item.name,
          subtitle: `${item.kind} · ${vid}:${pid} · USB ${device.busNum}-${device.devAddress}`,
          value: item.key
        });
      }
      if (options.length === 0) {
        subtitle = '没有可用的 USB 设备，连接后请重新打开';
      }
    }
    return {
      title: 'USB 直通主机',
      subtitle: subtitle,
      options: options,
      onSelect: (option: OptionItem): void => {
        if (option.value === 'stop') {
          service.stopForwardingFromMenu();
          this.showToast('已停止 USB 直通');
          return;
        }
        service.startForwardingFromMenu(option.value as string).catch((err: Error): void => {
          this.showToast(`USB 直通失败：${err.message}`);
        });
      }
    };
  }

  /**
   * 获取主串流菜单配置
   */
  getStreamMenuConfig(): OptionPickerDialogConfig {
    const options: OptionItem[] = [
      {
        title: '🎮 继续游戏',
        subtitle: '关闭此菜单，继续串流',
        value: 'resume'
      },
      {
        title: '⎋ 发送 ESC',
        subtitle: '向远程发送 ESC 键',
        value: 'send_esc'
      },
      {
        title: '⊞ 发送 Win',
        subtitle: '打开/关闭 Windows 开始菜单',
        value: 'send_win'
      },
      {
        title: '🌈 切换 HDR',
        subtitle: '发送 Win+Alt+B 切换 HDR',
        value: 'toggle_hdr'
      },
      {
        title: '⌨️ 打开主机键盘',
        subtitle: '发送 Win+Ctrl+O 呼出系统键盘',
        value: 'host_keyboard'
      },
      {
        title: `👆 切换触摸模式`,
        subtitle: `当前: ${this.getTouchModeName()}`,
        value: 'touch_mode'
      },
      {
        title: this.viewModel.showOverlay ? '📊 隐藏性能监控' : '📊 显示性能监控',
        subtitle: this.getPerformanceOverlayStatus(),
        value: 'toggle_overlay'
      },
      {
        title: this.viewModel.showController ? '🎮 隐藏虚拟按键' : '🎮 显示虚拟按键',
        subtitle: '切换屏幕虚拟控制器',
        value: 'toggle_controller'
      },
      {
        title: '🔌 USB 直通主机',
        subtitle: this.getUsbForwardingStatusLine(),
        value: 'usb_forwarding'
      },
      {
        title: '🔌 断开连接',
        subtitle: '结束串流但保持游戏运行',
        value: 'disconnect'
      },
      {
        title: '🚪 退出游戏',
        subtitle: '关闭远程游戏并返回',
        value: 'quit_game'
      }
    ];

    return {
      title: '🍥 串流菜单',
      subtitle: '按返回键可再次打开此菜单',
      options: options,
      selectedValue: '',
      onSelect: (option: OptionItem) => {
        this.handleMainMenuSelect(option);
      }
    };
  }

  /**
   * 处理主菜单选择
   */
  private handleMainMenuSelect(option: OptionItem): void {
    const session = this.getSession();

    switch (option.value) {
      case 'resume':
        this.callbacks.onResume();
        break;
      case 'send_esc':
        session?.sendKeys([VirtualKey.VK_ESCAPE]);
        this.showToast('已发送 ESC');
        break;
      case 'send_win':
        session?.sendKeys([VirtualKey.VK_LWIN]);
        this.showToast('已发送 Win');
        break;
      case 'toggle_hdr':
        session?.sendKeys([VirtualKey.VK_LWIN, VirtualKey.VK_MENU, VirtualKey.VK_B]);
        this.showToast('已发送 Win+Alt+B');
        break;
      case 'host_keyboard':
        session?.sendKeys([VirtualKey.VK_LWIN, VirtualKey.VK_CONTROL, VirtualKey.VK_O]);
        this.showToast('已发送 Win+Ctrl+O');
        break;
      case 'touch_mode':
        this.callbacks.onShowTouchModeMenu();
        break;
      case 'toggle_overlay':
        this.viewModel.toggleOverlay();
        break;
      case 'toggle_controller':
        this.viewModel.toggleController();
        break;
      case 'usb_forwarding':
        this.callbacks.onShowUsbForwardingMenu();
        break;
      case 'disconnect':
        this.callbacks.onDisconnect();
        break;
      case 'quit_game':
        this.callbacks.onQuitGame();
        break;
    }
  }

  /**
   * 获取触摸模式子菜单配置
   */
  getTouchModeMenuConfig(): OptionPickerDialogConfig {
    const currentMode = this.viewModel.touchMode;

    const options: OptionItem[] = TOUCH_MODE_MENU_OPTIONS.map((mode): OptionItem => {
      return {
        title: currentMode === mode.key ? '✓ ' + mode.title : '  ' + mode.title,
        subtitle: mode.subtitle,
        value: mode.key
      };
    });
    options.push({
        title: '🖱️ 切换远程鼠标指针',
        subtitle: '发送 Ctrl+Alt+Shift+N 切换鼠标',
        value: 'toggle_remote_mouse'
      });

    return {
      title: '👆 选择触摸模式',
      subtitle: `当前: ${this.getTouchModeName()}`,
      options: options,
      selectedValue: this.viewModel.touchMode,
      onSelect: (option: OptionItem) => {
        this.handleTouchModeSelect(option);
      }
    };
  }

  /**
   * 处理触摸模式选择
   */
  private handleTouchModeSelect(option: OptionItem): void {
    if (option.value === 'toggle_remote_mouse') {
      const session = this.getSession();
      session?.sendKeys([VirtualKey.VK_CONTROL, VirtualKey.VK_MENU, VirtualKey.VK_SHIFT, VirtualKey.VK_N]);
      this.showToast('已发送切换远程鼠标指针');
    } else {
      this.callbacks.onTouchModeChanged(option.value as string);
      this.showToast(`已切换到${this.getTouchModeName()}`);
    }
  }
}
