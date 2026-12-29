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
 * 手柄震动处理服务
 * 
 * 从 GamepadManager 中解耦的独立模块，负责：
 * 1. USB 手柄震动（直接发送到控制器）
 * 2. 设备震动回退（使用设备马达模拟手柄震动）
 * 3. 振动模式管理（仅手柄/仅设备/同时/自动）
 */

import { vibrator } from '@kit.SensorServiceKit';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';
import { UsbDriverService, AbstractController } from '../usbdriver/index';
import { AudioHapticFrameFlag } from '../AudioHapticFrame';
import { RUMBLE_MAX } from './GamepadTypes';
import { DeviceVibrationCoordinator } from './DeviceVibrationCoordinator';
import {
  Ds5HapticsIrV2Frame,
  Ds5HapticsIrLaneV2,
  AdaptiveTriggersFrame,
  DS_EFFECT_RIGHT_TRIGGER,
  DS_EFFECT_LEFT_TRIGGER,
  DS_EFFECT_PAYLOAD_SIZE
} from '../streaming/MoonBridge';
import {
  GAME_VIBRATION_STRENGTH_DEFAULT,
  GAME_VIBRATION_STRENGTH_ORIGINAL,
  normalizeGameVibrationStrength
} from '../../model/StreamConfig';
import { Logger } from '../../common/Logger';

interface MotorPair {
  low: number;
  high: number;
}

interface IrStreamState {
  hasSequence: boolean;
  lastSequence: number;
  watchdogTimer: number;
  lastFrameAtMs: number;
  gateOpen: boolean;
  quietFrameCount: number;
}

// ==================== 震动服务 ====================

export class GamepadVibrationService {
  private static readonly MINIMUM_DEVICE_INTENSITY = 5;
  private static readonly DEVICE_RUMBLE_UPDATE_THRESHOLD = 3000;
  private static readonly GAME_DEVICE_LEASE_MS = 500;
  private static readonly AUDIO_MUSIC_LEASE_MS = 240;
  private static readonly AUDIO_GAME_LEASE_MS = 1000;
  private static readonly AUDIO_GAME_FALLBACK_DURATION_MS = 500;
  private static readonly MUSIC_SCENE = 1;
  private static readonly MUSIC_RESTART_MINIMUM_INTENSITY = 58;
  private static readonly MUSIC_RHYTHM_MINIMUM_INTENSITY = 70;
  private static readonly MUSIC_TRANSIENT_MINIMUM_INTENSITY = 72;
  private static readonly IR_WATCHDOG_MS = 350;
  // The host's SILENT flag currently represents digital silence. Apply a
  // client-side gate so authored-channel noise does not become a persistent
  // low rumble. Separate thresholds avoid chattering around the boundary.
  private static readonly IR_GATE_OPEN_AMPLITUDE = 0.008;
  private static readonly IR_GATE_CLOSE_AMPLITUDE = 0.004;
  private static readonly IR_GATE_CLOSE_FRAMES = 4;
  private static readonly IR_OUTPUT_FLOOR = 0.004;
  /** Generic USB rumble actuators do not need the authored stream's 200 Hz update rate. */
  private static readonly IR_USB_RENDER_INTERVAL_MS = 10;
  /** Device vibrator APIs are relatively expensive; coalesce authored IR frames. */
  private static readonly DEVICE_RENDER_INTERVAL_MS = 40;
  /**
   * While IR renders every DEVICE_RENDER_INTERVAL_MS, an unchanged steady
   * effect is only re-submitted after this age. The 500 ms lease therefore
   * always keeps >= 250 ms of headroom while avoiding ~25 vibrator IPCs/s.
   */
  private static readonly STEADY_DEVICE_REFRESH_MS = 250;
  /**
   * The body actuator is a single, broad-band motor. In 协同 mode it should
   * add weight rather than mirror the controller's high-frequency detail.
   * Keep these gains separate from the controller output path.
   */
  private static readonly BODY_LOW_BAND_GAIN = 0.72;
  private static readonly BODY_HIGH_BAND_GAIN = 0.28;
  private static readonly IR_FLAG_DISCONTINUITY = 0x01;
  private static readonly IR_FLAG_STREAM_END = 0x04;
  private static readonly IR_FLAG_SILENT = 0x08;
  /** IR authored output takes the game slot while active; ordinary state resumes afterwards. */
  private static readonly IR_PRIORITY_OVER_GAME = true;
  private usbDriverService: UsbDriverService;
  private deviceVibrationCoordinator: DeviceVibrationCoordinator;
  
  // 设置
  private vibrationFeedbackEnabled = true;
  private gameVibrationStrength = GAME_VIBRATION_STRENGTH_DEFAULT;
  private vibrationMode = '自动';
  
  // 槽位→设备键的查找函数（由 GamepadManager 提供）
  private deviceKeyToSlotLookup: Map<string, number>;
  
  // 上次震动参数缓存（用于检测变化）
  private lastLowFreq: number = 0;
  private lastHighFreq: number = 0;
  // 震动活跃标志
  private isVibrating: boolean = false;
  // USB 振动 watchdog: 防止 USB 传输失败导致振动卡死
  private rumbleWatchdogTimer: number = -1;
  private lastRumbleControllerNumber: number = 0;
  private static readonly RUMBLE_WATCHDOG_MS = 3000;
  // USB 停止确认: 延迟重发 stop(0,0) 防止 USB 传输丢失
  private stopConfirmTimer: number = -1;

  // 游戏与音频分别保存状态，只有本服务可以写最终执行器。
  // 两路幅度使用有界 headroom 混合，避免简单相加削顶。
  private gameUsbRumble = new Map<number, MotorPair>();
  private irUsbRumble = new Map<number, MotorPair>();
  private audioUsbRumble = new Map<number, MotorPair>();
  private lastIrUsbRenderAtMs = new Map<number, number>();
  private pendingIrUsbRenderTimers = new Map<number, number>();
  private usbOutputClearedDeviceKeys: Set<string> = new Set();
  private gameDeviceLow: number = 0;
  private gameDeviceHigh: number = 0;
  private gameDeviceControllerNumber: number = 0;
  private irDeviceRumble = new Map<number, MotorPair>();
  private irStreamStates = new Map<number, IrStreamState>();
  private audioDeviceContinuous: number = 0;
  private audioDeviceContinuousUntilMs: number = 0;
  private audioDeviceTransient: number = 0;
  private audioDeviceTransientDurationMs: number = 0;
  private audioDeviceSharpness: number = 0.5;
  private audioDeviceScene: number = 0;
  private deviceRenderEpoch: number = 0;
  private lastDeviceRenderAtMs: number = 0;
  private pendingDeviceRenderTimer: number = -1;
  private pendingDeviceRenderTransient = false;
  private steadyDeviceEffectKey: string = '';
  private steadyDeviceEffectStartedAtMs: number = 0;

  constructor(usbDriverService: UsbDriverService, deviceKeyToSlot: Map<string, number>) {
    this.usbDriverService = usbDriverService;
    this.deviceKeyToSlotLookup = deviceKeyToSlot;
    this.deviceVibrationCoordinator = DeviceVibrationCoordinator.getInstance();
    this.deviceVibrationCoordinator.setSourceResumeCallback((): void => {
      // A touch haptic stopped the body motor; the steady effect must restart.
      this.invalidateSteadyDeviceEffect();
      this.renderMixedDevice(false);
    });
  }

  // ==================== 设置 ====================

  /**
   * 更新震动设置
   */
  setSettings(
    enabled: boolean,
    strength: number,
    mode: string
  ): void {
    const wasEnabled = this.vibrationFeedbackEnabled;
    const previousStrength = this.gameVibrationStrength;
    this.vibrationFeedbackEnabled = enabled;
    this.gameVibrationStrength = normalizeGameVibrationStrength(strength);
    this.vibrationMode = mode;
    if ((wasEnabled && !enabled) || (previousStrength > 0 && this.gameVibrationStrength === 0)) {
      this.stopGameSource();
    }
    if (!enabled || this.gameVibrationStrength <= 0) {
      this.stopIrSource();
    }
    this.rerenderAllSources();
  }

  // ==================== 公开 API ====================

  /**
   * 处理震动反馈
   */
  handleRumble(controllerNumber: number, lowFreqMotor: number, highFreqMotor: number): void {
    // Watchdog: 防止 USB 传输失败导致振动卡死 (3s 无新回调→强制停止)
    if (this.rumbleWatchdogTimer !== -1) {
      clearTimeout(this.rumbleWatchdogTimer);
      this.rumbleWatchdogTimer = -1;
    }
    // 取消旧的 stop 确认定时器 (新命令到达, 无论零/非零都以最新为准)
    if (this.stopConfirmTimer !== -1) {
      clearTimeout(this.stopConfirmTimer);
      this.stopConfirmTimer = -1;
    }
    if (!this.vibrationFeedbackEnabled) return;

    if (lowFreqMotor !== 0 || highFreqMotor !== 0) {
      this.lastRumbleControllerNumber = controllerNumber;
      this.rumbleWatchdogTimer = setTimeout(() => {
        this.rumbleWatchdogTimer = -1;
        Logger.warn('GamepadVibrationService', '[Vibration] watchdog: 3s 无回调, 强制停止振动');
        this.handleRumble(this.lastRumbleControllerNumber, 0, 0);
      }, GamepadVibrationService.RUMBLE_WATCHDOG_MS);
    }

    const controllers = this.usbDriverService.getControllers();
    const hasUsbController = controllers.length > 0;

    // Keep both game destinations current. The output policy is applied by
    // renderMixedUsb/renderMixedDevice, which makes mode changes and USB
    // detach/reconnect deterministic instead of relying on stale per-mode
    // caches.
    this.submitGameUsbRumble(
      controllers, controllerNumber, lowFreqMotor, highFreqMotor);
    this.submitGameDeviceRumble(lowFreqMotor, highFreqMotor);

    // USB 停止确认: 100ms 后重发 stop(0,0)，防止首次 USB 传输被覆盖或丢失
    if (lowFreqMotor === 0 && highFreqMotor === 0 && hasUsbController &&
        !this.isIrUsbPriorityActive(controllerNumber)) {
      this.scheduleUsbStopConfirm(controllerNumber);
    }
  }

  // PCM and host IR are mutually exclusive. After a USB failure estimate the
  // two lane envelopes locally and reuse the IR gate, mixer and stop watchdog.
  handlePcmFallback(slot: number, sequence: number, flags: number, data: ArrayBuffer): void {
    if (!this.vibrationFeedbackEnabled || this.gameVibrationStrength <= 0 ||
      !this.isValidControllerNumber(slot) || data.byteLength > 1920 || data.byteLength % 4 !== 0) return;
    const samples = new Int16Array(data);
    const count = samples.length / 2;
    const lanes: Ds5HapticsIrLaneV2[] = [];
    let silent = true;
    for (let channel = 0; channel < 2; channel++) {
      let sum = 0;
      let peak = 0;
      let lowEnergy = 0;
      let highEnergy = 0;
      let low = 0;
      let crossings = 0;
      for (let i = channel; i < samples.length; i += 2) {
        const sample = samples[i] / 32768;
        if (i >= 2 && (samples[i - 2] < 0) !== (sample < 0)) crossings++;
        peak = Math.max(peak, Math.abs(sample));
        sum += sample * sample;
        // One-pole 150 Hz crossover at 48 kHz.
        low += 0.01944 * (sample - low);
        lowEnergy += low * low;
        highEnergy += (sample - low) * (sample - low);
      }
      if (peak > 0) silent = false;
      const rms = count ? Math.sqrt(sum / count) : 0;
      lanes.push({
        rmsAmplitude: rms, peakAmplitude: peak, transientStrength: Math.max(0, peak - 1.5 * rms),
        lowBandRatio: sum ? lowEnergy / (lowEnergy + highEnergy) : 0,
        zeroCrossingRateHz: count ? crossings * 48000 / count : 0
      });
    }
    // PCM uses START=1, END=2, DISCONTINUITY=4. IR has different flag values.
    let irFlags = (flags & 5) ? GamepadVibrationService.IR_FLAG_DISCONTINUITY : 0;
    if (flags & 2) irFlags |= GamepadVibrationService.IR_FLAG_STREAM_END;
    if (silent) irFlags |= GamepadVibrationService.IR_FLAG_SILENT;
    this.handleDs5HapticsIrV2({
      controllerNumber: slot, sourceSequenceNumber: sequence, flags: irFlags,
      timestampUs: Date.now() * 1000, sourceFrameCount: count, lanes, laneCorrelation: 0
    });
  }

  /**
   * 处理设备无关的 DualSense IR v2 authored haptics。
   *
   * 该路径保留 IR 的序列和生命周期，不把帧伪装成普通 rumble。这样
   * SILENT/STREAM_END 只会清理 IR 来源，普通游戏振动和音频来源仍由
   * mixer 持有并继续输出。
   */
  handleDs5HapticsIrV2(frame: Ds5HapticsIrV2Frame): void {
    if (!this.vibrationFeedbackEnabled || this.gameVibrationStrength <= 0) {
      return;
    }

    if (!this.isValidControllerNumber(frame.controllerNumber)) {
      Logger.warn('GamepadVibrationService', '[Vibration] ignoring DS5 IR frame with invalid controller number');
      return;
    }
    const controllerNumber = Math.floor(frame.controllerNumber);
    const state = this.getOrCreateIrStreamState(controllerNumber);
    const flags = this.clampFlags(frame.flags);
    const discontinuity =
      (flags & GamepadVibrationService.IR_FLAG_DISCONTINUITY) !== 0;
    const streamEnd =
      (flags & GamepadVibrationService.IR_FLAG_STREAM_END) !== 0;
    const silent = (flags & GamepadVibrationService.IR_FLAG_SILENT) !== 0;

    if (discontinuity) {
      // A discontinuity starts a new sequence domain. The current frame is
      // still accepted so a host can recover without sending a separate packet.
      state.hasSequence = false;
      state.gateOpen = false;
      state.quietFrameCount = 0;
      this.clearIrUsbRenderSchedule(controllerNumber);
    }
    if (state.hasSequence &&
        !this.isIrSequenceNewer(frame.sourceSequenceNumber, state.lastSequence)) {
      return;
    }
    state.hasSequence = true;
    state.lastSequence = frame.sourceSequenceNumber;

    if (streamEnd || silent) {
      if (silent) {
        state.gateOpen = false;
        state.quietFrameCount = 0;
      }
      this.clearIrSource(controllerNumber, streamEnd);
      if (streamEnd) this.irStreamStates.delete(controllerNumber);
      return;
    }

    if (!this.updateIrNoiseGate(state, frame)) {
      // The frame advanced the sequence domain. Keep the watchdog alive: a
      // stalled gated stream must still reset the sequence domain or a
      // restarted producer would be rejected forever.
      this.clearIrSource(controllerNumber, false, true);
      this.armIrWatchdog(controllerNumber);
      return;
    }

    const motors = this.renderIrFrame(frame);
    if (motors.low === 0 && motors.high === 0) {
      // A valid silent analysis frame is still a lifecycle update, but it must
      // not leave a zero-valued entry that keeps the IR source "active".
      this.clearIrSource(controllerNumber, false, true);
      this.armIrWatchdog(controllerNumber);
      return;
    }
    this.irUsbRumble.set(controllerNumber, motors);
    this.irDeviceRumble.set(controllerNumber, motors);
    this.armIrWatchdog(controllerNumber);

    if (this.usbDriverService.getControllerCount() > 0) {
      this.scheduleIrUsbRender(controllerNumber);
    }
    this.renderMixedDevice(false);
  }

  /** Forward Sunshine's raw adaptive trigger state to the matching USB slot. */
  handleAdaptiveTriggers(frame: AdaptiveTriggersFrame): void {
    if (!this.isValidControllerNumber(frame.controllerNumber)) {
      Logger.warn('GamepadVibrationService', '[Vibration] ignoring adaptive trigger frame with invalid controller number');
      return;
    }

    const controllers = this.usbDriverService.getControllers();
    const controllerNumber = Math.floor(frame.controllerNumber);
    const controller = this.findControllerBySlot(controllers, controllerNumber);
    if (!controller) return;

    if (!this.vibrationFeedbackEnabled || this.gameVibrationStrength <= 0 ||
        !this.shouldRenderUsbOutput()) {
      this.clearAllTriggerEffects(controller);
      return;
    }

    if (frame.leftEffect.length !== DS_EFFECT_PAYLOAD_SIZE ||
        frame.rightEffect.length !== DS_EFFECT_PAYLOAD_SIZE) {
      Logger.warn('GamepadVibrationService', '[Vibration] ignoring adaptive trigger frame with invalid payload size');
      return;
    }

    const eventFlags = Math.floor(frame.eventFlags) &
      (DS_EFFECT_RIGHT_TRIGGER | DS_EFFECT_LEFT_TRIGGER);
    if (eventFlags === 0) return;

    this.usbOutputClearedDeviceKeys.delete(controller.getDeviceKey());
    controller.setAdaptiveTriggers(
      eventFlags,
      this.clampProtocolByte(frame.leftEffectType),
      this.clampProtocolByte(frame.rightEffectType),
      frame.leftEffect,
      frame.rightEffect
    );
  }

  /**
   * 处理扳机震动
   */
  handleRumbleTriggers(controllerNumber: number, leftTrigger: number, rightTrigger: number): void {
    const controllers = this.usbDriverService.getControllers();
    const controller = this.findControllerBySlot(controllers, controllerNumber);
    if (!controller) return;

    if (!this.vibrationFeedbackEnabled || this.gameVibrationStrength <= 0 ||
        !this.shouldRenderUsbOutput()) {
      this.clearAllTriggerEffects(controller);
      return;
    }

    this.usbOutputClearedDeviceKeys.delete(controller.getDeviceKey());
    controller.rumbleTriggers(
      this.applyGameVibrationStrength(leftTrigger),
      this.applyGameVibrationStrength(rightTrigger)
    );
  }

  /** 更新音频来源的 USB 振动；最终输出会与游戏来源混合。 */
  submitAudioUsbRumble(controllerNumber: number,
    lowFreqMotor: number, highFreqMotor: number): void {
    this.audioUsbRumble.set(controllerNumber, {
      low: this.clampRumbleValue(lowFreqMotor),
      high: this.clampRumbleValue(highFreqMotor)
    });
    const controllers = this.usbDriverService.getControllers();
    if (controllers.length > 0 &&
        !this.isIrUsbPriorityActive(controllerNumber)) {
      this.renderMixedUsb(controllers, controllerNumber);
    }
  }

  /**
   * 更新音频来源的设备触觉。游戏与音频分别保存状态并有界混合；
   * 音频 stop 不会再停止仍活跃的游戏振动。
   */
  submitAudioDeviceHaptics(continuous: number, transient: number,
    transientDurationMs: number, sharpness: number, hasTransient: boolean,
    activeScene: number, frameFlags: AudioHapticFrameFlag): void {
    this.audioDeviceContinuous = this.clampIntensity(continuous);
    this.audioDeviceContinuousUntilMs =
      this.audioDeviceContinuous >= GamepadVibrationService.MINIMUM_DEVICE_INTENSITY
        ? Date.now() + this.getAudioContinuousLeaseMs(activeScene)
        : 0;
    this.audioDeviceTransient = hasTransient
      ? this.clampIntensity(transient)
      : 0;
    this.audioDeviceTransientDurationMs = Math.max(
      0, Math.min(100, Math.round(transientDurationMs)));
    this.audioDeviceSharpness = Math.max(0, Math.min(1, sharpness));
    this.audioDeviceScene = activeScene;
    if (hasTransient &&
        activeScene === GamepadVibrationService.MUSIC_SCENE) {
      this.applyMusicTransientPolicy(frameFlags);
    }
    this.renderMixedDevice(hasTransient);
    this.audioDeviceTransient = 0;
  }

  /** 只清理音频来源，保留游戏来源。 */
  clearAudioDeviceHaptics(): void {
    this.audioDeviceContinuous = 0;
    this.audioDeviceContinuousUntilMs = 0;
    this.audioDeviceTransient = 0;
    this.renderMixedDevice(false);
  }

  /**
   * 检查是否有 USB 控制器连接
   */
  hasUsbControllers(): boolean {
    return this.usbDriverService.getControllerCount() > 0;
  }

  /**
   * 停止所有震动（设备马达 + USB 控制器马达）
   */
  stopAll(): void {
    this.clearGameTimers();
    this.clearAllIrTimers();
    this.clearPendingDeviceRender();
    this.gameUsbRumble.clear();
    this.irUsbRumble.clear();
    this.audioUsbRumble.clear();
    this.gameDeviceLow = 0;
    this.gameDeviceHigh = 0;
    this.gameDeviceControllerNumber = 0;
    this.irDeviceRumble.clear();
    this.irStreamStates.clear();
    this.audioDeviceContinuous = 0;
    this.audioDeviceContinuousUntilMs = 0;
    this.audioDeviceTransient = 0;
    this.lastLowFreq = 0;
    this.lastHighFreq = 0;

    this.deviceVibrationCoordinator.stopAll();
    this.invalidateSteadyDeviceEffect();
    this.isVibrating = false;

    try {
      const controllers = this.usbDriverService.getControllers();
      this.usbOutputClearedDeviceKeys.clear();
      for (const controller of controllers) {
        this.clearAllTriggerEffects(controller);
        controller.rumble(0, 0);
      }
      if (controllers.length > 0) {
        this.scheduleUsbStopConfirm(this.lastRumbleControllerNumber);
      }
    } catch (_) { /* ignore */ }
  }

  /** 清理单个槽位的所有振动来源（USB 设备真正断开时调用）。 */
  clearControllerSource(controllerNumber: number): void {
    if (!this.isValidControllerNumber(controllerNumber)) return;
    const slot = Math.floor(controllerNumber);
    this.gameUsbRumble.delete(slot);
    this.irUsbRumble.delete(slot);
    this.audioUsbRumble.delete(slot);
    this.irDeviceRumble.delete(slot);
    if (this.gameDeviceControllerNumber === slot) {
      this.gameDeviceLow = 0;
      this.gameDeviceHigh = 0;
      this.gameDeviceControllerNumber = 0;
      this.lastLowFreq = 0;
      this.lastHighFreq = 0;
    }
    this.clearIrTimer(slot);
    this.clearIrUsbRenderSchedule(slot);
    this.irStreamStates.delete(slot);

    const controllers = this.usbDriverService.getControllers();
    const controller = this.findControllerBySlot(controllers, slot);
    if (controller) {
      this.clearAllTriggerEffects(controller);
    }
    if (controllers.length > 0) {
      this.renderMixedUsb(controllers, slot);
    }
    this.renderMixedDevice(false);
  }

  /** 只清理 IR 来源；普通游戏和音频来源继续保留。 */
  private stopIrSource(): void {
    const affectedSlots = new Set<number>();
    this.irUsbRumble.forEach((_: MotorPair, slot: number): void => {
      affectedSlots.add(slot);
    });
    this.irDeviceRumble.forEach((_: MotorPair, slot: number): void => {
      affectedSlots.add(slot);
    });
    this.clearAllIrTimers();
    this.irUsbRumble.clear();
    this.irDeviceRumble.clear();
    this.irStreamStates.clear();

    const controllers = this.usbDriverService.getControllers();
    affectedSlots.forEach((slot: number): void => {
      this.renderMixedUsb(controllers, slot);
    });
    this.renderMixedDevice(false);
  }

  /** 只清理游戏来源；音频来源仍可继续输出。 */
  private stopGameSource(): void {
    this.clearGameTimers();
    const affectedSlots = new Set<number>();
    this.gameUsbRumble.forEach((_: MotorPair, slot: number): void => {
      affectedSlots.add(slot);
    });
    this.gameUsbRumble.clear();
    this.gameDeviceLow = 0;
    this.gameDeviceHigh = 0;
    this.gameDeviceControllerNumber = 0;
    this.lastLowFreq = 0;
    this.lastHighFreq = 0;

    const controllers = this.usbDriverService.getControllers();
    for (const controller of controllers) {
      this.clearAllTriggerEffects(controller);
    }
    affectedSlots.forEach((slot: number): void => {
      this.renderMixedUsb(controllers, slot);
    });
    this.renderMixedDevice(false);
  }

  private clearGameTimers(): void {
    if (this.rumbleWatchdogTimer !== -1) {
      clearTimeout(this.rumbleWatchdogTimer);
      this.rumbleWatchdogTimer = -1;
    }
    if (this.stopConfirmTimer !== -1) {
      clearTimeout(this.stopConfirmTimer);
      this.stopConfirmTimer = -1;
    }
  }

  private clearPendingDeviceRender(): void {
    if (this.pendingDeviceRenderTimer !== -1) {
      clearTimeout(this.pendingDeviceRenderTimer);
      this.pendingDeviceRenderTimer = -1;
    }
    this.pendingDeviceRenderTransient = false;
  }

  private clearIrTimer(controllerNumber: number): void {
    const state = this.irStreamStates.get(controllerNumber);
    if (!state) return;
    if (state.watchdogTimer !== -1) {
      clearTimeout(state.watchdogTimer);
      state.watchdogTimer = -1;
    }
  }

  private clearAllIrTimers(): void {
    this.irStreamStates.forEach((state: IrStreamState): void => {
      if (state.watchdogTimer !== -1) {
        clearTimeout(state.watchdogTimer);
        state.watchdogTimer = -1;
      }
    });
    this.pendingIrUsbRenderTimers.forEach((timerId: number): void => {
      clearTimeout(timerId);
    });
    this.pendingIrUsbRenderTimers.clear();
    this.lastIrUsbRenderAtMs.clear();
  }

  private getOrCreateIrStreamState(controllerNumber: number): IrStreamState {
    const existing = this.irStreamStates.get(controllerNumber);
    if (existing) return existing;
    const state: IrStreamState = {
      hasSequence: false,
      lastSequence: 0,
      watchdogTimer: -1,
      lastFrameAtMs: 0,
      gateOpen: false,
      quietFrameCount: 0
    };
    this.irStreamStates.set(controllerNumber, state);
    return state;
  }

  /**
   * Record frame liveness. The 200 Hz stream would otherwise cancel and create
   * a timer for every frame; a single timer re-arms itself for the remaining
   * time and still fires IR_WATCHDOG_MS after the last frame.
   */
  private armIrWatchdog(controllerNumber: number): void {
    const state = this.getOrCreateIrStreamState(controllerNumber);
    state.lastFrameAtMs = Date.now();
    if (state.watchdogTimer !== -1) return;
    this.startIrWatchdogTimer(controllerNumber, state,
      GamepadVibrationService.IR_WATCHDOG_MS);
  }

  private startIrWatchdogTimer(controllerNumber: number, state: IrStreamState,
    delayMs: number): void {
    let timerId: number = -1;
    timerId = setTimeout((): void => {
      const current = this.irStreamStates.get(controllerNumber);
      if (!current || current.watchdogTimer !== timerId) return;
      current.watchdogTimer = -1;
      const remainingMs = current.lastFrameAtMs +
        GamepadVibrationService.IR_WATCHDOG_MS - Date.now();
      if (remainingMs > 0) {
        this.startIrWatchdogTimer(controllerNumber, current, remainingMs);
        return;
      }
      Logger.warn('GamepadVibrationService', '[Vibration] DS5 IR watchdog: stream stalled, clearing IR source');
      this.clearIrSource(controllerNumber, true);
    }, delayMs);
    state.watchdogTimer = timerId;
  }

  private clearIrSource(controllerNumber: number, resetSequence: boolean,
    keepWatchdog: boolean = false): void {
    this.clearIrUsbRenderSchedule(controllerNumber);
    const hadUsbOutput = this.irUsbRumble.delete(controllerNumber);
    const hadDeviceOutput = this.irDeviceRumble.delete(controllerNumber);
    if (!keepWatchdog) {
      this.clearIrTimer(controllerNumber);
    }
    if (resetSequence) {
      const state = this.irStreamStates.get(controllerNumber);
      if (state) {
        state.hasSequence = false;
        state.gateOpen = false;
        state.quietFrameCount = 0;
      }
    }

    if (hadUsbOutput && this.usbDriverService.getControllerCount() > 0) {
      this.renderMixedUsb(this.usbDriverService.getControllers(), controllerNumber);
    }
    if (hadDeviceOutput) {
      this.renderMixedDevice(false);
    }
  }

  // ==================== 内部实现 ====================

  /**
   * 根据槽位号查找控制器（带多级后备）
   */
  private findControllerBySlot(controllers: AbstractController[], slotNumber: number): AbstractController | null {
    if (controllers.length === 0) return null;

    // 优先：槽位精确匹配
    for (const controller of controllers) {
      if (this.deviceKeyToSlotLookup.get(controller.getDeviceKey()) === slotNumber) {
        return controller;
      }
    }

    // 后备：使用索引或第一个
    if (controllers.length === 1) return controllers[0];
    if (slotNumber < controllers.length) return controllers[slotNumber];
    return controllers[0];
  }

  private submitGameUsbRumble(
    controllers: AbstractController[],
    controllerNumber: number,
    lowFreqMotor: number,
    highFreqMotor: number
  ): void {
    this.gameUsbRumble.set(controllerNumber, {
      low: this.clampRumbleValue(lowFreqMotor),
      high: this.clampRumbleValue(highFreqMotor)
    });
    if (this.isIrUsbPriorityActive(controllerNumber)) return;
    this.renderMixedUsb(controllers, controllerNumber);
  }

  private isIrUsbPriorityActive(controllerNumber: number): boolean {
    return GamepadVibrationService.IR_PRIORITY_OVER_GAME &&
      this.irUsbRumble.has(controllerNumber);
  }

  /** Coalesce the 5 ms authored stream into a latest-wins 100 Hz USB motor update. */
  private scheduleIrUsbRender(controllerNumber: number): void {
    const nowMs = Date.now();
    const lastRenderAtMs = this.lastIrUsbRenderAtMs.get(controllerNumber) ?? 0;
    const elapsedMs = nowMs - lastRenderAtMs;
    if (elapsedMs >= GamepadVibrationService.IR_USB_RENDER_INTERVAL_MS) {
      this.clearPendingIrUsbRender(controllerNumber);
      this.lastIrUsbRenderAtMs.set(controllerNumber, nowMs);
      this.renderMixedUsb(this.usbDriverService.getControllers(), controllerNumber);
      return;
    }
    if (this.pendingIrUsbRenderTimers.has(controllerNumber)) return;

    const delayMs = GamepadVibrationService.IR_USB_RENDER_INTERVAL_MS - elapsedMs;
    let timerId: number = -1;
    timerId = setTimeout((): void => {
      if (this.pendingIrUsbRenderTimers.get(controllerNumber) !== timerId) return;
      this.pendingIrUsbRenderTimers.delete(controllerNumber);
      if (!this.irUsbRumble.has(controllerNumber)) return;
      this.lastIrUsbRenderAtMs.set(controllerNumber, Date.now());
      this.renderMixedUsb(this.usbDriverService.getControllers(), controllerNumber);
    }, delayMs);
    this.pendingIrUsbRenderTimers.set(controllerNumber, timerId);
  }

  private clearPendingIrUsbRender(controllerNumber: number): void {
    const timerId = this.pendingIrUsbRenderTimers.get(controllerNumber);
    if (timerId === undefined) return;
    clearTimeout(timerId);
    this.pendingIrUsbRenderTimers.delete(controllerNumber);
  }

  private clearIrUsbRenderSchedule(controllerNumber: number): void {
    this.clearPendingIrUsbRender(controllerNumber);
    this.lastIrUsbRenderAtMs.delete(controllerNumber);
  }

  private renderMixedUsb(controllers: AbstractController[],
    controllerNumber: number): void {
    const controller = this.findControllerBySlot(controllers, controllerNumber);
    if (!controller) return;

    if (!this.shouldRenderUsbOutput()) {
      this.clearUsbOutputOnce(controller);
      return;
    }

    this.usbOutputClearedDeviceKeys.delete(controller.getDeviceKey());

    const emptyPair: MotorPair = { low: 0, high: 0 };
    const game = this.gameUsbRumble.get(controllerNumber) ?? emptyPair;
    const ir = this.irUsbRumble.get(controllerNumber) ?? emptyPair;
    const audio = this.audioUsbRumble.get(controllerNumber) ?? emptyPair;
    const scaledGameLow = this.applyGameVibrationStrength(game.low);
    const scaledGameHigh = this.applyGameVibrationStrength(game.high);
    const scaledIrLow = this.applyGameVibrationStrength(ir.low);
    const scaledIrHigh = this.applyGameVibrationStrength(ir.high);
    const irActive = scaledIrLow > 0 || scaledIrHigh > 0;
    let gameLow = scaledGameLow;
    let gameHigh = scaledGameHigh;
    if (GamepadVibrationService.IR_PRIORITY_OVER_GAME &&
        irActive) {
      gameLow = scaledIrLow;
      gameHigh = scaledIrHigh;
    } else if (!GamepadVibrationService.IR_PRIORITY_OVER_GAME) {
      gameLow = this.mixWithHeadroom(scaledGameLow, scaledIrLow, RUMBLE_MAX);
      gameHigh = this.mixWithHeadroom(scaledGameHigh, scaledIrHigh, RUMBLE_MAX);
    }
    // Authored Channel 3/4 haptics already describe the intended effect.
    // Mixing the legacy main-audio analyser while IR is active duplicates
    // energy and commonly produces an unexplained continuous background buzz.
    const effectiveAudio = irActive ? emptyPair : audio;
    controller.rumble(
      this.mixWithHeadroom(gameLow, effectiveAudio.low, RUMBLE_MAX),
      this.mixWithHeadroom(gameHigh, effectiveAudio.high, RUMBLE_MAX)
    );
  }

  private applyGameVibrationStrength(value: number): number {
    if (value <= 0) return 0;
    if (this.gameVibrationStrength === GAME_VIBRATION_STRENGTH_DEFAULT) {
      return this.clampRumbleValue(value);
    }
    const gained = Math.floor(value * this.gameVibrationStrength / GAME_VIBRATION_STRENGTH_ORIGINAL);
    return this.clampRumbleValue(gained);
  }

  private clampRumbleValue(value: number): number {
    if (!Number.isFinite(value)) return 0;
    return Math.max(0, Math.min(RUMBLE_MAX, Math.floor(value)));
  }

  private clampProtocolByte(value: number): number {
    if (!Number.isFinite(value)) return 0;
    return Math.max(0, Math.min(0xFF, Math.floor(value)));
  }

  /** Clear both the raw adaptive effect and the legacy trigger-rumble state. */
  private clearAllTriggerEffects(controller: AbstractController): void {
    controller.clearTriggerEffects();
  }

  private clearUsbOutputOnce(controller: AbstractController): void {
    const deviceKey = controller.getDeviceKey();
    if (this.usbOutputClearedDeviceKeys.has(deviceKey)) {
      return;
    }
    this.clearAllTriggerEffects(controller);
    controller.rumble(0, 0);
    this.usbOutputClearedDeviceKeys.add(deviceKey);
  }

  private clampIntensity(value: number): number {
    if (!Number.isFinite(value)) return 0;
    return Math.max(0, Math.min(100, Math.round(value)));
  }

  private isValidControllerNumber(value: number): boolean {
    if (!Number.isFinite(value)) return false;
    const normalized = Math.floor(value);
    return normalized >= 0 && normalized <= 3;
  }

  private clampFlags(value: number): number {
    if (!Number.isFinite(value)) return 0;
    return Math.floor(value) & 0xFF;
  }

  private isSequenceNewer(next: number, previous: number): boolean {
    const difference = next - previous;
    return (difference > 0 && difference < 2147483648) ||
      difference < -2147483648;
  }

  private isIrSequenceNewer(next: number, previous: number): boolean {
    return this.isSequenceNewer(next, previous);
  }

  getUsbPcmGain(): number {
    return this.vibrationFeedbackEnabled && this.shouldRenderUsbOutput()
      ? this.gameVibrationStrength / GAME_VIBRATION_STRENGTH_ORIGINAL : 0;
  }

  private shouldRenderUsbOutput(): boolean {
    if (this.usbDriverService.getControllerCount() === 0) return false;
    switch (this.vibrationMode) {
      case '仅设备':
        return false;
      case '仅手柄':
      case '协同':
        return true;
      case '自动':
      default:
        return true;
    }
  }

  private shouldRenderDeviceOutput(): boolean {
    switch (this.vibrationMode) {
      case '仅手柄':
        return false;
      case '仅设备':
      case '协同':
        return true;
      case '自动':
      default:
        // Bluetooth/GCK gamepads expose no rumble backend, so the body is the
        // only usable actuator whenever no USB-driven controller exists —
        // same policy as the audio haptics path.
        return this.usbDriverService.getControllerCount() === 0;
    }
  }

  /** 设置或设备插拔后，重新把所有保留来源提交给当前执行器。 */
  rerenderAllSources(): void {
    const controllers = this.usbDriverService.getControllers();
    const slots = new Set<number>();
    this.gameUsbRumble.forEach((_: MotorPair, slot: number): void => {
      slots.add(slot);
    });
    this.irUsbRumble.forEach((_: MotorPair, slot: number): void => {
      slots.add(slot);
    });
    this.audioUsbRumble.forEach((_: MotorPair, slot: number): void => {
      slots.add(slot);
    });

    if (!this.shouldRenderUsbOutput()) {
      for (const controller of controllers) {
        this.clearUsbOutputOnce(controller);
      }
    } else {
      slots.forEach((slot: number): void => {
        this.renderMixedUsb(controllers, slot);
      });
    }
    this.renderMixedDevice(false);
  }

  /**
   * 有界概率和：a + b - a*b/max。
   * 该公式保留任一路单独输出，并避免两路叠加发生硬削顶。
   */
  private mixWithHeadroom(first: number, second: number,
    maximum: number): number {
    const safeFirst = Math.max(0, Math.min(maximum, first));
    const safeSecond = Math.max(0, Math.min(maximum, second));
    return Math.max(0, Math.min(maximum, Math.round(
      safeFirst + safeSecond * (maximum - safeFirst) / maximum)));
  }

  private scheduleUsbStopConfirm(controllerNumber: number): void {
    this.stopConfirmTimer = setTimeout(() => {
      this.stopConfirmTimer = -1;
      const controllers = this.usbDriverService.getControllers();
      this.renderMixedUsb(controllers, controllerNumber);
    }, 100);
  }

  private getIrActivity(frame: Ds5HapticsIrV2Frame): number {
    let activity = 0;
    for (let index = 0; index < Math.min(2, frame.lanes.length); index++) {
      const lane = frame.lanes[index];
      activity = Math.max(
        activity,
        this.clampUnit(lane.rmsAmplitude),
        this.clampUnit(lane.peakAmplitude) * 0.5,
        this.clampUnit(lane.transientStrength) * 0.5
      );
    }
    return activity;
  }

  private updateIrNoiseGate(state: IrStreamState,
    frame: Ds5HapticsIrV2Frame): boolean {
    const activity = this.getIrActivity(frame);
    if (!state.gateOpen) {
      if (activity < GamepadVibrationService.IR_GATE_OPEN_AMPLITUDE) {
        return false;
      }
      state.gateOpen = true;
      state.quietFrameCount = 0;
      return true;
    }

    if (activity >= GamepadVibrationService.IR_GATE_CLOSE_AMPLITUDE) {
      state.quietFrameCount = 0;
      return true;
    }

    state.quietFrameCount++;
    if (state.quietFrameCount < GamepadVibrationService.IR_GATE_CLOSE_FRAMES) {
      return true;
    }
    state.gateOpen = false;
    state.quietFrameCount = 0;
    return false;
  }

  private shapeIrAmplitude(value: number): number {
    const normalized = Math.max(0, Math.min(1,
      (value - GamepadVibrationService.IR_OUTPUT_FLOOR) /
      (1 - GamepadVibrationService.IR_OUTPUT_FLOOR)));
    // A mild perceptual curve retains authored detail without sqrt() turning
    // sub-percent noise into a clearly perceptible motor command.
    return Math.pow(normalized, 0.8);
  }

  /** 将两条 IR 分析 lane 按客户端校准折叠为标准双马达幅度。 */
  private renderIrFrame(frame: Ds5HapticsIrV2Frame): MotorPair {
    if (frame.lanes.length < 2) {
      return { low: 0, high: 0 };
    }

    let low = 0;
    let high = 0;
    for (let index = 0; index < 2; index++) {
      const lane: Ds5HapticsIrLaneV2 = frame.lanes[index];
      const rms = this.clampUnit(lane.rmsAmplitude);
      const lowBand = this.clampUnit(lane.lowBandRatio);
      const transient = this.clampUnit(lane.transientStrength);
      low += rms * (0.35 + 0.65 * lowBand);
      high += rms * (1.0 - lowBand) * 0.65 + transient * 0.35;
    }

    low = this.shapeIrAmplitude(Math.max(0, Math.min(1, low * 0.5)));
    high = this.shapeIrAmplitude(Math.max(0, Math.min(1, high * 0.5)));
    return {
      low: this.clampRumbleValue(low * RUMBLE_MAX),
      high: this.clampRumbleValue(high * RUMBLE_MAX)
    };
  }

  private clampUnit(value: number): number {
    if (!Number.isFinite(value)) return 0;
    return Math.max(0, Math.min(1, value));
  }

  private getMixedIrDeviceRumble(): MotorPair {
    const mixed: MotorPair = { low: 0, high: 0 };
    this.irDeviceRumble.forEach((pair: MotorPair): void => {
      mixed.low = this.mixWithHeadroom(mixed.low, pair.low, RUMBLE_MAX);
      mixed.high = this.mixWithHeadroom(mixed.high, pair.high, RUMBLE_MAX);
    });
    return mixed;
  }

  /** 更新游戏来源的设备振动，并交给统一输出器混合。 */
  private submitGameDeviceRumble(lowFreqMotor: number, highFreqMotor: number): void {
    if (!this.vibrationFeedbackEnabled || this.gameVibrationStrength <= 0) return;

    if (lowFreqMotor === 0 && highFreqMotor === 0) {
      this.gameDeviceLow = 0;
      this.gameDeviceHigh = 0;
      this.gameDeviceControllerNumber = 0;
      this.lastLowFreq = 0;
      this.lastHighFreq = 0;
      this.renderMixedDevice(false);
      return;
    }

    const lowDelta = Math.abs(lowFreqMotor - this.lastLowFreq);
    const highDelta = Math.abs(highFreqMotor - this.lastHighFreq);
    const gameWasActive =
      this.gameDeviceLow > 0 || this.gameDeviceHigh > 0;
    if (gameWasActive &&
        lowDelta < GamepadVibrationService.DEVICE_RUMBLE_UPDATE_THRESHOLD &&
        highDelta < GamepadVibrationService.DEVICE_RUMBLE_UPDATE_THRESHOLD) {
      return;  // 变化太小，不更新
    }

    this.lastLowFreq = lowFreqMotor;
    this.lastHighFreq = highFreqMotor;
    this.gameDeviceLow = lowFreqMotor;
    this.gameDeviceHigh = highFreqMotor;
    this.gameDeviceControllerNumber = this.lastRumbleControllerNumber;
    this.renderMixedDevice(false);
  }

  private renderMixedDevice(hasAudioTransient: boolean): void {
    if (!this.shouldRenderDeviceOutput()) {
      this.clearPendingDeviceRender();
      if (this.isVibrating) this.stopVibrationImmediate();
      return;
    }

    const nowMs = Date.now();
    const irActive = this.irDeviceRumble.size > 0;
    const effectiveAudioTransient = hasAudioTransient && !irActive;
    if (effectiveAudioTransient || !irActive) {
      this.clearPendingDeviceRender();
    }
    if (irActive && !effectiveAudioTransient && this.lastDeviceRenderAtMs > 0) {
      const elapsedMs = nowMs - this.lastDeviceRenderAtMs;
      if (elapsedMs < GamepadVibrationService.DEVICE_RENDER_INTERVAL_MS) {
        this.pendingDeviceRenderTransient =
          this.pendingDeviceRenderTransient || effectiveAudioTransient;
        if (this.pendingDeviceRenderTimer === -1) {
          const delayMs = GamepadVibrationService.DEVICE_RENDER_INTERVAL_MS - elapsedMs;
          this.pendingDeviceRenderTimer = setTimeout((): void => {
            this.pendingDeviceRenderTimer = -1;
            const pendingTransient = this.pendingDeviceRenderTransient;
            this.pendingDeviceRenderTransient = false;
            this.renderMixedDevice(pendingTransient);
          }, delayMs);
        }
        return;
      }
    }
    this.lastDeviceRenderAtMs = nowMs;
    const renderEpoch = ++this.deviceRenderEpoch;

    const userStrength = Math.min(this.gameVibrationStrength, GAME_VIBRATION_STRENGTH_ORIGINAL) /
      GAME_VIBRATION_STRENGTH_ORIGINAL;
    const gameLowIntensity = this.clampIntensity(
      this.gameDeviceLow / RUMBLE_MAX * userStrength * 100);
    const gameHighIntensity = this.clampIntensity(
      this.gameDeviceHigh / RUMBLE_MAX * userStrength * 100);
    const irDevice = this.getMixedIrDeviceRumble();
    const irLowIntensity = this.clampIntensity(
      irDevice.low / RUMBLE_MAX * userStrength * 100);
    const irHighIntensity = this.clampIntensity(
      irDevice.high / RUMBLE_MAX * userStrength * 100);
    // IR and ordinary game rumble are merged before reducing the two motors to
    // the single scalar intensity accepted by the device vibrator.
    const lowIntensity = this.mixWithHeadroom(gameLowIntensity, irLowIntensity, 100);
    const highIntensity = this.mixWithHeadroom(gameHighIntensity, irHighIntensity, 100);
    // A controller can express two motor bands independently. The body motor
    // cannot, so its continuous channel deliberately favors the low band and
    // attenuates high-frequency detail. This makes "协同" complementary:
    // the controller carries detail while the body adds physical weight.
    const gameIntensity = this.getBodyContinuousIntensity(lowIntensity, highIntensity);
    const audioContinuous =
      !irActive && Date.now() <= this.audioDeviceContinuousUntilMs
        ? this.audioDeviceContinuous
        : 0;
    // Audio haptics gets the same complementary treatment while a controller
    // destination is live: the body adds weight instead of mirroring what the
    // controller already plays.
    const mixedContinuous = this.mixWithHeadroom(
      gameIntensity, this.shapeAudioForBody(audioContinuous), 100);
    const mixedTransient = effectiveAudioTransient
      ? this.mixWithHeadroom(
        gameIntensity, this.shapeAudioForBody(this.audioDeviceTransient), 100)
      : 0;

    if (this.deviceVibrationCoordinator.isTouchHapticActive()) return;

    const hdHapticSupported = this.deviceVibrationCoordinator.isHdHapticSupported();
    const minimumTransientIntensity = hdHapticSupported
      ? 1
      : GamepadVibrationService.MINIMUM_DEVICE_INTENSITY;
    if (mixedContinuous < GamepadVibrationService.MINIMUM_DEVICE_INTENSITY &&
        (!effectiveAudioTransient ||
         mixedTransient < minimumTransientIntensity)) {
      if (this.isVibrating) this.stopVibrationImmediate();
      return;
    }

    try {
      if (hdHapticSupported) {
        this.triggerMixedPattern(
          lowIntensity,
          highIntensity,
          mixedContinuous,
          mixedTransient,
          effectiveAudioTransient,
          renderEpoch
        );
      } else {
        this.triggerMixedTimeFallback(
          mixedContinuous, mixedTransient, effectiveAudioTransient, renderEpoch);
      }
      this.isVibrating = true;
    } catch (err) {
      Logger.warn('GamepadVibrationService', `[VIBRATION] 设备震动异常: ${err}`);
      this.triggerMixedTimeFallback(
        mixedContinuous, mixedTransient, effectiveAudioTransient, renderEpoch);
    }
  }

  private getBodyContinuousIntensity(lowIntensity: number,
    highIntensity: number): number {
    // With no live controller destination, the body is the only actuator and
    // must retain the full authored energy. Attenuation is reserved for 协同
    // mode with a USB controller attached, where the controller carries the
    // high-frequency detail.
    if (!this.isComplementaryBodyShapingActive()) {
      return Math.max(lowIntensity, highIntensity);
    }
    return this.clampIntensity(
      lowIntensity * GamepadVibrationService.BODY_LOW_BAND_GAIN +
      highIntensity * GamepadVibrationService.BODY_HIGH_BAND_GAIN
    );
  }

  /** 互补衰减只在「协同」且确实有 USB 手柄承载细节时生效。 */
  private isComplementaryBodyShapingActive(): boolean {
    return this.vibrationMode === '协同' && this.hasUsbControllers();
  }

  /**
   * 协同模式下的音频互塑：sharpness 反映音频频谱倾向，低频内容保留接近
   * BODY_LOW_BAND_GAIN 的量感，尖锐内容衰减到 BODY_HIGH_BAND_GAIN，与游戏
   * rumble 的双频段权重保持同一套互补语义。
   */
  private shapeAudioForBody(intensity: number): number {
    if (intensity <= 0 || !this.isComplementaryBodyShapingActive()) {
      return intensity;
    }
    const gain = GamepadVibrationService.BODY_HIGH_BAND_GAIN +
      (1 - this.audioDeviceSharpness) *
        (GamepadVibrationService.BODY_LOW_BAND_GAIN -
          GamepadVibrationService.BODY_HIGH_BAND_GAIN);
    return this.clampIntensity(intensity * gain);
  }

  /**
   * 立即停止震动（同步方式）
   */
  private stopVibrationImmediate(): void {
    this.deviceRenderEpoch++;
    this.invalidateSteadyDeviceEffect();
    this.deviceVibrationCoordinator.stopSourceVibration();
    this.isVibrating = false;
  }

  private invalidateSteadyDeviceEffect(): void {
    this.steadyDeviceEffectKey = '';
    this.steadyDeviceEffectStartedAtMs = 0;
  }

  /**
   * Only an IR-driven, transient-free constant effect is deduplicated: IR
   * guarantees a render every DEVICE_RENDER_INTERVAL_MS while it is active,
   * so the lease is always refreshed long before it expires. Audio envelopes
   * and transients keep restarting exactly as before.
   */
  private getSteadyDeviceEffectKey(kind: string, gameActive: boolean,
    hasTransient: boolean, value: number, frequency: number): string {
    if (!gameActive || hasTransient || this.irDeviceRumble.size === 0) return '';
    return `${kind}|${value}|${frequency}`;
  }

  private isSteadyDeviceEffectFresh(key: string): boolean {
    return key !== '' && key === this.steadyDeviceEffectKey &&
      Date.now() - this.steadyDeviceEffectStartedAtMs <
        GamepadVibrationService.STEADY_DEVICE_REFRESH_MS;
  }

  private recordDeviceEffect(started: boolean, key: string): void {
    if (!started || key === '') {
      this.invalidateSteadyDeviceEffect();
      return;
    }
    this.steadyDeviceEffectKey = key;
    this.steadyDeviceEffectStartedAtMs = Date.now();
  }

  @SuppressWarnings({ rules: [SuppressWarningsType.COMPATIBILITY] })
  private triggerMixedPattern(lowIntensity: number, highIntensity: number,
    mixedContinuous: number, mixedTransient: number,
    hasAudioTransient: boolean, renderEpoch: number): void {
    const hasContinuous =
      mixedContinuous >= GamepadVibrationService.MINIMUM_DEVICE_INTENSITY;
    const hasTransient = hasAudioTransient &&
      mixedTransient > 0;

    const gameActive = Math.max(lowIntensity, highIntensity) > 0;
    const audioFrequency = Math.round(
      30 + this.audioDeviceSharpness * 40);
    const frequency = Math.max(25,
      Math.round(gameActive
        ? this.getGameDeviceFrequency(lowIntensity, highIntensity)
        : audioFrequency - 8));
    const steadyKey = hasContinuous
      ? this.getSteadyDeviceEffectKey(
        'pattern', gameActive, hasTransient, mixedContinuous, frequency)
      : '';
    if (this.isSteadyDeviceEffectFresh(steadyKey)) return;

    const builder = new vibrator.VibratorPatternBuilder();
    if (hasTransient) {
      builder.addTransientEvent(0, {
        intensity: mixedTransient,
        frequency: audioFrequency,
        index: 0
      });
    }

    if (hasContinuous) {
      const startMs = hasTransient
        ? Math.max(8, Math.min(35, this.audioDeviceTransientDurationMs))
        : 0;
      const leaseMs = gameActive
        ? GamepadVibrationService.GAME_DEVICE_LEASE_MS
        : this.getAudioContinuousLeaseMs(this.audioDeviceScene);
      if (gameActive) {
        builder.addContinuousEvent(startMs, leaseMs, {
          intensity: mixedContinuous,
          frequency: frequency,
          index: 0
        });
      } else {
        builder.addContinuousEvent(startMs, leaseMs, {
          intensity: mixedContinuous,
          frequency: frequency,
          points: this.createAudioEnvelope(leaseMs, hasTransient),
          index: 0
        });
      }
    }

    const started = this.deviceVibrationCoordinator.startSourceVibration({
      type: 'pattern',
      pattern: builder.build()
    }, gameActive ? 'physicalFeedback' : 'media', (): void => {
      // The rejection may arrive after newer deduplicated renders; never let
      // the cache claim a pattern is playing when it was refused, but keep a
      // newer, different effect that has since started successfully.
      if (this.steadyDeviceEffectKey === steadyKey) {
        this.invalidateSteadyDeviceEffect();
      }
      this.triggerMixedTimeFallback(
        mixedContinuous, mixedTransient, hasAudioTransient, renderEpoch);
    });
    this.recordDeviceEffect(started, steadyKey);
  }

  private createAudioEnvelope(durationMs: number,
    followsTransient: boolean): vibrator.VibratorCurvePoint[] {
    const attackMs = Math.max(4, Math.min(12,
      Math.round(durationMs * 0.06)));
    const sustainMs = Math.max(attackMs + 1,
      Math.round(durationMs * 0.55));
    return [
      {
        time: 0,
        intensity: followsTransient ? 0.78 : 0.25,
        frequency: followsTransient ? -2 : -5
      },
      { time: attackMs, intensity: 1.0, frequency: 0 },
      { time: sustainMs, intensity: 0.68, frequency: -5 },
      { time: durationMs, intensity: 0, frequency: -12 }
    ];
  }

  private getGameDeviceFrequency(lowIntensity: number,
    highIntensity: number): number {
    if (lowIntensity > 0 && highIntensity > 0) {
      const ratio = highIntensity / (lowIntensity + highIntensity);
      return Math.floor(30 + ratio * 50);
    }
    return lowIntensity > 0 ? 35 : 70;
  }

  private triggerMixedTimeFallback(mixedContinuous: number,
    mixedTransient: number, hasAudioTransient: boolean,
    renderEpoch: number): void {
    if (renderEpoch !== this.deviceRenderEpoch) return;
    const selected = hasAudioTransient
      ? Math.max(mixedTransient, mixedContinuous)
      : mixedContinuous;
    let duration: number;
    if (hasAudioTransient) {
      const authored = Math.max(
        18, Math.min(100, this.audioDeviceTransientDurationMs));
      duration = Math.max(
        15, Math.round(authored * (0.65 + selected / 285)));
    } else if (this.isGameOrIrDeviceActive()) {
      duration = GamepadVibrationService.GAME_DEVICE_LEASE_MS;
    } else {
      duration = this.audioDeviceScene === GamepadVibrationService.MUSIC_SCENE
        ? GamepadVibrationService.AUDIO_MUSIC_LEASE_MS
        : GamepadVibrationService.AUDIO_GAME_FALLBACK_DURATION_MS;
    }

    const gameActive = this.isGameOrIrDeviceActive();
    // 'time' effects carry no intensity, so an unchanged duration/usage is the
    // whole effect; restarting it every render only costs vibrator IPC.
    const steadyKey = this.getSteadyDeviceEffectKey(
      'time', gameActive, hasAudioTransient, duration, 0);
    if (this.isSteadyDeviceEffectFresh(steadyKey)) return;
    const started = this.deviceVibrationCoordinator.startSourceVibration({
      type: 'time',
      duration: duration
    }, gameActive ? 'physicalFeedback' : 'media');
    this.recordDeviceEffect(started, steadyKey);
  }

  private getAudioContinuousLeaseMs(scene: number): number {
    return scene === GamepadVibrationService.MUSIC_SCENE
      ? GamepadVibrationService.AUDIO_MUSIC_LEASE_MS
      : GamepadVibrationService.AUDIO_GAME_LEASE_MS;
  }

  private isGameOrIrDeviceActive(): boolean {
    if (this.gameDeviceLow > 0 || this.gameDeviceHigh > 0) return true;
    let active = false;
    this.irDeviceRumble.forEach((pair: MotorPair): void => {
      if (pair.low > 0 || pair.high > 0) active = true;
    });
    return active;
  }

  /**
   * 对齐 Android 渲染器的音乐瞬态策略。高清马达保留创作幅度并缩短事件；
   * 时长回退马达需要更高的幅度下限与稍长脉冲，才能稳定感知弱节拍。
   */
  private applyMusicTransientPolicy(frameFlags: AudioHapticFrameFlag): void {
    if (this.deviceVibrationCoordinator.isHdHapticSupported()) {
      this.audioDeviceTransientDurationMs = Math.round(Math.max(
        28, Math.min(34, this.audioDeviceTransientDurationMs * 0.58)));
      return;
    }

    const predicted =
      (frameFlags & AudioHapticFrameFlag.RHYTHM_PREDICTED) !== 0;
    const restart =
      (frameFlags & AudioHapticFrameFlag.MUSIC_RESTART) !== 0;
    const minimumIntensity = restart
      ? GamepadVibrationService.MUSIC_RESTART_MINIMUM_INTENSITY
      : (predicted
        ? GamepadVibrationService.MUSIC_RHYTHM_MINIMUM_INTENSITY
        : GamepadVibrationService.MUSIC_TRANSIENT_MINIMUM_INTENSITY);
    if (this.audioDeviceTransient > 0) {
      this.audioDeviceTransient = Math.max(
        this.audioDeviceTransient, minimumIntensity);
    }

    // Match the SDK Android device policy: restart lowers the amplitude floor;
    // rhythm prediction still owns duration when both flags are present.
    const durationScale = predicted ? 0.75 : 0.78;
    const minimumDurationMs = predicted ? 36 : 40;
    const maximumDurationMs = predicted ? 42 : 46;
    this.audioDeviceTransientDurationMs = Math.round(Math.max(
      minimumDurationMs,
      Math.min(maximumDurationMs,
        this.audioDeviceTransientDurationMs * durationScale)));
  }

}
