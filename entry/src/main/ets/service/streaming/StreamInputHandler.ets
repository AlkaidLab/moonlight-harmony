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
 * 串流页面输入处理器
 *
 * 封装键盘、鼠标、滚轮、音量键、按键拦截器等所有输入处理逻辑，
 * 从 StreamPage 中解耦以降低单文件复杂度。
 */
import { display, window } from '@kit.ArkUI';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';
import { common } from '@kit.AbilityKit';
import { StreamViewModel } from '../../viewmodel/StreamViewModel';
import { GamepadManager } from '../input/GamepadManager';
import { ToastQueue } from '../../utils/ToastQueue';

import {
  MoonBridge,
  BUTTON_ACTION_PRESS,
  BUTTON_ACTION_RELEASE,
  BUTTON_LEFT,
  BUTTON_MIDDLE,
  BUTTON_RIGHT,
  BUTTON_X1,
  BUTTON_X2,
  KEY_ACTION_DOWN,
  KEY_ACTION_UP,
  MODIFIER_SHIFT,
  MODIFIER_CTRL,
  MODIFIER_ALT,
  MODIFIER_META
} from './MoonBridge';
import { KeyboardTranslator } from '../input/KeyboardTranslator';
import { InputInterceptorService, MouseInterceptorService } from '../input/InputInterceptorService';
import { Logger } from '../../common/Logger';
import { UI } from '../../common/UI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { RawMouseMotion } from '../../utils/RawMouseMotion';
import { Str } from '../../common/Str';

/**
 * 三修饰键本地热键动作（Ctrl+Alt+Shift+{Q,S,X}，对齐 Android 原版 Game.java）
 */
export enum StreamHotkeyAction {
  /** 断开连接（远端游戏继续运行） */
  QUIT = 'quit',
  /** 切换性能监控浮层 */
  TOGGLE_OVERLAY = 'toggle_overlay',
  /** 显示快捷键帮助 */
  HELP = 'help'
}

export class StreamInputHandler {
  // ── 键盘修饰键状态追踪（位掩码：Shift=0x01, Ctrl=0x02, Alt=0x04, Meta=0x08）──
  private modifierFlags: number = 0;
  // ── 当前通过 ArkUI onKeyEvent 按下的 VK 键集合（用于焦点丢失时释放残留键）──
  private activeVkKeys: Set<number> = new Set<number>();
  // ── 修饰键卡死自愈看门狗（#153：系统快捷键吞掉修饰键 KEY_UP 时兜底）──
  private modifierWatchdogTimer: number = -1;
  private static readonly MODIFIER_WATCHDOG_INTERVAL: number = 300; // ms

  // ── 鼠标拦截器（绕过 ArkUI 帧率限制，全速鼠标轮询）──
  private mouseInterceptorActive: boolean = false;
  private rawMouseMotion: RawMouseMotion = new RawMouseMotion();

  // ── XComponent 实际渲染尺寸（vp，用于绝对模式坐标归一化）──
  private viewWidthVp: number = 0;
  private viewHeightVp: number = 0;

  // ── 视频区域位置（vp，用于画面之外鼠标坐标换算 #152）──
  private viewGlobalLeftVp: number = 0;    // 视频区域全局 X
  private viewGlobalTopVp: number = 0;     // 视频区域全局 Y
  private containerOriginXvP: number = 0;  // 全屏容器全局原点 X
  private containerOriginYvP: number = 0;  // 全屏容器全局原点 Y
  private viewLeftVp: number = 0;          // 视频区域相对容器 X
  private viewTopVp: number = 0;           // 视频区域相对容器 Y

  // ── 屏幕物理尺寸（px，用于相对模式边缘检测和 configure 传参）──
  private screenWidthPx: number = 1080;
  private screenHeightPx: number = 2400;

  // ── ESC 双击检测（2in1 物理键盘用可配置按键代替返回手势打开串流菜单）──
  private lastEscUpTime: number = 0;
  private hasShownEscHint: boolean = false;
  private static readonly ESC_DOUBLE_TAP_INTERVAL: number = 500; // ms
  private static readonly KEYCODE_ESCAPE: number = 2070;
  /** 当前用于打开串流菜单的按键码（可通过设置替换为 F1/F12/~ 等） */
  private menuKeyCode: number = 2070; // 默认 ESC
  /** ESC 菜单功能是否启用（设置页开关） */
  private escMenuEnabled: boolean = true;
  private onShowStreamMenu: (() => void) | null = null;

  // ── 本地热键（Ctrl+Alt+Shift 组合命中后消费事件，不转发主机）──
  private onHotkeyAction: ((action: StreamHotkeyAction) => void) | null = null;
  /** KEY_DOWN 被本地热键消费的目标键：决定 KEY_UP 的消费归属，兼过滤按键重复 */
  private hotkeyClaimedKeys: Set<number> = new Set<number>();
  // ── 查询失败降级策略（物理状态不可用时无法消除的歧义，按保守处理）──
  // 1) 未核实认领上再次按下：无法区分旧键仍按住的重复与全新按下，一律消费
  //    不触发（最多吞掉一次动作，查询成功或复检清认领后自愈）；
  // 2) 静默复检清认领后目标键仍被按住（无自动重复事件的设备）：后续 KEY_UP
  //    以 stray UP 形式转发主机，Windows 端对未按下键的 UP 是 no-op，无副作用；
  //    若复检后仍按住期间才收到重复 DOWN，该事件可能被转发主机，或在修饰键
  //    仍齐全时再次触发本地动作；
  // 3) 区分信号不存在：ArkUI KeyEvent（API 26）仅有 type/keyCode/timestamp 等
  //    字段、原生拦截器事件仅有 actionTime，均无重复标志或次数，事件时间无法
  //    可靠区分重复与重按。
  // 两种降级都有界且自愈，仅出现在 OH_Input_GetKeyState 查询失败的场景。
  /** 认领键最近一次事件时间（重复 DOWN 视为活动）：查询失败时的静默复检依据 */
  private hotkeyClaimActivity: Map<number, number> = new Map();
  /** 未能确认物理按住的认领（查询失败遗留）：复检与按下时按需核实的对象 */
  private hotkeyClaimUnverified: Set<number> = new Set<number>();
  /** 认领静默复检定时器（物理状态查询失败时启动，一次性） */
  private hotkeyClaimRecheckTimer: number = -1;
  /** 复检前静默时长：超过视为已在弹窗期间松开（持续按住会有连续重复 DOWN） */
  private static readonly HOTKEY_CLAIM_RECHECK_DELAY: number = 1500; // ms

  // ── 应用音频音量回退（C++ 层无法回注音量键时的应用级音量补偿）──
  private appVolume: number = 1.0;
  private preMuteVolume: number = 1.0;
  private static readonly VOLUME_STEP: number = 0.1;

  // ── 已知手柄设备 ID 缓存（运行时通过收到手柄按键事件学习） ──
  private knownGamepadDeviceIds: Set<number> = new Set<number>();

  // ── 外部依赖 ──
  private viewModel: StreamViewModel | null = null;
  private gamepadManager: GamepadManager | null = null;



  /**
   * 初始化依赖项
   */
  initialize(viewModel: StreamViewModel, gamepadManager: GamepadManager): void {
    this.viewModel = viewModel;
    this.gamepadManager = gamepadManager;
  }

  /**
   * 设置打开串流菜单的回调（由 StreamPage 注入）
   */
  setOnShowStreamMenu(callback: () => void): void {
    this.onShowStreamMenu = callback;
  }

  /**
   * 设置本地热键回调（由 StreamPage 注入）
   */
  setOnHotkeyAction(callback: (action: StreamHotkeyAction) => void): void {
    this.onHotkeyAction = callback;
  }

  /**
   * 设置用于打开串流菜单的按键（由设置页配置）
   * @param keyName 按键名称: 'ESC' | 'F1' | 'F12' | '~'
   */
  setMenuKey(keyName: string): void {
    switch (keyName) {
      case 'F1':
        this.menuKeyCode = 2090;
        break;
      case 'F12':
        this.menuKeyCode = 2101;
        break;
      case '~':
        this.menuKeyCode = 2056;
        break;
      default: // 'ESC'
        this.menuKeyCode = StreamInputHandler.KEYCODE_ESCAPE;
        break;
    }
  }

  /**
   * 设置 ESC 菜单功能是否启用
   */
  setEscMenuEnabled(enabled: boolean): void {
    this.escMenuEnabled = enabled;
  }

  /**
   * 重置所有输入状态（串流停止时调用）
   */
  resetState(): void {
    this.releaseAllKeys();
    this.stopModifierWatchdog();
    // 取消在途的热键认领静默复检（认领已随 releaseAllKeys 清理，复检空转无意义）
    if (this.hotkeyClaimRecheckTimer >= 0) {
      clearTimeout(this.hotkeyClaimRecheckTimer);
      this.hotkeyClaimRecheckTimer = -1;
    }
    // 拦截器是消费型的，串流结束后必须停止，否则应用界面收不到物理键盘
    this.stopKeyInterceptor();
    // 对账记录不跨串流残留：新串流主机端状态全新，旧记录无意义
    this.releasedVkKeys.clear();
    this.modifierFlags = 0;
    this.lastEscUpTime = 0;
    this.hasShownEscHint = false;
    this.knownGamepadDeviceIds.clear();
    this.stopMouseInterceptor();
  }

  // ── Windows 修饰键 VK 码（用于失焦时补发 KEY_UP，防止主机端修饰键卡住）──
  private static readonly MODIFIER_VK_CODES: number[] = [
    0xA0, 0xA1, // VK_LSHIFT, VK_RSHIFT
    0xA2, 0xA3, // VK_LCONTROL, VK_RCONTROL
    0xA4, 0xA5, // VK_LMENU, VK_RMENU (Alt)
    0x5B, 0x5C  // VK_LWIN, VK_RWIN
  ];

  // ── 焦点恢复对账：修饰键 HarmonyOS KeyCode ↔ Windows VK（下标一一对应）──
  // ALT_L/R, SHIFT_L/R, CTRL_L/R, META_L/R
  private static readonly RECONCILE_KEY_CODES: number[] = [
    2045, 2046, 2047, 2048, 2072, 2073, 2076, 2077
  ];
  private static readonly RECONCILE_VK_CODES: number[] = [
    0xA4, 0xA5, 0xA0, 0xA1, 0xA2, 0xA3, 0x5B, 0x5C
  ];

  // ── 失焦释放时被强制抬起的普通键，恢复焦点时需复核是否仍物理按下 ──
  private releasedVkKeys: Set<number> = new Set<number>();

  /**
   * 释放所有按下但未释放的键（含修饰键），并清空本地修饰键状态。
   *
   * 调用时机：
   * - onBackPress 弹出对话框（焦点丢失）
   * - 应用退后台 / 窗口失焦（Alt+Tab 切走）
   * - 双击菜单键打开串流菜单
   * - 串流停止 resetState
   *
   * 对齐 Android Game.onWindowFocusChanged → KeyboardInputHandler.clearModifierState()：
   * 切后台期间 KEY_UP 不会送达应用，若不清除，Windows 端 Alt/Ctrl 会永久按下，
   * 导致返回串流后无法打字、Blender 鼠标选择异常（Alt+左键=旋转视图）。
   *
   * @param preserveHotkeyClaims 热键动作自身触发的释放（帮助浮层）传 true：
   *        目标键可能仍被按住，保留认领以继续消费重复 KEY_DOWN 与 KEY_UP，
   *        弹窗关闭时经 reconcileHotkeyClaims 按物理状态对账清理
   */
  releaseAllKeys(preserveHotkeyClaims: boolean = false): void {
    const session = this.viewModel?.getSession();
    if (session) {
      // 1. 释放所有追踪到的按键，并补齐 8 个 Windows 修饰键，兜底处理
      //    修饰键状态与按键追踪状态不一致的边缘情况。
      //    对未按下的键补发 KEY_UP 在 Windows 端是安全的 no-op。
      const keysToRelease = new Set<number>(this.activeVkKeys);
      StreamInputHandler.MODIFIER_VK_CODES.forEach((vkCode: number) => {
        keysToRelease.add(vkCode);
      });
      keysToRelease.forEach((vkCode: number) => {
        session.sendKeyboardInput(vkCode, KEY_ACTION_UP, 0);
      });
    }
    // 累积记录被强制抬起的键（失焦与退后台可能连续触发，第二次
    // activeVkKeys 已为空，覆盖赋值会丢掉记录），由 reconcileKeyState 消费后清空
    this.activeVkKeys.forEach((vkCode: number) => {
      this.releasedVkKeys.add(vkCode);
    });
    this.activeVkKeys.clear();
    // 2. 清空本地修饰键位掩码，防止后续按键被错误拼上残留的 Alt/Ctrl 位
    this.modifierFlags = 0;
    // 失焦期间热键目标键的 KEY_UP 收不到，归属标记一并清掉，
    // 否则恢复焦点后的首次按键会被当作重复事件吞掉
    if (!preserveHotkeyClaims) {
      this.hotkeyClaimedKeys.clear();
      this.hotkeyClaimUnverified.clear();
      this.hotkeyClaimActivity.clear();
    }
  }

  /**
   * 焦点恢复时对账按键状态
   *
   * 失焦边界 releaseAllKeys() 把主机端按键全部抬起，但用户可能仍物理按着
   * 部分键（典型：Alt+Tab 的 Alt、游戏中按住的方向键）。事件通道在失焦期间
   * 收不到任何信息，无法凭事件推断，因此通过 OH_Input_GetKeyState 查询系统
   * 权威按键状态，与本地追踪做差量同步：
   *   - 物理按下但本地认为松开 → 补发 KEY_DOWN（用户还按着，主机端应恢复）
   *   - 物理松开但本地认为按下 → 补发 KEY_UP（兜底 UP 被系统吞掉的情况）
   *
   * 低版本设备无该 API 时静默跳过（保持 releaseAllKeys 后的干净状态）。
   */
  reconcileKeyState(): void {
    // 未连接（如后台断连等待重连）时不消费记录，
    // 留给重连完成后窗口焦点恢复时再对账
    if (!this.viewModel?.isConnected) return;
    const session = this.viewModel.getSession();
    if (!session) return;

    // 1. 组装待查询的 HarmonyOS 键码：8 个修饰键 + 失焦时被强制释放的普通键
    //    （修饰键已在 RECONCILE 列表中，跳过避免重复查询）
    const harmonyCodes: number[] = StreamInputHandler.RECONCILE_KEY_CODES.slice(0);
    const vkCodes: number[] = StreamInputHandler.RECONCILE_VK_CODES.slice(0);
    this.releasedVkKeys.forEach((vkCode: number) => {
      if (StreamInputHandler.RECONCILE_VK_CODES.indexOf(vkCode) >= 0) return;
      const harmony = KeyboardTranslator.reverseTranslate(vkCode);
      if (harmony > 0) {
        harmonyCodes.push(harmony);
        vkCodes.push(vkCode);
      }
    });

    // 2. 查询真实物理状态（null = API 不可用，维持现状）
    const states = InputInterceptorService.getInstance().queryKeyStates(harmonyCodes);
    if (states === null || states.length !== harmonyCodes.length) return;

    // 3. 差量同步：只对与本地状态不一致的键补发事件
    let resynced = 0;
    for (let i = 0; i < vkCodes.length; i++) {
      if (states[i] < 0) continue; // 单键查询失败，保守跳过
      const vkCode = vkCodes[i];
      const pressed = states[i] === 1;
      if (pressed === this.activeVkKeys.has(vkCode)) continue;
      this.updateModifierFlags(vkCode, pressed);
      session.sendKeyboardInput(vkCode, pressed ? KEY_ACTION_DOWN : KEY_ACTION_UP, this.modifierFlags);
      if (pressed) {
        this.activeVkKeys.add(vkCode);
      } else {
        this.activeVkKeys.delete(vkCode);
      }
      resynced++;
    }
    this.releasedVkKeys.clear();
    if (resynced > 0) {
      Logger.info('StreamInputHandler', `[INPUT] 焦点恢复对账: ${resynced} 个按键状态已重新同步`);
    }
  }

  // ── 修饰键卡死自愈（#153）──

  /**
   * 判断 HarmonyOS 键码是否为修饰键（Alt/Shift/Ctrl/Meta 左右）
   */
  private static isModifierKeyCode(keyCode: number): boolean {
    return StreamInputHandler.RECONCILE_KEY_CODES.indexOf(keyCode) >= 0;
  }

  /**
   * 修饰键 VK → HarmonyOS 键码
   * 复用焦点对账的映射表，避免同一份对应关系出现两份实现而走偏
   *
   * @returns HarmonyOS 键码；非修饰键返回 -1
   */
  private static harmonyCodeForModifierVk(vkCode: number): number {
    const index = StreamInputHandler.RECONCILE_VK_CODES.indexOf(vkCode);
    return index >= 0 ? StreamInputHandler.RECONCILE_KEY_CODES[index] : -1;
  }

  /**
   * 修饰键卡死自愈（#153）
   *
   * 背景：修饰键的 KEY_UP 可能被系统快捷键流程吞掉（典型 Alt+Tab 切换应用），
   * 事件通道收不到这个 UP，于是本地掩码与主机端都会永久保持「按下」，
   * 表现为主机把后续所有按键都当成 Alt+xxx，且只能靠反复按 Alt 恢复。
   *
   * 权威来源：OH_Input_GetKeyState（经 queryKeyStates 查询；低版本设备无该 API 时
   * 返回 null，静默跳过）。
   *
   * 只纠正「本地认为按下、物理已抬起」这一个方向：
   * - 这正是 #153 的失效形态，补发一条 KEY_UP 即可同时清掉本地掩码与主机端状态；
   * - 反方向（物理按下、本地松开）由焦点恢复时的 reconcileKeyState 负责，放在这里
   *   会在失焦期间误重按，也会和虚拟键盘的粘滞修饰键互相打架。
   *
   * 只查询本地认为仍按下的修饰键，没有修饰键时零开销（虚拟键盘直接调用
   * sendKeyboardInput，不进入 activeVkKeys，因此不受影响）。
   *
   * @returns 本次纠正的修饰键数量
   */
  verifyStuckModifiers(): number {
    if (!this.viewModel?.isConnected) return 0;

    // 1. 收集本地认为仍按下的修饰键（无则直接返回，正常输入路径无额外开销）
    const vkCodes: number[] = [];
    const harmonyCodes: number[] = [];
    this.activeVkKeys.forEach((vkCode: number) => {
      const harmony = StreamInputHandler.harmonyCodeForModifierVk(vkCode);
      if (harmony > 0) {
        vkCodes.push(vkCode);
        harmonyCodes.push(harmony);
      }
    });
    if (vkCodes.length === 0) return 0;

    const session = this.viewModel.getSession();
    if (!session) return 0;

    // 2. 查询真实物理状态（null = API 不可用，维持现状）
    const states = InputInterceptorService.getInstance().queryKeyStates(harmonyCodes);
    if (states === null || states.length !== harmonyCodes.length) return 0;

    // 3. 仅对「物理已抬起」的修饰键补发 KEY_UP
    let released = 0;
    for (let i = 0; i < vkCodes.length; i++) {
      if (states[i] !== 0) continue; // 0=已抬起；1=按下 / -1=查询失败，保守跳过
      const vkCode = vkCodes[i];
      // 先移除该键再按剩余按键重建掩码：左右变体共享一个修饰位，若一对中只有
      // 一侧被自愈（如 LAlt/RAlt 同按、仅一侧的 KEY_UP 被吞），增量清位会把
      // 仍被按住的另一侧的修饰状态一起丢掉
      this.activeVkKeys.delete(vkCode);
      this.rebuildModifierFlags();
      session.sendKeyboardInput(vkCode, KEY_ACTION_UP, this.modifierFlags);
      released++;
    }
    if (released > 0) {
      Logger.info('StreamInputHandler',
        `[INPUT] 修饰键卡死自愈: 补发 ${released} 个 KEY_UP (掩码=0x${this.modifierFlags.toString(16)})`);
    }
    return released;
  }

  /**
   * 按当前仍按下的键（activeVkKeys）全量重建修饰键掩码
   *
   * 左右变体（LAlt/RAlt 等）共用一个修饰位，updateModifierFlags 的增量清位
   * 无法表达「一对中只松开一侧」；自愈补发 KEY_UP 前用本方法重算，
   * 保证掩码与剩余仍按下的修饰键一致。非修饰键不贡献任何位。
   */
  private rebuildModifierFlags(): void {
    this.modifierFlags = 0;
    this.activeVkKeys.forEach((vkCode: number) => {
      this.updateModifierFlags(vkCode, true);
    });
  }

  /**
   * 启动修饰键卡死自愈看门狗
   *
   * 用户停止输入时（主机端 Alt 一直卡住、菜单栏被激活）也能在
   * MODIFIER_WATCHDOG_INTERVAL 内自愈，不必等下一次按键。
   */
  startModifierWatchdog(): void {
    if (this.modifierWatchdogTimer >= 0) return;
    this.modifierWatchdogTimer = setInterval(() => {
      this.verifyStuckModifiers();
    }, StreamInputHandler.MODIFIER_WATCHDOG_INTERVAL);
    Logger.info('StreamInputHandler', 'StreamInputHandler: 修饰键自愈看门狗已启动');
  }

  /**
   * 停止修饰键卡死自愈看门狗
   */
  stopModifierWatchdog(): void {
    if (this.modifierWatchdogTimer >= 0) {
      clearInterval(this.modifierWatchdogTimer);
      this.modifierWatchdogTimer = -1;
      Logger.info('StreamInputHandler', 'StreamInputHandler: 修饰键自愈看门狗已停止');
    }
  }

  // ==================== 鼠标高速轮询 ====================

  /**
   * 启动鼠标高速轮询
   *
   * 优先尝试 C++ 层 OH_Input_AddMouseEventMonitor（需要 INPUT_MONITORING 权限），
   * 以硬件轮询率直接调用 moonlight API。
   *
   * @param viewWidth 视图宽度 (vp)
   * @param viewHeight 视图高度 (vp)
   * @param windowId 主窗口 ID
   * @param isFullscreen 是否处于全屏模式
   * @returns true 表示 C++ Monitor 已启动（不需要 keepalive），
   *          false 表示应启用 keepalive，由 ArkUI 处理鼠标事件
   */
  startMouseInterceptor(viewWidth: number, viewHeight: number,
                        windowId: number, isFullscreen: boolean): boolean {
    this.rawMouseMotion.reset();
    const mouseInterceptor = MouseInterceptorService.getInstance();
    mouseInterceptor.stop();
    this.mouseInterceptorActive = false;

    // 保存 XComponent 实际尺寸，供 ArkUI 回退路径绝对模式使用
    this.viewWidthVp = viewWidth;
    this.viewHeightVp = viewHeight;

    // 获取屏幕物理尺寸
    let screenWidthPx = 1080;
    let screenHeightPx = 2400;
    try {
      const displayInfo = display.getDefaultDisplaySync();
      screenWidthPx = displayInfo.width;
      screenHeightPx = displayInfo.height;
    } catch (_) {}

    // 保存屏幕尺寸供后续 configure 调用使用
    this.screenWidthPx = screenWidthPx;
    this.screenHeightPx = screenHeightPx;

    // 读取游戏鼠标模式设置
    const relativeMode = this.viewModel?.inputSettings?.gameMouseMode ?? false;

    // API 22+ 全屏窗口使用系统光标锁定。相对模式锁定后坐标保持不变，
    // 必须由 ArkUI rawDelta 处理移动，不能再用 C++ Monitor 计算坐标差。
    let cursorLocked = false;
    if (isFullscreen && windowId >= 0 && mouseInterceptor.isCursorLockAvailable()) {
      const lockResult = mouseInterceptor.lockCursor(windowId, !relativeMode);
      cursorLocked = lockResult === 0;
      if (!cursorLocked) {
        Logger.info('StreamInputHandler', `StreamInputHandler: 光标锁定不可用 (${lockResult})，保留原有鼠标处理`);
      }
    }
    if (relativeMode && cursorLocked) {
      Logger.info('StreamInputHandler', 'StreamInputHandler: 游戏鼠标模式已锁定光标，使用 ArkUI rawDelta');
      return false;
    }

    // 初始使用屏幕尺寸（全屏时完全正确），窗口模式下异步获取实际窗口矩形更新
    mouseInterceptor.configure(0, 0, screenWidthPx, screenHeightPx,
                                screenWidthPx, screenHeightPx, relativeMode);

    const result = mouseInterceptor.start();
    if (result === 0) {
      this.mouseInterceptorActive = true;
      const modeLabel = relativeMode ? '相对/游戏' : '绝对/桌面';
      Logger.info('StreamInputHandler', `StreamInputHandler: C++ 鼠标 Monitor 已启动 (${screenWidthPx}x${screenHeightPx}px, ${modeLabel})`);

      // 异步获取实际窗口矩形（窗口模式下与屏幕尺寸不同）
      this.fetchAndUpdateWindowRect();
      return true;
    }

    this.mouseInterceptorActive = false;
    Logger.info('StreamInputHandler', `StreamInputHandler: C++ Monitor 不可用 (${result})，将使用 keepalive 动画保持 .onMouse 全速`);
    return false;
  }

  /**
   * 更新 XComponent 实际渲染尺寸（由 onAreaChange 回调触发）
   * 窗口模式下 XComponent 为 '100%'，实际 vp 尺寸需从 onAreaChange 获取
   */
  updateXComponentActualSize(widthVp: number, heightVp: number): void {
    this.viewWidthVp = widthVp;
    this.viewHeightVp = heightVp;
  }

  /**
   * 更新 XComponent 在屏幕上的精确位置（由 onAreaChange 回调触发）
   * C++ 鼠标 Monitor 使用窗口矩形映射，onAreaChange 时重新获取窗口矩形
   */
  updateXComponentScreenPosition(screenX: number, screenY: number): void {
    // 记录视频区域位置：画面之外的鼠标移动需要用它把容器坐标换算成画面坐标（#152）
    if (screenX >= 0 && screenY >= 0) {
      this.viewGlobalLeftVp = screenX;
      this.viewGlobalTopVp = screenY;
      this.refreshViewRectInContainer();
    }
    // 窗口大小或位置可能变化，重新获取窗口矩形
    if (this.mouseInterceptorActive) {
      this.fetchAndUpdateWindowRect();
    }
  }

  /**
   * 更新全屏容器自身的全局原点（由容器 onAreaChange 触发）
   * 容器不位于页面原点时（如窗口模式/带标题栏），换算需要减去它才不会偏移
   */
  updateContainerOrigin(screenX: number, screenY: number): void {
    this.containerOriginXvP = screenX;
    this.containerOriginYvP = screenY;
    this.refreshViewRectInContainer();
  }

  /**
   * 按当前容器原点换算视频区域在容器内的位置
   */
  private refreshViewRectInContainer(): void {
    this.viewLeftVp = this.viewGlobalLeftVp - this.containerOriginXvP;
    this.viewTopVp = this.viewGlobalTopVp - this.containerOriginYvP;
  }

  /**
   * 处理全屏容器上的鼠标事件（覆盖视频画面之外的部分）
   *
   * 背景（#152）：全屏下 XComponent 按视频宽高比缩放，画面之外会留出
   * letterbox / pillarbox 黑边（例如 2800x1840 屏串 1920x1080 时上下各 132px）。
   * 挂在 XComponent 上的 .onMouse 只在指针位于画面内时才触发，指针进入黑边后
   * 一条事件都收不到 —— 绝对模式于是停发坐标，主机光标冻在原地；等指针回到
   * 画面内，下一条是绝对坐标，于是直接跳到新位置（表现为「卡住后瞬移」）。
   *
   * 这里在容器层兜住画面之外的移动：换算成画面坐标后夹到画面边缘，让主机光标
   * 贴边跟随而不是冻结，回来时也不会跳。画面内仍由 XComponent 的处理器负责，
   * 此方法对画面内的事件直接返回。
   *
   * @returns true 表示已按画面边缘坐标转发
   */
  handleContainerMouseEvent(event: MouseEvent): boolean {
    if (!this.viewModel?.isConnected) return false;
    // C++ Monitor 在输入管线层监听，本来就覆盖全屏，无需容器层兜底
    if (this.mouseInterceptorActive) return false;
    if (event.action !== MouseAction.Move) return false;
    if (this.viewWidthVp <= 0 || this.viewHeightVp <= 0) return false;

    const relX = event.x - this.viewLeftVp;
    const relY = event.y - this.viewTopVp;
    // 画面内：交给 XComponent 的 .onMouse（它会 stopPropagation），此处不重复发送
    if (relX >= 0 && relX <= this.viewWidthVp && relY >= 0 && relY <= this.viewHeightVp) {
      return false;
    }

    // 相对模式没有绝对坐标可夹，黑边问题仅存在于绝对/桌面模式
    const relativeMode = this.viewModel?.inputSettings?.gameMouseMode ?? false;
    if (relativeMode) return false;

    const clampedX = Math.max(0, Math.min(this.viewWidthVp, relX));
    const clampedY = Math.max(0, Math.min(this.viewHeightVp, relY));
    MoonBridge.sendMousePosition(
      Math.round(clampedX), Math.round(clampedY),
      this.viewWidthVp, this.viewHeightVp
    );
    return true;
  }

  /**
   * 异步获取窗口矩形并更新到 C++ 层
   * 全屏模式下窗口矩形=屏幕尺寸（已在初始化时设置），
   * 窗口模式下获取实际窗口位置和尺寸
   */
  private fetchAndUpdateWindowRect(): void {
    try {
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(context).then((win: window.Window) => {
        const rect = win.getWindowProperties().windowRect;
        if (rect && this.mouseInterceptorActive) {
          const relativeMode = this.viewModel?.inputSettings?.gameMouseMode ?? false;
          MouseInterceptorService.getInstance().configure(
            rect.left, rect.top, rect.width, rect.height,
            this.screenWidthPx, this.screenHeightPx, relativeMode
          );
          Logger.info('StreamInputHandler', `StreamInputHandler: 窗口矩形已更新 (${rect.left},${rect.top},${rect.width}x${rect.height})`);
        }
      }).catch((err: Error) => {
        Logger.warn('StreamInputHandler', `StreamInputHandler: 获取窗口矩形失败: ${err?.message}`);
      });
    } catch (_) {}
  }

  /**
   * 停止鼠标高速轮询
   */
  stopMouseInterceptor(): void {
    this.rawMouseMotion.reset();
    MouseInterceptorService.getInstance().stop();
    this.mouseInterceptorActive = false;
  }

  /**
   * 查询 C++ Monitor 是否激活
   */
  isMouseInterceptorActive(): boolean {
    return this.mouseInterceptorActive;
  }

  // ==================== 鼠标输入 ====================

  /**
   * 处理物理鼠标事件（挂载在 XComponent 上以获取原生 Surface 级事件频率）
   * 当鼠标拦截器启用时，鼠标事件由 C++ 层直接处理，此方法不再执行。
   */
  @SuppressWarnings({ rules: [SuppressWarningsType.COMPATIBILITY] })
  handleMouseEvent(event: MouseEvent, pixelsPerVp: number, surfaceX?: number, surfaceY?: number): void {
    if (!this.viewModel?.isConnected) return;

    // 阻止事件继续传递，避免触发系统默认行为（无论 Monitor 是否启用都要调用）
    event.stopPropagation();

    // Monitor 启用时鼠标事件已由 C++ 层直接处理，跳过 ArkTS 处理避免重复
    if (this.mouseInterceptorActive) return;

    if (event.action === MouseAction.Move) {
      const relativeMode = this.viewModel?.inputSettings?.gameMouseMode ?? false;
      if (relativeMode) {
        const motion = this.rawMouseMotion.consume(event.rawDeltaX ?? 0, event.rawDeltaY ?? 0,
          deviceInfo.sdkApiVersion, pixelsPerVp);
        if (motion.x !== 0 || motion.y !== 0) {
          MoonBridge.sendMouseMove(motion.x, motion.y);
        }
      } else {
        this.rawMouseMotion.reset();
        // 绝对模式：发送坐标位置
        // event.x/y 为相对于 XComponent 的 vp 坐标，用 XComponent 尺寸作为参考域
        MoonBridge.sendMousePosition(
          Math.round(surfaceX ?? event.x), Math.round(surfaceY ?? event.y),
          this.viewWidthVp, this.viewHeightVp
        );
      }
    } else if (event.action === MouseAction.Press || event.action === MouseAction.Release) {
      const button = this.mapMouseButton(event.button);
      if (button > 0) {
        const action = event.action === MouseAction.Press
          ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE;
        MoonBridge.sendMouseButton(action, button);
      }
    }
  }

  // ==================== 滚轮输入 ====================

  /**
   * 处理鼠标滚轮事件（挂载在 XComponent 上以确保 native surface 能接收轴事件）
   */
  @SuppressWarnings({ rules: [SuppressWarningsType.COMPATIBILITY] })
  handleAxisEvent(event: AxisEvent): void {
    if (!this.viewModel?.isConnected) return;

    const vertical = event.getVerticalAxisValue();
    const horizontal = event.getHorizontalAxisValue();

    // scrollStep: 系统「鼠标滚轮速度」设置的放大倍数（文档：上报数值受系统放大倍数影响）
    // 对于串流，我们模拟物理鼠标→应发送原始每格数据，让远端 PC 应用自己的滚轮速度
    // 因此需要除以 scrollStep 归一化掉本地放大倍数
    const scrollStep = (event.scrollStep && event.scrollStep > 0) ? event.scrollStep : 1;

    // HarmonyOS 滚轮：向前滚动（远离用户）= 负值，向后滚动（靠近用户）= 正值
    // Moonlight sendMouseHighResScroll：正值 = 向上滚动（远离用户）
    // 因此需要取反
    // 归一化后的值 / scrollStep 为每格原始值，× 8 = 120 units（Windows WHEEL_DELTA）
    if (vertical !== 0) {
      const scrollAmount = Math.round(-vertical / scrollStep * 8);
      MoonBridge.sendMouseHighResScroll(scrollAmount);
    }

    // 水平滚动（同样取反、归一化）
    if (horizontal !== 0) {
      MoonBridge.sendMouseHighResHScroll(Math.round(-horizontal / scrollStep * 8));
    }
  }

  // ==================== 键盘输入 ====================

  /**
   * 处理键盘/手柄按键事件
   *
   * 区分手柄按键与键盘按键：
   * - 手柄按键（传统 InputKit 19-22/96-110，GCK 2300-2320）→ GamepadManager
   * - 键盘按键（2000-2120）→ 翻译为 Windows VK 码后通过 sendKeyboardInput 发送
   *
   * @param event 按键事件
   * @returns 是否已处理该事件
   */
  handleKeyEvent(event: KeyEvent): boolean {
    const keyCode = event.keyCode;
    const isGamepadKey = KeyboardTranslator.isGamepadKey(keyCode);

    // 修饰键卡死自愈（#153）：非修饰键事件到达时先纠正残留的修饰键状态，
    // 避免本次按键被主机当成 Alt+xxx。修饰键自身的事件交给正常路径处理，
    // 否则每次松开修饰键都会重复补发一条 KEY_UP。
    if (!StreamInputHandler.isModifierKeyCode(keyCode)) {
      this.verifyStuckModifiers();
    }

    if (!this.viewModel?.isConnected) {
      // 即使未连接，也要拦截手柄按键，防止触发系统导航
      return isGamepadKey;
    }

    if (isGamepadKey) {
      // 手柄按键 → 转发给 GamepadManager
      const deviceId = event.deviceId ?? -1;
      // 学习该 deviceId 为手柄设备（用于后续 DPad 方向键过滤）
      if (deviceId > 0) {
        this.knownGamepadDeviceIds.add(deviceId);
      }
      this.gamepadManager?.handleKeyEvent(
        deviceId,
        keyCode,
        event.type === KeyType.Down
      );
      return true;
    }

    // D-pad 方向键 (2012-2015) - 通过 deviceId 区分键盘方向键和手柄 DPad
    // GCK 手柄活跃时：手柄 DPad 已由 GCK Axis 处理，此处 KeyEvent 需丢弃避免双发
    // 键盘方向键正常透传
    if (keyCode >= 2012 && keyCode <= 2015 && this.gamepadManager?.hasActiveGcGamepad()) {
      const deviceId = event.deviceId ?? 0;
      if (this.knownGamepadDeviceIds.has(deviceId)) {
        return true; // 已知手柄设备，丢弃
      }
    }

    // 菜单键双击检测（可配置按键，默认 ESC，2in1 物理键盘用于打开串流菜单）
    if (this.escMenuEnabled && keyCode === this.menuKeyCode) {
      if (this.checkEscDoubleTap(event.type === KeyType.Down)) {
        return true; // 事件被消费（第二次按键）
      }
      // 第一次或超时 → fall through 正常透传给主机
    }

    // 键盘按键 → 翻译为 Windows VK 码并发送
    if (KeyboardTranslator.isKeyboardKey(keyCode)) {
      const vkCode = KeyboardTranslator.translate(keyCode);
      if (vkCode > 0) {
        // 三修饰键本地热键：命中即消费，不转发主机（对齐 Android Game.java）
        if (this.tryHandleLocalHotkey(vkCode, event.type === KeyType.Down)) {
          return true;
        }
        this.updateModifierFlags(vkCode, event.type === KeyType.Down);
        const session = this.viewModel?.getSession();
        if (session) {
          const keyAction = event.type === KeyType.Down ? KEY_ACTION_DOWN : KEY_ACTION_UP;
          session.sendKeyboardInput(vkCode, keyAction, this.modifierFlags);
          // 跟踪按下的键，便于焦点丢失时释放
          if (event.type === KeyType.Down) {
            this.activeVkKeys.add(vkCode);
          } else {
            this.activeVkKeys.delete(vkCode);
          }
        }
      }
      return true;
    }

    // 未识别的按键，不拦截
    return false;
  }

  // ==================== 本地热键 ====================

  // 三修饰键位掩码（Shift+Ctrl+Alt 全按住才触发；Meta 不参与判定，与 Android 一致）
  private static readonly HOTKEY_MODIFIER_MASK: number = MODIFIER_SHIFT | MODIFIER_CTRL | MODIFIER_ALT;

  /**
   * 热键目标键 VK → 本地动作
   * Android 原版的 Z（切换鼠标捕获）在本项目无对应功能，暂缺
   */
  private static hotkeyActionForVk(vkCode: number): StreamHotkeyAction | null {
    switch (vkCode) {
      case 0x51: return StreamHotkeyAction.QUIT;           // VK_Q
      case 0x53: return StreamHotkeyAction.TOGGLE_OVERLAY; // VK_S
      case 0x58: return StreamHotkeyAction.HELP;           // VK_X
      default: return null;
    }
  }

  /**
   * 三修饰键本地热键（对齐 Android Game.java handleSpecialKeys）
   *
   * Ctrl+Alt+Shift 全按住时 Q/S/X 的 KEY_DOWN 触发本地动作并被消费，不转发主机。
   * 与 Android 一致：只吞目标键，修饰键自身的 DOWN/UP 照常转发，
   * Windows 端看到的是三修饰键短暂按下后松开，无副作用。
   *
   * 目标键的归属在首次 KEY_DOWN 时固定，后续重复 DOWN 与 UP 一律沿用：
   * - 首次按下时组合齐全 → 本地认领（claimedKeys）：重复 DOWN 与 UP 均消费，
   *   UP 时清理认领，无论修饰键当前是否仍按住；
   * - 首次按下时组合未齐 → 已转发主机（activeVkKeys 跟踪）：重复 DOWN 与 UP
   *   均继续转发完成释放，不因修饰键中途补齐而改为本地归属。
   * 归属不固定会造成 DOWN/UP 各进一条通道，主机端卡键或热键失效。
   *
   * claimedKeys 同时过滤按键重复：按住目标键不放只触发一次。
   *
   * @returns true 表示事件已消费，调用方不应再转发主机
   */
  private tryHandleLocalHotkey(vkCode: number, isDown: boolean): boolean {
    const action = StreamInputHandler.hotkeyActionForVk(vkCode);
    if (action === null) {
      return false;
    }
    if (isDown) {
      // 归属已固定的键沿用首次按下的分类，重复 KEY_DOWN 不改变归属
      if (this.hotkeyClaimedKeys.has(vkCode)) {
        if (this.hotkeyClaimUnverified.has(vkCode)) {
          // 未核实的认领（此前查询失败遗留）可能已随弹窗期间松开失效：
          // 借这次按下核实物理状态，避免复检窗口内的重按被误吞
          const released = this.isHotkeyKeyPhysicallyReleased(vkCode);
          if (released === true) {
            // 已松开：本次 DOWN 是全新按下，清除归属后走正常判定
            this.hotkeyClaimedKeys.delete(vkCode);
            this.hotkeyClaimUnverified.delete(vkCode);
            this.hotkeyClaimActivity.delete(vkCode);
          } else {
            if (released === false) {
              this.hotkeyClaimUnverified.delete(vkCode); // 确认仍按住，转正
            }
            this.hotkeyClaimActivity.set(vkCode, Date.now());
            return true;
          }
        } else {
          this.hotkeyClaimActivity.set(vkCode, Date.now());
          return true;
        }
      }
      if (this.activeVkKeys.has(vkCode)) {
        return false;
      }
      if ((this.modifierFlags & StreamInputHandler.HOTKEY_MODIFIER_MASK)
        !== StreamInputHandler.HOTKEY_MODIFIER_MASK) {
        return false;
      }
      this.hotkeyClaimedKeys.add(vkCode);
      this.hotkeyClaimActivity.set(vkCode, Date.now());
      Logger.info('StreamInputHandler', `[INPUT] 本地热键触发: ${action}`);
      this.onHotkeyAction?.(action);
      return true;
    }
    // KEY_UP：只对按下时被本地消费的键消费并清理，已转发主机的键继续转发
    const claimed = this.hotkeyClaimedKeys.delete(vkCode);
    if (claimed) {
      this.hotkeyClaimUnverified.delete(vkCode);
      this.hotkeyClaimActivity.delete(vkCode);
    }
    return claimed;
  }

  /**
   * 对账本地热键认领（帮助浮层关闭时调用）
   *
   * 浮层显示期间页面收不到按键事件，目标键可能在弹窗期间已松开。
   * 通过 OH_Input_GetKeyState 查询物理状态：已松开的清除认领（避免残留认领
   * 把下一次组合当作重复事件吞掉），仍按住的保留（重复 KEY_DOWN 继续被消费，
   * KEY_UP 到达时自然清理）。
   * 查询不可用（API 缺失返回 null / 单键 -1）的认领标记为未核实并启动静默
   * 复检兜底：复检时仍无任何按键活动的视为已松开清除；此后目标键再次按下
   * 时也会先按需核实（tryHandleLocalHotkey），避免残留认领吞掉下一次组合。
   * 已确认仍按住的认领不参与复检，防止无自动重复事件的设备误清认领。
   */
  reconcileHotkeyClaims(): void {
    if (this.hotkeyClaimedKeys.size === 0) return;
    const vkCodes: number[] = [];
    const harmonyCodes: number[] = [];
    this.hotkeyClaimedKeys.forEach((vkCode: number) => {
      const harmony = KeyboardTranslator.reverseTranslate(vkCode);
      if (harmony > 0) {
        vkCodes.push(vkCode);
        harmonyCodes.push(harmony);
      }
    });
    if (vkCodes.length === 0) {
      this.hotkeyClaimedKeys.clear();
      this.hotkeyClaimUnverified.clear();
      this.hotkeyClaimActivity.clear();
      return;
    }
    const states = InputInterceptorService.getInstance().queryKeyStates(harmonyCodes);
    if (states === null || states.length !== vkCodes.length) {
      // 查询整体不可用：全部转未核实，静默复检兜底
      this.hotkeyClaimedKeys.forEach((vkCode: number) => {
        this.hotkeyClaimUnverified.add(vkCode);
      });
      this.scheduleHotkeyClaimRecheck();
      return;
    }
    let hasUnverified = false;
    for (let i = 0; i < vkCodes.length; i++) {
      if (states[i] === 0) {
        // 弹窗期间已松开：清除归属
        this.hotkeyClaimedKeys.delete(vkCodes[i]);
        this.hotkeyClaimUnverified.delete(vkCodes[i]);
        this.hotkeyClaimActivity.delete(vkCodes[i]);
      } else if (states[i] === 1) {
        this.hotkeyClaimUnverified.delete(vkCodes[i]); // 确认仍按住，无需复检
      } else {
        this.hotkeyClaimUnverified.add(vkCodes[i]); // 单键查询失败：未核实
        hasUnverified = true;
      }
    }
    if (hasUnverified) {
      this.scheduleHotkeyClaimRecheck();
    }
  }

  /**
   * 查询热键目标键的物理状态（单键）
   *
   * @returns true=已松开, false=仍按住, null=查询不可用
   */
  private isHotkeyKeyPhysicallyReleased(vkCode: number): boolean | null {
    const harmony = KeyboardTranslator.reverseTranslate(vkCode);
    if (harmony <= 0) return null;
    const states = InputInterceptorService.getInstance().queryKeyStates([harmony]);
    if (states === null || states.length !== 1 || states[0] < 0) return null;
    return states[0] === 0;
  }

  /**
   * 认领静默复检（物理状态查询失败时的兜底）
   *
   * 一次性定时器：启动后仍无任何按键活动的未核实认领视为已在弹窗期间
   * 松开并清除（持续按住的键会持续产生重复 KEY_DOWN，活动时间戳保持
   * 新鲜，不受影响）。已确认按住的认领不参与复检；若期间认领因 KEY_UP /
   * releaseAllKeys 正常清理则自动空转，无副作用。
   */
  private scheduleHotkeyClaimRecheck(): void {
    if (this.hotkeyClaimRecheckTimer >= 0) return;
    const armedAt = Date.now();
    this.hotkeyClaimRecheckTimer = setTimeout(() => {
      this.hotkeyClaimRecheckTimer = -1;
      if (this.hotkeyClaimedKeys.size === 0) return;
      // 只复检未核实的认领：已确认按住的认领不参与（防止无自动重复
      // 事件的设备误清认领），其 KEY_UP 到达时自然清理
      const stale: number[] = [];
      this.hotkeyClaimUnverified.forEach((vkCode: number) => {
        const last = this.hotkeyClaimActivity.get(vkCode);
        if (last === undefined || last <= armedAt) {
          stale.push(vkCode);
        }
      });
      if (stale.length === 0) return;
      stale.forEach((vkCode: number) => {
        this.hotkeyClaimedKeys.delete(vkCode);
        this.hotkeyClaimUnverified.delete(vkCode);
        this.hotkeyClaimActivity.delete(vkCode);
      });
      Logger.info('StreamInputHandler',
        `[INPUT] 热键认领静默复检: 清除 ${stale.length} 个无活动认领`);
    }, StreamInputHandler.HOTKEY_CLAIM_RECHECK_DELAY);
  }

  // ==================== 按键拦截器 ====================

  /**
   * 启动按键事件拦截器
   * 拦截被系统劫持的手柄按键和特殊键盘按键，转发给 GamepadManager / StreamingSession 处理
   *
   * 启动条件在内部判断（而非调用方判断），保证所有启动路径口径一致：
   * - 设置开关 enableKeyInterceptor 关闭时不启动（force=true 可跳过该检查，
   *   供串流菜单按键直通卡片使用——用户显式意图优先于持久化设置）；
   * - 无按键注入 API（API 13 以下老设备）时强制跳过——拦截器是消费型的，
   *   音量键被吃掉后无法回注。与设置页的 keyInterceptorAvailable 检查一致，
   *   这里兜底覆盖从未打开过设置页的场景。
   *
   * @returns 是否启动成功（force=false 且设置关闭时返回 false 但不算失败；
   *          真正启动失败时内部已弹 Toast）
   */
  startKeyInterceptor(force: boolean = false): boolean {
    if (!force && this.viewModel?.inputSettings?.enableKeyInterceptor !== true) {
      return false;
    }
    if (!InputInterceptorService.getInstance().isInjectApiAvailable()) {
      Logger.warn('StreamInputHandler', 'StreamInputHandler: 无按键注入 API（API 13+），跳过按键拦截器');
      return false;
    }
    const result = InputInterceptorService.getInstance().start((event) => {
      if (!this.viewModel?.isConnected) {
        return;
      }
      const keyCode = event.keyCode;
      // action: 1=KEY_DOWN, 2=KEY_UP
      const isPressed = event.action === 1;

      // 修饰键卡死自愈（#153）：与 ArkUI 路径同源处理，非修饰键事件先纠正残留修饰键
      if (!StreamInputHandler.isModifierKeyCode(keyCode)) {
        this.verifyStuckModifiers();
      }

      // 1. 手柄按键范围 (2300-2320 GC Kit / 110 标准 Mode) - 转发给 GamepadManager
      if ((keyCode >= 2300 && keyCode <= 2320) || keyCode === 110) {
        // 学习该 deviceId 为手柄设备（用于后续 DPad 方向键过滤）
        const deviceId = event.deviceId ?? -1;
        if (deviceId > 0) {
          this.knownGamepadDeviceIds.add(deviceId);
        }
        this.gamepadManager?.handleKeyEvent(deviceId, keyCode, isPressed);
        return;
      }

      // 2. D-pad 方向键 (2012-2015) - 通过 deviceId 区分键盘方向键和手柄 DPad
      //    GCK 手柄活跃时：已知手柄 deviceId 的事件丢弃（GCK Axis 已处理），
      //    键盘方向键（deviceId 不在已知手柄集合中）正常透传
      if (keyCode >= 2012 && keyCode <= 2015 && this.gamepadManager?.hasActiveGcGamepad()) {
        const deviceId = event.deviceId ?? -1;
        if (deviceId >= 0 && this.knownGamepadDeviceIds.has(deviceId)) {
          return; // 已知手柄设备，丢弃
        }
        // deviceId 未知或不属于手柄 → fall through 当键盘方向键处理
      }

      // 3. 音量键 (16=VOLUME_UP, 17=VOLUME_DOWN, 22=VOLUME_MUTE)
      //    C++ 层已优先尝试回注到系统；到达这里说明回注失败，用应用级音量补偿
      if (keyCode === 16 || keyCode === 17 || keyCode === 22) {
        if (isPressed) {
          this.handleVolumeKey(keyCode);
        }
        return;
      }

      // 3.5 菜单键双击检测（同 handleKeyEvent 中的逻辑，拦截器路径也需要处理）
      if (this.escMenuEnabled && keyCode === this.menuKeyCode) {
        if (this.checkEscDoubleTap(isPressed)) {
          return; // 事件被消费（第二次按键）
        }
        // 第一次或超时 → fall through 正常透传给主机
      }

      // 4. 键盘按键（2000-2120）— 翻译为 Windows VK 码后发送
      if (KeyboardTranslator.isKeyboardKey(keyCode)) {
        const vkCode = KeyboardTranslator.translate(keyCode);
        if (vkCode > 0) {
          // 三修饰键本地热键：命中即消费，不转发主机（与 ArkUI 路径一致）
          if (this.tryHandleLocalHotkey(vkCode, isPressed)) {
            return;
          }
          this.updateModifierFlags(vkCode, isPressed);
          const session = this.viewModel?.getSession();
          if (session) {
            const keyAction = isPressed ? KEY_ACTION_DOWN : KEY_ACTION_UP;
            session.sendKeyboardInput(vkCode, keyAction, this.modifierFlags);
            // 拦截器路径同样需要跟踪按键，否则失焦时无法补发普通键 KEY_UP
            if (isPressed) {
              this.activeVkKeys.add(vkCode);
            } else {
              this.activeVkKeys.delete(vkCode);
            }
          }
        }
        return;
      }

      // 5. 容易被系统劫持的特殊键盘按键 - 转发到主机
      //    Home(1), Back(2), 多任务(3),
      //    媒体键: Play/Pause(10), Stop(11), Next(12), Previous(13)
      const SYSTEM_HIJACKED_KEYS: Set<number> = new Set([
        1, 2, 3,                   // Home, Back, Recent
        10, 11, 12, 13             // Media keys
      ]);

      if (SYSTEM_HIJACKED_KEYS.has(keyCode)) {
        const session = this.viewModel?.getSession();
        if (session) {
          // HarmonyOS keyCode -> Windows VK 映射
          const vkCode = this.mapSystemKeyToVK(keyCode);
          if (vkCode > 0) {
            const keyAction = isPressed ? 0x03 : 0x04; // KEY_DOWN : KEY_UP
            session.sendKeyboardInput(vkCode, keyAction, this.modifierFlags);
            if (isPressed) {
              this.activeVkKeys.add(vkCode);
            } else {
              this.activeVkKeys.delete(vkCode);
            }
          }
        }
      }
    });
    if (result !== 0) {
      Logger.warn('StreamInputHandler', `StreamPage: 按键拦截器启动失败 (${result})，手柄 Home 键可能被系统劫持`);
      ToastQueue.show({
        message: Str.get($r('app.string.stream_key_capture_failed')),
        duration: 3500
      });
      return false;
    }
    return true;
  }

  /**
   * 停止按键事件拦截器
   *
   * 拦截器是消费型的：被它接管的按键不会再传给应用自身。因此串流结束后必须
   * 停止，否则停留在应用界面时物理键盘会全部失效（事件被吞掉且无处转发）。
   *
   * @returns true 表示已停止（或本就未运行）；false 表示原生移除失败、
   *          拦截器仍在消费按键，调用方不应假定键盘输入已恢复应用侧
   */
  stopKeyInterceptor(): boolean {
    return InputInterceptorService.getInstance().stop() === 0;
  }

  // ==================== 映射工具 ====================

  /**
   * 将 HarmonyOS 系统按键码映射到 Windows 虚拟键码
   */
  private mapSystemKeyToVK(keyCode: number): number {
    switch (keyCode) {
      case 1: return 0; // Home - 不转发（避免触发 Windows 开始菜单）
      case 2: return 0x1B; // Back → VK_ESCAPE
      case 3: return 0; // Recent/多任务 - 不转发
      case 10: return 0xB3; // Media Play/Pause → VK_MEDIA_PLAY_PAUSE
      case 11: return 0xB2; // Media Stop → VK_MEDIA_STOP
      case 12: return 0xB0; // Media Next → VK_MEDIA_NEXT_TRACK
      case 13: return 0xB1; // Media Previous → VK_MEDIA_PREV_TRACK
      default: return 0;
    }
  }

  /**
   * 将 HarmonyOS MouseButton 映射到 MoonBridge 鼠标按钮常量
   */
  private mapMouseButton(button: MouseButton): number {
    switch (button) {
      case MouseButton.Left: return BUTTON_LEFT;       // 0x01
      case MouseButton.Middle: return BUTTON_MIDDLE;   // 0x02
      case MouseButton.Right: return BUTTON_RIGHT;     // 0x03
      case MouseButton.Back:
        return this.viewModel?.inputSettings?.mouseNavButtons ? BUTTON_X1 : 0;
      case MouseButton.Forward:
        return this.viewModel?.inputSettings?.mouseNavButtons ? BUTTON_X2 : 0;
      default: return 0;
    }
  }

  /**
   * 根据 Windows VK 码更新修饰键状态位掩码
   * 参照 Android 版 Game.java handleSpecialKeys() 的实现
   *
   * @param vkCode Windows 虚拟键码
   * @param isDown 是否按下
   */
  private updateModifierFlags(vkCode: number, isDown: boolean): void {
    let mask = 0;
    switch (vkCode) {
      case 0xA0: // VK_LSHIFT
      case 0xA1: // VK_RSHIFT
        mask = MODIFIER_SHIFT;
        break;
      case 0xA2: // VK_LCONTROL
      case 0xA3: // VK_RCONTROL
        mask = MODIFIER_CTRL;
        break;
      case 0xA4: // VK_LMENU (Alt Left)
      case 0xA5: // VK_RMENU (Alt Right)
        mask = MODIFIER_ALT;
        break;
      case 0x5B: // VK_LWIN
      case 0x5C: // VK_RWIN
        mask = MODIFIER_META;
        break;
    }
    if (mask !== 0) {
      if (isDown) {
        this.modifierFlags |= mask;
      } else {
        this.modifierFlags &= ~mask;
      }
    }
  }

  // ==================== 菜单键双击检测 ====================

  /**
   * 菜单键双击检测（2in1 设备通过物理键盘可配置按键打开串流菜单）
   *
   * 参照 Android 版 Game.java 的 ESC 双击菜单逻辑：
   * - 第一次按键：正常透传给主机 + 显示 Toast 提示
   * - 第二次按键（500ms 内）：消费事件，释放所有键，打开串流菜单
   *
   * @param isDown true=按下, false=抬起
   * @returns true 表示事件应被消费（不发送给主机），false 表示正常透传
   */
  private checkEscDoubleTap(isDown: boolean): boolean {
    if (isDown) {
      if (this.hasShownEscHint && Date.now() - this.lastEscUpTime <= StreamInputHandler.ESC_DOUBLE_TAP_INTERVAL) {
        return true;
      }
      return false;
    }

    const now = Date.now();
    if (this.hasShownEscHint && now - this.lastEscUpTime <= StreamInputHandler.ESC_DOUBLE_TAP_INTERVAL) {
      this.lastEscUpTime = 0;
      this.hasShownEscHint = false;
      this.releaseAllKeys();
      this.onShowStreamMenu?.();
      return true;
    }

    this.lastEscUpTime = now;
    this.hasShownEscHint = true;
    const keyLabel = this.getMenuKeyLabel();
    ToastQueue.show({ message: Str.get($r('app.string.stream_press_again'), keyLabel), duration: 1500 });
    return false;
  }

  /** 获取当前菜单键的显示名称 */
  private getMenuKeyLabel(): string {
    switch (this.menuKeyCode) {
      case 2090: return 'F1';
      case 2101: return 'F12';
      case 2056: return '~';
      default: return 'ESC';
    }
  }

  // ==================== 音量键 ====================

  /**
   * 处理音量键事件（回退路径）
   * C++ 层优先尝试 OH_Input_InjectKeyEvent 回注到系统；
   * 如果回注失败（无权限/API 不可用），音量键事件到达这里，
   * 用 OH_AudioRenderer 的应用级音量补偿。
   */
  private handleVolumeKey(keyCode: number): void {
    const session = this.viewModel?.getSession();
    if (!session) {
      return;
    }

    if (keyCode === 16) {
      this.appVolume = Math.min(1.0, this.appVolume + StreamInputHandler.VOLUME_STEP);
    } else if (keyCode === 17) {
      this.appVolume = Math.max(0.0, this.appVolume - StreamInputHandler.VOLUME_STEP);
    } else if (keyCode === 22) {
      if (this.appVolume > 0) {
        this.preMuteVolume = this.appVolume;
        this.appVolume = 0.0;
      } else {
        this.appVolume = this.preMuteVolume > 0 ? this.preMuteVolume : 1.0;
      }
    }

    this.appVolume = Math.round(this.appVolume * 10) / 10;
    session.setAudioVolume(this.appVolume);

    const percent = Math.round(this.appVolume * 100);
    ToastQueue.show({
      message: Str.get($r('app.string.stream_volume'), percent),
      duration: 1000
    });
  }
}
