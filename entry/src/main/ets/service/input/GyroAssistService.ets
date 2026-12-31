/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

// 移植自 Android ControllerHandler.applyGyroToRightStick()。
// 偏航 Z、俯仰 X 分别叠加到右摇杆 X、Y，角速度达到 180°/s ÷ 灵敏度倍率时满偏。
import { DeviceSensorService } from './DeviceSensorService';
import { GamepadState, GYRO_SOURCE_AUTO, GYRO_SOURCE_CONTROLLER, GYRO_SOURCE_DEVICE, normalizeGyroSource } from './GamepadTypes';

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

/** 与 DeviceSensorService 的 5 ms 最小请求间隔一致。 */
const GYRO_REPORT_RATE_HZ: number = 200;
const CONTROLLER_SEND_INTERVAL_MS = 4;

/**
 * 物理摇杆去噪阈值 (对齐 Android ControllerHandler.PHYS_EPSILON)
 * ~1.6% of full scale，消除微小抖动，避免陀螺仪融合时引入噪声
 */
const PHYS_EPSILON: number = 512;

type GyroSendCallback = (slot: number, state: GamepadState) => void;

const CONTROLLER_TIMEOUT_MS = 250;
// 先释放过期的摇杆量，稍后再决定是否切换来源，避免短暂断流触发切源。
const STICK_TIMEOUT_MS = 60;
// 单位 °/s。机身静置实测峰值 0.4，USB 手柄原始读数另留零偏余量。
const DEVICE_DEADZONE = 0.5;
const CONTROLLER_DEADZONE = 1.0;

export enum GyroStatus {
  Disabled = 'disabled',
  Controller = 'controller',
  Device = 'device',
  Mixed = 'mixed',
  Unavailable = 'unavailable'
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
  lastMotionMs: number = -1;
  lastDeflectionMs: number = -1;
  lastSendMs: number = -1;
  pendingSend: boolean = false;
  confirmX: number = 0;
  confirmY: number = 0;
  x: number = 0;
  y: number = 0;

  clearAssist(): void {
    this.lastDeflectionMs = -1;
    this.confirmX = 0;
    this.confirmY = 0;
    this.lastSendMs = -1;
    this.pendingSend = false;
    this.x = 0;
    this.y = 0;
  }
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
  private statusCallback: ((status: GyroStatus) => void) | null = null;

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

  setStatusCallback(callback: ((status: GyroStatus) => void) | null): void {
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
      if (this.deviceListening) this.startWatchdog();
      else this.sensorService.setGyroAssist(null, 0);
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
    if (!this._enabled) this.statusCallback(GyroStatus.Disabled);
    else if (controller && this.deviceListening) this.statusCallback(GyroStatus.Mixed);
    else if (controller) this.statusCallback(GyroStatus.Controller);
    else if (this.deviceListening) this.statusCallback(GyroStatus.Device);
    else this.statusCallback(GyroStatus.Unavailable);
  }

  // Select a physical gyro only after receiving a valid sample, including a
  // stationary zero. A capabilities bit alone does not prove that it works.
  onControllerGyro(slot: number, x: number, y: number, z: number): void {
    if (!this._enabled || !Number.isFinite(x) || !Number.isFinite(y) || !Number.isFinite(z)) return;
    const pad = this.slotFor(slot);
    const first = pad.lastMotionMs < 0;
    pad.lastMotionMs = Date.now();
    if (first) {
      if (slot === 0 && this.deviceListening && this.useController(pad)) this.resetStick(slot, pad);
      this.syncSource();
      this.startWatchdog();
    }
    if (this.useController(pad)) this.applyMotion(slot, pad, x, z);
  }

  private startWatchdog(): void {
    if (this.watchdog === -1) this.watchdog = setInterval(() => this.checkMotion(), 20);
  }

  private checkMotion(): void {
    const now = Date.now();
    let changed = false;
    let live = false;
    this.slots.forEach((pad: GyroSlot, slot: number) => {
      if (pad.lastDeflectionMs >= 0 && now - pad.lastDeflectionMs >= STICK_TIMEOUT_MS) this.resetStick(slot, pad);
      if (pad.lastMotionMs < 0) return;
      if (now - pad.lastMotionMs < CONTROLLER_TIMEOUT_MS) {
        live = true;
        return;
      }
      this.clearControllerMotion(slot, pad);
      changed = true;
    });
    if (!live && !this.deviceListening) {
      clearInterval(this.watchdog);
      this.watchdog = -1;
    }
    if (changed) this.syncSource();
  }

  private clearControllerMotion(slot: number, pad: GyroSlot): void {
    const wasController = this.useController(pad);
    pad.lastMotionMs = -1;
    if (wasController) this.resetStick(slot, pad);
  }

  // 混合模式的按键和摇杆仍由 GCK 持有。
  removeControllerMotion(slot: number): void {
    const pad = this.slots.get(slot);
    if (!pad || pad.lastMotionMs < 0) return;
    this.clearControllerMotion(slot, pad);
    this.syncSource();
  }

  removeController(slot: number): void {
    this.slots.delete(slot);
    this.syncSource();
  }

  // 逐轴抑制静止噪声，避免水平移动引入纵向抖动。超过两倍阈值后恢复原倍率。
  private filterRate(rate: number, deadzone: number): number {
    const speed = Math.abs(rate);
    if (speed <= deadzone) return 0;
    if (speed >= 2 * deadzone) return rate;
    return rate * (speed - deadzone) / deadzone;
  }

  private applyMotion(slot: number, pad: GyroSlot, gx: number, gz: number): void {
    if (!this.active(pad) || !Number.isFinite(gx) || !Number.isFinite(gz)) return;
    const now = Date.now();
    const deadzone = this.useController(pad) ? CONTROLLER_DEADZONE : DEVICE_DEADZONE;
    const scale = STICK_MAX * this._sensitivityMultiplier / 180;
    const rawX = this.clamp(this.filterRate(gz, deadzone) * scale * (this._invertX ? 1 : -1), STICK_MAX);
    const rawY = this.clamp(this.filterRate(gx, deadzone) * scale * (this._invertY ? -1 : 1), STICK_MAX);
    // 短暂过零仍算同一次转动。仅对突增超过半杆的样本等待一次同向确认。
    const moving = pad.lastDeflectionMs >= 0 && now - pad.lastDeflectionMs < STICK_TIMEOUT_MS;
    const holdX = moving && Math.abs(rawX) - Math.abs(pad.x) > STICK_MAX / 2 && pad.confirmX * rawX <= 0;
    const holdY = moving && Math.abs(rawY) - Math.abs(pad.y) > STICK_MAX / 2 && pad.confirmY * rawY <= 0;
    pad.confirmX = holdX ? rawX : 0;
    pad.confirmY = holdY ? rawY : 0;
    const x = holdX ? pad.x : rawX;
    const y = holdY ? pad.y : rawY;
    if (x !== 0 || y !== 0) pad.lastDeflectionMs = now;
    if (x === pad.x && y === pad.y && !pad.pendingSend) return;
    // 起转、换向和回中立即发出，只有持续同向的高频 USB 报告需要限速。
    const continuous = Math.sign(x) === Math.sign(pad.x) && Math.sign(y) === Math.sign(pad.y);
    pad.x = x;
    pad.y = y;
    if (this.useController(pad) && continuous && pad.lastSendMs >= 0 &&
      now - pad.lastSendMs < CONTROLLER_SEND_INTERVAL_MS) {
      pad.pendingSend = true;
      return;
    }
    pad.pendingSend = false;
    pad.lastSendMs = now;
    this.sendCallback?.(slot, pad.state);
  }

  private resetStick(slot: number, pad: GyroSlot): void {
    const changed = pad.x !== 0 || pad.y !== 0;
    pad.clearAssist();
    if (changed) this.sendCallback?.(slot, pad.state);
  }

  updateGamepadState(slot: number, state: GamepadState): StickXY {
    const pad = this.slotFor(slot);
    pad.state = state;
    pad.pendingSend = false;
    if (!this.active(pad) || (pad.lastDeflectionMs >= 0 && Date.now() - pad.lastDeflectionMs >= STICK_TIMEOUT_MS)) {
      pad.clearAssist();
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
    this.setEnabled(false);
    this.slots.clear();
  }
}
