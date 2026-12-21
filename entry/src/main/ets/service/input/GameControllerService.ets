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
 * Game Controller Kit Native 封装
 * 
 * 提供统一的 USB/蓝牙手柄输入接口
 * 基于 HarmonyOS Game Controller Kit (API 21+)
 */

import { inputDevice } from '@kit.InputKit';
import { PreferencesUtil } from '../../utils/PreferencesUtil';
import { SettingsKeys } from '../SettingsService';
import nativeLib from 'libmoonlight_nativelib.so';
import { Logger } from '../../common/Logger';
import { DualSenseGckQuirk, DS5_TOUCHPAD_CODE } from './DualSenseGckQuirk';

/**
 * 设备信息
 */
export interface GameControllerDeviceInfo {
  deviceId: string;
  name: string;
  product: number;
  deviceType: number;  // 0=未知, 1=手柄
  isConnected: boolean;
  physicalAddress?: string;  // 物理地址，用于去重同一物理设备的多个 HID 接口
}

/**
 * 设备状态变化回调
 */
export type DeviceCallback = (deviceId: string, isConnected: boolean, info: GameControllerDeviceInfo) => void;

/**
 * 按键事件回调
 */
export type ButtonCallback = (deviceId: string, buttonCode: number, isPressed: boolean) => void;

/**
 * 轴事件回调
 */
export type AxisCallback = (deviceId: string, axisType: number, x: number, y: number) => void;

/**
 * Game Controller Kit 原生接口
 */
interface NativeGameController {
  isAvailable(): boolean;
  init(): number;
  uninit(): void;
  startMonitor(): number;
  stopMonitor(): void;
  pauseInputMonitor(): void;   // 暂停输入监听（保留设备上下线监听）
  resumeInputMonitor(): void;  // 恢复输入监听
  setDeviceCallback(callback: DeviceCallback | null): void;
  setButtonCallback(callback: ButtonCallback | null): void;
  setAxisCallback(callback: AxisCallback | null): void;
  getDeviceCount(): number;
  getDeviceInfo(index: number): GameControllerDeviceInfo | null;
  heartbeatCheck(): number;  // 心跳检测 - 返回断开的设备数量
  refreshDevices(): number;  // 主动刷新设备缓存 - 返回新发现的设备数量
  
  // 常量
  AXIS_LEFT_THUMBSTICK: number;
  AXIS_RIGHT_THUMBSTICK: number;
  AXIS_DPAD: number;
  AXIS_LEFT_TRIGGER: number;
  AXIS_RIGHT_TRIGGER: number;
  
  KEYCODE_BUTTON_A: number;
  KEYCODE_BUTTON_B: number;
  KEYCODE_BUTTON_X: number;
  KEYCODE_BUTTON_Y: number;
}

/**
 * 原生库模块接口
 */
interface NativeLibModule {
  GameController?: NativeGameController;
}

// 获取原生模块
const native = (nativeLib as NativeLibModule).GameController;

/**
 * 轴类型常量
 */
export class AxisType {
  static readonly LEFT_THUMBSTICK = 0;
  static readonly RIGHT_THUMBSTICK = 1;
  static readonly DPAD = 2;
  static readonly LEFT_TRIGGER = 3;
  static readonly RIGHT_TRIGGER = 4;
}

/**
 * 按键码常量。
 * 2301-2312/2314/2315 来自 GCK；2313 是 InputKit 兼容键，
 * 部分手柄会用它上报 Guide/Home/Mode。
 */
export class ButtonCode {
  static readonly BUTTON_A = 2301;
  static readonly BUTTON_B = 2302;
  static readonly BUTTON_C = 2303;
  static readonly BUTTON_X = 2304;
  static readonly BUTTON_Y = 2305;
  static readonly LEFT_SHOULDER = 2307;
  static readonly RIGHT_SHOULDER = 2308;
  static readonly LEFT_TRIGGER = 2309;
  static readonly RIGHT_TRIGGER = 2310;
  static readonly BUTTON_HOME = 2311;  // GCK ButtonHome，实测常对应 Select/Back
  static readonly BUTTON_MENU = 2312;  // GCK ButtonMenu，Start/Menu
  static readonly LEFT_THUMBSTICK = 2314;
  static readonly RIGHT_THUMBSTICK = 2315;
  static readonly TOUCHPAD = DS5_TOUCHPAD_CODE;  // DualSense 触控板按下(DualSenseGckQuirk)
  static readonly DPAD_UP = 2012;
  static readonly DPAD_DOWN = 2013;
  static readonly DPAD_LEFT = 2014;
  static readonly DPAD_RIGHT = 2015;
}

// 按键码到 Moonlight 按钮标志的映射已统一在 GamepadManager.ets 的 gcButtonMap 中
// 此处仅保留 ButtonCode 常量类供引用

interface PendingButton {
  key: string;
  emit: () => void;
}

/** 识别期间保留按键顺序和每个轴的最新值。 */
class PendingControllerInput {
  private buttons: PendingButton[] = [];
  private prefix = new Map<string, () => void>();
  private axes = new Map<number, () => void>();

  button(key: string, emit: () => void): void {
    // 保留最近 128 次变化。更早的部分按来源和键压缩成回放起点，
    // 避免其他键的重复事件挤掉仍然按住的键或它最后一次释放。
    if (this.buttons.length >= 128) {
      const old = this.buttons.shift();
      if (old) {
        this.prefix.delete(old.key);
        this.prefix.set(old.key, old.emit);
      }
    }
    this.buttons.push({ key, emit });
  }

  axis(type: number, emit: () => void): void {
    this.axes.set(type, emit);
  }

  flush(): void {
    for (const emit of this.prefix.values()) emit();
    for (const button of this.buttons) button.emit();
    for (const emit of this.axes.values()) emit();
  }
}

/** Game Controller Kit 服务，统一处理 USB 和蓝牙手柄输入。 */
export class GameControllerService {
  private static instance: GameControllerService;
  private initialized: boolean = false;
  private monitoring: boolean = false;
  
  /** 鸿蒙 GCK 的 DualSense 映射修正,见 DualSenseGckQuirk.ets */
  private dualSenseQuirk = new DualSenseGckQuirk();

  private mappingGeneration = 0;
  private knownDevices = new Set<string>();
  private pendingInputs = new Map<string, PendingControllerInput>();

  isDualSense(deviceId: string): boolean {
    return this.dualSenseQuirk.enabled(deviceId);
  }

  dualSenseKeySource(inputId: number): string | undefined {
    return this.dualSenseQuirk.source(inputId);
  }

  // R1 仅来自 InputKit。识别完成后按数字 ID 校验归属，再交付给原监听者。
  handleDualSenseKey(inputId: number, code: number, pressed: boolean): void {
    const mapped = DualSenseGckQuirk.mapKeyEvent(code);
    const callback = this.buttonCallback;
    if (inputId < 0 || mapped === undefined || !callback) return;
    const source = this.dualSenseKeySource(inputId);
    if (source !== undefined) {
      callback(source, mapped, pressed);
      return;
    }
    this.pendingInputs.forEach((events: PendingControllerInput, id: string) => {
      events.button(`key:${inputId}:${code}`, () => {
        if (callback === this.buttonCallback && this.dualSenseKeySource(inputId) === id) {
          callback(id, mapped, pressed);
        }
      });
    });
  }

  // 只在枚举和热插拔时查询 InputKit，轴事件不做设备查询。
  private async refreshMapping(devices: GameControllerDeviceInfo[]): Promise<void> {
    const generation = ++this.mappingGeneration;
    // 首次查询期间暂存事件，避免按下和释放分别使用两套映射。
    const connected = new Set<string>();
    for (const device of devices) {
      connected.add(device.deviceId);
      if (device.product === 0x0CE6 && !this.knownDevices.has(device.deviceId)) {
        this.pendingInputs.set(device.deviceId, new PendingControllerInput());
      }
    }
    this.knownDevices = connected;
    this.dualSenseQuirk.retainConnected(connected);
    for (const id of this.pendingInputs.keys()) {
      if (!connected.has(id)) this.pendingInputs.delete(id);
    }
    if (this.pendingInputs.size === 0) return;
    let enabled = true;
    try {
      enabled = await PreferencesUtil.get<boolean>(SettingsKeys.DUALSENSE_GCK_MAPPING, true);
    } catch (err) {
      Logger.warn('GameControllerService', 'DualSense 设置读取失败: ' + String(err));
    }
    if (generation !== this.mappingGeneration) return;

    // GCK ONLINE 可能早于 InputKit。只重试还没有交付首个事件的新设备。
    if (enabled) {
      for (const delay of [0, 80, 200, 400]) {
        if (delay > 0) {
          await new Promise<void>((resolve) => { setTimeout(resolve, delay); });
          if (generation !== this.mappingGeneration) return;
        }
        const inputs: inputDevice.InputDeviceData[] = [];
        try {
          const ids = await inputDevice.getDeviceList();
          if (generation !== this.mappingGeneration) return;
          for (const id of ids) {
            try {
              inputs.push(inputDevice.getDeviceInfoSync(id));
            } catch {
              // 枚举期间设备可能已断开。
            }
          }
        } catch (err) {
          Logger.warn('GameControllerService', 'DualSense 设备查询失败: ' + String(err));
        }
        if (generation !== this.mappingGeneration) return;
        const waiting = new Set<string>(Array.from(this.pendingInputs.keys()));
        this.dualSenseQuirk.configure(devices, inputs, waiting);
        for (const id of waiting) {
          // 已确认是 USB 的设备无需等待蓝牙重试。
          const device = devices.find((d: GameControllerDeviceInfo) => d.deviceId === id);
          const phys = (device?.physicalAddress || '').trim().toLowerCase();
          const usb = phys.length > 0 && inputs.some((d: inputDevice.InputDeviceData) =>
            d.product === 0x0CE6 && d.bus === 0x03 && (d.phys || '').trim().toLowerCase() === phys);
          if (!usb && !this.isDualSense(id)) continue;
          const events = this.pendingInputs.get(id);
          this.pendingInputs.delete(id);
          events?.flush();
        }
        if (this.pendingInputs.size === 0) return;
      }
    }
    const pending = this.pendingInputs;
    this.pendingInputs = new Map<string, PendingControllerInput>();
    pending.forEach((events: PendingControllerInput) => events.flush());
  }

  private deviceCallback: DeviceCallback | null = null;
  private buttonCallback: ButtonCallback | null = null;
  private axisCallback: AxisCallback | null = null;
  
  private constructor() {}
  
  static getInstance(): GameControllerService {
    if (!GameControllerService.instance) {
      GameControllerService.instance = new GameControllerService();
    }
    return GameControllerService.instance;
  }
  
  /**
   * 检查 Game Controller Kit 是否可用
   */
  isAvailable(): boolean {
    if (!native) {
      Logger.warn('GameControllerService', '[GameController] Native 模块不可用');
      return false;
    }
    return native.isAvailable();
  }
  
  /**
   * 初始化服务
   */
  init(): boolean {
    if (!native) {
      Logger.error('GameControllerService', '[GameController] Native 模块不可用');
      return false;
    }
    
    if (this.initialized) {
      Logger.warn('GameControllerService', '[GameController] 已初始化');
      return true;
    }
    
    const result = native.init();
    if (result === 0) {
      this.initialized = true;
      Logger.info('GameControllerService', '[GameController] 初始化成功');
      return true;
    } else {
      Logger.error('GameControllerService', `[GameController] 初始化失败: ${result}`);
      return false;
    }
  }
  
  /**
   * 反初始化
   */
  uninit(): void {
    if (!native || !this.initialized) return;
    
    this.stopMonitor();
    this.refreshMapping([]);
    native.uninit();
    this.initialized = false;
    Logger.info('GameControllerService', '[GameController] 已反初始化');
  }
  
  /**
   * 设置设备状态变化回调
   */
  setDeviceCallback(callback: DeviceCallback | null): void {
    this.deviceCallback = callback;
    this.refreshMapping(callback ? this.getAllDevices() : []);
    if (native) {
      native.setDeviceCallback(callback === null ? null :
        (deviceId: string, isConnected: boolean, info: GameControllerDeviceInfo) => {
          this.refreshMapping(this.getAllDevices());
          callback(deviceId, isConnected, info);
        });
    }
  }
  
  /**
   * 设置按键事件回调
   */
  setButtonCallback(callback: ButtonCallback | null): void {
    this.buttonCallback = callback;
    if (native) {
      native.setButtonCallback(callback === null ? null : (id: string, code: number, pressed: boolean) => {
        const pending = this.pendingInputs.get(id);
        if (pending) {
          pending.button(`gc:${code}`, () => this.emitButton(id, code, pressed));
          return;
        }
        this.emitButton(id, code, pressed);
      });
    }
  }
  
  /**
   * 设置轴事件回调
   */
  setAxisCallback(callback: AxisCallback | null): void {
    this.axisCallback = callback;
    if (native) {
      native.setAxisCallback(callback === null ? null : (id: string, type: number, x: number, y: number) => {
        const pending = this.pendingInputs.get(id);
        if (pending) {
          pending.axis(type, () => this.emitAxis(id, type, x, y));
          return;
        }
        this.emitAxis(id, type, x, y);
      });
    }
  }
  
  private emitButton(id: string, code: number, pressed: boolean): void {
    this.buttonCallback?.(id, this.isDualSense(id) ? DualSenseGckQuirk.mapButton(code) : code, pressed);
  }

  private emitAxis(id: string, type: number, x: number, y: number): void {
    const callback = this.axisCallback;
    if (!callback) return;
    if (this.isDualSense(id) && this.dualSenseQuirk.mapAxis(id, type, x, y,
      (t: number, ax: number, ay: number) => callback(id, t, ax, ay))) return;
    callback(id, type, x, y);
  }

  /**
   * 开始监听
   */
  startMonitor(): boolean {
    if (!native || !this.initialized) {
      Logger.error('GameControllerService', '[GameController] 未初始化');
      return false;
    }
    
    if (this.monitoring) {
      // 即使已在监听，也调用 native 层以恢复可能被暂停的输入监听
      native.startMonitor();
      return true;
    }
    
    const result = native.startMonitor();
    if (result === 0) {
      this.monitoring = true;
      this.refreshMapping(this.getAllDevices());
      Logger.info('GameControllerService', '[GameController] 开始监听');
      return true;
    } else {
      Logger.error('GameControllerService', `[GameController] 开始监听失败: ${result}`);
      return false;
    }
  }
  
  /**
   * 停止监听
   */
  stopMonitor(): void {
    if (!native || !this.monitoring) return;
    
    native.stopMonitor();
    this.monitoring = false;
    Logger.info('GameControllerService', '[GameController] 停止监听');
  }

  /**
   * 暂停输入监听（仅按键+轴），保留设备上下线监听
   * 用于无手柄场景减少系统轮询干扰，同时保持设备热插拔检测
   */
  pauseInputMonitor(): void {
    if (!native || !this.monitoring) return;
    native.pauseInputMonitor();
    Logger.info('GameControllerService', '[GameController] 暂停输入监听（设备监听保持活跃）');
  }

  /**
   * 恢复输入监听（重新注册按键+轴）
   * 在手柄重新连接时调用
   */
  resumeInputMonitor(): void {
    if (!native || !this.monitoring) return;
    native.resumeInputMonitor();
    Logger.info('GameControllerService', '[GameController] 恢复输入监听');
  }

  /**
   * 获取已连接设备数量
   */
  getDeviceCount(): number {
    if (!native) return 0;
    return native.getDeviceCount();
  }
  
  /**
   * 获取设备信息
   */
  getDeviceInfo(index: number): GameControllerDeviceInfo | null {
    if (!native) return null;
    return native.getDeviceInfo(index);
  }
  
  /**
   * 获取所有已连接设备
   */
  getAllDevices(): GameControllerDeviceInfo[] {
    const devices: GameControllerDeviceInfo[] = [];
    const count = this.getDeviceCount();
    for (let i = 0; i < count; i++) {
      const info = this.getDeviceInfo(i);
      if (info) {
        devices.push(info);
      }
    }
    return devices;
  }

  /**
   * 主动刷新设备缓存
   * 
   * 调用 OH_GameDevice_GetAllDeviceInfos() 重新查询系统，
   * 并与内部缓存做差异比较，触发 ONLINE/OFFLINE 回调。
   * 
   * 用途：USB 驱动释放设备后，GCK 监听器可能不会立即收到 ONLINE 事件。
   *       此方法可显式刷新设备列表。
   * 
   * @returns 新发现的设备数量 (>=0)，负值表示错误
   */
  refreshDeviceCache(): number {
    if (!native || !this.initialized) {
      Logger.warn('GameControllerService', '[GameController] refreshDeviceCache: 未初始化');
      return -1;
    }
    const result = native.refreshDevices();
    Logger.info('GameControllerService', `[GameController] refreshDeviceCache: 新发现 ${result} 个设备`);
    return result;
  }

  /**
   * 心跳检测 - 检查设备是否仍然连接
   * 
   * 对于某些设备（如雷蛇手柄），电源管理不透明，
   * 系统可能不会及时发送断开事件。
   * 此函数通过重新查询设备列表来检测设备断开。
   * 
   * @returns 断开的设备数量
   */
  heartbeatCheck(): number {
    if (!native || !this.initialized || !this.monitoring) {
      return 0;
    }
    return native.heartbeatCheck();
  }
}

// 导出单例
export const gameControllerService = GameControllerService.getInstance();
