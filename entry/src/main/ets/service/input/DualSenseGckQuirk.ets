/*
 * Moonlight for HarmonyOS — DualSense 映射，原始补丁来自 Bruce Liu (#225)
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * 鸿蒙系统手柄服务(Game Controller Kit,GCK)对 DualSense 的映射修正。
 *
 * 问题(实测环境见 #225):蓝牙连接时,鸿蒙不认识 DualSense 的专用格式,
 * 按「通用 HID 手柄」的顺序给它的键和轴编号,结果键位、摇杆、扳机全部错位。安卓 / Linux 有
 * hid-playstation 专用驱动,Mac / Steam Deck 上 SDL 自己解析,所以只有鸿蒙上会乱。
 *
 * 实测对照(2026-12-17 PC 端记录 + 2026-12-19 真机日志,Pura 90 Pro Max):
 *
 *   按键(HID 第 N 个键 → 鸿蒙给的 GCK 键码 → 实际是 DualSense 的哪个键)
 *     2301 A            → □          2307 LeftShoulder  → L2(数字)
 *     2302 B            → ✕          2308 RightShoulder → R2(数字)
 *     2303 C            → ○          2309 LeftTrigger   → Create
 *     2304 X            → L1         2310 RightTrigger  → Options
 *     2305 Y            → △          2311 Home          → L3
 *     2306 Z            → R1         2312 Menu          → R3
 *       (GCK 没有 Z 键回调,R1 只从 KeyEvent 2306 来)
 *     2313              → PS(KeyEvent,和其他手柄一样)
 *     2314 LeftThumbstick → 触控板按下
 *
 *   轴
 *     右摇杆 Z / RZ([-1,1],松开 -1) → 实际是 L2 / R2 模拟量
 *     左扳机 Brake / 右扳机 Gas([0,1],回中 0.5) → 实际是右摇杆 X / Y(Y 向下为正)
 *
 *   震动:GCK 没有震动接口,蓝牙下手柄不会震(由 GamepadVibrationService 转给机身)。
 *
 * 做法:在 GameControllerService 把原生回调交给上层之前,把 DualSense 的事件翻译成标准 GCK 键码和轴,
 * 上层(GamepadManager 串流、手柄测试页)完全按普通手柄处理,原有逻辑不用改。
 * 鸿蒙修好后:删掉本文件和各处标了「DualSenseGckQuirk」的调用即可。
 */

import { inputDevice } from '@kit.InputKit';

/** 标准 GCK 键码(和 GameControllerService.ButtonCode 一致;这里不引用它,避免循环依赖) */
const BTN_A = 2301;
const BTN_B = 2302;
const BTN_C = 2303;
const BTN_X = 2304;
const BTN_Y = 2305;
const BTN_Z = 2306;
const LEFT_SHOULDER = 2307;
const RIGHT_SHOULDER = 2308;
const LEFT_TRIGGER = 2309;
const RIGHT_TRIGGER = 2310;
const BTN_HOME = 2311;
const BTN_MENU = 2312;
const LEFT_THUMBSTICK = 2314;
const RIGHT_THUMBSTICK = 2315;

/** 虚拟键码:DualSense 触控板按下，映射为 TOUCHPAD_FLAG。 */
export const DS5_TOUCHPAD_CODE = 2399;

/** 轴类型(和 GameControllerService.AxisType 一致) */
const AXIS_RIGHT_THUMBSTICK = 1;
const AXIS_LEFT_TRIGGER = 3;
const AXIS_RIGHT_TRIGGER = 4;

/** 设备识别信息 */
export interface QuirkDeviceInfo {
  deviceId: string;
  physicalAddress?: string;
  product: number;
}

/** 轴事件输出 */
export type QuirkAxisEmit = (axisType: number, x: number, y: number) => void;

export class DualSenseGckQuirk {
  /** 鸿蒙给的原始键码 → 标准 GCK 键码(见文件头对照表);未覆盖的键保留原值 */
  private static readonly BUTTONS = new Map<number, number>([
    [BTN_A, BTN_X],                 // □
    [BTN_B, BTN_A],                 // ✕
    [BTN_C, BTN_B],                 // ○
    [BTN_X, LEFT_SHOULDER],         // L1
    [BTN_Y, BTN_Y],                 // △
    [LEFT_SHOULDER, LEFT_TRIGGER],  // L2 数字(串流用模拟量,这里只给测试页看)
    [RIGHT_SHOULDER, RIGHT_TRIGGER],// R2 数字
    [LEFT_TRIGGER, BTN_C],          // Create → C(gcButtonMap 映射为 Back/Share)
    [RIGHT_TRIGGER, BTN_MENU],      // Options → Start
    [BTN_HOME, LEFT_THUMBSTICK],    // L3
    [BTN_MENU, RIGHT_THUMBSTICK],   // R3
    [LEFT_THUMBSTICK, DS5_TOUCHPAD_CODE], // 触控板按下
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
  configure(devices: QuirkDeviceInfo[], inputs: inputDevice.InputDeviceData[], pending: Set<string>): void {
    const candidates = devices.filter((device: QuirkDeviceInfo) => device.product === 0x0CE6);
    const peers = inputs.filter((input: inputDevice.InputDeviceData) => input.product === 0x0CE6);
    for (const input of peers) {
      if (input.vendor !== 0x054C || input.bus !== 0x05) continue;
      const address = (input.phys || '').trim().toLowerCase();
      const matches = candidates.filter((device: QuirkDeviceInfo) => {
        const other = (device.physicalAddress || '').trim().toLowerCase();
        if (address && other) return address === other;
        return candidates.length === 1 && peers.length === 1;
      });
      if (matches.length === 1 && pending.has(matches[0].deviceId) && !this.sources.has(input.id)) {
        this.sources.set(input.id, matches[0].deviceId);
      }
    }
  }

  enabled(deviceId: string): boolean {
    for (const id of this.sources.values()) {
      if (id === deviceId) return true;
    }
    return false;
  }

  source(inputId: number): string | undefined {
    return this.sources.get(inputId);
  }

  static mapButton(rawCode: number): number {
    return DualSenseGckQuirk.BUTTONS.get(rawCode) ?? rawCode;
  }

  /** KeyEvent 通道里需要补的键:R1 只从 KeyEvent 2306 来。返回标准键码,不需要处理时返回 undefined */
  static mapKeyEvent(keyCode: number): number | undefined {
    return keyCode === BTN_Z ? RIGHT_SHOULDER : undefined;
  }

  /**
   * 翻译轴事件。返回 true 表示已处理(结果通过 emit 发出),false 表示原样交给上层。
   */
  mapAxis(deviceId: string, axisType: number, x: number, y: number, emit: QuirkAxisEmit): boolean {
    if (axisType === AXIS_RIGHT_THUMBSTICK) {
      // Z / RZ 实为 L2 / R2:[-1,1](松开 -1)→ [0,1]
      emit(AXIS_LEFT_TRIGGER, DualSenseGckQuirk.unit((x + 1) / 2), 0);
      emit(AXIS_RIGHT_TRIGGER, DualSenseGckQuirk.unit((y + 1) / 2), 0);
      return true;
    }
    if (axisType === AXIS_LEFT_TRIGGER || axisType === AXIS_RIGHT_TRIGGER) {
      // Brake / Gas 实为右摇杆 X / Y:[0,1](回中 0.5)→ [-1,1]
      let rs = this.rightStick.get(deviceId);
      if (!rs) {
        rs = [0, 0];
        this.rightStick.set(deviceId, rs);
      }
      rs[axisType === AXIS_LEFT_TRIGGER ? 0 : 1] = Math.max(-1, Math.min(1, x * 2 - 1));
      emit(AXIS_RIGHT_THUMBSTICK, rs[0], rs[1]);
      return true;
    }
    return false;
  }

  private static unit(v: number): number {
    return Math.max(0, Math.min(1, v));
  }
}
