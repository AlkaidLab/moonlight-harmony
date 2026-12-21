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
import { ProductId } from './GamepadTypes';
import { DualSenseGckQuirk } from './DualSenseGckQuirk';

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

export interface ControllerCallbacks {
  device: DeviceCallback;
  button: ButtonCallback;
  axis: AxisCallback;
  mappingChanged?: () => void;
}

interface PendingButton {
  code: number;
  pressed: boolean;
  inputId?: number;
}

interface PendingAxis {
  x: number;
  y: number;
}

/** 最近 128 次按键变化按顺序回放，更早的按来源和键压缩为起始状态。 */
class PendingControllerInput {
  buttons: PendingButton[] = [];
  prefix = new Map<string, PendingButton>();
  axes = new Map<number, PendingAxis>();

  button(code: number, pressed: boolean, inputId?: number): void {
    if (this.buttons.length >= 128) {
      const old = this.buttons.shift();
      if (old) {
        const key = `${old.inputId ?? -1}:${old.code}`;
        this.prefix.delete(key);
        this.prefix.set(key, old);
      }
    }
    this.buttons.push({ code, pressed, inputId });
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

  handleDualSenseKey(inputId: number, code: number, pressed: boolean): void {
    const mapped = DualSenseGckQuirk.mapKeyEvent(code);
    if (inputId < 0 || mapped === undefined || !this.callbacks) return;
    const source = this.dualSenseQuirk.source(inputId);
    if (source !== undefined) {
      this.callbacks.button(source, mapped, pressed);
      return;
    }
    for (const events of this.pendingInputs.values()) events.button(mapped, pressed, inputId);
  }

  private flush(id: string): void {
    const events = this.pendingInputs.get(id);
    this.pendingInputs.delete(id);
    const target = this.callbacks;
    if (!events || !target) return;
    const emit = (event: PendingButton): void => {
      if (this.callbacks !== target) return;
      if (event.inputId === undefined) this.emitButton(id, event.code, event.pressed);
      else if (this.dualSenseQuirk.source(event.inputId) === id) target.button(id, event.code, event.pressed);
    };
    events.prefix.forEach(emit);
    events.buttons.forEach(emit);
    events.axes.forEach((axis: PendingAxis, type: number) => {
      if (this.callbacks === target) this.emitAxis(id, type, axis.x, axis.y);
    });
  }

  // 只在枚举和热插拔时查询 InputKit，轴事件不做设备查询。
  private async refreshMapping(devices: GameControllerDeviceInfo[]): Promise<void> {
    const generation = ++this.mappingGeneration;
    // 首次查询期间暂存事件，避免按下和释放分别使用两套映射。
    const connected = new Set<string>();
    for (const device of devices) {
      connected.add(device.deviceId);
      if (device.product === ProductId.DUALSENSE && !this.knownDevices.has(device.deviceId)) {
        this.pendingInputs.set(device.deviceId, new PendingControllerInput());
      }
    }
    this.knownDevices = connected;
    this.dualSenseQuirk.retainConnected(connected);
    this.callbacks?.mappingChanged?.();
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
        const ready = this.dualSenseQuirk.configure(devices, inputs, waiting);
        if (ready.size > 0) this.callbacks?.mappingChanged?.();
        for (const id of waiting) {
          if (!ready.has(id)) continue;
          if (generation !== this.mappingGeneration) return;
          this.flush(id);
        }
        if (this.pendingInputs.size === 0) return;
      }
    }
    for (const id of Array.from(this.pendingInputs.keys())) {
      if (generation !== this.mappingGeneration) return;
      this.flush(id);
    }
  }

  private callbacks: ControllerCallbacks | null = null;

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
    this.setCallbacks(null);
    native.uninit();
    this.initialized = false;
    Logger.info('GameControllerService', '[GameController] 已反初始化');
  }
  
  /** 三个通道一起换绑；旧队列、未配对的半轴和已排队的原生回调都属于旧监听者。 */
  setCallbacks(target: ControllerCallbacks | null): void {
    this.callbacks = target;
    this.dualSenseQuirk.resetAxes();
    this.pendingInputs.forEach((_: PendingControllerInput, id: string) => {
      this.pendingInputs.set(id, new PendingControllerInput());
    });
    this.refreshMapping(target ? this.getAllDevices() : []);
    if (!native) return;
    native.setDeviceCallback(!target ? null : (id: string, connected: boolean, info: GameControllerDeviceInfo) => {
      if (this.callbacks !== target) return;
      this.refreshMapping(this.getAllDevices());
      target.device(id, connected, info);
    });
    native.setButtonCallback(!target ? null : (id: string, code: number, pressed: boolean) => {
      if (this.callbacks !== target) return;
      const pending = this.pendingInputs.get(id);
      if (pending) pending.button(code, pressed);
      else this.emitButton(id, code, pressed);
    });
    native.setAxisCallback(!target ? null : (id: string, type: number, x: number, y: number) => {
      if (this.callbacks !== target) return;
      const pending = this.pendingInputs.get(id);
      if (pending) pending.axes.set(type, { x, y });
      else this.emitAxis(id, type, x, y);
    });
  }

  private emitButton(id: string, code: number, pressed: boolean): void {
    this.callbacks?.button(id, this.isDualSense(id) ? DualSenseGckQuirk.mapButton(code) : code, pressed);
  }

  private emitAxis(id: string, type: number, x: number, y: number): void {
    const callback = this.callbacks?.axis;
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
