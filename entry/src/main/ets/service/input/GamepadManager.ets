/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { inputDevice } from '@kit.InputKit';
import {
  UsbDriverService, UsbDriverListener, AbstractController, ButtonFlags,
  ControllerCapabilities, KnownUsbGamepadInfo, DualSenseController
} from '../usbdriver/index';
import {
  gameControllerService, 
  GameControllerDeviceInfo 
} from './GameControllerService';
import { SettingsService, SettingsKeys } from '../SettingsService';
import { PreferencesUtil } from '../../utils/PreferencesUtil';
import { DeviceSensorService, LI_MOTION_TYPE_ACCEL, LI_MOTION_TYPE_GYRO } from './DeviceSensorService';
import { GyroAssistService } from './GyroAssistService';
import { MoonBridge, Ds5HapticsIrV2Frame, AdaptiveTriggersFrame,
  TOUCH_EVENT_DOWN, TOUCH_EVENT_MOVE, TOUCH_EVENT_UP, TOUCH_EVENT_CANCEL,
  LI_BATTERY_STATE_UNKNOWN, LI_BATTERY_STATE_DISCHARGING, LI_BATTERY_STATE_CHARGING,
  LI_BATTERY_STATE_NOT_CHARGING, LI_BATTERY_STATE_FULL, LI_BATTERY_PERCENTAGE_UNKNOWN
} from '../streaming/MoonBridge';
import { MouseEmulationService, MouseEmulationCallback } from './MouseEmulationService';
import { GamepadVibrationService } from './GamepadVibrationService';
import { AudioHapticFrameFlag } from '../AudioHapticFrame';
import {
  AxisType, GamepadState, GamepadInfo, GamepadInputListener, DeviceBusType,
  MoonlightButton, GCButton2313Action, GCButton2313ActionCallback,
  MoonlightControllerType, VendorId, ProductId,
  AXIS_MAX, TRIGGER_MAX, SPECIAL_KEYCODE_MIN, SPECIAL_KEYCODE_MAX,
  buttonMap, gcButtonMap, GAMEPAD_NAME_KEYWORDS, NON_GAMEPAD_KEYWORDS, isNonGamepadByName,
  hasStrongNonGamepadKeyword
} from './GamepadTypes';
import { Logger } from '../../common/Logger';

// 重新导出公共类型，保持向后兼容
export {
  GamepadState, GamepadInfo, GamepadInputListener, DeviceBusType,
  MoonlightButton, GCButton2313Action, GCButton2313ActionCallback,
  MoonlightControllerType
} from './GamepadTypes';
export { MouseEmulationCallback } from './MouseEmulationService';

/** 一次串流持有一条输出通道，ISO 写入失败后仍可接收主机的 PCM。 */
export interface Ds5PcmSession {
  push: (slot: number, sequence: number, flags: number, data: ArrayBuffer) => void;
  close: () => void;
}

// ==================== 手柄输入管理器 ====================

/**
 * 手柄输入管理器
 * 
 * 优先使用 Game Controller Kit (API 21+) 提供统一的 USB/蓝牙手柄支持
 * 如果不可用则回退到 InputKit + USB 驱动方案
 */
export class GamepadManager implements UsbDriverListener {
  private static instance: GamepadManager;
  private static readonly DEBUG = false;
  private static readonly MAX_CONTROLLERS = 4;
  
  // 监听器
  private listener: GamepadInputListener | null = null;
  /** 当前 listener 已收到连接通知的设备 Key，避免初始化即时上报 + 补发已连接设备造成重复 Toast */
  private notifiedConnectionKeys = new Set<string>();
  
  // 通用状态
  private connectedDevices = new Map<number, string>();
  private deviceStates = new Map<number, GamepadState>();
  private deviceInfoMap = new Map<number, GamepadInfo>();
  
  // USB 驱动服务
  private usbDriverService: UsbDriverService;
  
  // Game Controller Kit 状态
  private useGameControllerKit = false;
  /** USB 驱动是否已启用（混合模式：GCK 处理蓝牙，UsbDriver 处理 USB 震动/附加功能） */
  private useUsbDriverMode = false;
  /** 输入模式是否已确定（loadUsbDriverSetting 异步完成后置 true）。
   *  在此之前 setListener 不应扫描/通知设备，避免传统路径与 GCK 竞争产生幽灵手柄。 */
  private modeInitialized = false;
  private gcDeviceIdToSlot = new Map<string, number>();
  private gcDeviceStates = new Map<string, GamepadState>();
  private gcPhysicalAddressToDeviceId = new Map<string, string>();  // 物理地址→主设备ID，用于去重同一物理手柄的多个HID接口
  private gcDeviceInfoCache = new Map<string, GameControllerDeviceInfo>();  // 设备信息缓存，用于后备去重
  /** 异步 GCK 设备校验的连接代次，防止断开后旧校验重新注册设备。 */
  private gcDeviceConnectionGenerations = new Map<string, number>();
  /** 管理器生命周期代次，防止 cleanup/模式切换后的旧校验写回状态。 */
  private gcLifecycleGeneration: number = 0;
  private usbControllerIdToGcDeviceId = new Map<number, string>();  // USB controllerId→同一物理设备的 GCK deviceId
  private usbControllerIdToSlot = new Map<number, number>();  // USB controllerId→串流槽位，供高频 IMU 路由
  
  // 槽位管理（统一 GC Kit、InputKit 和 USB 驱动的槽位分配）
  private deviceKeyToSlot = new Map<string, number>();
  private slotOccupied = [false, false, false, false];
  private controllerIdToDeviceKey = new Map<number, string>();
  private usbDeviceKeyToId = new Map<string, number>();
  
  // 设备传感器回退
  private deviceSensorService: DeviceSensorService;
  private sensorFallbackEnabled = false;  // 用户设置：是否启用设备传感器回退
  private gamepadMotionSensorsEnabled = true;  // 用户设置：是否启用手柄运动传感器
  private usingDeviceSensorFallback = false;  // 当前是否正在使用设备传感器回退
  
  // 传感器数据发送回调（由 StreamingSession 设置）
  private sensorDataCallback: ((controllerNumber: number, motionType: number, x: number, y: number, z: number) => void) | null = null;

  /** 控制器触摸板原生触点回调（由 StreamingSession 设置，发送 SS_CONTROLLER_TOUCH） */
  private controllerTouchCallback: ((controllerNumber: number, eventType: number,
    pointerId: number, x: number, y: number, pressure: number) => void) | null = null;
  /** 控制器电池状态回调（由 StreamingSession 设置，发送 SS_CONTROLLER_BATTERY） */
  private controllerBatteryCallback: ((controllerNumber: number,
    batteryState: number, batteryPercentage: number) => void) | null = null;
  /** 触点状态缓存：key = slot*2+pointIndex → [active, x, y]，用于计算 down/move/up 转换 */
  private touchPointStates = new Map<number, [boolean, number, number]>();
  /** 主机当前请求的物理手柄传感器，key 为 "controllerNumber:motionType"。 */
  private requestedPhysicalMotion = new Set<string>();

  // 触摸板鼠标模拟
  private touchpadMouseEnabled: boolean = false;
  private touchpadLastX: number = -1;
  private touchpadLastY: number = -1;
  private touchpadMouseCallback: ((deltaX: number, deltaY: number) => void) | null = null;
  // 触摸板灵敏度：原始坐标差值 → 鼠标像素的缩放系数
  private static readonly TOUCHPAD_SENSITIVITY: number = 0.5;

  // 2313 自定义动作设置
  private gcButton2313Action: GCButton2313Action = 'guide';
  private gcButton2313ActionCallback: GCButton2313ActionCallback | null = null;
  
  // ==================== 解耦的子服务 ====================
  /** 鼠标模拟服务（从本类解耦） */
  private mouseEmulationService: MouseEmulationService;
  /** 震动处理服务（从本类解耦） */
  private vibrationService: GamepadVibrationService;
  
  // ==================== 通道级D-pad去重 ====================
  /** GCK设备中已通过 Axis(DPAD) 通道提供D-pad数据的设备集合。
   *  当 Axis 通道活跃时，Button/KeyEvent 通道的 D-pad 事件被静默丢弃 */
  private gcDpadAxisActive = new Set<string>();
  /** 传统模式中已通过 ABS_HAT0X/Y 轴提供D-pad数据的设备集合 */
  private dpadAxisActive = new Set<number>();

  // ==================== USB 设备移除防抖 ====================
  /** USB 设备移除的待执行定时器，用于防抖闪断式 disconnect/reconnect */
  private pendingRemovalTimers = new Map<number, number>();
  /** USB 驱动层设备移除防抖（按物理设备 Key 索引，与 GCK 路径的 deviceId 防抖独立） */
  private pendingUsbRemovalTimers = new Map<string, number>();
  /** 防抖延迟（ms）：USB 设备移除后等待此时间再真正清理 */
  private static readonly DEVICE_REMOVAL_DEBOUNCE_MS = 5000;

  /** GCK 轴事件合并：Android 一次 MotionEvent 含所有轴只发 1 包，我们按轴类型多次回调会发 N 包，此处合并为每 tick 每 slot 只通知一次 */
  private gcAxisFlushPending = new Set<number>();
  private gcAxisFlushTimerId: number = -1;
  
  // ==================== 长按 Start → 返回菜单 ====================
  /** Start 按键按下的时间戳 (ms)，0 表示未按下 */
  private startKeyDownTime: number = 0;
  /** 长按 Start 的阈值 (ms)，对齐 Android START_DOWN_TIME_MOUSE_MODE_MS */
  private static readonly START_LONG_PRESS_MS = 750;
  /** 是否启用长按 Start 显示返回菜单（由设置控制） */
  private enableStartKeyMenu = true;
  /** 长按 Start 显示菜单的回调 */
  private showGameMenuCallback: (() => void) | null = null;

  // ==================== 摇杆/扳机死区 ====================
  /** 摇杆径向死区半径 (0.0~1.0)，对齐 Android handleDeadZone */
  private stickDeadzone: number = 0.07;
  /** 扳机死区 (0.0~1.0)，对齐 Android triggerDeadzone */
  private static readonly TRIGGER_DEADZONE: number = 0.13;

  /**
   * Start 长按检测（handleGCButtonEvent 和 handleKeyEvent 共用）
   * @returns true 表示长按已触发，调用方应吐掉此次按键释放
   */
  private handleStartLongPress(isPressed: boolean): boolean {
    if (isPressed) {
      this.startKeyDownTime = Date.now();
    } else if (this.startKeyDownTime > 0) {
      const pressDuration = Date.now() - this.startKeyDownTime;
      this.startKeyDownTime = 0;
      if (pressDuration > GamepadManager.START_LONG_PRESS_MS && this.enableStartKeyMenu) {
        this.showGameMenuCallback?.();
        return true;
      }
    }
    return false;
  }
  
  private constructor() {
    this.usbDriverService = UsbDriverService.getInstance();
    this.deviceSensorService = DeviceSensorService.getInstance();
    this.mouseEmulationService = new MouseEmulationService();
    this.vibrationService = new GamepadVibrationService(
      this.usbDriverService,
      (controller: AbstractController) => this.getUsbControllerSlot(controller)
    );
    this.loadGCButtonMappingSettings();
    this.loadSensorSettings();
    this.loadUsbDriverSetting();
    this.loadStartKeyMenuSetting();
    this.loadTouchpadMouseSetting();
    this.loadDeadzoneSetting();
  }

  /**
   * 加载 USB 驱动设置并决定输入模式
   * 
   * 三种模式：
   * 1. 纯 GCK 模式（默认）：仅使用 Game Controller Kit，支持 USB + 蓝牙手柄
   * 2. 混合模式（USB_DRIVER_ENABLED=true）：GCK 处理输入 + USB 驱动提供震动/LED
   * 3. 强制 USB 模式（FORCE_USB_DRIVER_ONLY=true）：禁用 GCK，USB 驱动接管全部功能
   * 
   * 优先级：FORCE_USB_DRIVER_ONLY > USB_DRIVER_ENABLED > 默认 GCK
   */
  private loadUsbDriverSetting(): void {
    Promise.all([
      PreferencesUtil.get<boolean>(SettingsKeys.USB_DRIVER_ENABLED, false),
      PreferencesUtil.get<boolean>(SettingsKeys.FORCE_USB_DRIVER_ONLY, false)
    ]).then((results: boolean[]) => {
      const usbEnabled = results[0];
      const forceUsbOnly = results[1];
      
      if (forceUsbOnly) {
        // 模式 3：强制纯 USB 驱动模式（不启动 GCK）
        Logger.info('GamepadManager', '[GAMEPAD] 强制 USB 驱动模式：跳过 GCK，USB 驱动接管全部输入');
        this.useGameControllerKit = false;
        this.useUsbDriverMode = true;
        this.initializeDeviceListener();
        this.initializeUsbDriver();
      } else {
        // 始终优先尝试 GCK（为蓝牙手柄提供完整轴数据支持）
        this.initializeGameControllerKit();
        
        if (usbEnabled && this.useGameControllerKit) {
          // 模式 2：混合模式 - GCK 处理所有手柄输入，USB 驱动提供震动/LED
          Logger.info('GamepadManager', '[GAMEPAD] 混合模式：GCK(输入) + USB驱动(震动/高级功能)');
          this.useUsbDriverMode = true;
          this.initializeUsbDriver();
        } else if (usbEnabled && !this.useGameControllerKit) {
          // GCK 不可用，回退到纯 USB 驱动
          Logger.info('GamepadManager', '[GAMEPAD] GCK 不可用，回退到纯 USB 驱动 + InputKit 模式');
          this.useUsbDriverMode = true;
          this.initializeDeviceListener();
          this.initializeUsbDriver();
        } else if (!this.useGameControllerKit) {
          // GCK 不可用且 USB 驱动未启用
          Logger.info('GamepadManager', '[GAMEPAD] GCK 不可用，使用 InputKit 传统模式');
          this.initializeDeviceListener();
        }
        // else: 模式 1 - 纯 GCK 模式（默认）
      }

      this.modeInitialized = true;
      Logger.info('GamepadManager', `[GAMEPAD] 最终输入模式: ${this.getInputModeDescription()}`);
      this.notifyListenerOfExistingDevices();
    }).catch(() => {
      // 读取设置失败，使用默认行为（尝试 GCK）
      this.initializeGameControllerKit();
      if (!this.useGameControllerKit) {
        this.initializeDeviceListener();
      }
      this.modeInitialized = true;
      this.notifyListenerOfExistingDevices();
    });
  }

  /**
   * 加载长按 Start 键显示返回菜单的设置
   */
  private async loadStartKeyMenuSetting(): Promise<void> {
    try {
      this.enableStartKeyMenu = await PreferencesUtil.get<boolean>(SettingsKeys.ENABLE_START_KEY_MENU, true);
    } catch (e) {
      this.enableStartKeyMenu = true;
    }
  }

  /**
   * 设置长按 Start 键显示返回菜单的回调
   */
  setShowGameMenuCallback(callback: (() => void) | null): void {
    this.showGameMenuCallback = callback;
  }
  
  static getInstance(): GamepadManager {
    if (!GamepadManager.instance) {
      GamepadManager.instance = new GamepadManager();
    }
    return GamepadManager.instance;
  }

  /**
   * 加载 Game Controller Kit 按键映射设置
   * 根据用户设置动态调整 2313 兼容键的动作
   */
  private async loadGCButtonMappingSettings(): Promise<void> {
    try {
      const action = await PreferencesUtil.get<string>(SettingsKeys.GC_BUTTON_HOME_MAPPING, 'guide');
      this.updateGCButton2313Action(action as GCButton2313Action);
    } catch (e) {
      this.updateGCButton2313Action('guide');
    }
  }

  /**
   * 设置 2313 兼容键的自定义动作回调
   * @param callback 回调接口，包含各种自定义动作的处理函数
   */
  setGCButton2313ActionCallback(callback: GCButton2313ActionCallback | null): void {
    this.gcButton2313ActionCallback = callback;
  }

  /**
   * 更新 2313 兼容键动作
   * @param action 动作类型
   */
  updateGCButton2313Action(action: GCButton2313Action): void {
    this.gcButton2313Action = action;

    // 对于按键映射类型，更新 gcButtonMap
    switch (action) {
      case 'guide':
        gcButtonMap.set(2313, MoonlightButton.SPECIAL);  // 映射为 Guide/Home/Mode
        break;
      case 'select':
        gcButtonMap.set(2313, MoonlightButton.BACK);  // 映射为 Select/Back
        break;
      default:
        // 自定义动作时，从映射表中移除 2313（在按键处理中单独处理）
        gcButtonMap.delete(2313);
        break;
    }
  }

  /**
   * 处理 2313 兼容键自定义动作
   * @returns true 如果动作已处理（不需要发送按键），false 如果需要正常发送按键
   */
  private handleGCButton2313Action(): boolean {
    switch (this.gcButton2313Action) {
      case 'toggle_mouse':
        this.toggleMouseEmulation();
        this.gcButton2313ActionCallback?.onToggleMouse?.();
        return true;
      case 'toggle_perf':
        this.gcButton2313ActionCallback?.onTogglePerf?.();
        return true;
      case 'show_menu':
        this.gcButton2313ActionCallback?.onShowMenu?.();
        return true;
      case 'none':
        return true;  // 不做任何操作，也不发送按键
      default:
        return false;  // guide/select 通过映射表处理
    }
  }
  
  /**
   * 初始化 Game Controller Kit (API 21+)
   * 优先使用系统级 API 提供统一的 USB/蓝牙手柄支持
   */
  private initializeGameControllerKit(): void {
    if (!gameControllerService.isAvailable()) {
      Logger.info('GamepadManager', '[GAMEPAD] Game Controller Kit 不可用，使用传统输入方案');
      this.fallbackToLegacyInput();
      return;
    }
    
    Logger.info('GamepadManager', '[GAMEPAD] Game Controller Kit 可用，初始化中...');
    
    if (!gameControllerService.init()) {
      Logger.warn('GamepadManager', '[GAMEPAD] Game Controller Kit 初始化失败，回退到传统方案');
      this.fallbackToLegacyInput();
      return;
    }
    
    this.useGameControllerKit = true;
    
    // 清理初始化竞争窗口内可能残留的传统设备状态
    // （setListener 在 modeInitialized 之前就被调用了，虽然我们阻止了扫描，
    //   仍需防范 handleKeyEvent 动态注册的幽灵设备）
    if (this.connectedDevices.size > 0) {
      Logger.info('GamepadManager', `[GAMEPAD] 清理 ${this.connectedDevices.size} 个竞争期间注册的传统设备`);
      this.connectedDevices.forEach((name, deviceId) => {
        this.notifyGamepadDisconnectedByKey(this.getConnectionNotificationKey(deviceId), this.getControllerSlot(deviceId));
      });
      this.notifiedConnectionKeys.clear();
      this.connectedDevices.clear();
      this.deviceStates.clear();
      this.deviceInfoMap.clear();
      this.dpadAxisActive.clear();
    }
    
    this.setupGCCallbacks();
    gameControllerService.startMonitor();
    Logger.info('GamepadManager', '[GAMEPAD] Game Controller Kit 初始化成功');
  }
  
  /**
   * 设置 Game Controller Kit 回调
   */
  private setupGCCallbacks(): void {
    gameControllerService.setCallbacks({
      device: (id, connected, info) => this.handleGCDeviceChange(id, connected, info),
      button: (id, code, pressed) => this.handleGCButtonEvent(id, code, pressed),
      axis: (id, type, x, y) => this.handleGCAxisEvent(id, type, x, y),
      mappingChanged: () => this.refreshClickSlots()
    });
  }
  
  /**
   * 回退到传统输入方案
   * 仅标记模式切换，不启动驱动服务（由 loadUsbDriverSetting 统一管理）
   */
  private fallbackToLegacyInput(): void {
    this.useGameControllerKit = false;
  }
  
  /**
   * 强制切换到 USB 驱动模式
   * 用于用户手动接管或 Game Controller Kit 有问题时
   * @returns 是否切换成功
   */
  async forceUsbDriverMode(): Promise<boolean> {
    Logger.info('GamepadManager', '[GAMEPAD] 用户请求强制切换到 USB 驱动模式');
    
    // 如果已经在纯传统模式，直接返回
    if (!this.useGameControllerKit) {
      Logger.info('GamepadManager', '[GAMEPAD] 当前已是 USB 驱动模式');
      return true;
    }

    this.invalidateAllGCRegistrations();

    // 停止 Game Controller Kit
    try {
      gameControllerService.stopMonitor();
      gameControllerService.setCallbacks(null);
      
      // 清理 GC Kit 相关状态
      // 先通知所有 GC Kit 设备断开，并释放槽位
      this.gcDeviceIdToSlot.forEach((slot, deviceId) => {
        this.notifyGamepadDisconnectedByKey(`gc_${deviceId}`, slot);
        // 释放 slotOccupied，防止后续 USB 设备无法分配到该槽位
        this.slotOccupied[slot] = false;
      });
      this.gcDeviceIdToSlot.clear();
      this.clickSlots.clear();
      this.gcDeviceStates.clear();
      this.gcDpadAxisActive.clear();
      this.gcAxisFlushPending.clear();
      this.gcPhysicalAddressToDeviceId.clear();
      this.gcDeviceInfoCache.clear();
      this.usbControllerIdToGcDeviceId.clear();
      this.usbControllerIdToSlot.clear();
      
      Logger.info('GamepadManager', '[GAMEPAD] Game Controller Kit 已停止');
    } catch (err) {
      Logger.error('GamepadManager', '[GAMEPAD] 停止 Game Controller Kit 失败:', err);
    }
    
    // 如果是混合模式，USB 驱动已在运行，只需切到纯传统模式
    // 清理混合模式下仅用于震动的 USB 记录，让它们重新注册为输入设备
    const wasHybridMode = this.useUsbDriverMode;
    if (wasHybridMode) {
      this.usbDeviceKeyToId.clear();
      this.controllerIdToDeviceKey.clear();
    }
    
    // 切换到纯传统模式
    this.useGameControllerKit = false;
    this.useUsbDriverMode = true;
    this.initializeDeviceListener();
    
    // 如果 USB 驱动尚未运行（此前是纯 GCK 模式），启动它
    if (!wasHybridMode) {
      this.initializeUsbDriver();
    }
    
    // 持久化状态，下次串流启动时自动使用强制 USB 驱动模式
    Promise.all([
      PreferencesUtil.put(SettingsKeys.USB_DRIVER_ENABLED, true),
      PreferencesUtil.put(SettingsKeys.FORCE_USB_DRIVER_ONLY, true)
    ]).catch((err: Error) => {
      Logger.error('GamepadManager', '[GAMEPAD] 持久化 USB 驱动设置失败:', err);
    });
    
    Logger.info('GamepadManager', '[GAMEPAD] 已切换到纯 USB 驱动模式（已保存设置）');
    return true;
  }
  
  /**
   * 检查当前是否使用 Game Controller Kit
   * @returns true 表示使用 Game Controller Kit，false 表示使用 USB 驱动
   */
  isUsingGameControllerKit(): boolean {
    return this.useGameControllerKit;
  }

  /**
   * 是否有活跃的 GCK 手柄连接
   * 用于判断 D-pad 2012-2015 事件是否需要过滤
   * 仅当 GCK 已启用 且 有手柄实际连接时返回 true
   */
  hasActiveGcGamepad(): boolean {
    return this.useGameControllerKit && this.gcDeviceIdToSlot.size > 0;
  }

  // ==================== 鼠标模拟（委托 MouseEmulationService） ====================

  /** 设置鼠标模拟回调（由 StreamPage 调用） */
  setMouseEmulationCallback(callback: MouseEmulationCallback | null): void {
    this.mouseEmulationService.setCallback(callback);
  }

  /** 切换鼠标模拟模式 */
  toggleMouseEmulation(): void {
    this.mouseEmulationService.toggle();
  }

  /** 当前是否处于鼠标模拟模式 */
  isMouseEmulationActive(): boolean {
    return this.mouseEmulationService.isActive();
  }

  /**
   * 重新加载所有设置（串流开始时调用）
   * 
   * GamepadManager 是单例，构造函数里的设置加载仅执行一次。
   * 用户在设置页修改后需要手动同步，否则设置不会生效。
   */
  async reloadSettings(): Promise<void> {
    await Promise.all([
      this.loadStartKeyMenuSetting(),
      this.loadGCButtonMappingSettings(),
      this.loadSensorSettings(),
      this.loadDeadzoneSetting()
    ]);
    // 注意：USB_DRIVER_ENABLED 和 FORCE_USB_DRIVER_ONLY 不在这里重新加载，因为切换需要完全重初始化手柄驱动
  }

  /**
   * 手柄状态拦截：鼠标模拟时委托给 MouseEmulationService
   * @returns true 表示已拦截（鼠标模拟模式），false 表示正常手柄处理
   */
  private interceptForMouseEmulation(slot: number, state: GamepadState): boolean {
    return this.mouseEmulationService.intercept(state, () => {
      if (this.listener) {
        this.listener.onGamepadInput(slot, this.createEmptyState());
      }
    });
  }

  /**
   * 重新挂载输入回调
   * 
   * 当手柄测试页面临时接管了底层服务的回调/监听器后，
   * 退出测试页面时应调用此方法将回调恢复给 GamepadManager，
   * 避免串流时手柄输入丢失。
   */
  reattachInputCallbacks(): void {
    Logger.info('GamepadManager', '[GAMEPAD] 重新挂载输入回调');

    if (this.useGameControllerKit) {
      // GC Kit 模式：重新设置回调并确保监听运行中
      this.setupGCCallbacks();
      gameControllerService.startMonitor();
      Logger.info('GamepadManager', '[GAMEPAD] GC Kit 回调已恢复');
      
      // 混合模式：同时恢复 USB 驱动（用于震动）
      if (this.useUsbDriverMode) {
        this.usbDriverService.setListener(this);
        this.usbDriverService.start();
        Logger.info('GamepadManager', '[GAMEPAD] USB 驱动 listener 已恢复（混合模式-震动）');
      }
    } else {
      // 传统模式：重新设置 USB 驱动 listener 并确保驱动运行中
      this.usbDriverService.setListener(this);
      this.usbDriverService.start();
      Logger.info('GamepadManager', '[GAMEPAD] USB 驱动 listener 已恢复并重启');
    }
  }
  
  /**
   * 获取当前输入模式的描述
   */
  getInputModeDescription(): string {
    if (this.useGameControllerKit && this.useUsbDriverMode) {
      return 'Game Controller Kit + USB 驱动 (混合模式)';
    } else if (this.useGameControllerKit) {
      return 'Game Controller Kit (系统统一输入)';
    } else {
      return 'USB 驱动 (直接设备控制)';
    }
  }

  // ==================== 未识别 USB 手柄检测 ====================

  /** 上次检测时间（节流） */
  private lastUnhandledDetectAt: number = 0;
  /** 检测节流窗口（ms） */
  private static readonly UNHANDLED_DETECT_THROTTLE_MS: number = 30000;

  /**
   * 检测 USB 已插入但系统未识别的手柄
   * 判定原则（保守）：
   *   - 必须不在纯 USB 驱动模式（USB 驱动模式下手柄已被我们直接接管，无需提示）
   *   - 注意：混合模式下 USB 驱动仅接管震动，输入仍依赖 GCK，故仍需检测
   *   - 仅当存在已知 USB 手柄 (N>=1)，且系统当前活跃手柄数 (M)=0 时报告
   *     （M = GCK 槽位 + InputKit 已注册）
   *   - 蓝牙手柄不在 usbManager.getDevices() 中，自动排除（不导致误报）
   * @returns 未识别 USB 手柄列表，空数组表示无需提示
   */
  detectUnhandledUsbGamepads(): KnownUsbGamepadInfo[] {
    // 已是纯 USB 驱动模式：跳过（USB 驱动直接处理输入）
    if (!this.useGameControllerKit && this.useUsbDriverMode) {
      return [];
    }
    // 模式还未确定：跳过（避免与 GCK 初始化竞争）
    if (!this.modeInitialized) {
      return [];
    }

    const knownUsb = UsbDriverService.listKnownUsbGamepads();
    if (knownUsb.length === 0) {
      return [];
    }

    // 系统当前已识别的手柄数
    // 注意：混合模式下 USB 驱动只处理震动，不计入"系统已识别输入"
    const activeSystemCount =
      this.gcDeviceIdToSlot.size +
      this.connectedDevices.size;

    // 系统已识别 >= 1 → 视为正常工作（保守，不报告漏识别的另一只手柄以避免误报）
    if (activeSystemCount > 0) {
      return [];
    }

    return knownUsb;
  }

  /**
   * 节流版本的检测：30 秒内只返回一次结果
   */
  detectUnhandledUsbGamepadsThrottled(): KnownUsbGamepadInfo[] {
    const now = Date.now();
    if (now - this.lastUnhandledDetectAt < GamepadManager.UNHANDLED_DETECT_THROTTLE_MS) {
      return [];
    }
    const result = this.detectUnhandledUsbGamepads();
    if (result.length > 0) {
      this.lastUnhandledDetectAt = now;
    }
    return result;
  }
  
  /**
   * 初始化 USB 驱动
   */
  private async initializeUsbDriver(): Promise<void> {
    try {
      Logger.info('GamepadManager', '[GAMEPAD] 初始化 USB 驱动服务...');
      this.usbDriverService.setListener(this);
      await this.usbDriverService.start();
      Logger.info('GamepadManager', '[GAMEPAD] USB 驱动服务已启动');
    } catch (err) {
      Logger.error('GamepadManager', '[GAMEPAD] USB 驱动服务启动失败:', err);
    }
  }
  
  /**
   * 设置串流游戏震动
   * @param enabled 是否启用串流游戏震动反馈
   * @param strength 串流游戏震动强度 (0-200, 100=原始强度)
   * @param mode 震动模式：自动/仅手柄/仅设备/同时
   */
  setGameVibration(
    enabled: boolean,
    strength: number,
    mode: string
  ): void {
    this.vibrationService.setSettings(enabled, strength, mode);
  }

  /**
   * 设置输入监听器
   * 设置后会立即通知所有已连接的设备
   * 如果使用 Game Controller Kit 模式，会确保 GC Kit 回调已设置
   */
  setListener(listener: GamepadInputListener | null): void {
    const listenerChanged = this.listener !== listener;
    this.listener = listener;
    if (listenerChanged) {
      this.notifiedConnectionKeys.clear();
    }
    
    // 通知已连接的设备
    if (listener) {
      if (!this.modeInitialized) {
        // 输入模式尚未确定（loadUsbDriverSetting 异步初始化中）
        // 此时不扫描设备，避免传统路径与即将激活的 GCK 竞争产生幽灵手柄
        // 模式确定后 notifyListenerOfExistingDevices() 会自动补发通知
        Logger.info('GamepadManager', 'GamepadManager: 设置监听器（输入模式初始化中，稍后通知已连接设备）');
        return;
      }
      this.notifyListenerOfExistingDevices();
    }
  }

  /**
   * 获取传统/InputKit/USB 控制器的连接通知 Key。
   * 优先使用物理设备 Key（如 USB 的 VID:PID:bus:addr），没有时退回 controllerId。
   */
  private getConnectionNotificationKey(controllerId: number): string {
    return this.controllerIdToDeviceKey.get(controllerId) ?? `controller_${controllerId}`;
  }

  /**
   * 向当前 listener 发送连接通知（同一个 listener 生命周期内同一设备只通知一次）。
   * 解决 DDK/USB 初始化时 deviceAdded 已即时通知，随后 notifyListenerOfExistingDevices 又补发导致 Toast 重复的问题。
   */
  private notifyGamepadConnectedOnce(notificationKey: string, slot: number, name: string, controllerType: number): void {
    const listener = this.listener;
    if (!listener) return;
    if (this.notifiedConnectionKeys.has(notificationKey)) {
      Logger.info('GamepadManager', `[GAMEPAD] 跳过重复连接通知: ${name} (Key=${notificationKey}, Slot=${slot})`);
      return;
    }
    this.notifiedConnectionKeys.add(notificationKey);
    listener.onGamepadConnected(slot, name, controllerType);
  }

  /**
   * 发送断开通知并释放连接通知 Key，允许同一设备后续真正重连时再次提示。
   */
  private notifyGamepadDisconnectedByKey(notificationKey: string, slot: number): void {
    this.notifiedConnectionKeys.delete(notificationKey);
    this.listener?.onGamepadDisconnected(slot);
  }
  
  /**
   * 通知 listener 所有已连接的设备
   * 在 setListener 和 loadUsbDriverSetting 完成时调用
   */
  private notifyListenerOfExistingDevices(): void {
    const listener = this.listener;
    if (!listener) return;
    
    if (this.useGameControllerKit) {
        // Game Controller Kit 模式
        Logger.info('GamepadManager', `GamepadManager: 设置监听器 (Game Controller Kit 模式)`);
        
        // 确保 GC Kit 回调已设置（可能被测试页面清空）
        // 临时置空 listener 避免 rescan 期间触发重复通知
        this.listener = null;
        this.ensureGCKitCallbacks();
        this.listener = listener;
        
        // 统一通知所有已连接的 Game Controller Kit 设备（仅此一处通知，按槽位去重）
        const devices = gameControllerService.getAllDevices();
        const notifiedSlots = new Set<number>();
        for (const device of devices) {
          if (!this.gcDeviceIdToSlot.has(device.deviceId)) {
            Logger.info('GamepadManager', `GamepadManager: 跳过未通过手柄校验的设备: ${device.name}`);
            continue;
          }
          // 过滤非手柄设备（如手表、手环等），但同时含手柄关键词时不过滤
          const deviceNameLower = (device.name || '').toLowerCase();
          if (isNonGamepadByName(deviceNameLower)) {
            Logger.info('GamepadManager', `GamepadManager: 跳过非手柄设备: ${device.name}`);
            continue;
          }
          const slot = this.getSlotForGCDevice(device.deviceId);
          if (notifiedSlots.has(slot)) {
            Logger.info('GamepadManager', `GamepadManager: 跳过重复槽位手柄: ${device.name} (Slot: ${slot})`);
            continue;
          }
          notifiedSlots.add(slot);
          const ctrlType = MoonlightControllerType.fromDeviceName(device.name);
          Logger.info('GamepadManager', `GamepadManager: 通知已连接手柄: ${device.name} (Slot: ${slot}, Type: ${ctrlType})`);
          this.notifyGamepadConnectedOnce(`gc_${device.deviceId}`, slot, device.name, ctrlType);
        }
      } else {
        // 会话重置只清空槽位，已运行的 USB 驱动不会再次发出连接事件。
        this.restoreUsbControllers();
        Logger.info('GamepadManager', `GamepadManager: 设置监听器，已连接设备数: ${this.connectedDevices.size}`);
        this.connectedDevices.forEach((name, deviceId) => {
          const info = this.deviceInfoMap.get(deviceId);
          const ctrlType = info?.vendor ? MoonlightControllerType.fromVendorProduct(info.vendor, info.product ?? 0) : MoonlightControllerType.fromDeviceName(name);
          const slot = this.getControllerSlot(deviceId);
          Logger.info('GamepadManager', `GamepadManager: 通知已连接手柄: ${name} (ID: ${deviceId}, Slot: ${slot}, Type: ${ctrlType})`);
          this.notifyGamepadConnectedOnce(this.getConnectionNotificationKey(deviceId), slot, name, ctrlType);
        });
        
        // 重新扫描设备，确保不遗漏
        this.scanConnectedDevices();
        
        // 刷新 USB 设备
        this.usbDriverService.refreshDevices();
      }
  }
  
  /**
   * 确保 Game Controller Kit 回调已设置
   * 用于处理回调被其他组件（如测试页面）覆盖的情况
   */
  private ensureGCKitCallbacks(): void {
    // 检查 GC Kit 是否初始化
    if (!gameControllerService.init()) {
      Logger.warn('GamepadManager', '[GAMEPAD] GC Kit 初始化失败');
      return;
    }
    
    // 重新设置回调
    Logger.info('GamepadManager', '[GAMEPAD] 重新设置 Game Controller Kit 回调');
    this.setupGCCallbacks();
    
    // 确保监听器已启动
    gameControllerService.startMonitor();
    
    // 扫描已连接的设备（可能在监听暂停期间已经连接）
    this.rescanGCKitDevices();
    // 键鼠场景：若无手柄则暂停输入监听，避免系统层以约 30Hz 占用/干扰鼠标轮询
    // 保留设备上下线监听，确保蓝牙手柄重连时能被检测
    if (this.gcDeviceIdToSlot.size === 0) {
      gameControllerService.pauseInputMonitor();
      Logger.info('GamepadManager', '[GAMEPAD] 初始扫描无手柄，暂停输入监听（设备监听保持活跃）');
    }
  }
  
  /**
   * 重新扫描 GC Kit 设备
   * 用于处理监听暂停后恢复的场景
   */
  private rescanGCKitDevices(): void {
    const devices = gameControllerService.getAllDevices();
    Logger.info('GamepadManager', `[GAMEPAD] 扫描 GC Kit 设备: 发现 ${devices.length} 个`);
    
    for (const device of devices) {
      // 检查是否已经注册
      if (!this.gcDeviceIdToSlot.has(device.deviceId)) {
        Logger.info('GamepadManager', `[GAMEPAD] 补充注册 GC Kit 设备: ${device.name} (${device.deviceId})`);
        this.handleGCDeviceChange(device.deviceId, true, device);
      }
    }
  }
  
  /**
   * 初始化设备监听
   */
  private initializeDeviceListener(): void {
    // 监听设备热插拔
    inputDevice.on('change', (data) => {
      Logger.info('GamepadManager', `[GAMEPAD] 系统输入设备变化: type=${data.type}, deviceId=${data.deviceId}`);
      if (data.type === 'add') {
        this.handleDeviceAdded(data.deviceId);
        // 同时刷新 USB 设备，因为新的 USB 手柄插入也会触发此事件
        this.usbDriverService.refreshDevices();
        // 键鼠场景下曾暂停输入监听；新设备加入时恢复并同步 GCK 设备列表
        if (this.useGameControllerKit && this.gcDeviceIdToSlot.size === 0) {
          gameControllerService.refreshDeviceCache();
          gameControllerService.resumeInputMonitor();
          this.rescanGCKitDevices();
        }
      } else if (data.type === 'remove') {
        this.handleDeviceRemoved(data.deviceId);
        // 检查 USB 控制器是否需要清理
        this.checkUsbControllerStatus();
      }
    });
    
    // 扫描已连接的设备
    this.scanConnectedDevices();
  }
  
  /**
   * 检查 USB 控制器状态，清理已断开的设备
   */
  private checkUsbControllerStatus(): void {
    // 获取当前 USB 设备列表，用于检查哪些控制器已断开
    const controllers = this.usbDriverService.getControllers();
    for (const controller of controllers) {
      if (!controller.isConnected()) {
        Logger.info('GamepadManager', `[GAMEPAD] USB 控制器已断开: ID=${controller.getControllerId()}`);
        controller.stop();
      }
    }
  }
  
  /**
   * 扫描已连接的设备
   */
  private async scanConnectedDevices(): Promise<void> {
    try {
      // getDeviceIds 已废弃，官方替代 API 为 getDeviceList
      const deviceIds = await inputDevice.getDeviceList();
      
      Logger.info('GamepadManager', `[GAMEPAD] ============ 开始扫描输入设备 ============`);
      Logger.info('GamepadManager', `[GAMEPAD] 发现 ${deviceIds.length} 个输入设备`);
      
      for (const deviceId of deviceIds) {
        // 打印所有设备信息以便调试
        try {
          const info = await inputDevice.getDeviceInfo(deviceId);
          Logger.info('GamepadManager', `[GAMEPAD] 设备[${deviceId}]: "${info.name}"`);
          Logger.info('GamepadManager', `[GAMEPAD]   - sources: ${JSON.stringify(info.sources)}`);
          Logger.info('GamepadManager', `[GAMEPAD]   - bus: ${info.bus}, vendor: 0x${info.vendor?.toString(16) || '0'}, product: 0x${info.product?.toString(16) || '0'}`);
        } catch (e) {
          Logger.error('GamepadManager', `[GAMEPAD] 获取设备 ${deviceId} 信息失败`, e);
        }
        
        await this.checkAndRegisterDevice(deviceId);
      }
      
      Logger.info('GamepadManager', `[GAMEPAD] ============ 扫描完成，注册了 ${this.connectedDevices.size} 个手柄 ============`);
    } catch (err) {
      Logger.error('GamepadManager', '[GAMEPAD] 扫描设备失败', err);
    }
  }
  
  /**
   * 检查并注册设备
   */
  private async checkAndRegisterDevice(deviceId: number): Promise<void> {
    try {
      const deviceInfo = await inputDevice.getDeviceInfo(deviceId);
      const deviceNameLower = deviceInfo.name.toLowerCase();
      const isUsbInForceUsbMode =
        !this.useGameControllerKit &&
        this.useUsbDriverMode &&
        deviceInfo.bus === DeviceBusType.BUS_USB;
      
      // 强制 USB 模式下，USB 手柄由 UsbDriverService 统一注册和上报；
      // 跳过 InputKit 的 USB 注册，避免同一物理手柄被重复识别为多个设备。
      if (isUsbInForceUsbMode) {
        Logger.info('GamepadManager', `[GAMEPAD] 强制 USB 模式下跳过 InputKit USB 设备注册: "${deviceInfo.name}" (ID: ${deviceId})`);
        return;
      }
      
      // 检查是否应排除（键盘/鼠标等）
      if (this.isNonGamepadDevice(deviceNameLower, deviceInfo.sources)) {
        GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD] 跳过非手柄设备: "${deviceInfo.name}"`);
        return;
      }
      
      // 检查是否是手柄
      const hasJoystickSource = deviceInfo.sources.some(s => s === 'joystick');
      const nameIndicatesGamepad = GAMEPAD_NAME_KEYWORDS.some(kw => deviceNameLower.includes(kw));
      
      if (!hasJoystickSource && !nameIndicatesGamepad) {
        GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD] 跳过未识别设备: "${deviceInfo.name}"`);
        return;
      }
      
      // 注册手柄
      this.registerGamepad(deviceId, deviceInfo, hasJoystickSource, nameIndicatesGamepad);
    } catch (err) {
      Logger.error('GamepadManager', `[GAMEPAD] 获取设备信息失败 ${deviceId}`, err);
    }
  }
  
  /**
   * 检查是否是非手柄设备
   */
  private isNonGamepadDevice(nameLower: string, sources: inputDevice.SourceType[]): boolean {
    // 智能判断：名称含手柄关键词时（如 "gamesir g8+ keyboard"），即使有 keyboard source 也视为手柄
    const hasGamepadKeyword = GAMEPAD_NAME_KEYWORDS.some(kw => nameLower.includes(kw));
    if (hasGamepadKeyword) return false;
    // 名称或 source 匹配非手柄特征
    if (isNonGamepadByName(nameLower)) return true;
    const hasNonGamepadSource = sources.includes('keyboard' as inputDevice.SourceType) ||
                                 sources.includes('mouse' as inputDevice.SourceType);
    return hasNonGamepadSource;
  }
  
  /**
   * 注册手柄设备
   */
  private registerGamepad(
    deviceId: number, 
    deviceInfo: inputDevice.InputDeviceData,
    hasJoystickSource: boolean,
    nameIndicatesGamepad: boolean
  ): void {
    // 防止重复注册：同一 deviceId 已注册时直接跳过
    if (this.connectedDevices.has(deviceId)) {
      GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD] 设备 ${deviceId} 已注册，跳过重复注册`);
      return;
    }

    const bus = deviceInfo.bus;
    const isUsb = bus === DeviceBusType.BUS_USB;
    const isBluetooth = bus === DeviceBusType.BUS_BLUETOOTH;
    
    this.connectedDevices.set(deviceId, deviceInfo.name);
    this.deviceStates.set(deviceId, this.createEmptyState());
    
    const gamepadInfo: GamepadInfo = {
      id: deviceId,
      name: deviceInfo.name,
      bus, vendor: deviceInfo.vendor, product: deviceInfo.product,
      isUsb, isBluetooth
    };
    this.deviceInfoMap.set(deviceId, gamepadInfo);
    
    // 为 InputKit 设备分配正确的槽位 (0-3)
    // USB 设备可能稍后由 UsbDriverService 接管（使用 USB deviceKey），
    // 这里用 InputKit deviceId 作为 key 先行分配
    const deviceKey = `inputkit_${deviceId}`;
    const slot = this.allocateSlotForDevice(deviceKey);
    if (slot >= 0) {
      this.controllerIdToDeviceKey.set(deviceId, deviceKey);
    }
    
    const connectionType = isBluetooth ? '蓝牙' : (isUsb ? 'USB' : `其他(${bus})`);
    const effectiveSlot = slot >= 0 ? slot : 0;
    Logger.info('GamepadManager', `[GAMEPAD] ★ 注册手柄: "${deviceInfo.name}" (ID: ${deviceId}, Slot: ${effectiveSlot}, ${connectionType})`);
    GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD]   检测: joystick源=${hasJoystickSource}, 名称匹配=${nameIndicatesGamepad}`);
    
    const ctrlType = deviceInfo.vendor ? MoonlightControllerType.fromVendorProduct(deviceInfo.vendor, deviceInfo.product ?? 0) : MoonlightControllerType.fromDeviceName(deviceInfo.name);
    this.notifyGamepadConnectedOnce(deviceKey, effectiveSlot, deviceInfo.name, ctrlType);
  }
  
  /**
   * 处理设备添加
   */
  private handleDeviceAdded(deviceId: number): void {
    // 如果该设备有待执行的移除定时器，取消之（USB 设备闪断后重新出现）
    const pendingTimer = this.pendingRemovalTimers.get(deviceId);
    if (pendingTimer !== undefined) {
      clearTimeout(pendingTimer);
      this.pendingRemovalTimers.delete(deviceId);
      Logger.info('GamepadManager', `[GAMEPAD] USB 设备已恢复，取消移除: (ID: ${deviceId})`);
      return; // 设备从未真正移除，无需重新注册
    }
    this.checkAndRegisterDevice(deviceId);
  }
  
  /**
   * 处理设备移除
   */
  private async handleDeviceRemoved(deviceId: number): Promise<void> {
    if (!this.connectedDevices.has(deviceId)) {
      return;
    }

    // USB 驱动模式下，USB 设备移除使用防抖机制：
    // 某些手柄（如 Razer）会频繁闪断导致反复 disconnect/reconnect 通知。
    // 延迟处理移除事件，如果设备在延迟内重新出现则取消移除。
    const info = this.deviceInfoMap.get(deviceId);
    if (this.useUsbDriverMode && info?.isUsb) {
      // 如果已有待执行的移除定时器，先取消（重置防抖）
      const existingTimer = this.pendingRemovalTimers.get(deviceId);
      if (existingTimer !== undefined) {
        clearTimeout(existingTimer);
      }
      const name = this.connectedDevices.get(deviceId) || 'Unknown';
      Logger.info('GamepadManager', `[GAMEPAD] USB 设备短暂断开，${GamepadManager.DEVICE_REMOVAL_DEBOUNCE_MS}ms 防抖: "${name}" (ID: ${deviceId})`);
      const timerId = setTimeout(() => {
        this.pendingRemovalTimers.delete(deviceId);
        this.executeDeviceRemoval(deviceId);
      }, GamepadManager.DEVICE_REMOVAL_DEBOUNCE_MS);
      this.pendingRemovalTimers.set(deviceId, timerId);
      return;
    }

    this.executeDeviceRemoval(deviceId);
  }

  /**
   * 执行设备移除清理（防抖后的实际操作）
   */
  private executeDeviceRemoval(deviceId: number): void {
    if (!this.connectedDevices.has(deviceId)) {
      return; // 防抖期间可能已通过其他路径清理
    }
    
    const name = this.connectedDevices.get(deviceId) || 'Unknown';
    const info = this.deviceInfoMap.get(deviceId);
    const connectionType = info?.isBluetooth ? '蓝牙' : (info?.isUsb ? 'USB' : '未知');
    
    // 获取槽位（在清理之前）
    const slot = this.getControllerSlot(deviceId);
    
    this.connectedDevices.delete(deviceId);
    this.deviceStates.delete(deviceId);
    this.deviceInfoMap.delete(deviceId);
    this.dpadAxisActive.delete(deviceId);
    
    // 释放 InputKit 设备的槽位
    const deviceKey = this.controllerIdToDeviceKey.get(deviceId);
    if (deviceKey) {
      this.releaseSlotForDevice(deviceKey);
      this.controllerIdToDeviceKey.delete(deviceId);
    }
    
    Logger.info('GamepadManager', `GamepadManager: 移除手柄 ${name} (ID: ${deviceId}, Slot: ${slot}, 连接类型: ${connectionType})`);

    // 清理该槽位的普通、IR 和音频振动来源，避免重连后复用旧输出。
    this.vibrationService.clearControllerSource(slot);
    this.notifyGamepadDisconnectedByKey(deviceKey ?? `controller_${deviceId}`, slot);
  }
  
  /**
   * 创建空状态
   */
  private createEmptyState(): GamepadState {
    return {
      buttons: 0,
      leftStickX: 0,
      leftStickY: 0,
      rightStickX: 0,
      rightStickY: 0,
      leftTrigger: 0,
      rightTrigger: 0
    };
  }
  
  /**
   * 更新按钮状态
   * @param state 状态对象
   * @param buttonFlag 按钮标志位
   * @param isPressed 是否按下
   */
  private updateButtonState(state: GamepadState, buttonFlag: number, isPressed: boolean): void {
    if (isPressed) {
      state.buttons |= buttonFlag;
    } else {
      state.buttons &= ~buttonFlag;
    }
  }
  
  /**
   * 创建状态副本
   * 避免直接传递引用导致状态被意外修改
   */
  private copyState(state: GamepadState): GamepadState {
    return {
      buttons: state.buttons,
      leftStickX: state.leftStickX,
      leftStickY: state.leftStickY,
      rightStickX: state.rightStickX,
      rightStickY: state.rightStickY,
      leftTrigger: state.leftTrigger,
      rightTrigger: state.rightTrigger
    };
  }

  // ==================== Game Controller Kit 事件处理 ====================
  
  /**
   * 通用槽位分配方法
   * @param deviceKey 设备唯一标识
   * @param keyToSlotMap 设备key到槽位的映射
   * @param logPrefix 日志前缀
   * @returns 分配的槽位 (0-3)，失败返回 -1
   */
  private allocateSlot(deviceKey: string, keyToSlotMap: Map<string, number>, logPrefix: string): number {
    // 检查是否已有槽位
    const existingSlot = keyToSlotMap.get(deviceKey);
    if (existingSlot !== undefined) {
      return existingSlot;
    }
    
    // 分配第一个空闲槽位
    for (let i = 0; i < GamepadManager.MAX_CONTROLLERS; i++) {
      if (!this.slotOccupied[i]) {
        this.slotOccupied[i] = true;
        keyToSlotMap.set(deviceKey, i);
        Logger.info('GamepadManager', `[${logPrefix}] 为设备分配槽位: Key=${deviceKey}, Slot=${i}`);
        return i;
      }
    }
    
    Logger.warn('GamepadManager', `[${logPrefix}] 所有槽位已满，无法分配: Key=${deviceKey}`);
    return -1;
  }
  
  /**
   * 通用槽位释放方法
   */
  private releaseSlot(deviceKey: string, keyToSlotMap: Map<string, number>, logPrefix: string): void {
    const slot = keyToSlotMap.get(deviceKey);
    if (slot !== undefined) {
      this.slotOccupied[slot] = false;
      keyToSlotMap.delete(deviceKey);
      Logger.info('GamepadManager', `[${logPrefix}] 释放设备槽位: Key=${deviceKey}, Slot=${slot}`);
    }
  }

  /**
   * 释放已知槽位，并移除对应映射。
   * 用于 GCK 多 HID 接口共槽场景：断开流程会先清理 deviceId 映射，
   * 不能再依赖 releaseSlot() 从 map 中回查 slot。
   */
  private releaseKnownSlot(deviceKey: string, slot: number, keyToSlotMap: Map<string, number>, logPrefix: string): void {
    if (slot >= 0 && slot < GamepadManager.MAX_CONTROLLERS) {
      this.slotOccupied[slot] = false;
      Logger.info('GamepadManager', `[${logPrefix}] 释放设备槽位: Key=${deviceKey}, Slot=${slot}`);
    }
    keyToSlotMap.delete(deviceKey);
  }
  
  /**
   * 判断是否为特殊按键码（2311-2315）
   * 仅用于传统 InputKit 路径：这些按键应路由到已连接设备而非创建新设备
   */
  private isSpecialKeyCode(keyCode: number): boolean {
    return keyCode >= SPECIAL_KEYCODE_MIN && keyCode <= SPECIAL_KEYCODE_MAX;
  }
  
  /**
   * 为 Game Controller Kit 设备分配槽位
   */
  private allocateSlotForGCDevice(deviceId: string): number {
    return this.allocateSlot(deviceId, this.gcDeviceIdToSlot, 'GAMEPAD-GC');
  }
  
  /**
   * 释放 Game Controller Kit 设备槽位
   */
  private releaseSlotForGCDevice(deviceId: string): void {
    this.releaseSlot(deviceId, this.gcDeviceIdToSlot, 'GAMEPAD-GC');
  }
  
  /**
   * 获取 Game Controller Kit 设备的槽位
   */
  private getSlotForGCDevice(deviceId: string): number {
    return this.gcDeviceIdToSlot.get(deviceId) ?? 0;
  }
  
  /**
   * 获取缓存的 GC Kit 设备信息（用于去重比较）
   */
  private getGCDeviceInfoCached(deviceId: string): GameControllerDeviceInfo | null {
    return this.gcDeviceInfoCache.get(deviceId) ?? null;
  }

  private beginGCDeviceConnection(deviceId: string): number {
    const generation = (this.gcDeviceConnectionGenerations.get(deviceId) ?? 0) + 1;
    this.gcDeviceConnectionGenerations.set(deviceId, generation);
    return generation;
  }

  private invalidateGCDeviceConnection(deviceId: string): void {
    this.beginGCDeviceConnection(deviceId);
  }

  private isGCRegistrationCurrent(deviceId: string, connectionGeneration: number,
    lifecycleGeneration: number): boolean {
    return this.gcLifecycleGeneration === lifecycleGeneration &&
      this.gcDeviceConnectionGenerations.get(deviceId) === connectionGeneration;
  }

  private invalidateAllGCRegistrations(): void {
    this.gcLifecycleGeneration++;
    this.gcDeviceConnectionGenerations.clear();
  }

  /**
   * 处理 Game Controller Kit 设备状态变化
   * 包含去重逻辑：同一物理 USB 手柄的多个 HID 接口只注册一次
   */
  private handleGCDeviceChange(deviceId: string, isConnected: boolean, info: GameControllerDeviceInfo): void {
    Logger.info('GamepadManager', `[GAMEPAD-GC] 设备状态变化: deviceId=${deviceId}, isConnected=${isConnected}, name=${info?.name}, physAddr=${info?.physicalAddress || 'N/A'}`);
    
    if (isConnected) {
      // 防止重复注册：同一 deviceId 已分配槽位时，跳过（startMonitor 重复回调防护）
      if (this.gcDeviceIdToSlot.has(deviceId)) {
        Logger.info('GamepadManager', `[GAMEPAD-GC] 设备已注册，跳过: deviceId=${deviceId}, slot=${this.gcDeviceIdToSlot.get(deviceId)}`);
        return;
      }

      const connectionGeneration = this.beginGCDeviceConnection(deviceId);
      const lifecycleGeneration = this.gcLifecycleGeneration;

      // 过滤非手柄设备（如手表、手环等），但同时含手柄关键词时不过滤
      const deviceNameLower = (info?.name || '').toLowerCase();
      if (isNonGamepadByName(deviceNameLower)) {
        Logger.info('GamepadManager', `[GAMEPAD-GC] 跳过非手柄设备: "${info?.name}"`);
        return;
      }

      // GCK may expose a keyboard HID interface as a device with a generic
      // name (for example, "System Control").  Do not register unknown
      // device types as gamepads solely because they arrived through GCK.
      // InputKit's joystick source also keeps hybrid keyboard/gamepads valid.
      if (info.deviceType !== 1) {
        Logger.info('GamepadManager', '[GAMEPAD-GC] 未明确识别为手柄，验证设备源类型: "' +
          info.name + '" (type=' + info.deviceType + ')');
        this.verifyAndRegisterGCDevice(deviceId, info, connectionGeneration, lifecycleGeneration);
        return;
      }

      // 品牌匹配通过但名称含强非手柄关键词（如 "RAPOO Keyboard-1 System Control"）
      // → 异步验证：查询 InputDevice 源类型，只有确实有 joystick 源才注册
      if (hasStrongNonGamepadKeyword(deviceNameLower)) {
        Logger.info('GamepadManager', `[GAMEPAD-GC] 名称含非手柄关键词，验证设备源类型: "${info?.name}"`);
        this.verifyAndRegisterGCDevice(deviceId, info, connectionGeneration, lifecycleGeneration);
        return;
      }

      this.registerGCDevice(deviceId, info);
    } else {
      this.invalidateGCDeviceConnection(deviceId);

      // 获取槽位（在清理之前）。未知 deviceId 的 OFFLINE 事件直接忽略，
      // 避免 getSlotForGCDevice() 的默认 0 误释放一号槽。
      const slot = this.gcDeviceIdToSlot.get(deviceId);
      if (slot === undefined) {
        this.gcDeviceStates.delete(deviceId);
        this.gcDeviceInfoCache.delete(deviceId);
        this.gcDpadAxisActive.delete(deviceId);
        Logger.info('GamepadManager', `[GAMEPAD-GC] 收到未注册设备断开事件，忽略: deviceId=${deviceId}`);
        return;
      }
      
      // 清理物理地址映射
      const addrEntries = Array.from(this.gcPhysicalAddressToDeviceId.entries());
      for (let i = 0; i < addrEntries.length; i++) {
        const addr = addrEntries[i][0];
        const id = addrEntries[i][1];
        if (id === deviceId) {
          this.gcPhysicalAddressToDeviceId.delete(addr);
          break;
        }
      }
      
      // 检查是否是某个物理设备的副本（共享槽位的设备）
      // 如果还有其他设备占据同一槽位，不释放槽位也不通知断开
      let isSharedSlotDevice = false;
      const slotEntries2 = Array.from(this.gcDeviceIdToSlot.entries());
      for (let i = 0; i < slotEntries2.length; i++) {
        const otherId = slotEntries2[i][0];
        const otherSlot = slotEntries2[i][1];
        if (otherId !== deviceId && otherSlot === slot) {
          isSharedSlotDevice = true;
          break;
        }
      }
      
      // 清理当前 GCK deviceId 的状态和映射。副本设备共享主设备槽位时，
      // 只移除副本映射；最后一个占用者断开时再释放 slotOccupied。
      this.gcDeviceStates.delete(deviceId);
      this.gcDeviceInfoCache.delete(deviceId);
      this.gcDpadAxisActive.delete(deviceId);
      this.gcAxisFlushPending.delete(slot);
      this.gcDeviceIdToSlot.delete(deviceId);
      
      if (isSharedSlotDevice) {
        // 主接口断开时，将物理地址索引提升到仍占用该槽位的接口。
        this.gcDeviceIdToSlot.forEach((survivorSlot: number, survivorId: string) => {
          if (survivorSlot !== slot) return;
          const survivorAddress = this.normalizePhysicalDeviceIdentifier(
            this.gcDeviceInfoCache.get(survivorId)?.physicalAddress || ''
          );
          if (survivorAddress.length > 0) {
            this.gcPhysicalAddressToDeviceId.set(survivorAddress, survivorId);
          }
        });
        this.refreshUsbControllerMappings();
        Logger.info('GamepadManager', `[GAMEPAD-GC] 副本设备断开: deviceId=${deviceId}, 主设备仍在，不通知断开`);
        return;
      }
      this.refreshUsbControllerMappings();
      
      // 释放槽位：此时 deviceId 映射已移除，使用断开前保存的 slot 显式释放。
      this.releaseKnownSlot(deviceId, slot, this.gcDeviceIdToSlot, 'GAMEPAD-GC');
      this.vibrationService.clearControllerSource(slot);
      // 通知监听器
      this.notifyGamepadDisconnectedByKey(`gc_${deviceId}`, slot);

      // 无手柄时暂停输入监听，减轻键鼠场景下对鼠标轮询的干扰
      // 保留设备上下线监听，确保蓝牙手柄重连时能被检测到
      if (this.gcDeviceIdToSlot.size === 0) {
        gameControllerService.pauseInputMonitor();
        Logger.info('GamepadManager', '[GAMEPAD] 无手柄连接，暂停输入监听（设备监听保持活跃）');
      }
    }
  }

  /**
   * 完成 GCK 手柄注册。同步发现和异步 source 校验共用此路径，确保去重规则一致。
   */
  private registerGCDevice(deviceId: string, info: GameControllerDeviceInfo): void {
    if (this.gcDeviceIdToSlot.has(deviceId)) {
      return;
    }

    // 去重检查 1：同一物理地址的设备只注册一次。
    const physAddr = this.normalizePhysicalDeviceIdentifier(info?.physicalAddress || '');
    if (physAddr.length > 0) {
      const existingDeviceId = this.gcPhysicalAddressToDeviceId.get(physAddr);
      if (existingDeviceId && existingDeviceId !== deviceId) {
        const existSlot = this.gcDeviceIdToSlot.get(existingDeviceId);
        if (existSlot !== undefined) {
          Logger.info('GamepadManager', `[GAMEPAD-GC] 跳过重复设备(物理地址): deviceId=${deviceId} -> 已有设备 ${existingDeviceId} (physAddr=${physAddr})`);
          this.gcDeviceIdToSlot.set(deviceId, existSlot);
          this.gcDeviceStates.set(deviceId, this.gcDeviceStates.get(existingDeviceId) || this.createEmptyState());
          this.gcDeviceInfoCache.set(deviceId, info);
          this.refreshUsbControllerMappings();
        }
        return;
      }
      this.gcPhysicalAddressToDeviceId.set(physAddr, deviceId);
    }

    // 去重检查 2：名称和 product 相同且物理地址无法区分时合并 HID 接口。
    const slotEntries = Array.from(this.gcDeviceIdToSlot.entries());
    for (let i = 0; i < slotEntries.length; i++) {
      const existId = slotEntries[i][0];
      const existSlot = slotEntries[i][1];
      if (existId === deviceId) continue;
      const existInfo = this.getGCDeviceInfoCached(existId);
      if (existInfo && existInfo.name === info?.name && existInfo.product === info?.product) {
        const existPhysAddr = this.normalizePhysicalDeviceIdentifier(existInfo.physicalAddress || '');
        if (physAddr.length > 0 && existPhysAddr.length > 0 && physAddr !== existPhysAddr) {
          continue;
        }
        Logger.info('GamepadManager', `[GAMEPAD-GC] 跳过重复设备(名称+产品ID): deviceId=${deviceId} -> 已有设备 ${existId} (name=${info?.name}, product=${info?.product})`);
        this.gcDeviceIdToSlot.set(deviceId, existSlot);
        this.gcDeviceStates.set(deviceId, this.gcDeviceStates.get(existId) || this.createEmptyState());
        this.gcDeviceInfoCache.set(deviceId, info);
        this.refreshUsbControllerMappings();
        return;
      }
    }

    const hadNoGcDevices = this.gcDeviceIdToSlot.size === 0;
    const slot = this.allocateSlotForGCDevice(deviceId);
    if (slot < 0) {
      Logger.warn('GamepadManager', `[GAMEPAD-GC] 无法分配槽位，忽略设备: ${info?.name}`);
      return;
    }

    this.gcDeviceInfoCache.set(deviceId, info);
    this.gcDeviceStates.set(deviceId, this.createEmptyState());
    this.refreshUsbControllerMappings();

    const ctrlType = MoonlightControllerType.fromDeviceName(info?.name || '');
    const displayName = info?.name || `Controller ${slot}`;
    Logger.info('GamepadManager', `[GAMEPAD-GC] 通知手柄连接: slot=${slot}, name=${displayName}, type=${ctrlType}`);
    this.notifyGamepadConnectedOnce(`gc_${deviceId}`, slot, displayName, ctrlType);

    if (hadNoGcDevices) {
      gameControllerService.resumeInputMonitor();
      Logger.info('GamepadManager', '[GAMEPAD] 检测到手柄连接，恢复输入监听');
    }
  }

  /**
   * 异步验证 GCK 报告的设备是否真的是手柄
   *
   * 当设备类型未知，或设备名称包含强非手柄关键词时，
   * 通过 InputDevice API 查询实际设备源类型来确认：
   * - 有 joystick 源 → 是带键盘功能的手柄（如 Gamesir G8+ keyboard）→ 注册
   * - 无 joystick 源 → 是手柄品牌的键盘产品（如 RAPOO Keyboard-1）→ 跳过
   */
  private async verifyAndRegisterGCDevice(deviceId: string, info: GameControllerDeviceInfo,
    connectionGeneration: number, lifecycleGeneration: number): Promise<void> {
    try {
      // 通过名称或 vendor/product 匹配 InputDevice（getDeviceIds 已废弃，改用 getDeviceList）
      const deviceIds = await inputDevice.getDeviceList();
      let hasJoystickSource = false;

      for (const id of deviceIds) {
        const devInfo = await inputDevice.getDeviceInfo(id);
        // 按名称匹配（GCK 和 InputDevice 通常报告相同名称）
        // 同时匹配 product 以提高准确性
        const nameMatch = devInfo.name === info?.name;
        const productMatch = info?.product !== undefined &&
          devInfo.product === info.product;

        if (nameMatch || productMatch) {
          hasJoystickSource = devInfo.sources.some(
            (s: inputDevice.SourceType) => s === 'joystick'
          );
          if (hasJoystickSource) break;
        }
      }

      if (!hasJoystickSource) {
        // 设备不是手柄（如 RAPOO Keyboard-1），跳过
        Logger.info('GamepadManager', `[GAMEPAD-GC] 设备 "${info?.name}" 无 joystick 源，跳过（不是手柄）`);
      } else if (!this.isGCRegistrationCurrent(deviceId, connectionGeneration, lifecycleGeneration)) {
        Logger.info('GamepadManager', `[GAMEPAD-GC] 设备 "${info?.name}" 的异步校验已过期，跳过注册`);
      } else {
        // 设备确实是手柄（带键盘功能），正常注册
        Logger.info('GamepadManager', `[GAMEPAD-GC] 设备 "${info?.name}" 验证通过（有 joystick 源），继续注册`);
        this.registerGCDevice(deviceId, info);
      }
    } catch (err) {
      // 查询失败，安全起见跳过（避免误注册键盘为手柄）
      Logger.warn('GamepadManager', `[GAMEPAD-GC] 验证设备 "${info?.name}" 失败，跳过: ${err}`);
    }
  }

  /**
   * 处理 Game Controller Kit 按键事件
   */
  private handleGCButtonEvent(deviceId: string, buttonCode: number, isPressed: boolean): void {
    if (!this.gcDeviceIdToSlot.has(deviceId)) {
      return;
    }

    // 获取或创建设备状态
    let state = this.gcDeviceStates.get(deviceId);
    if (!state) {
      state = this.createEmptyState();
      this.gcDeviceStates.set(deviceId, state);
    }
    
    // 长按 Start 检测 (2312 = BUTTON_MENU/Start)
    if (buttonCode === 2312 && this.handleStartLongPress(isPressed)) {
      return;
    }
    
    // 映射按键码到按钮标志
    const buttonFlag = gcButtonMap.get(buttonCode);
    if (buttonFlag !== undefined) {
      // D-pad 通道去重：Axis 通道已处理 D-pad 时，Button 通道事件全部丢弃（含释放）。
      // Axis 通道通过 hatX/hatY 归零正确处理释放，Button release 放行反而会与 Axis flush
      // 产生时序竞争导致 D-pad 鬼畜振荡（Button 立即清除 → Axis flush 又设置）。
      if ((buttonFlag & MoonlightButton.DPAD_MASK) !== 0 && this.gcDpadAxisActive.has(deviceId)) {
        return;
      }
      this.updateButtonState(state, buttonFlag, isPressed);
      this.notifyGCStateChange(this.getSlotForGCDevice(deviceId), state);
    } else {
      GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD-GC] 未映射的按键: buttonCode=${buttonCode}`);
    }
  }
  
  /** 已记录过首次轴事件日志的设备集合（避免日志洪泛） */
  private gcAxisFirstEventLogged = new Set<string>();

  /**
   * 处理 Game Controller Kit 轴事件
   */
  private handleGCAxisEvent(deviceId: string, axisType: number, x: number, y: number): void {
    if (!this.gcDeviceIdToSlot.has(deviceId)) {
      return;
    }

    // 首次轴事件诊断日志（每设备仅一次）
    if (!this.gcAxisFirstEventLogged.has(deviceId)) {
      this.gcAxisFirstEventLogged.add(deviceId);
      const registered = this.gcDeviceIdToSlot.has(deviceId);
      const slot = this.getSlotForGCDevice(deviceId);
      Logger.info('GamepadManager', `[GAMEPAD-GC] 首次轴事件: deviceId=${deviceId}, axisType=${axisType}, registered=${registered}, slot=${slot}, listener=${!!this.listener}`);
    }
    let state = this.gcDeviceStates.get(deviceId);
    if (!state) {
      state = this.createEmptyState();
      this.gcDeviceStates.set(deviceId, state);
    }
    
    const clampStick = (v: number) => Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(v)));
    const clampTrigger = (v: number) => Math.max(0, Math.min(TRIGGER_MAX, Math.floor(v)));

    switch (axisType) {
      case AxisType.LEFT_THUMBSTICK: {
        const dz = this.applyStickDeadzone(x, y);
        state.leftStickX = clampStick(dz[0] * AXIS_MAX);
        state.leftStickY = clampStick(-dz[1] * AXIS_MAX);  // Y轴取负与Android一致
        break;
      }
      case AxisType.RIGHT_THUMBSTICK: {
        const dz = this.applyStickDeadzone(x, y);
        state.rightStickX = clampStick(dz[0] * AXIS_MAX);
        state.rightStickY = clampStick(-dz[1] * AXIS_MAX);
        break;
      }
        
      case AxisType.DPAD:
        // 标记此设备的D-pad由Axis通道提供，Button/KeyEvent通道将静默丢弃D-pad事件
        this.gcDpadAxisActive.add(deviceId);
        state.buttons &= ~MoonlightButton.DPAD_MASK;
        if (y < -0.5) state.buttons |= MoonlightButton.UP;
        if (y > 0.5) state.buttons |= MoonlightButton.DOWN;
        if (x < -0.5) state.buttons |= MoonlightButton.LEFT;
        if (x > 0.5) state.buttons |= MoonlightButton.RIGHT;
        break;
        
      case AxisType.LEFT_TRIGGER:
        state.leftTrigger = clampTrigger(this.applyTriggerDeadzone(x) * TRIGGER_MAX);
        break;
        
      case AxisType.RIGHT_TRIGGER:
        state.rightTrigger = clampTrigger(this.applyTriggerDeadzone(x) * TRIGGER_MAX);
        break;
    }
    
    const slot = this.getSlotForGCDevice(deviceId);
    this.gcAxisFlushPending.add(slot);
    this.scheduleGCAxisFlush();
  }

  /** 调度一次轴状态合并发送（同一 event loop tick 内多次轴回调只发 1 次，与 Android 一次 MotionEvent 一发一致） */
  private scheduleGCAxisFlush(): void {
    if (this.gcAxisFlushTimerId !== -1) {
      return;
    }
    this.gcAxisFlushTimerId = setTimeout(() => {
      this.gcAxisFlushTimerId = -1;
      this.flushGCAxisPending();
    }, 0);
  }

  private flushGCAxisPending(): void {
    if (this.gcAxisFlushPending.size === 0 || !this.listener) {
      if (this.gcAxisFlushPending.size > 0 && !this.listener) {
        Logger.warn('GamepadManager', `[GAMEPAD-GC] 轴事件丢弃: listener 为空, pending slots=${this.gcAxisFlushPending.size}`);
      }
      this.gcAxisFlushPending.clear();
      return;
    }
    // 多 HID 蓝牙手柄的多个 deviceId 共享同一 slot 和 state，用 flushedSlots 避免重复发送
    const flushedSlots = new Set<number>();
    this.gcDeviceIdToSlot.forEach((slot: number, deviceId: string) => {
      if (!this.gcAxisFlushPending.has(slot) || flushedSlots.has(slot)) {
        return;
      }
      const state = this.gcDeviceStates.get(deviceId);
      if (state) {
        flushedSlots.add(slot);
        this.notifyGCStateChange(slot, state);
      }
    });
    this.gcAxisFlushPending.clear();
  }
  
  /**
   * 通知 Game Controller Kit 状态变化
   */
  private notifyGCStateChange(slot: number, state: GamepadState): void {
    const copy = this.copyState(state);
    // 鼠标模拟拦截
    if (this.interceptForMouseEmulation(slot, copy)) {
      return;
    }
    if (this.listener) {
      this.listener.onGamepadInput(slot, copy);
    }
  }
  
  // ==================== 传统 InputKit 事件处理 ====================
  
  /**
   * 处理按键事件 (InputKit KeyEvent)
   * 
   * GCK 模式下：
   *   GCK 原生回调已覆盖大部分手柄按键。
   *   此处保留 2313(Guide/Mode 兼容键) 和 Start 长按兜底，其余静默丢弃。
   * 
   * 传统模式下：
   *   所有 KeyEvent 通过 buttonMap 映射并更新设备状态。
   */
  handleKeyEvent(deviceId: number, keyCode: number, isPressed: boolean): void {
    // 输入模式尚未确定（异步初始化中），丢弃按键事件避免传统路径创建幽灵设备
    if (!this.modeInitialized) return;
    
    GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD-KEY] handleKeyEvent: deviceId=${deviceId}, keyCode=${keyCode}, isPressed=${isPressed}`);
    
    // 特殊处理 2313：部分手柄将 Guide/Mode/Home 键只通过 KeyEvent 上报。
    // 无论是否使用 GC Kit 都处理，避免官方 GCK 通道识别不到时按键丢失。
    if (keyCode === 2313) {
      if (isPressed && this.handleGCButton2313Action()) {
        return;  // 自定义动作已处理（toggle_mouse, toggle_perf, show_menu, none）
      }
      // 'guide'/'select' 映射：通过映射表发送按钮状态
      // 某些手柄的 Guide/Mode/Home 键仅通过 KeyEvent 到达（不经过 GCK Button 回调），
      // 如果依赖 GCK Button 回调处理会导致按键丢失
      if (this.useGameControllerKit) {
        const mappedButton = gcButtonMap.get(2313);
        if (mappedButton !== undefined) {
          const firstDeviceId = this.gcDeviceStates.keys().next().value as string;
          if (firstDeviceId) {
            const state = this.gcDeviceStates.get(firstDeviceId);
            if (state) {
              this.updateButtonState(state, mappedButton, isPressed);
              this.notifyGCStateChange(this.getSlotForGCDevice(firstDeviceId), state);
            }
          }
        }
        return;
      }
    }

    // 长按 Start 检测 (108 = KEYCODE_BUTTON_START, 2312 = GCK Start)
    if ((keyCode === 108 || keyCode === 2312) && this.handleStartLongPress(isPressed)) {
      return;
    }
    
    // 其余按键由 GCK 上报，避免双发。R1 由服务按实际来源匹配。
    if (this.useGameControllerKit) {
      gameControllerService.handleDualSenseKey(deviceId, keyCode, isPressed);
      return;
    }

    // 仅传统路径使用默认设备 0。GCK 不能把未知来源的 R1 分配给玩家 0。
    const legacyId = deviceId < 0 ? 0 : deviceId;
    const isSpecialKey = this.isSpecialKeyCode(keyCode);
    const resolvedDeviceId = this.resolveDeviceIdForKeyEvent(legacyId, keyCode, isSpecialKey);
    if (resolvedDeviceId === -1) return;
    
    const state = this.deviceStates.get(resolvedDeviceId);
    if (!state) {
      Logger.warn('GamepadManager', `[GAMEPAD-KEY] 无法获取设备 ${resolvedDeviceId} 的状态`);
      return;
    }
    
    const buttonFlag = buttonMap.get(keyCode);
    if (buttonFlag !== undefined) {
      // 通道级D-pad去重：如果Axis通道已提供D-pad，KeyEvent通道静默丢弃
      if ((buttonFlag & MoonlightButton.DPAD_MASK) !== 0 && this.dpadAxisActive.has(resolvedDeviceId)) {
        GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD-KEY] D-pad通道去重: keyCode=${keyCode} (Axis通道已处理)`);
        return;
      }
      GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD-KEY] 映射按键: keyCode=${keyCode} -> 0x${buttonFlag.toString(16)}`);
      this.updateButtonState(state, buttonFlag, isPressed);
      this.notifyStateChange(resolvedDeviceId, state);
    } else {
      GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD-KEY] 未映射的按键: keyCode=${keyCode}`);
    }
  }
  
  /**
   * 解析按键事件的目标设备 ID
   * @returns 解析后的设备 ID，-1 表示无法处理
   */
  private resolveDeviceIdForKeyEvent(deviceId: number, keyCode: number, isSpecialKey: boolean): number {
    if (this.connectedDevices.has(deviceId)) {
      return deviceId;
    }
    
    // 特殊按键：路由到第一个已连接设备
    if (isSpecialKey) {
      const existingDevices = Array.from(this.connectedDevices.keys());
      if (existingDevices.length > 0) {
        GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD-KEY] 特殊按键 ${keyCode} 路由到设备 ${existingDevices[0]}`);
        return existingDevices[0];
      }
      Logger.warn('GamepadManager', `[GAMEPAD-KEY] 特殊按键 ${keyCode} 无可用设备处理`);
      return -1;
    }
    
    // 普通按键：动态注册设备
    if (!this.deviceStates.has(deviceId)) {
      this.deviceStates.set(deviceId, this.createEmptyState());
      this.connectedDevices.set(deviceId, `Unknown Controller ${deviceId}`);
      // 分配正确的槽位 (0-3)，避免原始 deviceId 溢出
      const deviceKey = `inputkit_${deviceId}`;
      const slot = this.allocateSlotForDevice(deviceKey);
      if (slot >= 0) {
        this.controllerIdToDeviceKey.set(deviceId, deviceKey);
      }
      const effectiveSlot = slot >= 0 ? slot : 0;
      Logger.info('GamepadManager', `[GAMEPAD-KEY] 动态注册设备 ${deviceId} -> Slot ${effectiveSlot}`);
      this.notifyGamepadConnectedOnce(deviceKey, effectiveSlot, `Controller ${effectiveSlot}`, MoonlightControllerType.XBOX);
    }
    return deviceId;
  }
  
  /**
   * 处理轴事件 (InputKit)
   */
  handleAxisEvent(deviceId: number, axisCode: number, value: number): void {
    if (!this.connectedDevices.has(deviceId)) return;
    
    const state = this.deviceStates.get(deviceId);
    if (!state) return;
    
    switch (axisCode) {
      case 0: { // ABS_X - 左摇杆 X
        const dz = this.applyStickDeadzone(value, state.leftStickY / AXIS_MAX);
        state.leftStickX = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[0] * AXIS_MAX)));
        state.leftStickY = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[1] * AXIS_MAX)));
        break;
      }
      case 1: { // ABS_Y - 左摇杆 Y
        const dz = this.applyStickDeadzone(state.leftStickX / AXIS_MAX, value);
        state.leftStickX = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[0] * AXIS_MAX)));
        state.leftStickY = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[1] * AXIS_MAX)));
        break;
      }
      case 2: { // ABS_Z - 右摇杆 X
        const dz = this.applyStickDeadzone(value, state.rightStickY / AXIS_MAX);
        state.rightStickX = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[0] * AXIS_MAX)));
        state.rightStickY = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[1] * AXIS_MAX)));
        break;
      }
      case 5: { // ABS_RZ - 右摇杆 Y
        const dz = this.applyStickDeadzone(state.rightStickX / AXIS_MAX, value);
        state.rightStickX = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[0] * AXIS_MAX)));
        state.rightStickY = Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(dz[1] * AXIS_MAX)));
        break;
      }
      case 17: // ABS_HAT0X - D-Pad X
        this.dpadAxisActive.add(deviceId);
        this.updateDpadHorizontal(state, value);
        break;
      case 18: // ABS_HAT0Y - D-Pad Y
        this.dpadAxisActive.add(deviceId);
        this.updateDpadVertical(state, value);
        break;
      case 9: { // ABS_GAS - 右扳机
        const normalized = this.applyTriggerDeadzone((value + 1) / 2);
        state.rightTrigger = Math.max(0, Math.min(TRIGGER_MAX, Math.floor(normalized * TRIGGER_MAX)));
        break;
      }
      case 10: { // ABS_BRAKE - 左扳机
        const normalized = this.applyTriggerDeadzone((value + 1) / 2);
        state.leftTrigger = Math.max(0, Math.min(TRIGGER_MAX, Math.floor(normalized * TRIGGER_MAX)));
        break;
      }
    }
    
    this.notifyStateChange(deviceId, state);
  }
  
  /**
   * 更新 D-Pad 水平方向按钮
   */
  private updateDpadHorizontal(state: GamepadState, value: number): void {
    if (value < 0) {
      state.buttons |= MoonlightButton.LEFT;
      state.buttons &= ~MoonlightButton.RIGHT;
    } else if (value > 0) {
      state.buttons |= MoonlightButton.RIGHT;
      state.buttons &= ~MoonlightButton.LEFT;
    } else {
      state.buttons &= ~(MoonlightButton.LEFT | MoonlightButton.RIGHT);
    }
  }
  
  /**
   * 更新 D-Pad 垂直方向按钮
   */
  private updateDpadVertical(state: GamepadState, value: number): void {
    if (value < 0) {
      state.buttons |= MoonlightButton.UP;
      state.buttons &= ~MoonlightButton.DOWN;
    } else if (value > 0) {
      state.buttons |= MoonlightButton.DOWN;
      state.buttons &= ~MoonlightButton.UP;
    } else {
      state.buttons &= ~(MoonlightButton.UP | MoonlightButton.DOWN);
    }
  }
  
  // ==================== 槽位管理 ====================
  
  /**
   * 为 USB 设备分配槽位
   */
  private allocateSlotForDevice(deviceKey: string): number {
    return this.allocateSlot(deviceKey, this.deviceKeyToSlot, 'GAMEPAD');
  }
  
  /**
   * 释放 USB 设备槽位
   */
  private releaseSlotForDevice(deviceKey: string): void {
    this.releaseSlot(deviceKey, this.deviceKeyToSlot, 'GAMEPAD');
  }
  
  /**
   * 获取 controllerId 对应的槽位
   */
  getControllerSlot(controllerId: number): number {
    const gcSlot = this.gcDeviceIdToSlot.get(controllerId.toString());
    if (gcSlot !== undefined) return gcSlot;
    const deviceKey = this.controllerIdToDeviceKey.get(controllerId);
    if (deviceKey) {
      const slot = this.deviceKeyToSlot.get(deviceKey);
      if (slot !== undefined) return slot;
    }
    // 回退：钳位到 0，避免原始 controllerId (可能 ≥1000) 溢出
    return 0;
  }

  private normalizePhysicalDeviceIdentifier(identifier: string): string {
    return identifier.trim().toLowerCase().replace(/\\/g, '/').replace(/\/+$/, '');
  }

  /**
   * 关联 USB 驱动和 GCK 对同一物理设备使用的独立运行时 ID。
   * 只接受唯一的物理标识匹配，避免多手柄或混合模式下错误回退到槽位 0。
   */
  private refreshUsbControllerMappings(): void {
    this.refreshClickSlots();
    this.usbControllerIdToGcDeviceId.clear();
    this.usbControllerIdToSlot.clear();
    if (!this.useGameControllerKit) return;

    for (const controller of this.usbDriverService.getControllers()) {
      const identifiers = new Set<string>();
      for (const identifier of controller.getPhysicalDeviceIdentifiers()) {
        const normalized = this.normalizePhysicalDeviceIdentifier(identifier);
        if (normalized.length > 0) identifiers.add(normalized);
      }

      const matchingSlots = new Set<number>();
      const representativeBySlot = new Map<number, string>();
      this.gcDeviceInfoCache.forEach((info: GameControllerDeviceInfo, gcDeviceId: string) => {
        const physicalAddress = this.normalizePhysicalDeviceIdentifier(info.physicalAddress || '');
        const slot = this.gcDeviceIdToSlot.get(gcDeviceId);
        if (physicalAddress.length > 0 && identifiers.has(physicalAddress) && slot !== undefined) {
          matchingSlots.add(slot);
          if (!representativeBySlot.has(slot)) representativeBySlot.set(slot, gcDeviceId);
        }
      });

      if (matchingSlots.size === 1) {
        const slot = Array.from(matchingSlots)[0];
        const representative = representativeBySlot.get(slot);
        if (representative !== undefined) {
          this.usbControllerIdToGcDeviceId.set(controller.getControllerId(), representative);
          this.usbControllerIdToSlot.set(controller.getControllerId(), slot);
        }
      } else if (matchingSlots.size > 1) {
        Logger.warn('GamepadManager', `[GAMEPAD-USB] 物理设备映射不唯一，忽略附加输入: ID=${controller.getControllerId()}`);
      }
    }
  }

  /** 获取 USB 控制器实际对应的串流槽位；无法可靠关联时返回 undefined。 */
  private getUsbControllerSlot(controller: AbstractController): number | undefined {
    const cachedSlot = this.usbControllerIdToSlot.get(controller.getControllerId());
    if (cachedSlot !== undefined) return cachedSlot;
    if (!this.useGameControllerKit) {
      return this.deviceKeyToSlot.get(controller.getDeviceKey());
    }

    const gcDeviceId = this.usbControllerIdToGcDeviceId.get(controller.getControllerId());
    return gcDeviceId === undefined ? undefined : this.gcDeviceIdToSlot.get(gcDeviceId);
  }
  
  /**
   * 通知监听器状态变化
   */
  private notifyStateChange(deviceId: number, state: GamepadState): void {
    const slot = this.getControllerSlot(deviceId);
    const copy = this.copyState(state);
    // 鼠标模拟拦截
    if (this.interceptForMouseEmulation(slot, copy)) {
      return;
    }
    this.listener?.onGamepadInput(slot, copy);
  }

  /**
   * 检查是否有 USB 手柄连接
   * 用于 UI 决定是否显示 USB 驱动相关选项
   */
  hasUsbGamepad(): boolean {
    return this.usbDriverService.getControllerCount() > 0;
  }

  /**
   * 获取已连接的手柄列表（已去重）
   */
  getConnectedGamepads(): GamepadInfo[] {
    if (this.useGameControllerKit) {
      // Game Controller Kit 模式下从设备列表构建，按槽位去重
      const devices = gameControllerService.getAllDevices();
      const slotSeen = new Set<number>();
      const result: GamepadInfo[] = [];
      for (const d of devices) {
        if (!this.gcDeviceIdToSlot.has(d.deviceId)) continue;
        const slot = this.getSlotForGCDevice(d.deviceId);
        if (slotSeen.has(slot)) continue;  // 同一物理设备的另一个接口，跳过
        slotSeen.add(slot);
        const info: GamepadInfo = {
          id: slot,
          name: d.name,
          isUsb: false,
          isBluetooth: false
        };
        result.push(info);
      }
      return result;
    }
    // 传统模式下直接返回 deviceInfoMap 的值
    return Array.from(this.deviceInfoMap.values());
  }
  
  /**
   * 重置会话状态（串流结束时调用）
   * 与 cleanup() 不同，此方法保留单例和驱动生命周期，只重置会话相关状态
   * 同时清理设备缓存，避免下次进入串流时先重放旧连接再扫描导致重复识别
   */
  resetSession(): void {
    Logger.info('GamepadManager', '[GAMEPAD] 重置会话状态');
    this.invalidateAllGCRegistrations();
    
    // 停止鼠标模拟 & 震动
    this.mouseEmulationService.cleanup();
    this.vibrationService.stopAll();

    // 重置触摸板鼠标状态
    this.touchpadLastX = -1;
    this.touchpadLastY = -1;

    if (this.gcAxisFlushTimerId !== -1) {
      clearTimeout(this.gcAxisFlushTimerId);
      this.gcAxisFlushTimerId = -1;
    }
    this.gcAxisFlushPending.clear();

    // 取消所有待执行的设备移除防抖定时器
    this.pendingRemovalTimers.forEach((timerId) => clearTimeout(timerId));
    this.pendingRemovalTimers.clear();
    this.pendingUsbRemovalTimers.forEach((timerId) => clearTimeout(timerId));
    this.pendingUsbRemovalTimers.clear();

    // 重置槽位管理状态
    this.slotOccupied = [false, false, false, false];
    this.deviceKeyToSlot.clear();
    this.gcDeviceIdToSlot.clear();
    this.clickSlots.clear();
    this.gcPhysicalAddressToDeviceId.clear();
    this.gcDeviceInfoCache.clear();
    this.usbControllerIdToGcDeviceId.clear();
    this.usbControllerIdToSlot.clear();
    this.controllerIdToDeviceKey.clear();
    this.usbDeviceKeyToId.clear();
    
    // 清空传统路径设备缓存，下一会话由真实扫描/驱动事件重建
    this.connectedDevices.clear();
    this.deviceStates.clear();
    this.deviceInfoMap.clear();
    this.dpadAxisActive.clear();
    this.notifiedConnectionKeys.clear();
    
    // 重置 GC Kit 设备状态
    this.gcDeviceStates.forEach((state, _deviceId) => {
      state.buttons = 0;
      state.leftStickX = 0;
      state.leftStickY = 0;
      state.rightStickX = 0;
      state.rightStickY = 0;
      state.leftTrigger = 0;
      state.rightTrigger = 0;
    });
    
    Logger.info('GamepadManager', '[GAMEPAD] 会话状态已重置');
  }
  
  /**
   * 清理
   */
  cleanup(): void {
    this.invalidateAllGCRegistrations();

    // 停止鼠标模拟 & 震动
    this.mouseEmulationService.cleanup();
    this.vibrationService.stopAll();

    if (this.gcAxisFlushTimerId !== -1) {
      clearTimeout(this.gcAxisFlushTimerId);
      this.gcAxisFlushTimerId = -1;
    }
    this.gcAxisFlushPending.clear();

    // 取消所有待执行的设备移除防抖定时器
    this.pendingRemovalTimers.forEach((timerId) => clearTimeout(timerId));
    this.pendingRemovalTimers.clear();
    this.pendingUsbRemovalTimers.forEach((timerId) => clearTimeout(timerId));
    this.pendingUsbRemovalTimers.clear();

    // 清理 Game Controller Kit
    if (this.useGameControllerKit) {
      gameControllerService.stopMonitor();
      gameControllerService.setCallbacks(null);
      gameControllerService.uninit();
      this.gcDeviceStates.clear();
      this.gcDeviceIdToSlot.clear();
      this.clickSlots.clear();
      this.gcPhysicalAddressToDeviceId.clear();
      this.gcDeviceInfoCache.clear();
      this.usbControllerIdToGcDeviceId.clear();
      this.usbControllerIdToSlot.clear();
      this.gcDpadAxisActive.clear();
    }
    
    // 清理传统输入
    try {
      inputDevice.off('change');
    } catch (err) {
      // ignore
    }
    
    // 停止 USB 驱动服务
    this.usbDriverService.stop();
    
    this.connectedDevices.clear();
    this.deviceStates.clear();
    this.deviceInfoMap.clear();
    this.dpadAxisActive.clear();
    this.usbDeviceKeyToId.clear();
    this.usbControllerIdToSlot.clear();
    this.deviceKeyToSlot.clear();
    this.controllerIdToDeviceKey.clear();
    this.slotOccupied = [false, false, false, false];
    this.listener = null;
  }
  
  // ==================== UsbDriverListener 实现 ====================
  
  /**
   * USB 控制器状态报告
   * 
   * 混合模式下（GCK + USB 驱动），GCK 已处理所有输入，
   * USB 驱动的状态报告仅用于设备震动/附加功能的状态同步，不重复发送到主机。
   */
  reportControllerState(
    controllerId: number,
    buttonFlags: number,
    leftStickX: number,
    leftStickY: number,
    rightStickX: number,
    rightStickY: number,
    leftTrigger: number,
    rightTrigger: number
  ): void {
    // 混合模式：GCK 已处理输入，跳过 USB 驱动的输入报告避免双重发送
    if (this.useGameControllerKit) {
      return;
    }
    
    let state = this.deviceStates.get(controllerId);
    if (!state) {
      state = this.createEmptyState();
      this.deviceStates.set(controllerId, state);
    }
    
    const clampAxis = (v: number) => Math.max(-AXIS_MAX, Math.min(AXIS_MAX, Math.floor(v * AXIS_MAX)));
    
    const lDz = this.applyStickDeadzone(leftStickX, leftStickY);
    const rDz = this.applyStickDeadzone(rightStickX, rightStickY);
    
    state.buttons = buttonFlags;
    state.leftStickX = clampAxis(lDz[0]);
    state.leftStickY = clampAxis(-lDz[1]);  // Y轴取负与Android一致
    state.rightStickX = clampAxis(rDz[0]);
    state.rightStickY = clampAxis(-rDz[1]);
    state.leftTrigger = Math.max(0, Math.min(TRIGGER_MAX, Math.floor(this.applyTriggerDeadzone(leftTrigger) * TRIGGER_MAX)));
    state.rightTrigger = Math.max(0, Math.min(TRIGGER_MAX, Math.floor(this.applyTriggerDeadzone(rightTrigger) * TRIGGER_MAX)));
    
    this.notifyStateChange(controllerId, state);
  }
  
  /**
   * USB 控制器运动数据报告（陀螺仪/加速度计）
   * 当 USB 手柄自带 IMU 时，直接转发数据到串流
   */
  reportControllerMotion(
    controllerId: number,
    motionType: number,
    x: number,
    y: number,
    z: number
  ): void {
    const slot = this.usbControllerIdToSlot.get(controllerId);
    if (slot === undefined) return;
    // Local aiming is independent of host motion requests and forwarding preferences.
    if (motionType === LI_MOTION_TYPE_GYRO) {
      GyroAssistService.getInstance().onControllerGyro(slot, x, y, z);
    }
    if (!this.gamepadMotionSensorsEnabled) return;
    if (this.requestedPhysicalMotion.has(`${slot}:${motionType}`) && this.sensorDataCallback) {
      this.sensorDataCallback(slot, motionType, x, y, z);
    }
  }

  /**
   * USB 控制器触摸板数据报告
   * 当启用触摸板鼠标模拟时，将触摸位移转换为鼠标移动
   */
  reportTouchpadInput(
    controllerId: number,
    active: boolean,
    x: number,
    y: number
  ): void {
    if (!this.touchpadMouseEnabled || !this.touchpadMouseCallback) {
      return;
    }

    if (active) {
      if (this.touchpadLastX >= 0 && this.touchpadLastY >= 0) {
        // 计算位移差值并转换为鼠标移动
        const deltaX = (x - this.touchpadLastX) * GamepadManager.TOUCHPAD_SENSITIVITY;
        const deltaY = (y - this.touchpadLastY) * GamepadManager.TOUCHPAD_SENSITIVITY;
        if (deltaX !== 0 || deltaY !== 0) {
          this.touchpadMouseCallback(Math.round(deltaX), Math.round(deltaY));
        }
      }
      this.touchpadLastX = x;
      this.touchpadLastY = y;
    } else {
      // 手指离开，重置上次位置
      this.touchpadLastX = -1;
      this.touchpadLastY = -1;
    }
  }

  /**
   * 设置触摸板鼠标回调
   */
  setTouchpadMouseCallback(callback: ((deltaX: number, deltaY: number) => void) | null): void {
    this.touchpadMouseCallback = callback;
  }

  /**
   * 设置控制器触摸板原生触点回调
   * 由 StreamingSession 调用；主机能力门控（LI_FF_CONTROLLER_TOUCH_EVENTS）由回调内部处理
   */
  setControllerTouchCallback(callback: ((controllerNumber: number, eventType: number,
    pointerId: number, x: number, y: number, pressure: number) => void) | null): void {
    // 会话停止/重启时注销回调：先经旧回调对活动触点发 CANCEL（回调闭包以
    // isRunning 守卫，仅在会话仍存活时真正发出），再清空跨会话残留的触点缓存。
    if (this.controllerTouchCallback && this.touchPointStates.size > 0) {
      const slots: Set<number> = new Set<number>();
      this.touchPointStates.forEach((_state, key) => slots.add(Math.floor(key / 2)));
      for (const slot of slots) {
        this.cancelActiveTouchPoints(slot);
      }
    }
    this.controllerTouchCallback = callback;
    this.touchPointStates.clear();
  }

  /**
   * 设置控制器电池状态回调
   */
  setControllerBatteryCallback(callback: ((controllerNumber: number,
    batteryState: number, batteryPercentage: number) => void) | null): void {
    this.controllerBatteryCallback = callback;
  }

  /** DS5 触摸板原始分辨率，用于归一化到协议的 0.0-1.0 */
  private static readonly DS5_TOUCHPAD_WIDTH = 1920;
  private static readonly DS5_TOUCHPAD_HEIGHT = 1080;

  /**
   * USB 控制器多触点触摸板数据报告（DS5 双触点）
   * 计算触点状态转换（down/move/up）并归一化坐标后转发到串流；
   * 触摸板鼠标模拟开启时让位（鼠标模式独占触摸板）。
   */
  reportTouchPoint(
    controllerId: number,
    pointIndex: number,
    active: boolean,
    x: number,
    y: number
  ): void {
    if (this.touchpadMouseEnabled || !this.controllerTouchCallback) {
      return;
    }
    const slot = this.usbControllerIdToSlot.get(controllerId);
    if (slot === undefined) return;

    const key = slot * 2 + pointIndex;
    const prev = this.touchPointStates.get(key);
    const wasActive = prev !== undefined && prev[0];
    if (!wasActive && !active) {
      // 两帧都无手指：不产生事件，也不留缓存
      if (prev !== undefined) this.touchPointStates.delete(key);
      return;
    }

    let eventType: number;
    let sendX = x;
    let sendY = y;
    if (!wasActive && active) {
      eventType = TOUCH_EVENT_DOWN;
      this.touchPointStates.set(key, [true, x, y]);
    } else if (wasActive && !active) {
      eventType = TOUCH_EVENT_UP;
      this.touchPointStates.delete(key);
      sendX = prev![1];
      sendY = prev![2];
    } else {
      // wasActive && active
      if (prev![1] === x && prev![2] === y) {
        return; // 坐标未变，避免按输入报告频率刷 MOVE
      }
      eventType = TOUCH_EVENT_MOVE;
      this.touchPointStates.set(key, [true, x, y]);
    }

    const nx = Math.max(0, Math.min(1, sendX / GamepadManager.DS5_TOUCHPAD_WIDTH));
    const ny = Math.max(0, Math.min(1, sendY / GamepadManager.DS5_TOUCHPAD_HEIGHT));
    this.controllerTouchCallback(slot, eventType, pointIndex, nx, ny, 1.0);
  }

  /** 取消某槽位所有活动触点（设备移除/会话结束时发送 CANCEL） */
  private cancelActiveTouchPoints(slot: number): void {
    if (!this.controllerTouchCallback) return;
    const keysToCancel: number[] = [];
    this.touchPointStates.forEach((_state, key) => {
      if (Math.floor(key / 2) === slot) keysToCancel.push(key);
    });
    for (const key of keysToCancel) {
      this.touchPointStates.delete(key);
      this.controllerTouchCallback(slot, TOUCH_EVENT_CANCEL, key % 2, 0, 0, 0);
    }
  }

  /**
   * USB 控制器电池状态报告
   * 将 DS5 原始充电状态映射为 moonlight 协议的 LI_BATTERY_STATE_* 后转发。
   */
  reportControllerBattery(
    controllerId: number,
    chargingStatus: number,
    batteryPercent: number
  ): void {
    if (!this.controllerBatteryCallback) return;
    const slot = this.usbControllerIdToSlot.get(controllerId);
    if (slot === undefined) return;

    let batteryState: number;
    switch (chargingStatus) {
      case 0x0:
        batteryState = LI_BATTERY_STATE_DISCHARGING;
        break;
      case 0x1:
        batteryState = LI_BATTERY_STATE_CHARGING;
        break;
      case 0x2:
        batteryState = LI_BATTERY_STATE_FULL;
        break;
      case 0xa:
      case 0xb:
        batteryState = LI_BATTERY_STATE_NOT_CHARGING;
        break;
      default:
        batteryState = LI_BATTERY_STATE_UNKNOWN;
        break;
    }
    // 未知态（percent < 0）或异常值统一转为协议的 UNKNOWN 百分比标记
    const reportedPercent = (batteryPercent >= 0 && batteryPercent <= 100)
      ? batteryPercent
      : LI_BATTERY_PERCENTAGE_UNKNOWN;
    this.controllerBatteryCallback(slot, batteryState, reportedPercent);
  }

  private clickSlots = new Set<number>();

  private refreshClickSlots(): void {
    this.clickSlots.clear();
    this.gcDeviceIdToSlot.forEach((slot: number, id: string) => {
      if (gameControllerService.isDualSense(id)) this.clickSlots.add(slot);
    });
  }

  hasDualSenseClick(controllerNumber: number): boolean {
    return this.clickSlots.has(controllerNumber);
  }

  private restoreUsbControllers(): void {
    if (this.useGameControllerKit) return;
    for (const pad of this.usbDriverService.getControllers()) {
      if (pad.isReady() && !this.connectedDevices.has(pad.getControllerId())) this.deviceAdded(pad);
    }
  }

  // PCM and IR negotiation is session-wide. Do not take IR away from a second pad.
  async prepareDs5Pcm(): Promise<Ds5PcmSession | null> {
    try {
      // No extra startup wait for an absent controller or a pending permission dialog.
      const pads = this.usbDriverService.getControllers();
      const pad = pads[0];
      if (pads.length !== 1 || !(pad instanceof DualSenseController) || !pad.isReady() ||
        !pad.isDdkPolling() || pad.getProductId() !== ProductId.DUALSENSE ||
        this.vibrationService.getUsbPcmGain() <= 0) return null;
      const settings = await SettingsService.getInstance().getInputSettings();
      if (settings.usbForwardingEnabled || !settings.ddkHighSpeedPolling || !settings.usbDriverEnabled ||
        !pad.isReady() || this.usbDriverService.getControllerCount() !== 1) return null;
      if (this.getUsbControllerSlot(pad) === undefined) return null;
      if (!await pad.openPcm()) {
        Logger.warn('GamepadManager', 'DualSense ISO OUT 不可用，保留 IR 触觉');
        return null;
      }
      if (!pad.isReady() || this.getUsbControllerSlot(pad) === undefined ||
        this.usbDriverService.getControllerCount() !== 1) {
        pad.closePcm();
        return null;
      }
      Logger.info('GamepadManager', 'DualSense ISO OUT 探测成功，启用原生 PCM 触觉');
      let output: DualSenseController = pad;
      let closed = false;
      const session: Ds5PcmSession = {
        push: (slot: number, sequence: number, flags: number, data: ArrayBuffer): void => {
          if (closed) return;
          // PCM 是会话级协商。热插拔后按当前槽位路由，不能向旧对象或其他槽位发送。
          const controllers = this.usbDriverService.getControllers();
          const current = this.vibrationService.findControllerBySlot(controllers, slot);
          if (!current) {
            if (this.useGameControllerKit && Array.from(this.gcDeviceIdToSlot.values()).includes(slot)) {
              this.vibrationService.handlePcmFrame(slot, sequence, flags, data, true);
            }
            return;
          }
          // 主机强制虚拟 DS5 时，换成普通手柄后仍可能收到 PCM，交给下方马达回退。
          if (current instanceof DualSenseController && current !== output &&
            (!output.isReady() || !controllers.includes(output))) {
            output.closePcm();
            output = current;
            // 每个新对象仅探测一次，等待期间以及失败后走马达回退。
            if (current.isDdkPolling() && current.getProductId() === ProductId.DUALSENSE) {
              current.openPcm().then((ok: boolean) => {
                if (ok && !closed && output === current && current.isReady() &&
                  this.getUsbControllerSlot(current) === slot) {
                  this.listener?.onGamepadCapabilitiesChanged?.(slot, MoonlightControllerType.PS);
                }
              }).catch((err: Error) => Logger.warn('GamepadManager', 'PCM 重连失败: ' + err));
            }
          }
          const nativePcm = current === output && (output.getCapabilities() & ControllerCapabilities.DS5_HAPTICS_PCM) !== 0;
          if (nativePcm) output.playPcm(sequence, flags, data, this.vibrationService.getUsbPcmGain());
          this.vibrationService.handlePcmFrame(slot, sequence, flags, data, nativePcm);
        },
        close: (): void => {
          if (closed) return;
          closed = true;
          output.closePcm();
        }
      };
      return session;
    } catch (err) {
      Logger.warn('GamepadManager', `PCM 探测失败，保留 IR 触觉: ${err}`);
    }
    return null;
  }

  /** 获取指定槽位 USB 驱动报告的设备身份和能力。 */
  getPhysicalControllerCapabilities(controllerNumber: number): number {
    let capabilities = 0;
    for (const controller of this.usbDriverService.getControllers()) {
      if (this.getUsbControllerSlot(controller) !== controllerNumber) continue;
      capabilities |= controller.getCapabilities();
    }
    return capabilities;
  }

  /**
   * 加载触摸板鼠标设置
   */
  async loadTouchpadMouseSetting(): Promise<void> {
    this.touchpadMouseEnabled = await PreferencesUtil.get<boolean>(SettingsKeys.GAMEPAD_TOUCHPAD_MOUSE, false);
    Logger.info('GamepadManager', `[GAMEPAD] 触摸板鼠标模拟: ${this.touchpadMouseEnabled}`);
  }

  // ==================== 摇杆/扳机死区处理 ====================

  /**
   * 加载死区设置
   */
  private async loadDeadzoneSetting(): Promise<void> {
    const percentage = await PreferencesUtil.get<number>(SettingsKeys.DEADZONE, 7);
    this.stickDeadzone = Math.max(1, percentage) / 100.0;
    Logger.info('GamepadManager', `[GAMEPAD] 摇杆死区: ${percentage}% (radius=${this.stickDeadzone})`);
  }

  /**
   * 径向死区处理（对齐 Android handleDeadZone）
   * 当摇杆矢量长度小于死区半径时归零
   * @param x 水平轴值 (-1.0 ~ 1.0)
   * @param y 垂直轴值 (-1.0 ~ 1.0)
   * @returns [x, y] 处理后的值
   */
  private applyStickDeadzone(x: number, y: number): number[] {
    const magnitude = Math.sqrt(x * x + y * y);
    if (magnitude <= this.stickDeadzone) {
      return [0, 0];
    }
    return [x, y];
  }

  /**
   * 扳机死区处理
   * @param value 扳机值 (0.0 ~ 1.0)
   * @returns 处理后的值
   */
  private applyTriggerDeadzone(value: number): number {
    return value <= GamepadManager.TRIGGER_DEADZONE ? 0 : value;
  }

  // ==================== 设备传感器回退 ====================

  /**
   * 加载传感器相关设置
   */
  private async loadSensorSettings(): Promise<void> {
    try {
      const results = await Promise.all([
        PreferencesUtil.get<boolean>(SettingsKeys.GAMEPAD_MOTION_SENSORS, true),
        PreferencesUtil.get<boolean>(SettingsKeys.GAMEPAD_MOTION_FALLBACK, false)
      ]);
      this.gamepadMotionSensorsEnabled = results[0];
      this.sensorFallbackEnabled = results[1];
      Logger.info('GamepadManager', `[GAMEPAD] 设备传感器回退设置: ${results[1]}`);
    } catch (e) {
      this.gamepadMotionSensorsEnabled = true;
      this.sensorFallbackEnabled = false;
    }
  }

  /**
   * 设置传感器数据回调
   * 由 StreamingSession 调用，用于将传感器数据发送到串流
   */
  setSensorDataCallback(callback: ((controllerNumber: number, motionType: number, x: number, y: number, z: number) => void) | null): void {
    this.sensorDataCallback = callback;

    // 同时设置设备传感器服务的回调
    if (callback) {
      this.deviceSensorService.setDataCallback((controllerNumber, motionType, x, y, z) => {
        if (this.sensorDataCallback) {
          this.sensorDataCallback(controllerNumber, motionType, x, y, z);
        }
      });
    } else {
      this.deviceSensorService.setDataCallback(null);
      this.deviceSensorService.disableAll();
      this.usingDeviceSensorFallback = false;
    }
  }

  /**
   * 处理主机请求的运动传感器状态变更
   * 由 StreamingSession 的 setMotionEventState 回调触发
   * 
   * 逻辑参照 Android ControllerHandler.handleSetMotionEventState():
   * 1. 如果手柄自带传感器 → 使用手柄传感器（USB 控制器 IMU）
   * 2. 如果手柄无传感器且用户启用了回退 → 使用设备传感器
   * 3. 如果均不可用 → 忽略
   * 
   * @param controllerNumber 控制器编号
   * @param motionType LI_MOTION_TYPE_ACCEL (0x01) 或 LI_MOTION_TYPE_GYRO (0x02)
   * @param reportRateHz 报告频率，0 表示停止
   */
  handleSetMotionEventState(controllerNumber: number, motionType: number, reportRateHz: number): void {
    Logger.info('GamepadManager', `[GAMEPAD] 主机请求传感器: ctrl=${controllerNumber}, type=${motionType}, rate=${reportRateHz}Hz`);

    if (!this.gamepadMotionSensorsEnabled) {
      Logger.info('GamepadManager', '[GAMEPAD] 传感器功能已被用户禁用');
      return;
    }

    const requestedCapability = motionType === LI_MOTION_TYPE_ACCEL
      ? ControllerCapabilities.ACCEL
      : motionType === LI_MOTION_TYPE_GYRO
        ? ControllerCapabilities.GYRO
        : 0;
    if (requestedCapability === 0) {
      Logger.warn('GamepadManager', `[GAMEPAD] 未知传感器类型: ${motionType}`);
      return;
    }

    const requestKey = `${controllerNumber}:${motionType}`;
    const physicalCapabilities = this.getPhysicalControllerCapabilities(controllerNumber);
    if ((physicalCapabilities & requestedCapability) !== 0) {
      if (reportRateHz > 0) {
        this.requestedPhysicalMotion.add(requestKey);
      } else {
        this.requestedPhysicalMotion.delete(requestKey);
      }
      // 设备传感器只服务控制器 0；其他槽位的物理 IMU 不应改变其全局状态。
      if (controllerNumber === 0) {
        this.deviceSensorService.setMotionEventState(motionType, 0);
        this.usingDeviceSensorFallback = false;
      }
      Logger.info('GamepadManager', `[GAMEPAD] 物理手柄传感器: ${reportRateHz > 0 ? '启用' : '禁用'}`);
      return;
    }

    this.requestedPhysicalMotion.delete(requestKey);

    // 回退到设备传感器
    if (!this.sensorFallbackEnabled) {
      Logger.info('GamepadManager', '[GAMEPAD] 设备传感器回退未启用');
      return;
    }

    // 仅对控制器 0 使用设备传感器回退（和 Android 一致）
    if (controllerNumber !== 0) {
      Logger.info('GamepadManager', `[GAMEPAD] 仅控制器 0 支持设备传感器回退 (当前: ${controllerNumber})`);
      return;
    }

    // 检查设备传感器可用性
    if (motionType === LI_MOTION_TYPE_GYRO && !this.deviceSensorService.hasGyroscope()) {
      Logger.warn('GamepadManager', '[GAMEPAD] 设备没有陀螺仪');
      return;
    }
    if (motionType === LI_MOTION_TYPE_ACCEL && !this.deviceSensorService.hasAccelerometer()) {
      Logger.warn('GamepadManager', '[GAMEPAD] 设备没有加速度计');
      return;
    }

    // 设置设备传感器的控制器编号
    this.deviceSensorService.setControllerNumber(controllerNumber);

    // 启用/禁用设备传感器
    this.deviceSensorService.setMotionEventState(motionType, reportRateHz);

    this.usingDeviceSensorFallback = reportRateHz > 0;
    Logger.info('GamepadManager', `[GAMEPAD] 设备传感器回退: ${this.usingDeviceSensorFallback ? '启用' : '禁用'}`);
  }

  /** 仅对启用运动上报的槽位声明传感器，设备传感器只补充槽位 0。 */
  getSensorCapabilities(controllerNumber: number, physicalCaps: number): number {
    if (!this.gamepadMotionSensorsEnabled) return 0;
    let capabilities = physicalCaps & (ControllerCapabilities.ACCEL | ControllerCapabilities.GYRO);
    if (this.sensorFallbackEnabled && controllerNumber === 0) {
      if (this.deviceSensorService.hasAccelerometer()) capabilities |= ControllerCapabilities.ACCEL;
      if (this.deviceSensorService.hasGyroscope()) capabilities |= ControllerCapabilities.GYRO;
    }
    return capabilities;
  }

  /**
   * 停止所有传感器（串流断开时调用）
   */
  stopAllSensors(): void {
    GyroAssistService.getInstance().dispose();
    this.deviceSensorService.disableAll();
    this.requestedPhysicalMotion.clear();
    this.usingDeviceSensorFallback = false;
    this.sensorDataCallback = null;
    Logger.info('GamepadManager', '[GAMEPAD] 所有传感器已停止');
  }
  
  /**
   * USB 设备移除
   */
  deviceRemoved(controller: AbstractController): void {
    const controllerId = controller.getControllerId();
    const deviceKey = controller.getDeviceKey();
    Logger.info('GamepadManager', `[GAMEPAD-USB] 设备移除: ID=${controllerId}, Key=${deviceKey}`);

    // 混合模式保留 GCK 输入，仅移除 USB 提供的体感、触摸和反馈。
    if (this.useGameControllerKit) {
      const slot = this.getUsbControllerSlot(controller);
      this.usbDeviceKeyToId.delete(deviceKey);
      this.controllerIdToDeviceKey.delete(controllerId);
      this.usbControllerIdToGcDeviceId.delete(controllerId);
      this.usbControllerIdToSlot.delete(controllerId);
      if (slot !== undefined) {
        GyroAssistService.getInstance().removeControllerMotion(slot);
        this.vibrationService.clearControllerSource(slot);
        this.cancelActiveTouchPoints(slot);
      }
      Logger.info('GamepadManager', '[GAMEPAD-USB] 混合模式: 已清理 USB 路由');
      return;
    }

    if (!this.connectedDevices.has(controllerId)) return;

    const gyroSlot = this.usbControllerIdToSlot.get(controllerId);
    if (gyroSlot !== undefined) GyroAssistService.getInstance().removeController(gyroSlot);

    // 防抖：某些手柄（如雷蛇）频繁闪断导致反复 disconnect/reconnect toast。
    // 延迟处理移除事件，如果设备在延迟内通过 deviceAdded 重新出现则取消移除。
    const existingTimer = this.pendingUsbRemovalTimers.get(deviceKey);
    if (existingTimer !== undefined) {
      clearTimeout(existingTimer);
    }
    Logger.info('GamepadManager', `[GAMEPAD-USB] 设备短暂断开，${GamepadManager.DEVICE_REMOVAL_DEBOUNCE_MS}ms 防抖: Key=${deviceKey}`);
    const timerId = setTimeout(() => {
      this.pendingUsbRemovalTimers.delete(deviceKey);
      // 防抖超时 — 设备确实已断开
      if (!this.connectedDevices.has(controllerId)) return;
      const slot = this.getControllerSlot(controllerId);
      Logger.info('GamepadManager', `[GAMEPAD-USB] 防抖超时，确认移除: ID=${controllerId}, Key=${deviceKey}, Slot=${slot}`);
      this.connectedDevices.delete(controllerId);
      this.deviceStates.delete(controllerId);
      this.deviceInfoMap.delete(controllerId);
      this.usbDeviceKeyToId.delete(deviceKey);
      this.controllerIdToDeviceKey.delete(controllerId);
      // 槽位映射删除前先取消该槽位活动触点，避免主机侧触点悬死
      this.cancelActiveTouchPoints(slot);
      this.usbControllerIdToSlot.delete(controllerId);
      this.releaseSlotForDevice(deviceKey);
      this.dpadAxisActive.delete(controllerId);
      this.vibrationService.clearControllerSource(slot);
      this.notifyGamepadDisconnectedByKey(deviceKey, slot);
    }, GamepadManager.DEVICE_REMOVAL_DEBOUNCE_MS);
    this.pendingUsbRemovalTimers.set(deviceKey, timerId);
  }
  
  /**
   * USB 设备添加
   */
  deviceAdded(controller: AbstractController): void {
    const controllerId = controller.getControllerId();
    const vendorId = controller.getVendorId();
    const productId = controller.getProductId();
    const deviceKey = controller.getDeviceKey();
    
    // 混合模式：GCK 处理设备管理和输入，USB 驱动只提供震动/附加功能
    // 不注册设备、不分配槽位、不通知 listener（避免与 GCK 双重注册）
    if (this.useGameControllerKit) {
      const name = this.getControllerFriendlyName(vendorId, productId);
      // 仅记录 USB 设备 key → 用于震动路由
      this.usbDeviceKeyToId.set(deviceKey, controllerId);
      this.controllerIdToDeviceKey.set(controllerId, deviceKey);
      this.refreshUsbControllerMappings();
      const slot = this.getUsbControllerSlot(controller);
      if (slot !== undefined) {
        const controllerType = MoonlightControllerType.fromVendorProduct(vendorId, productId);
        this.listener?.onGamepadCapabilitiesChanged?.(slot, controllerType);
      }
      this.vibrationService.rerenderAllSources();
      Logger.info('GamepadManager', `[GAMEPAD-USB] 混合模式: 记录 USB 设备用于震动: ${name} (ID=${controllerId})`);
      return;
    }
    
    // 检查是否有待执行的防抖移除定时器（设备闪断后重新出现）
    // 如有则取消定时器，走正常注册流程但跳过连接 toast
    let silentReconnect = false;
    const pendingTimer = this.pendingUsbRemovalTimers.get(deviceKey);
    if (pendingTimer !== undefined) {
      clearTimeout(pendingTimer);
      this.pendingUsbRemovalTimers.delete(deviceKey);
      Logger.info('GamepadManager', `[GAMEPAD-USB] 设备闪断后恢复，静默重连: Key=${deviceKey}, newID=${controllerId}`);
      silentReconnect = true;
    }
    
    // 防止重复添加
    if (this.connectedDevices.has(controllerId)) {
      GamepadManager.DEBUG && Logger.info('GamepadManager', `[GAMEPAD-USB] 控制器 ID=${controllerId} 已存在，跳过`);
      return;
    }
    
    // 处理设备重连（同一物理设备，不同 controllerId）
    this.handleDeviceReconnect(deviceKey, controllerId);
    
    // 获取友好名称
    const name = this.getControllerFriendlyName(vendorId, productId);
    
    // 分配槽位
    const slot = this.allocateSlotForDevice(deviceKey);
    if (slot < 0) {
      Logger.warn('GamepadManager', `[GAMEPAD-USB] 无法分配槽位，设备被忽略: ${name}`);
      return;
    }
    
    // 注册设备
    this.registerUsbDevice(controllerId, deviceKey, name, vendorId, productId);
    this.vibrationService.rerenderAllSources();
    const ddkTag = controller.isDdkPolling() ? ' [DDK]' : '';
    
    if (silentReconnect) {
      Logger.info('GamepadManager', `[GAMEPAD-USB] 设备静默重连完成: ${name}${ddkTag} (ID=${controllerId}, Slot=${slot})`);
    } else {
      Logger.info('GamepadManager', `[GAMEPAD-USB] 设备添加: ${name}${ddkTag} (ID=${controllerId}, Slot=${slot})`);
      const ctrlType = MoonlightControllerType.fromVendorProduct(vendorId, productId);
      this.notifyGamepadConnectedOnce(deviceKey, slot, `${name}${ddkTag}`, ctrlType);
    }
  }
  
  /**
   * 处理设备重连
   */
  private handleDeviceReconnect(deviceKey: string, newControllerId: number): void {
    const existingControllerId = this.usbDeviceKeyToId.get(deviceKey);
    if (existingControllerId !== undefined && existingControllerId !== newControllerId) {
      Logger.info('GamepadManager', `[GAMEPAD-USB] 设备重连: Key=${deviceKey}, 旧ID=${existingControllerId}, 新ID=${newControllerId}`);
      // 清理旧记录但保留槽位
      this.connectedDevices.delete(existingControllerId);
      this.deviceStates.delete(existingControllerId);
      this.deviceInfoMap.delete(existingControllerId);
      this.controllerIdToDeviceKey.delete(existingControllerId);
      this.usbControllerIdToSlot.delete(existingControllerId);
    }
  }
  
  /**
   * 获取控制器友好名称
   */
  private getControllerFriendlyName(vendorId: number, productId: number): string {
    if (vendorId === VendorId.MICROSOFT) {
      return 'Xbox Controller';
    }
    if (vendorId === VendorId.SONY) {
      if (productId === ProductId.DUALSENSE || productId === ProductId.DUALSENSE_EDGE) {
        return 'DualSense Controller';
      }
      return 'DualShock 4 Controller';
    }
    if (vendorId === VendorId.NINTENDO) {
      if (productId === ProductId.SWITCH_PRO) {
        return 'Switch Pro Controller';
      }
      return 'Nintendo Joy-Con';
    }
    return `USB Controller (VID:0x${vendorId.toString(16)}, PID:0x${productId.toString(16)})`;
  }
  
  /**
   * 注册 USB 设备
   */
  private registerUsbDevice(
    controllerId: number, 
    deviceKey: string, 
    name: string, 
    vendorId: number, 
    productId: number
  ): void {
    this.connectedDevices.set(controllerId, name);
    this.deviceStates.set(controllerId, this.createEmptyState());
    this.usbDeviceKeyToId.set(deviceKey, controllerId);
    this.controllerIdToDeviceKey.set(controllerId, deviceKey);
    const slot = this.deviceKeyToSlot.get(deviceKey);
    if (slot !== undefined) this.usbControllerIdToSlot.set(controllerId, slot);
    
    this.deviceInfoMap.set(controllerId, {
      id: controllerId,
      name, vendor: vendorId, product: productId,
      isUsb: true, bus: DeviceBusType.BUS_USB
    });
  }
  
  /**
   * 刷新 USB 设备
   */
  // ==================== 震动处理（委托 GamepadVibrationService） ====================

  /** 处理震动反馈 */
  handleRumble(controllerNumber: number, lowFreqMotor: number, highFreqMotor: number): void {
    this.vibrationService.handleRumble(controllerNumber, lowFreqMotor, highFreqMotor);
  }

  /**
   * 处理设备无关的 DualSense IR v2 authored haptics。
   *
   * IR 与普通 rumble 使用独立来源状态，不能通过 handleRumble 转发，
   * 否则一帧 IR 会覆盖同一槽位仍在持续的普通振动。
   */
  handleDs5HapticsIrV2(frame: Ds5HapticsIrV2Frame): void {
    this.vibrationService.handleDs5HapticsIrV2(frame);
  }

  /** Route a raw DualSense adaptive trigger update to its controller slot. */
  handleAdaptiveTriggers(frame: AdaptiveTriggersFrame): void {
    this.vibrationService.handleAdaptiveTriggers(frame);
  }

  /** 处理扳机震动 */
  handleRumbleTriggers(controllerNumber: number, leftTrigger: number, rightTrigger: number): void {
    this.vibrationService.handleRumbleTriggers(controllerNumber, leftTrigger, rightTrigger);
  }

  /** 更新音频来源的 USB 振动；由平台层与游戏振动统一混合。 */
  submitAudioUsbRumble(controllerNumber: number,
    lowFreqMotor: number, highFreqMotor: number): void {
    this.vibrationService.submitAudioUsbRumble(
      controllerNumber, lowFreqMotor, highFreqMotor);
  }

  /** 更新音频来源的设备触觉；最终只有振动服务写系统马达。 */
  submitAudioDeviceHaptics(continuous: number, transient: number,
    transientDurationMs: number, sharpness: number, hasTransient: boolean,
    activeScene: number, frameFlags: AudioHapticFrameFlag): void {
    this.vibrationService.submitAudioDeviceHaptics(
      continuous,
      transient,
      transientDurationMs,
      sharpness,
      hasTransient,
      activeScene,
      frameFlags
    );
  }

  /** 只清除音频来源的设备触觉，保留游戏振动。 */
  clearAudioDeviceHaptics(): void {
    this.vibrationService.clearAudioDeviceHaptics();
  }

  /** 检查是否有 USB 控制器连接 */
  hasUsbControllers(): boolean {
    return this.vibrationService.hasUsbControllers();
  }

  /** 立即停止所有振动（设备马达 + USB 控制器马达） */
  stopAllVibration(): void {
    this.vibrationService.stopAll();
  }
}
