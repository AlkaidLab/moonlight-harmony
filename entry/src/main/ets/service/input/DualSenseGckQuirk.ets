/*
 * Moonlight for HarmonyOS — DualSense 映射，原始补丁来自 Bruce Liu (#225)
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * #225 在 Pura 90 Pro Max 上记录到通用 HID 顺序。仅对已识别的蓝牙标准版修正。
 * GCK 的 Z/RZ 是扳机，Brake/Gas 是右摇杆。R1 只通过 InputKit 上报。
 */
import { inputDevice } from '@kit.InputKit';
import { AxisType, ButtonCode, DeviceBusType, ProductId, VendorId } from './GamepadTypes';

/** 设备识别信息 */
export interface QuirkDeviceInfo {
  deviceId: string;
  physicalAddress?: string;
  product: number;
}

/** 轴事件输出 */
export type QuirkAxisEmit = (axisType: number, x: number, y: number) => void;

export class DualSenseGckQuirk {
  /** #225 实测键位，未覆盖的键保留原值。 */
  private static readonly BUTTONS = new Map<number, number>([
    [ButtonCode.BUTTON_A, ButtonCode.BUTTON_X], // □
    [ButtonCode.BUTTON_B, ButtonCode.BUTTON_A], // ✕
    [ButtonCode.BUTTON_C, ButtonCode.BUTTON_B], // ○
    [ButtonCode.BUTTON_X, ButtonCode.LEFT_SHOULDER], // L1
    [ButtonCode.LEFT_SHOULDER, ButtonCode.LEFT_TRIGGER], // L2 数字(串流用模拟量,这里只给测试页看)
    [ButtonCode.RIGHT_SHOULDER, ButtonCode.RIGHT_TRIGGER], // R2 数字
    [ButtonCode.LEFT_TRIGGER, ButtonCode.BUTTON_C], // Create → C(gcButtonMap 映射为 Back/Share)
    [ButtonCode.RIGHT_TRIGGER, ButtonCode.BUTTON_MENU], // Options → Start
    [ButtonCode.BUTTON_HOME, ButtonCode.LEFT_THUMBSTICK], // L3
    [ButtonCode.BUTTON_MENU, ButtonCode.RIGHT_THUMBSTICK], // R3
    [ButtonCode.LEFT_THUMBSTICK, ButtonCode.TOUCHPAD], // 触控板按下
  ]);

  private readonly rightStick = new Map<string, number[]>();
  private readonly sources = new Map<number, string>();

  // 已发送过输入的设备在本次连接期间保持原映射，避免热插拔改变松键的含义。
  retainConnected(connected: Set<string>): void {
    for (const entry of this.sources.entries()) {
      if (!connected.has(entry[1])) this.sources.delete(entry[0]);
    }
    for (const id of this.rightStick.keys()) {
      if (!connected.has(id)) this.rightStick.delete(id);
    }
  }

  // GCK 使用字符串 ID，InputKit 使用数字 ID。只关联已验证的蓝牙标准版；
  // 同型号并存时必须有唯一的物理地址，不猜测玩家顺序。
  configure(devices: QuirkDeviceInfo[], inputs: inputDevice.InputDeviceData[], pending: Set<string>): Set<string> {
    const ready = new Set<string>();
    const candidates = devices.filter((d: QuirkDeviceInfo) => d.product === ProductId.DUALSENSE);
    const peers = inputs.filter((d: inputDevice.InputDeviceData) => d.product === ProductId.DUALSENSE);
    for (const input of peers) {
      const address = (input.phys || '').trim().toLowerCase();
      const matches = candidates.filter((device: QuirkDeviceInfo) => {
        const other = (device.physicalAddress || '').trim().toLowerCase();
        if (address && other) return address === other;
        return candidates.length === 1 && peers.length === 1;
      });
      if (matches.length !== 1 || !pending.has(matches[0].deviceId)) continue;
      const id = matches[0].deviceId;
      if (input.bus === DeviceBusType.BUS_USB) {
        ready.add(id); // USB 沿用原始输入，无需等待蓝牙识别。
      } else if (input.vendor === VendorId.SONY && input.bus === DeviceBusType.BUS_BLUETOOTH &&
        !this.sources.has(input.id)) {
        this.sources.set(input.id, id);
        this.rightStick.set(id, [0, 0]);
        ready.add(id);
      }
    }
    return ready;
  }

  resetAxes(): void {
    for (const stick of this.rightStick.values()) stick.fill(0);
  }

  enabled(deviceId: string): boolean {
    return this.rightStick.has(deviceId);
  }

  source(inputId: number): string | undefined {
    return this.sources.get(inputId);
  }

  static mapButton(rawCode: number): number {
    return DualSenseGckQuirk.BUTTONS.get(rawCode) ?? rawCode;
  }

  /** KeyEvent 通道里需要补的键:R1 只从 KeyEvent 2306 来。返回标准键码,不需要处理时返回 undefined */
  static mapKeyEvent(keyCode: number): number | undefined {
    return keyCode === ButtonCode.BUTTON_Z ? ButtonCode.RIGHT_SHOULDER : undefined;
  }

  /**
   * 翻译轴事件。返回 true 表示已处理(结果通过 emit 发出),false 表示原样交给上层。
   */
  mapAxis(deviceId: string, axisType: number, x: number, y: number, emit: QuirkAxisEmit): boolean {
    const rs = this.rightStick.get(deviceId);
    if (!rs) return false;
    if (axisType === AxisType.RIGHT_THUMBSTICK) {
      // Z / RZ 实为 L2 / R2:[-1,1](松开 -1)→ [0,1]
      emit(AxisType.LEFT_TRIGGER, DualSenseGckQuirk.unit((x + 1) / 2), 0);
      emit(AxisType.RIGHT_TRIGGER, DualSenseGckQuirk.unit((y + 1) / 2), 0);
      return true;
    }
    if (axisType === AxisType.LEFT_TRIGGER || axisType === AxisType.RIGHT_TRIGGER) {
      // Brake / Gas 实为右摇杆 X / Y:[0,1](回中 0.5)→ [-1,1]
      rs[axisType === AxisType.LEFT_TRIGGER ? 0 : 1] = Math.max(-1, Math.min(1, x * 2 - 1));
      emit(AxisType.RIGHT_THUMBSTICK, rs[0], rs[1]);
      return true;
    }
    return false;
  }

  private static unit(v: number): number {
    return Math.max(0, Math.min(1, v));
  }
}
