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
 * 体感助手服务 — 将陀螺仪角速度映射到右摇杆
 *
 * 移植自 Android Moonlight ControllerHandler.applyGyroToRightStick()
 *
 * 数据流:
 *   USB 手柄或设备传感器 (deg/s) → GyroAssistService.applyMotion()
 *   → 灵敏度缩放 + 轴反转 → 每个槽位的摇杆增量 (±32766)
 *   → StreamPage.handleGamepadInput() 中与物理摇杆叠加
 *
 * 轴映射 (与 Android 一致):
 *   陀螺仪 Z轴 (Yaw/偏航)  → 右摇杆 X (水平瞄准)
 *   陀螺仪 X轴 (Pitch/俯仰) → 右摇杆 Y (垂直瞄准)
 *
 * 灵敏度模型:
 *   effectiveSensitivity = 180° / multiplier
 *   旋转速度达到 effectiveSensitivity deg/s 时摇杆满偏
 *   multiplier=1.0 → 180°/s 满偏; multiplier=10.0 → 18°/s 满偏
 */

import { DeviceSensorService } from './DeviceSensorService';
import { GamepadState } from './GamepadTypes';

// ==================== 常量 ====================

/** 摇杆值范围 */
const STICK_MAX: number = 0x7FFE; // 32766

/** 激活模式 */
export const GYRO_ACTIVATION_ALWAYS: number = -1;
export const GYRO_ACTIVATION_LT: number = 0;
export const GYRO_ACTIVATION_RT: number = 1;

/** 模拟触发器激活阈值 (0~255 中的 20%) */
const TRIGGER_ACTIVATE_THRESHOLD: number = 51; // 255 * 0.2

/** 默认灵敏度倍率 */
const DEFAULT_SENSITIVITY: number = 2.0;

/** 体感灵敏度倍率范围 */
export const GYRO_SENSITIVITY_MIN: number = 0.5;
export const GYRO_SENSITIVITY_MAX: number = 10.0;

/** 默认报告频率 */
const GYRO_REPORT_RATE_HZ: number = 120;

/**
 * 物理摇杆去噪阈值 (对齐 Android ControllerHandler.PHYS_EPSILON)
 * ~1.6% of full scale，消除微小抖动，避免陀螺仪融合时引入噪声
 */
const PHYS_EPSILON: number = 512;

/**
 * 即时发送回调类型
 * 当陀螺仪数据更新时，GyroAssist 会通过此回调立即发送融合后的手柄状态
 * 参数含义与 sendGamepadState 一致
 */
export type GyroSendCallback = (
  deviceId: number,
  buttons: number,
  leftStickX: number,
  leftStickY: number,
  rightStickX: number,
  rightStickY: number,
  leftTrigger: number,
  rightTrigger: number,
  controllerType: number
) => void;

export const GYRO_SOURCE_AUTO = 'auto';
export const GYRO_SOURCE_CONTROLLER = 'controller';
export const GYRO_SOURCE_DEVICE = 'device';
const CONTROLLER_TIMEOUT_MS = 250;

export function normalizeGyroSource(source: string): string {
  return source === GYRO_SOURCE_CONTROLLER || source === GYRO_SOURCE_DEVICE ? source : GYRO_SOURCE_AUTO;
}

export interface GyroAssistSettings {
  source: string;
  sensitivity: number;
  invertX: boolean;
  invertY: boolean;
  activationKey: number;
}

export interface StickXY {
  x: number;
  y: number;
}

class GyroSlot {
  state: GamepadState = {
    buttons: 0, leftStickX: 0, leftStickY: 0, rightStickX: 0, rightStickY: 0, leftTrigger: 0, rightTrigger: 0
  };
  controllerType: number = 1;
  lastMotionMs: number = -1;
  lastSendMs: number = -1;
  pendingSend: boolean = false;
  x: number = 0;
  y: number = 0;
}

export class GyroAssistService {
  private static instance: GyroAssistService | null = null;
  private _enabled: boolean = false;
  private _source: string = GYRO_SOURCE_AUTO;
  private _sensitivityMultiplier: number = DEFAULT_SENSITIVITY;
  private _invertX: boolean = false;
  private _invertY: boolean = false;
  private _activationKey: number = GYRO_ACTIVATION_ALWAYS;
  private sensorService: DeviceSensorService = DeviceSensorService.getInstance();
  private deviceListening: boolean = false;
  private watchdog: number = -1;
  private slots: Map<number, GyroSlot> = new Map();
  private sendCallback: GyroSendCallback | null = null;
  private statusCallback: ((status: string) => void) | null = null;

  private constructor() {}

  static getInstance(): GyroAssistService {
    if (!GyroAssistService.instance) GyroAssistService.instance = new GyroAssistService();
    return GyroAssistService.instance;
  }

  get enabled(): boolean { return this._enabled; }
  get source(): string { return this._source; }
  get sensitivityMultiplier(): number { return this._sensitivityMultiplier; }
  get invertX(): boolean { return this._invertX; }
  get invertY(): boolean { return this._invertY; }
  get activationKey(): number { return this._activationKey; }

  loadSettings(settings: GyroAssistSettings): void {
    this.setSensitivity(settings.sensitivity);
    this.setInvertX(settings.invertX);
    this.setInvertY(settings.invertY);
    this.setActivationKey(settings.activationKey);
    this.setSource(settings.source);
  }

  setSensitivity(multiplier: number): void {
    this._sensitivityMultiplier = Math.max(GYRO_SENSITIVITY_MIN, Math.min(GYRO_SENSITIVITY_MAX, multiplier));
  }

  setInvertX(invert: boolean): void { this._invertX = invert; }
  setInvertY(invert: boolean): void { this._invertY = invert; }

  setActivationKey(key: number): void {
    this._activationKey = key;
    this.slots.forEach((pad: GyroSlot, slot: number) => {
      if (!this.active(pad)) this.resetStick(slot, pad);
    });
  }

  setSendCallback(callback: GyroSendCallback | null): void {
    this.sendCallback = callback;
  }

  setStatusCallback(callback: ((status: string) => void) | null): void {
    this.statusCallback = callback;
    this.notifyStatus();
  }

  setEnabled(enabled: boolean): void {
    if (this._enabled === enabled) return;
    this._enabled = enabled;
    if (!enabled) {
      clearInterval(this.watchdog);
      this.watchdog = -1;
      this.slots.forEach((pad: GyroSlot, slot: number) => {
        pad.lastMotionMs = -1;
        this.resetStick(slot, pad);
      });
    }
    this.syncSource();
  }

  setSource(source: string): void {
    const next = normalizeGyroSource(source);
    if (this._source === next) return;
    this._source = next;
    this.slots.forEach((pad: GyroSlot, slot: number) => this.resetStick(slot, pad));
    this.syncSource();
  }

  private slotFor(slot: number): GyroSlot {
    let pad = this.slots.get(slot);
    if (!pad) {
      pad = new GyroSlot();
      this.slots.set(slot, pad);
    }
    return pad;
  }

  private active(pad: GyroSlot): boolean {
    if (!this._enabled) return false;
    if (this._activationKey === GYRO_ACTIVATION_LT) return pad.state.leftTrigger >= TRIGGER_ACTIVATE_THRESHOLD;
    if (this._activationKey === GYRO_ACTIVATION_RT) return pad.state.rightTrigger >= TRIGGER_ACTIVATE_THRESHOLD;
    return this._activationKey === GYRO_ACTIVATION_ALWAYS;
  }

  // Each USB IMU belongs to its own slot. The tablet controls only the primary
  // slot, so a second controller never inherits another player's stick/buttons.
  private useController(pad: GyroSlot): boolean {
    return this._source !== GYRO_SOURCE_DEVICE && pad.lastMotionMs >= 0;
  }

  private syncSource(): void {
    const primary = this.slots.get(0);
    const wantDevice = this._enabled && this._source !== GYRO_SOURCE_CONTROLLER &&
      (!primary || !this.useController(primary));
    if (wantDevice && !this.deviceListening && this.sensorService.hasGyroscope()) {
      this.deviceListening = this.sensorService.setGyroAssist(
        (_slot: number, _type: number, x: number, _y: number, z: number) => {
          if (!this.deviceListening || !this._enabled) return;
          const pad = this.slotFor(0);
          if (!this.useController(pad)) this.applyMotion(0, pad, x, z);
        }, GYRO_REPORT_RATE_HZ);
      if (!this.deviceListening) this.sensorService.setGyroAssist(null, 0);
    } else if (!wantDevice && this.deviceListening) {
      this.deviceListening = false;
      this.sensorService.setGyroAssist(null, 0);
    }
    this.notifyStatus();
  }

  private notifyStatus(): void {
    if (!this.statusCallback) return;
    let controller = false;
    this.slots.forEach((pad: GyroSlot) => {
      if (this.useController(pad)) controller = true;
    });
    let status = '陀螺仪 → 右摇杆映射';
    if (this._enabled) {
      if (controller && this.deviceListening) status = '主手柄使用设备，其他手柄使用自身陀螺仪';
      else if (controller) status = '正在使用手柄陀螺仪';
      else if (this.deviceListening) status = '正在使用设备陀螺仪';
      else if (this._source === GYRO_SOURCE_CONTROLLER) status = '未收到手柄陀螺仪数据';
      else if (this._source === GYRO_SOURCE_DEVICE) status = '设备陀螺仪不可用';
      else status = '暂无可用的陀螺仪';
    }
    this.statusCallback(status);
  }

  // Select a physical gyro only after receiving a valid sample, including a
  // stationary zero. A capabilities bit alone does not prove that it works.
  onControllerGyro(slot: number, x: number, y: number, z: number): void {
    if (!this._enabled || !Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(z)) return;
    const pad = this.slotFor(slot);
    const first = pad.lastMotionMs < 0;
    pad.lastMotionMs = Date.now();
    if (first) {
      this.syncSource();
      if (this.watchdog === -1) this.watchdog = setInterval(() => this.checkControllers(), 100);
    }
    if (this.useController(pad)) this.applyMotion(slot, pad, x, z);
  }

  private checkControllers(): void {
    const now = Date.now();
    let changed = false;
    let live = false;
    this.slots.forEach((pad: GyroSlot, slot: number) => {
      if (pad.lastMotionMs < 0) return;
      if (now - pad.lastMotionMs < CONTROLLER_TIMEOUT_MS) {
        live = true;
        return;
      }
      const wasController = this.useController(pad);
      pad.lastMotionMs = -1;
      if (wasController) this.resetStick(slot, pad);
      changed = true;
    });
    if (!live) {
      clearInterval(this.watchdog);
      this.watchdog = -1;
    }
    if (changed) this.syncSource();
  }

  removeController(slot: number): void {
    this.slots.delete(slot);
    this.syncSource();
  }

  private applyMotion(slot: number, pad: GyroSlot, gx: number, gz: number): void {
    if (!this.active(pad) || !Number.isFinite(gx) || !Number.isFinite(gz)) return;
    const scale = STICK_MAX * this._sensitivityMultiplier / 180;
    const x = this.clamp(gz * scale * (this._invertX ? 1 : -1), STICK_MAX);
    const y = this.clamp(gx * scale * (this._invertY ? -1 : 1), STICK_MAX);
    if (x === pad.x && y === pad.y && !pad.pendingSend) return;
    pad.x = x;
    pad.y = y;
    // DDK already delivers normal stick reports at the USB polling rate.
    // Bound extra immediate sends, but never postpone a return to neutral.
    const now = Date.now();
    if (this.useController(pad) && (x !== 0 || y !== 0) && pad.lastSendMs >= 0 && now - pad.lastSendMs < 8) {
      pad.pendingSend = true;
      return;
    }
    pad.pendingSend = false;
    pad.lastSendMs = now;
    this.send(slot, pad);
  }

  private resetStick(slot: number, pad: GyroSlot): void {
    pad.lastSendMs = -1;
    pad.pendingSend = false;
    if (!pad.x && !pad.y) return;
    pad.x = 0;
    pad.y = 0;
    this.send(slot, pad);
  }

  private send(slot: number, pad: GyroSlot): void {
    if (!this.sendCallback) return;
    const state = pad.state;
    const stick = this.fuse(pad);
    this.sendCallback(slot, state.buttons, state.leftStickX, state.leftStickY,
      stick.x, stick.y, state.leftTrigger, state.rightTrigger, pad.controllerType);
  }

  updateGamepadState(slot: number, state: GamepadState, controllerType: number): StickXY {
    const pad = this.slotFor(slot);
    pad.state = state;
    pad.controllerType = controllerType;
    pad.pendingSend = false;
    if (!this.active(pad)) {
      pad.x = 0;
      pad.y = 0;
    }
    return this.fuse(pad);
  }

  private fuse(pad: GyroSlot): StickXY {
    const x = pad.state.rightStickX;
    const y = pad.state.rightStickY;
    if (!this.active(pad) || (!pad.x && !pad.y)) return { x, y };
    return {
      x: this.clamp((Math.abs(x) <= PHYS_EPSILON ? 0 : x) + pad.x, 32767),
      y: this.clamp((Math.abs(y) <= PHYS_EPSILON ? 0 : y) + pad.y, 32767)
    };
  }

  private clamp(value: number, limit: number): number {
    return Math.max(-limit, Math.min(limit, Math.round(value)));
  }

  dispose(): void {
    this.sendCallback = null;
    this.statusCallback = null;
    this._enabled = false;
    clearInterval(this.watchdog);
    this.watchdog = -1;
    this.slots.clear();
    this.syncSource();
  }
}
