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
import { getTouchModeMenuOptions, getTouchModeMenuTitle } from './TouchModeMenuOptions';

// VirtualKey 统一定义在 CustomKeyTypes 中，此处 re-export 保持向后兼容
import { VirtualKey } from '../service/customkey/CustomKeyTypes';
import { Str } from '../common/Str';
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
      return Str.get($r('app.string.stream_overlay_off'));
    } else if (this.viewModel.overlayState.config.isLocked) {
      return Str.get($r('app.string.stream_overlay_pinned'));
    } else {
      return Str.get($r('app.string.stream_overlay_floating'));
    }
  }

  /**
   * 获取 USB 直通状态行（串流菜单展示）
   */
  getUsbForwardingStatusLine(): string {
    const status = UsbForwardingService.getInstance().getStatus();
    switch (status.phase) {
      case 'disabled':
        return Str.get($r('app.string.stream_usb_auto_off'));
      case 'no-device':
        return Str.get($r('app.string.stream_usb_choose'));
      case 'starting':
        return Str.get($r('app.string.stream_usb_connecting'), status.deviceName);
      case 'ready':
        return Str.get($r('app.string.stream_usb_ready'), status.deviceName);
      case 'error': {
        const brief = status.message.length > 100
          ? `${status.message.substring(0, 100)}…` : status.message;
        return Str.get($r('app.string.stream_usb_error'), brief);
      }
      default:
        return Str.get($r('app.string.stream_usb_choose'));
    }
  }

  getUsbForwardingMenuConfig(): OptionPickerDialogConfig {
    const service = UsbForwardingService.getInstance();
    const phase = service.getStatus().phase;
    const options: OptionItem[] = [];
    let subtitle = this.getUsbForwardingStatusLine();
    if (phase === 'ready' || phase === 'starting') {
      options.push({
        title: Str.get($r('app.string.stream_usb_stop')),
        subtitle: Str.get($r('app.string.stream_usb_stop_desc')),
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
        subtitle = Str.get($r('app.string.stream_usb_none'));
      }
    }
    return {
      title: Str.get($r('app.string.stream_usb_title')),
      subtitle: subtitle,
      options: options,
      onSelect: (option: OptionItem): void => {
        if (option.value === 'stop') {
          service.stopForwardingFromMenu();
          this.showToast(Str.get($r('app.string.stream_usb_stopped')));
          return;
        }
        service.startForwardingFromMenu(option.value as string).catch((err: Error): void => {
          this.showToast(Str.get($r('app.string.stream_usb_failed'), err.message));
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
        title: Str.get($r('app.string.stream_menu_continue')),
        subtitle: Str.get($r('app.string.stream_menu_continue_desc')),
        value: 'resume'
      },
      {
        title: Str.get($r('app.string.stream_menu_esc')),
        subtitle: Str.get($r('app.string.stream_menu_esc_desc')),
        value: 'send_esc'
      },
      {
        title: Str.get($r('app.string.stream_menu_win')),
        subtitle: Str.get($r('app.string.stream_menu_win_desc')),
        value: 'send_win'
      },
      {
        title: Str.get($r('app.string.stream_menu_hdr')),
        subtitle: Str.get($r('app.string.stream_menu_hdr_desc')),
        value: 'toggle_hdr'
      },
      {
        title: Str.get($r('app.string.stream_menu_osk')),
        subtitle: Str.get($r('app.string.stream_menu_osk_desc')),
        value: 'host_keyboard'
      },
      {
        title: Str.get($r('app.string.stream_menu_touch')),
        subtitle: Str.get($r('app.string.stream_now'), this.getTouchModeName()),
        value: 'touch_mode'
      },
      {
        title: this.viewModel.showOverlay ? Str.get($r('app.string.stream_menu_overlay_hide')) : Str.get($r('app.string.stream_menu_overlay_show')),
        subtitle: this.getPerformanceOverlayStatus(),
        value: 'toggle_overlay'
      },
      {
        title: this.viewModel.showController ? Str.get($r('app.string.stream_menu_controller_hide')) : Str.get($r('app.string.stream_menu_controller_show')),
        subtitle: Str.get($r('app.string.stream_menu_controller_desc')),
        value: 'toggle_controller'
      },
      {
        title: Str.get($r('app.string.stream_menu_usb')),
        subtitle: this.getUsbForwardingStatusLine(),
        value: 'usb_forwarding'
      },
      {
        title: Str.get($r('app.string.stream_menu_disconnect')),
        subtitle: Str.get($r('app.string.stream_menu_disconnect_desc')),
        value: 'disconnect'
      },
      {
        title: Str.get($r('app.string.stream_menu_quit')),
        subtitle: Str.get($r('app.string.stream_menu_quit_desc')),
        value: 'quit_game'
      }
    ];

    return {
      title: Str.get($r('app.string.stream_menu_title')),
      subtitle: Str.get($r('app.string.stream_menu_desc')),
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
        this.showToast(Str.get($r('app.string.stream_sent_esc')));
        break;
      case 'send_win':
        session?.sendKeys([VirtualKey.VK_LWIN]);
        this.showToast(Str.get($r('app.string.stream_sent_win')));
        break;
      case 'toggle_hdr':
        session?.sendKeys([VirtualKey.VK_LWIN, VirtualKey.VK_MENU, VirtualKey.VK_B]);
        this.showToast(Str.get($r('app.string.stream_sent_hdr')));
        break;
      case 'host_keyboard':
        session?.sendKeys([VirtualKey.VK_LWIN, VirtualKey.VK_CONTROL, VirtualKey.VK_O]);
        this.showToast(Str.get($r('app.string.stream_sent_osk')));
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

    const options: OptionItem[] = getTouchModeMenuOptions().map((mode): OptionItem => {
      return {
        title: currentMode === mode.key ? '✓ ' + mode.title : '  ' + mode.title,
        subtitle: mode.subtitle,
        value: mode.key
      };
    });
    options.push({
        title: Str.get($r('app.string.stream_menu_cursor')),
        subtitle: Str.get($r('app.string.stream_menu_cursor_desc')),
        value: 'toggle_remote_mouse'
      });

    return {
      title: Str.get($r('app.string.stream_menu_touch_choose')),
      subtitle: Str.get($r('app.string.stream_now'), this.getTouchModeName()),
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
      this.showToast(Str.get($r('app.string.stream_sent_cursor')));
    } else {
      this.callbacks.onTouchModeChanged(option.value as string);
      this.showToast(Str.get($r('app.string.stream_switched_to_mode'), this.getTouchModeName()));
    }
  }
}
