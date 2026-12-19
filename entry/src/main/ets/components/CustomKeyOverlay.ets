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
 * 自定义按键覆盖层
 *
 * 参照 VirtualController 的经验重构（ARKUI_TOUCH_HANDLING_LESSONS.md）：
 *   - 每个按键是独立 @Component（如 AnalogStick），有自己的 @State 和触摸处理器
 *   - 每个按钮使用 HitTestMode.Block + event.stopPropagation()
 *   - 编辑模式拖拽通过按钮内部 @State 实现，不触发父级重渲染
 *   - 父层使用 hitTestReady 延迟刷新命中测试区域
 */

import { APP_NAME } from '../common/AppBrand';
import { display, LengthMetrics, window } from '@kit.ArkUI';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';
import { ToastQueue } from '../utils/ToastQueue';
import {
  CustomKeyDef,
  KeyAction,
  KeyBehavior,
  KeyShape,
  AnalogStickAction,
  MouseLookAction,
  DPadAction,
  WheelPadAction,
  KeyActionItem,
  KeyMenuAction,
  ShortcutAction,
  DigitalStickAction,
  KeyboardAction,
  createDefaultKeyDef,
  cloneKeyDef,
  cloneKeyAction,
  resolveMouseLookLayout,
  generateKeyId,
  getActionDisplayName,
  getKeyPresetCategories,
  KeyPreset,
  KeyPresetCategory,
  KeyPresetCategoryIds,
  findKeyPresetCategory,
} from '../service/customkey/CustomKeyTypes';
import { CustomKeyStore } from '../service/customkey/CustomKeyStore';
import { QrShareService } from '../service/network/QrShareService';
import { VirtualJoystick } from './virtual/VirtualJoystick';
import { MouseLookRegion } from './virtual/MouseLookRegion';
import { VirtualDPad } from './virtual/VirtualDPad';
import { VirtualWheelPad } from './virtual/VirtualWheelPad';
import { image } from '@kit.ImageKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { systemShare } from '@kit.ShareKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { common, abilityAccessCtrl, bundleManager, Permissions } from '@kit.AbilityKit';
import {
  OV_ACCENT_BLUE, OV_TEXT_BRIGHT, OV_TEXT_MEDIUM, OV_TEXT_DIM,
  OV_TEXT_WHITE, OV_TEXT_SUBTLE, OV_BG_TRACK, OV_BG_CARD_LIGHTER,
  OV_BG_CARD_DARK, OV_BLUE_40, OV_BLUE_50,
  OV_FONT_SM, OV_FONT_MD, OV_FONT_LG,
} from '../common/OverlayConstants';
import {
  DigitalDirState, SnapResult,
  EDIT_BORDER_COLOR, SELECT_BORDER_COLOR, EDIT_TOOLBAR_HEIGHT, DRAG_THRESHOLD,
  KEY_LABEL_MAX_LENGTH, WHEEL_LABEL_MAX_LENGTH,
  BG_COLOR_PRESETS, TEXT_COLOR_PRESETS, PRESSED_COLOR_PRESETS, HAPTIC_OPTIONS,
  doKeyHaptic,
  BUTTON_ICON_PRESETS, ButtonIconPreset, getButtonIconResource,
} from './CustomKeyConstants';
import {
  ColorTheme, COLOR_THEMES, RGBPixel,
  parseHexRGB, toHexARGB, generateThemeFromAccent,
  kMeansPlusPlus, pickAccentFromClusters,
} from '../service/customkey/CustomKeyTheme';
import { CustomKeyBtn } from './CustomKeyBtn';
import { CustomKeyMenuPanel } from './CustomKeyMenuPanel';
import { KeyMenuController, isKeyMenuItemAction } from '../service/customkey/KeyMenuController';
import { ShortcutEditorDialog, ShortcutEditData } from './dialogs/ShortcutEditorDialog';
import { Shortcut } from './ShortcutManager';
import { AiKeyRecommendation } from '../service/AiKeyService';
import { Logger } from '../common/Logger';
import { UI } from '../common/UI';
import { Str } from '../common/Str';

// =============================================================================
// 主覆盖层组件
// =============================================================================

@Component
export struct CustomKeyOverlay {
  @Prop @Watch('onMenuInputChanged') inputEnabled: boolean = true;
  onMouseLookMovement: (deltaX: number, deltaY: number) => void = () => {};
  /** 按键事件回调（统一入口，包含 keyboard/mouse/gamepad/special 所有类型） */
  onKeyAction: (action: KeyAction, isDown: boolean) => void = () => {};
  onPulseAction: (action: KeyAction) => void = () => {};
  onInputReset: () => void = () => {};
  /** 模拟摇杆移动回调 */
  onAnalogStickMovement: (stick: string, x: number, y: number) => void = () => {};
  /** 模拟摇杆 L3/R3 点击回调（双击触发，自动短按+释放） */
  onAnalogStickClick: (stick: string) => void = () => {};
  /** 十字键盘方向变化回调（位掩码，0=无方向） */
  onDPadDirectionChange: (direction: number) => void = () => {};
  /** 编辑模式变化回调 */
  onEditModeChanged: (editing: boolean) => void = () => {};

  // ── 状态 ──
  @State keys: CustomKeyDef[] = [];
  private readonly presetCategories: KeyPresetCategory[] = getKeyPresetCategories();
  @Link @Watch('onMenuInputChanged') editMode: boolean;
  @State private openKeyMenuId: string = '';
  private keyMenuController: KeyMenuController = new KeyMenuController();
  private menuShortcutEditor: CustomDialogController | null = null;
  /** 配置版本号（外部递增触发重新加载按键） */
  @Prop @Watch('onProfileVersionChanged') profileVersion: number = 0;
  @State selectedKeyId: string = '';
  @State showAddPanel: boolean = false;
  @State showPropertyPanel: boolean = false;
  @State addPanelCategoryIdx: number = 0;
  /** 轮盘分区编辑：正在选择按键的分区索引，-1 表示未在选择 */
  @State private segmentPickerIndex: number = -1;
  /** 分区按键选择器的分类索引 */
  @State private segmentPickerCategoryIdx: number = 0;
  /** 属性面板：是否展开 action 选择器 */
  @State private propActionPickerOpen: boolean = false;
  /** 属性面板：action 选择器的分类索引 */
  @State private propActionCategoryIdx: number = 0;
  /** 属性面板：是否展开图标选择器 */
  @State private propIconPickerOpen: boolean = false;

  /**
   * 命中测试刷新触发器（参照 VirtualControllerOverlay）。
   * 延迟在父层触发一次重渲染，刷新整棵子树的命中测试区域。
   */
  @State private hitTestReady: number = 0;

  /** 屏幕尺寸 (vp)，用于百分比坐标↔绝对坐标转换 */
  @State private screenWidthVp: number = 0;
  @State private screenHeightVp: number = 0;
  /** 数字摇杆方向追踪状态（按 keyId 索引） */
  private digitalStickStates: Map<string, DigitalDirState> = new Map();
  /** 撤销/重做栈 */
  private undoStack: CustomKeyDef[][] = [];
  private redoStack: CustomKeyDef[][] = [];
  private static readonly MAX_UNDO = 50;
  @State private canUndo: boolean = false;
  @State private canRedo: boolean = false;
  /** 缩放手柄拖拽状态 */
  @State private resizeDragDX: number = 0;
  @State private resizeDragDY: number = 0;
  private resizing: boolean = false;
  private resizeStartX: number = 0;
  private resizeStartY: number = 0;
  private resizeOrigWidth: number = 0;
  private resizeOrigHeight: number = 0;
  /** 元素对齐吸附 */
  @State private snapEnabled: boolean = false;
  /** 吸附阈值 (vp) */
  private static readonly SNAP_THRESHOLD_VP = 8;
  /** 编辑工具栏避让按键时保留的缓冲距离 (vp) */
  private static readonly EDIT_TOOLBAR_AVOID_MARGIN_VP = 12;
  /** 对齐辅助线位置 (vp)，-1 表示隐藏 */
  @State private alignGuideX: number = -1;
  @State private alignGuideY: number = -1;

  /** 组拖拽实时偏移（编辑模式视觉跟随） */
  @State private groupDragId: string = '';
  @State private groupDragKeyId: string = ''; // 正在被直接拖拽的键 ID
  @State private groupDragX: number = 0;
  @State private groupDragY: number = 0;
  /** 正在拖拽的按键，用于让编辑工具栏避让当前操作区域 */
  @State private activeDragKeyId: string = '';
  @State private activeDragY: number = 0;

  /** 二维码分享面板 */
  @State private showSharePanel: boolean = false;
  @State private qrPixelMap: image.PixelMap | undefined = undefined;
  @State private qrLoading: boolean = false;
  @State private qrTooLarge: boolean = false;
  @State private qrError: string = '';
  @State private shareJson: string = '';
  @State private qrDataLen: number = 0;
  @State private canScanQrCode: boolean = true;
  /** 扫码导入预览 */
  @State private importPreviewName: string = '';
  @State private importPreviewCount: number = 0;
  @State private importPreviewKeys: CustomKeyDef[] = [];
  @State private showImportConfirm: boolean = false;

  /** 删除确认对话框 */
  /** 配色主题面板 */
  @State private showThemePanel: boolean = false;
  /** 配置档案面板 */
  @State private showProfilePanel: boolean = false;
  @State private profileNames: string[] = [];
  @State private activeProfileName: string = '';
  /** 正在重命名的配置名（空字符串表示未在编辑） */
  @State private editingProfileName: string = '';
  @State private editingProfileNewName: string = '';
  /** 配置切换回调（通知 StreamPage 刷新） */
  onProfileSwitched: () => void = () => {};
  @State private themeExtracting: boolean = false;
  @State private extractedAccentColor: string = '';
  /** 截屏取色时临时隐藏覆盖层，避免 UI 元素污染采样 */
  @State private hidingForCapture: boolean = false;
  /** 取色动画 */
  @State private captureAnimColor: string = '';
  @State private captureAnimActive: boolean = false;
  @State private scanLineY: number = 0;        // 扫描线 Y 位置百分比 0~100
  @State private scanTintOpacity: number = 0;  // 扫过区域染色透明度
  @State private scanLabelOpacity: number = 0; // 颜色标签透明度
  @State private scanFlashOpacity: number = 0; // 完成时闪光效果

  /** AI 推荐面板 */
  @State private showAiPanel: boolean = false;
  @State private aiGameInput: string = '';
  @State private aiLoading: boolean = false;
  @State private aiError: string = '';
  @State private aiDescription: string = '';
  @State private aiPreviewKeys: CustomKeyDef[] = [];
  @State private aiTerminalLogs: string[] = [];
  @State private aiElapsedSec: number = 0;
  private aiLoadingTimer: number = 0;
  /** AI 推荐回调（由 StreamPage 注入，提供 NvHttp 访问） */
  onAiRecommend: (gameName: string) => Promise<AiKeyRecommendation> = () => {
    return Promise.reject(new Error(Str.get($r('app.string.keys_ai_unavailable'))));
  };

  /** 获取按 layer 升序排列的按键（layer 大的在上层） */
  private getSortedKeys(): CustomKeyDef[] {
    return this.keys.map((key: CustomKeyDef) => resolveMouseLookLayout(key, this.screenWidthVp, this.screenHeightVp))
      .sort((a: CustomKeyDef, b: CustomKeyDef) => {
        // 游玩时按钮始终优先于大面积视角区，保证攻击/技能多指操作。
        if (!this.editMode && (a.action.type === 'mouseLook') !== (b.action.type === 'mouseLook')) {
          return a.action.type === 'mouseLook' ? -1 : 1;
        }
        return a.layer - b.layer;
      });
  }

  private isEditToolbarVisible(): boolean {
    return this.editMode &&
      !this.showAddPanel &&
      !this.showPropertyPanel &&
      !this.showSharePanel &&
      !this.showThemePanel &&
      !this.showProfilePanel &&
      !this.showAiPanel;
  }

  private getToolbarTargetKeyId(): string {
    return this.activeDragKeyId !== '' ? this.activeDragKeyId : this.selectedKeyId;
  }

  private getToolbarTargetGroupId(): string {
    const keyId = this.getToolbarTargetKeyId();
    if (keyId === '') return '';
    const key = this.keys.find((item: CustomKeyDef): boolean => item.id === keyId);
    return key?.groupId ?? '';
  }

  private isToolbarTargetKey(key: CustomKeyDef): boolean {
    const keyId = this.getToolbarTargetKeyId();
    if (keyId === '') return false;
    if (key.id === keyId) return true;
    const groupId = this.getToolbarTargetGroupId();
    return groupId !== '' && key.groupId === groupId;
  }

  private getToolbarKeyVisualDy(key: CustomKeyDef): number {
    if (this.activeDragKeyId === '') return 0;
    if (key.id === this.activeDragKeyId) return this.activeDragY;
    const groupId = this.getToolbarTargetGroupId();
    if (groupId !== '' && key.groupId === groupId) {
      return this.activeDragY;
    }
    return 0;
  }

  private getToolbarDockOverlapScore(dockTop: boolean, targetOnly: boolean): number {
    if (this.screenHeightVp <= 0) return 0;
    const margin = CustomKeyOverlay.EDIT_TOOLBAR_AVOID_MARGIN_VP;
    const bandTop = dockTop ? 0 : Math.max(0, this.screenHeightVp - EDIT_TOOLBAR_HEIGHT - margin);
    const bandBottom = dockTop ? Math.min(this.screenHeightVp, EDIT_TOOLBAR_HEIGHT + margin) : this.screenHeightVp;
    let score = 0;

    for (const key of this.getSortedKeys()) {
      if (targetOnly && !this.isToolbarTargetKey(key)) continue;
      const dy = this.getToolbarKeyVisualDy(key);
      const keyTop = key.yPercent * this.screenHeightVp - key.height / 2 + dy;
      const keyBottom = key.yPercent * this.screenHeightVp + key.height / 2 + dy;
      const overlapTop = Math.max(keyTop, bandTop);
      const overlapBottom = Math.min(keyBottom, bandBottom);
      if (overlapBottom > overlapTop) {
        score += overlapBottom - overlapTop;
      }
    }

    return score;
  }

  private shouldDockToolbarToTop(): boolean {
    if (this.screenHeightVp <= 0) return false;

    const bottomTargetScore = this.getToolbarDockOverlapScore(false, true);
    const topTargetScore = this.getToolbarDockOverlapScore(true, true);
    if (bottomTargetScore !== topTargetScore) {
      return topTargetScore < bottomTargetScore;
    }

    const bottomScore = this.getToolbarDockOverlapScore(false, false);
    const topScore = this.getToolbarDockOverlapScore(true, false);
    if (bottomScore !== topScore) {
      return topScore < bottomScore;
    }

    return false;
  }

  private getEditToolbarY(): number {
    if (this.shouldDockToolbarToTop()) return 0;
    return Math.max(0, this.screenHeightVp - EDIT_TOOLBAR_HEIGHT);
  }

  /** 屏幕变化监听回调引用，用于注销 */
  private displayChangeCallback: ((displayId: number) => void) | null = null;
  /** 取色扫描动画定时器，aboutToDisappear 时清理，避免销毁后触发 getUIContext */
  private captureAnimTimers: number[] = [];

  async aboutToAppear(): Promise<void> {
    this.keyMenuController.onOpenChanged = (keyId: string): void => { this.openKeyMenuId = keyId; };
    this.keyMenuController.onAction = (action: KeyAction, isDown: boolean): void => {
      this.onKeyAction(action, isDown);
    };
    // 获取屏幕尺寸（getDefaultDisplaySync 可能抛错；失败时保持初值 0，
    // 后续由 display.on('change') 监听在屏幕信息可获取时补偿更新）
    try {
      const displayInfo = display.getDefaultDisplaySync();
      this.screenWidthVp = this.getUIContext().px2vp(displayInfo.width);
      this.screenHeightVp = this.getUIContext().px2vp(displayInfo.height);
    } catch (e) {
      Logger.warn('CustomKeyOverlay', '[CustomKeyOverlay] 获取屏幕尺寸失败:', e);
    }

    // 监听屏幕变化（折叠屏展开/折叠、旋转等），动态更新坐标基准
    this.displayChangeCallback = (_displayId: number): void => {
      try {
        const info = display.getDefaultDisplaySync();
        const newW = this.getUIContext().px2vp(info.width);
        const newH = this.getUIContext().px2vp(info.height);
        if (newW > 0 && newH > 0 && (newW !== this.screenWidthVp || newH !== this.screenHeightVp)) {
          Logger.info('CustomKeyOverlay', `[CustomKeyOverlay] 屏幕尺寸变化: ${this.screenWidthVp}x${this.screenHeightVp} → ${newW}x${newH}`);
          this.screenWidthVp = newW;
          this.screenHeightVp = newH;
        }
      } catch (e) {
        Logger.warn('CustomKeyOverlay', '[CustomKeyOverlay] 获取屏幕尺寸失败:', e);
      }
    };
    try {
      display.on('change', this.displayChangeCallback);
    } catch (e) {
      Logger.warn('CustomKeyOverlay', '[CustomKeyOverlay] 注册屏幕变化监听失败:', e);
    }

    await CustomKeyStore.init();
    this.keys = await CustomKeyStore.getKeys();
    this.activeProfileName = await CustomKeyStore.getActiveProfileName();
    this.canScanQrCode = QrShareService.isScanQrCodeSupported();

    // 延迟刷新命中测试区域（与 VirtualControllerOverlay 同理）
    setTimeout(() => {
      this.hitTestReady = 1;
    }, 100);
  }

  aboutToDisappear(): void {
    this.resetCustomInputs();
    this.menuShortcutEditor?.close();
    for (const t of this.captureAnimTimers) {
      clearTimeout(t);
    }
    this.captureAnimTimers = [];
    // 注销屏幕变化监听
    if (this.displayChangeCallback) {
      try {
        display.off('change', this.displayChangeCallback);
      } catch (_e) { /* ignore */ }
      this.displayChangeCallback = null;
    }
  }

  /** 外部配置版本变化时重新加载按键 */
  async onProfileVersionChanged(): Promise<void> {
    this.resetCustomInputs();
    this.menuShortcutEditor?.close();
    this.keys = await CustomKeyStore.getKeys();
    this.activeProfileName = await CustomKeyStore.getActiveProfileName();
    this.selectedKeyId = '';
  }

  build() {
    Stack() {
      // 主区域
      Stack() {
        // 对齐辅助线（拖拽吸附时显示）
        if (this.editMode && this.snapEnabled) {
          this.AlignmentGuides()
        }

        // 自定义按键 —— 每个是独立 @Component，有自己的触摸生命周期
        // 按 layer 升序排列，layer 大的在上层
        ForEach(this.getSortedKeys(), (key: CustomKeyDef) => {
          if (key.action.type === 'mouseLook' && !this.editMode) {
            // 自定义组件必须作为容器的子组件声明，避免 ArkTS UI 组件语法检查失败。
            Column() {
              MouseLookRegion({
                regionWidth: key.width,
                regionHeight: key.height,
                sensitivity: (key.action as MouseLookAction).sensitivity ?? 1.5,
                invertY: (key.action as MouseLookAction).invertY ?? false,
                inputEnabled: this.inputEnabled,
                onMovement: (dx: number, dy: number): void => this.onMouseLookMovement(dx, dy),
              })
            }
            .width(key.width)
            .height(key.height)
            .position({
              x: key.xPercent * this.screenWidthVp - key.width / 2,
              y: key.yPercent * this.screenHeightVp - key.height / 2,
            })
          } else if (key.action.type === 'analogStick' && !this.editMode) {
            // 模拟摇杆：非编辑模式时渲染真正的虚拟摇杆 UI
            Column() {
              VirtualJoystick({
                inputEnabled: this.inputEnabled,
                joystickSize: Math.max(key.width, key.height),
                ringColor: key.normalColor,
                stickColor: key.bgColor,
                pressedColor: key.pressedColor,
                opacity_: key.opacity,
                invisibleMode: (key.action as AnalogStickAction).invisible === true,
                onMovement: (x: number, y: number): void => {
                  const stickAction = key.action as AnalogStickAction;
                  const sens = stickAction.sensitivity ?? 1.0;
                  const sx = Math.max(-1, Math.min(1, x * sens));
                  const sy = Math.max(-1, Math.min(1, y * sens));
                  this.onAnalogStickMovement(stickAction.stick, sx, sy);
                },
                onStickClick: (): void => {
                  // 单击仅开始追踪，不发送任何按键
                },
                onDoubleClick: (): void => {
                  // 双击触发 L3/R3 短按+自动释放（与 AnalogStick 一致）
                  const stickAction = key.action as AnalogStickAction;
                  doKeyHaptic(key.haptic ?? 'light');
                  this.onAnalogStickClick(stickAction.stick);
                },
                onRevoke: (): void => {
                  // 手指抬起：无需额外操作（L3/R3 已自动释放）
                },
                isEditMode: (): boolean => this.editMode,
              })
            }
              .position({
                x: key.xPercent * this.screenWidthVp - Math.max(key.width, key.height) / 2,
                y: key.yPercent * this.screenHeightVp - Math.max(key.width, key.height) / 2,
              })
          } else if (key.action.type === 'dpad' && !this.editMode) {
            // 十字键盘：非编辑模式时渲染 VirtualDPad 控件
            Column() {
              VirtualDPad({
                inputEnabled: this.inputEnabled,
                dpadSize: Math.max(key.width, key.height),
                normalColor: key.normalColor,
                pressedColor: key.pressedColor,
                bgColor: key.bgColor,
                opacity_: key.opacity,
                onDirectionChange: (direction: number): void => {
                  if (direction > 0) doKeyHaptic(key.haptic ?? 'light');
                  this.onDPadDirectionChange(direction);
                },
                isEditMode: (): boolean => this.editMode,
              })
            }
              .position({
                x: key.xPercent * this.screenWidthVp - Math.max(key.width, key.height) / 2,
                y: key.yPercent * this.screenHeightVp - Math.max(key.width, key.height) / 2,
              })
          } else if (key.action.type === 'wheelPad' && !this.editMode) {
            // 轮盘菜单：非编辑模式时渲染 VirtualWheelPad 控件
            Column() {
              VirtualWheelPad({
                inputEnabled: this.inputEnabled,
                wheelSize: Math.max(key.width, key.height),
                normalColor: key.normalColor,
                pressedColor: key.pressedColor,
                bgColor: key.bgColor,
                textColor: key.textColor,
                opacity_: key.opacity,
                segments: (key.action as WheelPadAction).segments,
                onSegmentAction: (action: KeyAction, isDown: boolean): void => {
                  if (isDown) doKeyHaptic(key.haptic ?? 'light');
                  this.onKeyAction(action, isDown);
                },
                isEditMode: (): boolean => this.editMode,
              })
            }
              .position({
                x: key.xPercent * this.screenWidthVp - Math.max(key.width, key.height) / 2,
                y: key.yPercent * this.screenHeightVp - Math.max(key.width, key.height) / 2,
              })
          } else if (key.action.type === 'digitalStick' && !this.editMode) {
            // 数字摇杆：外观同模拟摇杆，输出离散四方向
            Column() {
              VirtualJoystick({
                inputEnabled: this.inputEnabled,
                joystickSize: Math.max(key.width, key.height),
                ringColor: key.normalColor,
                stickColor: key.bgColor,
                pressedColor: key.pressedColor,
                opacity_: key.opacity,
                onMovement: (x: number, y: number): void => {
                  this.handleDigitalStickMovement(key.id, key.action as DigitalStickAction, x, y);
                },
                onStickClick: (): void => {},
                onDoubleClick: (): void => {
                  const dsAction = key.action as DigitalStickAction;
                  if (dsAction.clickAction) {
                    doKeyHaptic(key.haptic ?? 'light');
                    this.onPulseAction(dsAction.clickAction);
                  }
                },
                onRevoke: (): void => {
                  this.releaseAllDigitalDirections(key.id, key.action as DigitalStickAction);
                },
                isEditMode: (): boolean => this.editMode,
              })
            }
              .position({
                x: key.xPercent * this.screenWidthVp - Math.max(key.width, key.height) / 2,
                y: key.yPercent * this.screenHeightVp - Math.max(key.width, key.height) / 2,
              })
          } else {
            // 普通按键（含编辑模式下的 analogStick 占位）
            Column() {
              CustomKeyBtn({
                keyDef: key,
                editMode: this.editMode,
                inputEnabled: this.inputEnabled,
                isSelected: this.selectedKeyId === key.id,
                menuOpen: this.openKeyMenuId === key.id,
                onMenuToggle: (): void => {
                  if (!this.inputEnabled || this.editMode) return;
                  doKeyHaptic(key.haptic ?? 'light');
                  this.keyMenuController.toggle(key.id);
                },
                snapCalculator: (keyId: string, rawDx: number, rawDy: number): SnapResult | null => {
                  return this.calcAlignmentSnap(keyId, rawDx, rawDy);
                },
                onAction: (action: KeyAction, isDown: boolean): void => {
                  this.onKeyAction(action, isDown);
                },
                onGroupDragMove: (keyId: string, deltaX: number, deltaY: number): void => {
                  this.activeDragKeyId = deltaX === 0 && deltaY === 0 ? '' : keyId;
                  this.activeDragY = deltaY;
                  // 更新组拖拽视觉偏移
                  const dragKey = this.keys.find(k => k.id === keyId);
                  if (dragKey && dragKey.groupId) {
                    if (deltaX === 0 && deltaY === 0) {
                      this.groupDragId = '';
                      this.groupDragKeyId = '';
                    } else {
                      this.groupDragId = dragKey.groupId;
                      this.groupDragKeyId = keyId;
                    }
                    this.groupDragX = deltaX;
                    this.groupDragY = deltaY;
                  }
                },
                onDragFinish: (keyId: string, deltaX: number, deltaY: number): void => {
                  this.groupDragId = '';
                  this.groupDragKeyId = '';
                  this.groupDragX = 0;
                  this.groupDragY = 0;
                  this.activeDragKeyId = '';
                  this.activeDragY = 0;
                  this.alignGuideX = -1;
                  this.alignGuideY = -1;
                  this.handleDragEnd(keyId, deltaX, deltaY);
                },
                onSelect: (keyId: string): void => {
                  this.selectedKeyId = keyId;
                },
                onLongPress: (keyId: string): void => {
                  this.selectedKeyId = keyId;
                  this.showPropertyPanel = true;
                  this.propActionPickerOpen = false;
                  this.propIconPickerOpen = false;
                },
              })
            }
              .position({
                x: key.xPercent * this.screenWidthVp - key.width / 2
                  + (this.groupDragId !== '' && key.groupId === this.groupDragId && key.id !== this.groupDragKeyId ? this.groupDragX : 0),
                y: key.yPercent * this.screenHeightVp - key.height / 2
                  + (this.groupDragId !== '' && key.groupId === this.groupDragId && key.id !== this.groupDragKeyId ? this.groupDragY : 0),
              })
          }
        }, (key: CustomKeyDef) => {
          // key 包含位置和外观属性，任何变化都触发组件重建
          // 加上 editMode 以在模式切换时强制重建（切换 VirtualJoystick ↔ CustomKeyBtn）
          return `${key.id}|${this.editMode}|${key.xPercent.toFixed(4)}|${key.yPercent.toFixed(4)}|${key.width}|${key.height}|${key.opacity}|${key.fontSize}|${key.borderRadius}|${key.borderWidth}|${key.shape}|${key.behavior}|${key.label}|${key.bgColor}|${key.textColor}|${JSON.stringify(key.action)}`;
        })

        // 菜单独立于入口渲染，始终在常驻按键和视角区上方；无全屏遮罩。
        if (!this.editMode && this.inputEnabled) {
          ForEach(this.getOpenKeyMenus(), (menuKey: CustomKeyDef) => {
            Column() {
              CustomKeyMenuPanel({
                menuKey: menuKey,
                viewWidth: this.screenWidthVp,
                viewHeight: this.screenHeightVp,
                onExecute: (action: KeyAction): void => {
                  const key = this.getOpenKeyMenu();
                  if (!key || key.id !== menuKey.id || !this.inputEnabled || this.editMode) return;
                  if (this.keyMenuController.execute(action, (key.action as KeyMenuAction).autoClose !== false)) {
                    doKeyHaptic(key.haptic ?? 'light');
                  }
                },
                onClose: (): void => {
                  if (this.openKeyMenuId === menuKey.id) this.keyMenuController.close();
                },
                onAutoCloseChanged: (autoClose: boolean): void => {
                  if (this.openKeyMenuId === menuKey.id) this.updateKeyMenuAutoClose(menuKey.id, autoClose);
                },
              })
            }
            .width('100%').height('100%').hitTestBehavior(HitTestMode.Transparent)
          }, (menuKey: CustomKeyDef) => this.getKeyMenuRenderKey(menuKey))
        }

        // 缩放手柄：选中按键时显示在右下角
        if (this.editMode && this.selectedKeyId) {
          this.ResizeHandle()
        }

        // 编辑模式空状态引导
        if (this.editMode && this.keys.length === 0) {
          this.EmptyStateGuide()
        }

        // 配色主题面板
        if (this.showThemePanel) {
          this.ThemePanel()
        }

        // 添加按键面板
        if (this.showAddPanel) {
          this.AddKeyPanel()
        }

        // 属性编辑面板
        if (this.showPropertyPanel && this.selectedKeyId) {
          this.PropertyPanel()
        }

        // 配置档案面板
        if (this.showProfilePanel) {
          this.ProfilePanel()
        }

        // 二维码分享面板
        if (this.showSharePanel) {
          this.SharePanel()
        }

        // AI 推荐面板 - 锚定底部
        if (this.showAiPanel) {
          Column() {
            Blank()
            this.AiPanel()
          }
          .width('100%')
          .height('100%')
        }

        // 科幻扫描线取色动画
        if (this.captureAnimActive) {
          Stack() {
            // 扫描过的区域渐变染色
            Column()
              .width('100%')
              .height(this.scanLineY + '%')
              .linearGradient({
                angle: 180,
                colors: [[this.captureAnimColor, 0.0], ['#00000000', 1.0]]
              })
              .opacity(this.scanTintOpacity)

            // 扫描线（发光横条）
            Column()
              .width('100%')
              .height(3)
              .backgroundColor('#FFFFFF')
              .shadow({
                radius: 20,
                color: this.captureAnimColor,
                offsetX: 0,
                offsetY: 0
              })
              .opacity(this.scanLineY > 0 && this.scanLineY < 100 ? 0.9 : 0)
              .position({ x: 0, y: this.scanLineY + '%' })

            // 扫描线两侧的装饰短线
            Row() {
              Column().width(40).height(1).backgroundColor(this.captureAnimColor).opacity(0.6)
              Blank()
              Column().width(40).height(1).backgroundColor(this.captureAnimColor).opacity(0.6)
            }
            .width('100%')
            .padding({ left: 12, right: 12 })
            .opacity(this.scanLineY > 0 && this.scanLineY < 100 ? 1 : 0)
            .position({ x: 0, y: this.scanLineY + '%' })

            // 完成时全屏闪烁
            Column()
              .width('100%')
              .height('100%')
              .backgroundColor(this.captureAnimColor)
              .opacity(this.scanFlashOpacity)

            // 颜色标签
            Column({ space: 4 }) {
              Text('SCAN COMPLETE')
                .fontSize(11)
                .fontColor(this.captureAnimColor)
                .fontWeight(FontWeight.Bold)
                .letterSpacing(3)
              Row({ space: 6 }) {
                Column()
                  .width(12)
                  .height(12)
                  .borderRadius(6)
                  .backgroundColor(this.captureAnimColor)
                Text(this.captureAnimColor)
                  .fontSize(13)
                  .fontColor('#DDFFFFFF')
                  .fontFamily('monospace')
              }
            }
            .opacity(this.scanLabelOpacity)
            .position({ x: '50%', y: '50%' })
            .translate({ x: '-50%', y: '-50%' })
          }
          .width('100%')
          .height('100%')
          .hitTestBehavior(HitTestMode.None)
        }
      }
      .width('100%')
      .height('100%')
      .alignContent(Alignment.BottomStart)
      .hitTestBehavior(HitTestMode.Transparent)
      // hitTestReady: 微小 opacity 变化触发父层重渲染，刷新命中测试树
      .opacity(this.hidingForCapture ? 0 : (this.hitTestReady > 0 ? 1 : 0.99))

      // 编辑模式工具栏（面板打开时隐藏，避免遮挡面板）
      if (this.isEditToolbarVisible()) {
        Row({ space: 12 }) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.plus_circle'))
              .fontSize(16).fontColor([Color.White])
            Text(Str.get($r('app.string.keys_add')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#50C080')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.showAddPanel = true; })

          Row({ space: 4 }) {
            Text('✨')
              .fontSize(14)
            Text('AI')
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#9060D0')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.showAiPanel = true; })

          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.trash'))
              .fontSize(16).fontColor([Color.White])
            Text(this.getSelectedKey()?.groupId ? Str.get($r('app.string.keys_delete_group')) : Str.get($r('app.string.keys_delete')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#D06060')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => {
            if (this.selectedKeyId) {
              this.deleteSelectedKey();
            }
          })

          Row({ space: 4 }) {
            Image($r('app.media.ic_copy'))
              .width(16).height(16).fillColor(Color.White)
            Text(this.getSelectedKey()?.groupId ? Str.get($r('app.string.keys_copy_group')) : Str.get($r('app.string.keys_copy')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#8070A0')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { if (this.selectedKeyId) { this.cloneSelectedKey(); } })

          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.gearshape'))
              .fontSize(16).fontColor([Color.White])
            Text(Str.get($r('app.string.keys_properties')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#6098C0')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { if (this.selectedKeyId) { this.showPropertyPanel = true; this.propActionPickerOpen = false; this.propIconPickerOpen = false; } })

          Row({ space: 4 }) {
            Text('⊞')
              .fontSize(16).fontColor(this.snapEnabled ? Color.White : '#60FFFFFF')
            Text(Str.get($r('app.string.keys_snap')))
              .fontSize(OV_FONT_LG).fontColor(this.snapEnabled ? OV_TEXT_WHITE : '#60FFFFFF').fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor(this.snapEnabled ? '#5090B0' : '#40404060')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.snapEnabled = !this.snapEnabled; })

          Row({ space: 4 }) {
            Image($r('app.media.perf_opacity'))
              .width(14).height(14).fillColor(OV_TEXT_WHITE)
            Text(Str.get($r('app.string.keys_colors')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#C07050')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.showThemePanel = true; })

          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.share'))
              .fontSize(16)
              .fontColor([Color.White])
            Text(Str.get($r('app.string.keys_share')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#7060A0')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.openSharePanel(); })

          Row() {
            Text(Str.get($r('app.string.keys_profiles')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 12, right: 12 })
          .borderRadius(16).backgroundColor('#6080A0')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.openProfilePanel(); })

          Blank()

          Stack() {
            SymbolGlyph($r('sys.symbol.undo'))
              .fontSize(18)
              .fontColor(this.canUndo ? [Color.White] : ['#60FFFFFF'])
          }
          .width(32).height(32)
          .borderRadius(16)
          .backgroundColor(this.canUndo ? '#8070B0' : '#40404060')
          .alignContent(Alignment.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.performUndo(); })

          Stack() {
            SymbolGlyph($r('sys.symbol.redo'))
              .fontSize(18)
              .fontColor(this.canRedo ? [Color.White] : ['#60FFFFFF'])
          }
          .width(32).height(32)
          .borderRadius(16)
          .backgroundColor(this.canRedo ? '#8070B0' : '#40404060')
          .alignContent(Alignment.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.performRedo(); })

          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.checkmark_circle'))
              .fontSize(16).fontColor([Color.White])
            Text(Str.get($r('app.string.keys_done')))
              .fontSize(OV_FONT_LG).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 10, right: 12 })
          .borderRadius(16).backgroundColor('#A8D8EA')
          .justifyContent(FlexAlign.Center).alignItems(VerticalAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.exitEditMode(); })
        }
        .width('100%')
        .height(EDIT_TOOLBAR_HEIGHT)
        .padding({ left: 16, right: 16 })
        .backgroundColor('#CC1A1A2E')
        .backdropBlur(30)
        .border({ width: { top: 1 }, color: '#20FFFFFF' })
        .position({ x: 0, y: this.getEditToolbarY() })
        .hitTestBehavior(HitTestMode.Transparent)
      }
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)
    // 布局尺寸就绪后校准屏幕基准（覆盖 aboutToAppear 阶段 getDefaultDisplaySync
    // 失败的补偿场景，旋转/折叠时也直接跟随组件实际区域）
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      const w = newValue.width as number;
      const h = newValue.height as number;
      if (w > 0 && h > 0 && (w !== this.screenWidthVp || h !== this.screenHeightVp)) {
        this.screenWidthVp = w;
        this.screenHeightVp = h;
      }
    })
  }

  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  // 撤销/重做
  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  private onMenuInputChanged(): void {
    if (this.editMode || !this.inputEnabled) this.resetCustomInputs();
  }

  private resetCustomInputs(): void {
    this.keyMenuController.reset();
    this.digitalStickStates.clear();
    this.onInputReset();
  }

  private getOpenKeyMenu(): CustomKeyDef | undefined {
    return this.keys.find((key: CustomKeyDef) => key.id === this.openKeyMenuId && key.action.type === 'keyMenu');
  }

  private getOpenKeyMenus(): CustomKeyDef[] {
    const key = this.getOpenKeyMenu();
    return key ? [key] : [];
  }

  private getKeyMenuRenderKey(menuKey: CustomKeyDef): string {
    if (menuKey.action.type !== 'keyMenu') return menuKey.id;
    return menuKey.id + '|' + (menuKey.action.autoClose !== false ? 'auto-close' : 'pinned');
  }

  private updateKeyMenuAutoClose(keyId: string, autoClose: boolean): void {
    const index = this.keys.findIndex((key: CustomKeyDef) => key.id === keyId && key.action.type === 'keyMenu');
    if (index < 0) return;
    if (this.editMode) this.pushUndoState();
    const keys = this.keys.slice();
    const key = cloneKeyDef(keys[index]);
    (key.action as KeyMenuAction).autoClose = autoClose;
    keys[index] = key;
    this.keys = keys;
    CustomKeyStore.saveKeys(this.keys);
  }

  /** 保存当前状态到撤销栈（在操作之前调用） */
  private pushUndoState(): void {
    this.undoStack.push(this.keys.map(k => cloneKeyDef(k)));
    if (this.undoStack.length > CustomKeyOverlay.MAX_UNDO) {
      this.undoStack.shift();
    }
    this.redoStack = [];
    this.canUndo = this.undoStack.length > 0;
    this.canRedo = false;
  }

  /** 撤销：恢复上一个状态 */
  private async performUndo(): Promise<void> {
    if (this.undoStack.length === 0) return;
    // 当前状态压入重做栈
    this.redoStack.push(this.keys.map(k => cloneKeyDef(k)));
    // 弹出上一个状态
    const prev = this.undoStack.pop()!;
    this.keys = prev;
    this.selectedKeyId = '';
    this.canUndo = this.undoStack.length > 0;
    this.canRedo = this.redoStack.length > 0;
    await CustomKeyStore.saveKeys(this.keys);
  }

  /** 重做：恢复下一个状态 */
  private async performRedo(): Promise<void> {
    if (this.redoStack.length === 0) return;
    // 当前状态压入撤销栈
    this.undoStack.push(this.keys.map(k => cloneKeyDef(k)));
    // 弹出重做状态
    const next = this.redoStack.pop()!;
    this.keys = next;
    this.selectedKeyId = '';
    this.canUndo = this.undoStack.length > 0;
    this.canRedo = this.redoStack.length > 0;
    await CustomKeyStore.saveKeys(this.keys);
  }

  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  // 编辑操作
  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  /**
   * 数字摇杆移动：将连续 x/y → 离散四方向 pressed/released
   * 阈值 0.5，支持对角线同时激活相邻方向
   */
  private handleDigitalStickMovement(keyId: string, action: DigitalStickAction, x: number, y: number): void {
    let state = this.digitalStickStates.get(keyId);
    if (!state) {
      state = { up: false, down: false, left: false, right: false } as DigitalDirState;
      this.digitalStickStates.set(keyId, state);
    }
    const threshold = 0.5;

    // 左右轴
    if (x < -threshold && !state.left) {
      state.left = true;
      this.onKeyAction(action.leftAction, true);
    } else if (x >= -threshold && state.left) {
      state.left = false;
      this.onKeyAction(action.leftAction, false);
    }
    if (x > threshold && !state.right) {
      state.right = true;
      this.onKeyAction(action.rightAction, true);
    } else if (x <= threshold && state.right) {
      state.right = false;
      this.onKeyAction(action.rightAction, false);
    }

    // 上下轴（y 负=上，正=下）
    if (y < -threshold && !state.up) {
      state.up = true;
      this.onKeyAction(action.upAction, true);
    } else if (y >= -threshold && state.up) {
      state.up = false;
      this.onKeyAction(action.upAction, false);
    }
    if (y > threshold && !state.down) {
      state.down = true;
      this.onKeyAction(action.downAction, true);
    } else if (y <= threshold && state.down) {
      state.down = false;
      this.onKeyAction(action.downAction, false);
    }
  }

  /** 数字摇杆释放：释放所有仍处于按下状态的方向 */
  private releaseAllDigitalDirections(keyId: string, action: DigitalStickAction): void {
    const state = this.digitalStickStates.get(keyId);
    if (!state) return;
    if (state.up) { this.onKeyAction(action.upAction, false); state.up = false; }
    if (state.down) { this.onKeyAction(action.downAction, false); state.down = false; }
    if (state.left) { this.onKeyAction(action.leftAction, false); state.left = false; }
    if (state.right) { this.onKeyAction(action.rightAction, false); state.right = false; }
  }

  /**
   * PPT 风格元素对齐吸附计算。
   * 检查拖拽中按键的边缘/中心是否与其他按键的边缘/中心对齐，
   * 在阈值范围内则吸附到对齐位置，并更新辅助线坐标。
   */
  private calcAlignmentSnap(keyId: string, rawDx: number, rawDy: number): SnapResult | null {
    if (!this.snapEnabled) return null;
    const layoutKeys = this.getSortedKeys();
    const key = layoutKeys.find(k => k.id === keyId);
    if (!key || this.screenWidthVp <= 0) return null;

    const THRESHOLD = CustomKeyOverlay.SNAP_THRESHOLD_VP;
    const W = this.screenWidthVp;
    const H = this.screenHeightVp;

    // 当前拖拽候选位置（中心，vp）
    const candCx = key.xPercent * W + rawDx;
    const candCy = key.yPercent * H + rawDy;
    const halfW = key.width / 2;
    const halfH = key.height / 2;

    // 收集其他元素的对齐目标（vp）
    const targetsX: number[] = [0, W / 2, W]; // 屏幕左、中、右
    const targetsY: number[] = [0, H / 2, H]; // 屏幕上、中、下

    for (const other of layoutKeys) {
      if (other.id === keyId) continue;
      const ocx = other.xPercent * W;
      const ocy = other.yPercent * H;
      const ohw = other.width / 2;
      const ohh = other.height / 2;
      targetsX.push(ocx - ohw, ocx, ocx + ohw); // 左边缘、中心、右边缘
      targetsY.push(ocy - ohh, ocy, ocy + ohh); // 上边缘、中心、下边缘
    }

    // X 轴：检查左边缘、中心、右边缘与目标的距离
    const candXPoints: number[] = [candCx - halfW, candCx, candCx + halfW];
    let bestDx = rawDx;
    let bestDistX = THRESHOLD;
    let guideX = -1;

    for (let i = 0; i < candXPoints.length; i++) {
      for (const target of targetsX) {
        const dist = Math.abs(candXPoints[i] - target);
        if (dist < bestDistX) {
          bestDistX = dist;
          bestDx = rawDx + (target - candXPoints[i]); // 修正偏移使候选点对齐到目标
          guideX = target;
        }
      }
    }

    // Y 轴：检查上边缘、中心、下边缘与目标的距离
    const candYPoints: number[] = [candCy - halfH, candCy, candCy + halfH];
    let bestDy = rawDy;
    let bestDistY = THRESHOLD;
    let guideY = -1;

    for (let i = 0; i < candYPoints.length; i++) {
      for (const target of targetsY) {
        const dist = Math.abs(candYPoints[i] - target);
        if (dist < bestDistY) {
          bestDistY = dist;
          bestDy = rawDy + (target - candYPoints[i]);
          guideY = target;
        }
      }
    }

    // 更新辅助线（-1 = 隐藏）
    this.alignGuideX = guideX;
    this.alignGuideY = guideY;

    // 有任何一个轴发生吸附就返回结果
    if (guideX >= 0 || guideY >= 0) {
      return { dx: bestDx, dy: bestDy };
    }
    return null;
  }

  private handleDragEnd(keyId: string, deltaX: number, deltaY: number): void {
    const idx = this.keys.findIndex(k => k.id === keyId);
    if (idx === -1) return;
    this.pushUndoState();
    if (this.screenWidthVp <= 0 || this.screenHeightVp <= 0) return;

    const dxPercent = deltaX / this.screenWidthVp;
    const dyPercent = deltaY / this.screenHeightVp;
    const draggedKey = this.keys[idx];
    const groupId = draggedKey.groupId;

    const newKeys: CustomKeyDef[] = this.keys.slice();

    // 整组拖动：同 groupId 的按键都偏移相同百分比
    for (let i = 0; i < newKeys.length; i++) {
      const shouldMove = newKeys[i].id === keyId ||
        (groupId !== undefined && groupId !== '' && newKeys[i].groupId === groupId);
      if (shouldMove) {
        const updated = this.toCustomMouseLookLayout(newKeys[i]);
        updated.xPercent = Math.max(0.0, Math.min(1.0, updated.xPercent + dxPercent));
        updated.yPercent = Math.max(0.0, Math.min(1.0, updated.yPercent + dyPercent));
        newKeys[i] = updated;
      }
    }

    this.keys = newKeys;
    CustomKeyStore.saveKeys(this.keys);
  }

  private async addKeyFromPreset(preset: KeyPreset): Promise<void> {
    // 随机偏移让多个按键不完全重叠（偏移量约 ±5% 屏幕宽度）
    const centerXPercent = 0.5 + (Math.random() - 0.5) * 0.1;
    const centerYPercent = 0.5 + (Math.random() - 0.5) * 0.1;

    // 根据按键类型设定智能默认外观
    let shape: KeyShape = 'rect';
    let width = 60;
    let height = 60;
    let bgColor = '#30FFFFFF';
    let textColor = '#E0FFFFFF';
    let pressedColor = '#80A8D8EA';
    let borderRadius = 12;
    let fontSize = 14;

    switch (preset.action.type) {
      case 'gamepadButton':
      case 'gamepadTrigger':
      case 'gamepadStick':
        // 手柄按键：圆形、略大、绿色系
        shape = 'circle';
        width = 56;
        height = 56;
        bgColor = '#3050C080';
        pressedColor = '#8050C080';
        textColor = '#E0FFFFFF';
        borderRadius = 28;
        fontSize = 13;
        break;
      case 'special':
        // 特殊功能：宽矩形、蓝色系
        shape = 'rect';
        width = 72;
        height = 44;
        bgColor = '#306098C0';
        pressedColor = '#806098C0';
        textColor = '#FFA8D8EA';
        fontSize = 12;
        break;
      case 'shortcut':
        // 快捷键：宽矩形、橙色系
        shape = 'rect';
        width = 76;
        height = 44;
        bgColor = '#30C09050';
        pressedColor = '#80C09050';
        textColor = '#FFFFD080';
        fontSize = 11;
        break;
      case 'keyMenu':
        width = 112;
        height = 48;
        bgColor = '#80406070';
        pressedColor = '#C06098B0';
        textColor = '#F0FFFFFF';
        fontSize = 13;
        break;
      case 'mouse':
      case 'mouseScroll':
        // 鼠标：圆形、紫色系
        shape = 'circle';
        width = 52;
        height = 52;
        bgColor = '#30A070C0';
        pressedColor = '#80A070C0';
        borderRadius = 26;
        break;
      case 'mouseLook':
        width = this.screenWidthVp / 2;
        height = this.screenHeightVp;
        bgColor = '#10000000';
        borderRadius = 8;
        break;
      case 'analogStick':
        // 模拟摇杆：大圆形、绿色系（与手柄按键同色调）
        shape = 'circle';
        if ((preset.action as AnalogStickAction).invisible === true) {
          // 隐形摇杆：更大触摸区域、半透明
          width = 200;
          height = 200;
        } else {
          width = 120;
          height = 120;
        }
        bgColor = '#4050C080';
        pressedColor = '#8070E090';
        textColor = '#E0FFFFFF';
        borderRadius = 60;
        fontSize = 12;
        break;
      case 'dpad':
        // 十字键盘：大正方形、绿色系
        shape = 'rect';
        width = 120;
        height = 120;
        bgColor = '#3050C080';
        pressedColor = '#8070E090';
        textColor = '#E0FFFFFF';
        borderRadius = 8;
        fontSize = 12;
        break;
      case 'wheelPad':
        // 轮盘菜单：大圆形、紫蓝色系
        shape = 'circle';
        width = 150;
        height = 150;
        bgColor = '#306080C0';
        pressedColor = '#80A070E0';
        textColor = '#E0FFFFFF';
        borderRadius = 75;
        fontSize = 11;
        break;
      case 'digitalStick':
        // 数字摇杆：与模拟摇杆同外观，橙色系区分
        shape = 'circle';
        width = 120;
        height = 120;
        bgColor = '#40C09050';
        pressedColor = '#80E0B060';
        textColor = '#E0FFFFFF';
        borderRadius = 60;
        fontSize = 11;
        break;
      default:
        break;
    }

    const newKey = createDefaultKeyDef({
      label: preset.label,
      action: preset.action,
      xPercent: centerXPercent,
      yPercent: centerYPercent,
      shape: shape,
      width: width,
      height: height,
      bgColor: bgColor,
      pressedColor: pressedColor,
      textColor: textColor,
      borderRadius: borderRadius,
      fontSize: fontSize,
      layer: preset.action.type === 'mouseLook' ? -1 : 0,
      haptic: preset.action.type === 'mouseLook' ? 'none' : 'light',
    });
    if (preset.action.type === 'mouseLook') {
      newKey.xPercent = 0.75;
      newKey.yPercent = 0.5;
    }

    const newArr: CustomKeyDef[] = this.keys.slice();
    newArr.push(newKey);
    this.pushUndoState();
    this.keys = newArr;
    await CustomKeyStore.addKey(newKey);
    this.selectedKeyId = newKey.id;
    this.showAddPanel = false;
    if (preset.action.type === 'mouseLook') {
      ToastQueue.show({ message: Str.get($r('app.string.keys_look_added')), duration: 2200 });
    } else if (preset.action.type === 'keyMenu') {
      this.showPropertyPanel = true;
      this.segmentPickerIndex = -1;
      ToastQueue.show({ message: Str.get($r('app.string.keys_menu_added')), duration: 2200 });
    }
  }

  private async deleteSelectedKey(): Promise<void> {
    if (!this.selectedKeyId) return;
    this.pushUndoState();
    const sel = this.getSelectedKey();
    if (sel && sel.groupId) {
      // 整组删除
      const gid = sel.groupId;
      this.keys = this.keys.filter(k => k.groupId !== gid);
    } else {
      this.keys = this.keys.filter(k => k.id !== this.selectedKeyId);
    }
    await CustomKeyStore.saveKeys(this.keys);
    this.selectedKeyId = '';
    this.showPropertyPanel = false;
  }

  /** 克隆选中按键：如果属于组则整组克隆，否则单键克隆 */
  private async cloneSelectedKey(): Promise<void> {
    const src = this.getSelectedKey();
    if (!src) return;
    this.pushUndoState();

    if (src.groupId) {
      // 整组克隆：新 groupId，所有成员偏移
      const newGroupId = generateKeyId();
      const groupKeys = this.keys.filter(k => k.groupId === src.groupId);
      const newArr: CustomKeyDef[] = this.keys.slice();
      for (let i = 0; i < groupKeys.length; i++) {
        const cloned = this.toCustomMouseLookLayout(groupKeys[i]);
        cloned.id = generateKeyId();
        cloned.groupId = newGroupId;
        cloned.xPercent = Math.min(1.0, cloned.xPercent + 0.05);
        cloned.yPercent = Math.min(1.0, cloned.yPercent + 0.05);
        newArr.push(cloned);
      }
      this.keys = newArr;
      await CustomKeyStore.saveKeys(this.keys);
      ToastQueue.show({ message: Str.get($r('app.string.keys_group_copied'), groupKeys.length), duration: 1200 });
    } else {
      const cloned = this.toCustomMouseLookLayout(src);
      cloned.id = generateKeyId();
      cloned.xPercent = Math.min(1.0, cloned.xPercent + 0.03);
      cloned.yPercent = Math.min(1.0, cloned.yPercent + 0.03);
      const newArr: CustomKeyDef[] = this.keys.slice();
      newArr.push(cloned);
      this.keys = newArr;
      await CustomKeyStore.saveKeys(this.keys);
      this.selectedKeyId = cloned.id;
      ToastQueue.show({ message: Str.get($r('app.string.keys_key_copied')), duration: 1200 });
    }
  }

  /**
   * 添加蜂窝群组：7 个六边形按键（1 中心 + 6 外围）紧密排列
   */
  /**
   * 添加蜂窝群组
   * @param layout 排列方式: 'hex7' (1+6环绕), 'row3' (横排3), 'grid2x3' (2行交错3+4)
   */
  private async addHoneycombCluster(layout: string = 'hex7'): Promise<void> {
    if (this.screenWidthVp <= 0) return;
    this.pushUndoState();

    const groupId = generateKeyId();
    const keySize = 52;
    const keyHeight = Math.round(keySize * 0.866);
    const gap = 4;

    const W = this.screenWidthVp;
    const H = this.screenHeightVp;
    const centerX = W / 2;
    const centerY = H / 2;

    // 计算偏移量
    const dx34 = (keySize + gap) * 0.75;
    const dy12 = (keyHeight + gap) / 2;
    const dyFull = keyHeight + gap;

    // 根据布局生成 (label, dx, dy) 数组
    let cells: Array<[string, number, number]> = [];

    // 同行水平间距（平顶六边形同行中心距 = 宽 + gap）
    const dxRow = keySize + gap;

    if (layout === 'row3') {
      // 横排3键（蜂窝交错）：左右键与中键交错 dy12，水平间距 dx34
      cells = [
        ['1', -dx34, dy12],
        ['2', 0, 0],
        ['3', dx34, dy12],
      ];
    } else if (layout === 'grid2x3') {
      // 2行交错排列（蜂窝紧密5键）：2-1-2 菱形
      cells = [
        // 上排2个
        ['1', -dx34, -dy12],
        ['2', dx34, -dy12],
        // 中心1个
        ['3', 0, 0],
        // 下排2个
        ['4', -dx34, dy12],
        ['5', dx34, dy12],
      ];
    } else {
      // hex7: 1中心 + 6环绕
      cells = [
        ['●', 0, 0],
        ['1', dx34, -dy12],
        ['2', dx34, dy12],
        ['3', 0, dyFull],
        ['4', -dx34, dy12],
        ['5', -dx34, -dy12],
        ['6', 0, -dyFull],
      ];
    }

    const newKeys: CustomKeyDef[] = this.keys.slice();

    for (let i = 0; i < cells.length; i++) {
      const label = cells[i][0];
      const dx = cells[i][1];
      const dy = cells[i][2];

      newKeys.push(createDefaultKeyDef({
        label: label,
        action: { type: 'keyboard', vk: 0 },
        xPercent: (centerX + dx) / W,
        yPercent: (centerY + dy) / H,
        shape: 'hexagon',
        width: keySize,
        height: keyHeight,
        bgColor: '#3050C080',
        pressedColor: '#8050C080',
        textColor: '#E0FFFFFF',
        fontSize: 13,
        borderRadius: 0,
        groupId: groupId,
      }));
    }

    this.keys = newKeys;
    await CustomKeyStore.saveKeys(this.keys);
    this.showAddPanel = false;

    const countMap: Record<string, number> = { 'hex7': 7, 'row3': 3, 'grid2x3': 5 };
    const count = countMap[layout] ?? cells.length;
    ToastQueue.show({ message: Str.get($r('app.string.keys_honeycomb_added'), count), duration: 1500 });
  }

  /** 微调选中按键位置，单位 vp */
  private nudgeSelectedKey(dx: number, dy: number): void {
    const idx = this.keys.findIndex(k => k.id === this.selectedKeyId);
    if (idx === -1 || this.screenWidthVp <= 0) return;
    this.pushUndoState();
    const updated = this.toCustomMouseLookLayout(this.keys[idx]);
    updated.xPercent = Math.max(0, Math.min(1, updated.xPercent + dx / this.screenWidthVp));
    updated.yPercent = Math.max(0, Math.min(1, updated.yPercent + dy / this.screenHeightVp));
    const newKeys: CustomKeyDef[] = this.keys.slice();
    newKeys[idx] = updated;
    this.keys = newKeys;
    CustomKeyStore.saveKeys(this.keys);
  }

  private getSelectedKey(): CustomKeyDef | undefined {
    const key = this.keys.find(k => k.id === this.selectedKeyId);
    return key ? resolveMouseLookLayout(key, this.screenWidthVp, this.screenHeightVp) : undefined;
  }

  /** 拖动/缩放半屏区时，以当前可见布局切换到自由尺寸。 */
  private toCustomMouseLookLayout(key: CustomKeyDef): CustomKeyDef {
    const updated = cloneKeyDef(resolveMouseLookLayout(key, this.screenWidthVp, this.screenHeightVp));
    if (key.action.type === 'mouseLook') {
      const action = key.action as MouseLookAction;
      updated.action = { type: 'mouseLook', region: 'custom', sensitivity: action.sensitivity, invertY: action.invertY } as MouseLookAction;
    }
    return updated;
  }

  private updateMouseLookOptions(region: string, sensitivity: number, invertY: boolean): void {
    const key = this.getSelectedKey();
    if (!key || key.action.type !== 'mouseLook') return;
    this.pushUndoState();
    const updated = cloneKeyDef(key);
    updated.action = {
      type: 'mouseLook', region: region as 'leftHalf' | 'rightHalf' | 'custom', sensitivity: sensitivity, invertY: invertY,
    } as MouseLookAction;
    this.keys = this.keys.map((item: CustomKeyDef) => item.id === updated.id ? updated : item);
    CustomKeyStore.saveKeys(this.keys);
  }

  private updateSelectedKeyProp(prop: string, value: Object): void {
    const idx = this.keys.findIndex(k => k.id === this.selectedKeyId);
    if (idx === -1) return;
    this.pushUndoState();
    const updated = prop === 'width' || prop === 'height'
      ? this.toCustomMouseLookLayout(this.keys[idx]) : cloneKeyDef(this.keys[idx]);
    switch (prop) {
      case 'width': updated.width = value as number; break;
      case 'height': updated.height = value as number; break;
      case 'opacity': updated.opacity = value as number; break;
      case 'fontSize': updated.fontSize = value as number; break;
      case 'borderRadius': updated.borderRadius = value as number; break;
      case 'behavior': updated.behavior = value as KeyBehavior; break;
      case 'shape': updated.shape = value as KeyShape; break;
      case 'label': updated.label = value as string; break;
      case 'bgColor': updated.bgColor = value as string; break;
      case 'textColor': updated.textColor = value as string; break;
      case 'pressedColor': updated.pressedColor = value as string; break;
      case 'haptic': updated.haptic = value as string; break;
      case 'layer': updated.layer = value as number; break;
      case 'borderWidth': updated.borderWidth = value as number; break;
      case 'icon': updated.icon = (value as string) || undefined; break;
      case 'action': updated.action = value as KeyAction; break;
      default: break;
    }
    const newKeys: CustomKeyDef[] = this.keys.slice();
    newKeys[idx] = updated;
    this.keys = newKeys;
    CustomKeyStore.saveKeys(this.keys);
  }

  // ── AI 推荐 ──

  private async requestAiRecommendation(): Promise<void> {
    const gameName = this.aiGameInput.trim();
    if (!gameName || this.aiLoading) return;

    this.aiLoading = true;
    this.aiError = '';
    this.aiPreviewKeys = [];
    this.aiDescription = '';
    this.aiElapsedSec = 0;
    this.aiTerminalLogs = [`> ai-layout-engine --game "${gameName}"`];

    // 终端虚拟日志
    const fakeLogs: string[] = [
      Str.get($r('app.string.keys_log_init')),
      Str.get($r('app.string.keys_log_tls')),
      Str.get($r('app.string.keys_log_db')),
      Str.get($r('app.string.keys_log_match'), gameName),
      Str.get($r('app.string.keys_log_scan')),
      Str.get($r('app.string.keys_log_screen')),
      Str.get($r('app.string.keys_log_graph')),
      Str.get($r('app.string.keys_log_plan')),
      Str.get($r('app.string.keys_log_spacing')),
      Str.get($r('app.string.keys_log_touch')),
      Str.get($r('app.string.keys_log_wait')),
      Str.get($r('app.string.keys_log_tokens')),
      Str.get($r('app.string.keys_log_json')),
    ];
    let logIdx = 0;
    this.aiLoadingTimer = setInterval(() => {
      this.aiElapsedSec++;
      if (logIdx < fakeLogs.length) {
        this.aiTerminalLogs = [...this.aiTerminalLogs, fakeLogs[logIdx]];
        logIdx++;
      }
    }, 1000) as number;

    try {
      const result = await this.onAiRecommend(gameName);
      this.aiTerminalLogs = [...this.aiTerminalLogs, Str.get($r('app.string.keys_log_done'), result.keys.length)];
      this.aiPreviewKeys = result.keys;
      this.aiDescription = result.description;
      if (result.keys.length === 0) {
        this.aiError = Str.get($r('app.string.keys_ai_empty'));
      }
    } catch (err) {
      const msg = (err as Error).message ?? '';
      const detail = msg || Str.get($r('app.string.keys_unknown_error'));
      this.aiTerminalLogs = [...this.aiTerminalLogs, `[err]  ${detail} ✗`];
      if (msg.includes('SyntaxError') || msg.includes('JSON')) {
        this.aiError = Str.get($r('app.string.keys_ai_bad_format'));
      } else if (msg.includes('timed out') || msg.includes('timeout') || msg.includes('ETIMEDOUT')) {
        this.aiError = Str.get($r('app.string.keys_ai_timeout'));
      } else if (msg.includes('connect') || msg.includes('ECONNREFUSED') || msg.includes('network')) {
        this.aiError = Str.get($r('app.string.keys_ai_no_connection'));
      } else if (msg) {
        this.aiError = msg;
      } else {
        this.aiError = Str.get($r('app.string.keys_ai_unknown_error'));
      }
    } finally {
      clearInterval(this.aiLoadingTimer);
      this.aiLoadingTimer = 0;
      this.aiLoading = false;
    }
  }

  private async applyAiKeys(replace: boolean): Promise<void> {
    if (this.aiPreviewKeys.length === 0) return;

    this.pushUndoState();
    const appendCount = this.aiPreviewKeys.length;

    if (replace) {
      // 替换模式：清空现有按键
      this.keys = this.aiPreviewKeys.slice();
    } else {
      // 追加模式：合并
      const merged = this.keys.slice();
      for (const key of this.aiPreviewKeys) {
        merged.push(key);
      }
      this.keys = merged;
    }

    await CustomKeyStore.saveKeys(this.keys);

    // 替换模式下自动将当前配置命名为游戏名
    let toastMsg: string;
    if (replace && this.aiGameInput.trim()) {
      const gameName = this.aiGameInput.trim();
      const currentName = await CustomKeyStore.getActiveProfileName();
      if (currentName !== gameName) {
        try {
          await CustomKeyStore.renameProfile(currentName, gameName);
          toastMsg = Str.get($r('app.string.keys_ai_applied_named'), gameName);
        } catch (_) {
          toastMsg = Str.get($r('app.string.keys_ai_applied'));
        }
      } else {
        toastMsg = Str.get($r('app.string.keys_ai_applied'));
      }
    } else {
      toastMsg = Str.get($r('app.string.keys_ai_appended'), appendCount);
    }

    this.showAiPanel = false;
    this.aiPreviewKeys = [];
    this.aiDescription = '';

    ToastQueue.show({ message: toastMsg, duration: 2000 });
  }

  enterEditMode(): void {
    this.editMode = true;
    this.selectedKeyId = '';
    this.showAddPanel = false;
    this.showPropertyPanel = false;
    this.showSharePanel = false;
    this.showThemePanel = false;
    this.showProfilePanel = false;
    this.showAiPanel = false;
    this.undoStack = [];
    this.redoStack = [];
    this.canUndo = false;
    this.canRedo = false;
    this.onEditModeChanged(true);
    ToastQueue.show({
      message: Str.get($r('app.string.keys_edit_hint')),
      duration: 2500,
    });
  }

  private async exitEditMode(): Promise<void> {
    this.editMode = false;
    this.selectedKeyId = '';
    this.showAddPanel = false;
    this.showPropertyPanel = false;
    this.showSharePanel = false;
    this.showThemePanel = false;
    this.showProfilePanel = false;
    this.showAiPanel = false;
    await CustomKeyStore.saveKeys(this.keys);
    this.onEditModeChanged(false);
  }

  async reloadKeys(): Promise<void> {
    this.resetCustomInputs();
    this.keys = await CustomKeyStore.getKeys();
  }

  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  // 智能配色
  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  /** 将配色主题应用到所有按键 */
  private async applyThemeToAllKeys(theme: ColorTheme): Promise<void> {
    if (this.keys.length === 0) return;
    this.pushUndoState();
    const newKeys: CustomKeyDef[] = this.keys.map((k: CustomKeyDef): CustomKeyDef => {
      const updated = cloneKeyDef(k);
      updated.bgColor = theme.bgColor;
      updated.textColor = theme.textColor;
      updated.pressedColor = theme.pressedColor;
      updated.normalColor = theme.normalColor;
      return updated;
    });
    this.keys = newKeys;
    await CustomKeyStore.saveKeys(this.keys);
    this.showThemePanel = false;
    ToastQueue.show({ message: Str.get($r('app.string.keys_theme_applied'), Str.get(theme.name)), duration: 1500 });
  }

  /**
   * 从当前屏幕截图提取主色调，生成智能配色方案
   * 使用 window.snapshot() 获取窗口截图，然后采样像素提取主色
   */
  private async extractColorsFromScreen(): Promise<void> {
    this.themeExtracting = true;
    this.extractedAccentColor = '';

    // ── 步骤1：隐藏覆盖层 UI，等一帧让渲染生效 ──
    this.showThemePanel = false;
    this.hidingForCapture = true;
    await new Promise<void>((resolve) => setTimeout(resolve, 150));

    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const win = await window.getLastWindow(context);
      const pixelMap = await win.snapshot();

      // ── 步骤2：截图完成后立刻恢复 UI 显示 ──
      this.hidingForCapture = false;
      this.showThemePanel = true;

      const info = await pixelMap.getImageInfo();
      const width = info.size.width;
      const height = info.size.height;

      // 采样区域：聚焦中心 60% 区域
      const startX = Math.floor(width * 0.2);
      const endX = Math.floor(width * 0.8);
      const startY = Math.floor(height * 0.15);
      const endY = Math.floor(height * 0.75);
      const sampleCount = 300;

      // 读取整图像素
      const bufferSize = width * height * 4; // RGBA
      const buffer = new ArrayBuffer(bufferSize);
      await pixelMap.readPixelsToBuffer(buffer);
      const view = new Uint8Array(buffer);
      pixelMap.release();

      // 随机采样像素，过滤接近纯黑的点
      const samples: RGBPixel[] = [];
      for (let i = 0; i < sampleCount; i++) {
        const sx = startX + Math.floor(Math.random() * (endX - startX));
        const sy = startY + Math.floor(Math.random() * (endY - startY));
        const offset = (sy * width + sx) * 4;
        if (offset + 3 < view.length) {
          const r = view[offset];
          const g = view[offset + 1];
          const b = view[offset + 2];
          if (r + g + b > 30) {
            const pixel: RGBPixel = { r: r, g: g, b: b };
            samples.push(pixel);
          }
        }
      }

      if (samples.length < 10) {
        ToastQueue.show({ message: Str.get($r('app.string.keys_too_dark')), duration: 2000 });
        this.themeExtracting = false;
        return;
      }

      // ── 步骤3：K-means++ 聚类提取主色调 ──
      const clusters = kMeansPlusPlus(samples, 5);
      const accent = pickAccentFromClusters(clusters, samples.length);
      const accentHex = toHexARGB(255, accent.r, accent.g, accent.b);

      // ── 步骤4：科幻扫描线动画 ──
      this.captureAnimColor = accentHex;
      this.scanLineY = 0;
      this.scanTintOpacity = 0;
      this.scanLabelOpacity = 0;
      this.scanFlashOpacity = 0;
      this.captureAnimActive = true;

      // 阶段1：扫描线从上往下扫（0→600ms）
      this.getUIContext().animateTo({ duration: 600, curve: Curve.Linear }, () => {
        this.scanLineY = 100;
      });
      // 扫过区域同步染色
      this.getUIContext().animateTo({ duration: 600, curve: Curve.EaseIn }, () => {
        this.scanTintOpacity = 0.3;
      });

      // 动画播放期间同时应用主题
      this.extractedAccentColor = accentHex;
      const theme = generateThemeFromAccent(accent.r, accent.g, accent.b);
      await this.applyThemeToAllKeys(theme);

      // 阶段2：扫描完成 → 全屏闪烁 + 标签淡入（600ms后）
      this.captureAnimTimers.push(setTimeout(() => {
        // 闪光
        this.getUIContext().animateTo({ duration: 150, curve: Curve.EaseOut }, () => {
          this.scanFlashOpacity = 0.25;
        });
        this.captureAnimTimers.push(setTimeout(() => {
          this.getUIContext().animateTo({ duration: 300, curve: Curve.EaseIn }, () => {
            this.scanFlashOpacity = 0;
          });
        }, 150));
        // 标签淡入
        this.getUIContext().animateTo({ duration: 300, curve: Curve.EaseInOut }, () => {
          this.scanLabelOpacity = 1;
        });
      }, 600));

      // 阶段3：整体淡出（1200ms后开始）
      this.captureAnimTimers.push(setTimeout(() => {
        this.getUIContext().animateTo({ duration: 400, curve: Curve.EaseIn }, () => {
          this.scanTintOpacity = 0;
          this.scanLabelOpacity = 0;
        });
        this.captureAnimTimers.push(setTimeout(() => { this.captureAnimActive = false; }, 450));
      }, 1200));
    } catch (e) {
      this.hidingForCapture = false;
      this.showThemePanel = true;
      Logger.error('CustomKeyOverlay', '[CustomKeyOverlay] 屏幕取色失败:', JSON.stringify(e));
      ToastQueue.show({ message: Str.get($r('app.string.keys_sample_failed')), duration: 2000 });
    }
    this.themeExtracting = false;
  }

  private getSelectedCategoryPresets(): KeyPreset[] {
    if (this.addPanelCategoryIdx >= 0 && this.addPanelCategoryIdx < this.presetCategories.length) {
      return this.presetCategories[this.addPanelCategoryIdx].presets;
    }
    return [];
  }

  /** 当前选中的分类是否为"按键组" */
  private isGroupCategory(): boolean {
    if (this.addPanelCategoryIdx >= 0 && this.addPanelCategoryIdx < this.presetCategories.length) {
      return this.presetCategories[this.addPanelCategoryIdx].id === KeyPresetCategoryIds.KEY_GROUP;
    }
    return false;
  }

  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  // 配置档案切换
  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  /** 打开配置档案面板 */
  private async openProfilePanel(): Promise<void> {
    this.profileNames = await CustomKeyStore.getProfileNames();
    this.activeProfileName = await CustomKeyStore.getActiveProfileName();
    this.showProfilePanel = true;
  }

  /** 切换到指定配置 */
  private async switchToProfile(name: string): Promise<void> {
    if (name === this.activeProfileName) return;
    // 先保存当前配置
    await CustomKeyStore.saveKeys(this.keys);
    // 切换
    const profile = await CustomKeyStore.switchProfile(name);
    if (profile) {
      this.activeProfileName = name;
      this.keys = profile.keys;
      this.selectedKeyId = '';
      this.undoStack = [];
      this.redoStack = [];
      this.canUndo = false;
      this.canRedo = false;
      this.onProfileSwitched();
      ToastQueue.show({ message: Str.get($r('app.string.keys_switched_to'), name), duration: 1500 });
    }
  }

  /** 新建空配置 */
  private async createNewProfile(): Promise<void> {
    // 生成不重复的名称
    let idx = this.profileNames.length + 1;
    let name = Str.get($r('app.string.keys_profile_n'), idx);
    while (this.profileNames.indexOf(name) >= 0) {
      idx++;
      name = Str.get($r('app.string.keys_profile_n'), idx);
    }
    await CustomKeyStore.saveKeys(this.keys);
    const profile = await CustomKeyStore.createProfile(name);
    if (profile) {
      this.profileNames = await CustomKeyStore.getProfileNames();
      this.activeProfileName = name;
      this.keys = profile.keys;
      this.selectedKeyId = '';
      this.undoStack = [];
      this.redoStack = [];
      this.canUndo = false;
      this.canRedo = false;
      this.onProfileSwitched();
      ToastQueue.show({ message: Str.get($r('app.string.keys_profile_created'), name), duration: 1500 });
    }
  }

  /** 复制当前配置 */
  private async duplicateCurrentProfile(): Promise<void> {
    let idx = 1;
    let name = Str.get($r('app.string.keys_profile_copy'), this.activeProfileName);
    while (this.profileNames.indexOf(name) >= 0) {
      idx++;
      name = Str.get($r('app.string.keys_profile_copy_n'), this.activeProfileName, idx);
    }
    await CustomKeyStore.saveKeys(this.keys);
    const profile = await CustomKeyStore.duplicateProfile(name);
    if (profile) {
      this.profileNames = await CustomKeyStore.getProfileNames();
      this.activeProfileName = name;
      this.keys = profile.keys;
      this.selectedKeyId = '';
      this.undoStack = [];
      this.redoStack = [];
      this.canUndo = false;
      this.canRedo = false;
      this.onProfileSwitched();
      ToastQueue.show({ message: Str.get($r('app.string.keys_profile_copied_as'), name), duration: 1500 });
    }
  }

  /** 删除指定配置 */
  private async deleteProfileByName(name: string): Promise<void> {
    if (this.profileNames.length <= 1) {
      ToastQueue.show({ message: Str.get($r('app.string.keys_profile_keep_one')), duration: 1500 });
      return;
    }
    const ok = await CustomKeyStore.deleteProfile(name);
    if (ok) {
      this.profileNames = await CustomKeyStore.getProfileNames();
      this.activeProfileName = await CustomKeyStore.getActiveProfileName();
      this.keys = await CustomKeyStore.getKeys();
      this.selectedKeyId = '';
      this.undoStack = [];
      this.redoStack = [];
      this.canUndo = false;
      this.canRedo = false;
      this.onProfileSwitched();
      ToastQueue.show({ message: Str.get($r('app.string.keys_profile_deleted'), name), duration: 1500 });
    }
  }

  private async commitProfileRename(): Promise<void> {
    const oldName = this.editingProfileName;
    const newName = this.editingProfileNewName.trim();
    this.editingProfileName = '';
    this.editingProfileNewName = '';
    if (!newName || newName === oldName) return;
    if (this.profileNames.includes(newName)) {
      ToastQueue.show({ message: Str.get($r('app.string.keys_profile_exists')), duration: 1500 });
      return;
    }
    const ok = await CustomKeyStore.renameProfile(oldName, newName);
    if (ok) {
      this.profileNames = await CustomKeyStore.getProfileNames();
      this.activeProfileName = await CustomKeyStore.getActiveProfileName();
    }
  }

  /** 循环切换到下一个配置（SpecialAction 使用） */
  async cycleNextProfile(): Promise<void> {
    const names = await CustomKeyStore.getProfileNames();
    if (names.length <= 1) {
      ToastQueue.show({ message: Str.get($r('app.string.keys_profile_only_one')), duration: 1500 });
      return;
    }
    const currentName = await CustomKeyStore.getActiveProfileName();
    const currentIdx = names.indexOf(currentName);
    const nextIdx = (currentIdx + 1) % names.length;
    await this.switchToProfile(names[nextIdx]);
  }

  @Builder
  ProfilePanel() {
    Column() {
      // 遮罩层
      Column()
        .width('100%')
        .layoutWeight(1)
        .backgroundColor('#40000000')
        .onClick(() => { this.editingProfileName = ''; this.showProfilePanel = false; })

      // 底部面板
      Column({ space: 12 }) {
        // 标题行
        Row() {
          Text(Str.get($r('app.string.keys_profiles_title')))
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(OV_TEXT_BRIGHT)
          Blank()
          Text('✕')
            .fontSize(18)
            .fontColor(OV_TEXT_DIM)
            .onClick(() => { this.editingProfileName = ''; this.showProfilePanel = false; })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 16, bottom: 4 })

        // 配置列表 — 水平胶囊
        Scroll() {
          Row({ space: 8 }) {
            ForEach(this.profileNames, (name: string) => {
              Row() {
                if (this.editingProfileName === name) {
                  TextInput({ text: this.editingProfileNewName })
                    .fontSize(OV_FONT_MD)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(OV_TEXT_WHITE)
                    .caretColor(OV_TEXT_WHITE)
                    .backgroundColor(Color.Transparent)
                    .padding(0)
                    .borderRadius(0)
                    .height(28)
                    .width(80)
                    .onChange((val: string) => { this.editingProfileNewName = val; })
                    .onSubmit(() => { this.commitProfileRename(); })
                } else {
                  Text(name)
                    .fontSize(OV_FONT_MD)
                    .fontWeight(name === this.activeProfileName ? FontWeight.Bold : FontWeight.Medium)
                    .fontColor(name === this.activeProfileName ? OV_TEXT_WHITE : OV_TEXT_MEDIUM)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }
              .height(36)
              .padding({ left: 16, right: 16 })
              .borderRadius(18)
              .backgroundColor(name === this.activeProfileName ? OV_ACCENT_BLUE : '#20FFFFFF')
              .border({ width: 1, color: this.editingProfileName === name ? '#80FFFF00' : (name === this.activeProfileName ? OV_BLUE_50 : '#15FFFFFF') })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => {
                if (this.editingProfileName) {
                  this.commitProfileRename();
                } else {
                  this.switchToProfile(name);
                }
              })
              .gesture(
                LongPressGesture({ repeat: false, duration: 600 })
                  .onAction(() => {
                    if (this.editingProfileName) return;
                    if (name === this.activeProfileName) {
                      // 长按当前配置 → 重命名
                      this.editingProfileName = name;
                      this.editingProfileNewName = name;
                    } else if (this.profileNames.length > 1) {
                      this.deleteProfileByName(name);
                    }
                  })
              )
            }, (name: string) => `${name}_${this.editingProfileName === name ? 'edit' : 'show'}`)
          }
          .padding({ left: 20, right: 20 })
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .width('100%')

        // 操作按钮行
        Row({ space: 10 }) {
          Row({ space: 4 }) {
            Text('+')
              .fontSize(16).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
            Text(Str.get($r('app.string.keys_profile_new')))
              .fontSize(OV_FONT_MD).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 12, right: 14 })
          .borderRadius(16).backgroundColor('#50C080')
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.createNewProfile(); })

          Row({ space: 4 }) {
            Image($r('app.media.ic_copy'))
              .width(14).height(14).fillColor(OV_TEXT_WHITE)
            Text(Str.get($r('app.string.keys_profile_duplicate')))
              .fontSize(OV_FONT_MD).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
          }
          .height(32).padding({ left: 12, right: 14 })
          .borderRadius(16).backgroundColor('#8070A0')
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => { this.duplicateCurrentProfile(); })
        }
        .width('100%')
        .padding({ left: 20, right: 20, bottom: 16 })

        // 提示
        Text(Str.get($r('app.string.keys_profile_hint')))
          .fontSize(OV_FONT_SM)
          .fontColor(OV_TEXT_DIM)
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ bottom: 12 })
      }
      .width('100%')
      .backgroundColor('#E6191925')
      .backdropBlur(40)
      .borderRadius({ topLeft: 20, topRight: 20 })
      .border({ width: { top: 1 }, color: '#20FFFFFF' })
    }
    .width('100%')
    .height('100%')
  }

  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  // 二维码分享
  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  /** 打开分享面板并生成二维码 */
  private async openSharePanel(): Promise<void> {
    this.showSharePanel = true;
    this.showImportConfirm = false;
    this.qrLoading = true;
    this.qrTooLarge = false;
    this.qrError = '';
    this.qrPixelMap = undefined;

    const profileName = await CustomKeyStore.getActiveProfileName();
    // 使用压缩序列化，QR 数据量减少 50-70%
    const compressed = await QrShareService.serializeCompressed(profileName, this.keys);
    this.qrDataLen = compressed.length;
    // 剪贴板仍使用未压缩 JSON（方便人工阅读/编辑）
    const rawJson = QrShareService.serializeJson(profileName, this.keys);
    this.shareJson = rawJson;

    if (!QrShareService.canFitInQr(compressed)) {
      this.qrTooLarge = true;
      this.qrLoading = false;
      return;
    }

    const result = await QrShareService.generateQrCode(compressed, 600);
    if (result.pixelMap) {
      this.qrPixelMap = result.pixelMap;
    } else {
      this.qrError = result.error ?? Str.get($r('app.string.keys_unknown_error'));
    }
    this.qrLoading = false;
  }

  /** 复制配置 JSON 到剪贴板 */
  private async copyToClipboard(): Promise<void> {
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.shareJson);
      const sysBoard = pasteboard.getSystemPasteboard();
      await sysBoard.setData(pasteData);
      ToastQueue.show({ message: Str.get($r('app.string.keys_copied')), duration: 1500 });
    } catch (_e) {
      ToastQueue.show({ message: Str.get($r('app.string.keys_copy_failed')), duration: 1500 });
    }
  }

  /** 通过系统分享面板分享美化卡片（含二维码 + 标题） */
  private async shareToFriend(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const profileName = await CustomKeyStore.getActiveProfileName();
      const keyCount = this.keys.length;
      const qrPixel = this.qrPixelMap;

      // 先关闭自身面板，避免与系统分享面板冲突
      this.showSharePanel = false;

      let shareData: systemShare.SharedData;

      if (qrPixel) {
        // 用 componentSnapshot 渲染美化卡片（改走 UIContext 作用域 API）
        const cardPixelMap = await UI.get().getComponentSnapshot().createFromBuilder((): void => {
          this.ShareCardBuilder(qrPixel, profileName, keyCount);
        }, 300, true);

        const tempPath = context.tempDir + '/vv_share_card.png';
        const packer = image.createImagePacker();
        const buf = await packer.packToData(cardPixelMap, { format: 'image/png', quality: 100 });
        packer.release();
        const file = fileIo.openSync(tempPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        fileIo.writeSync(file.fd, buf);
        fileIo.closeSync(file.fd);

        shareData = new systemShare.SharedData({
          utd: 'general.png',
          uri: fileUri.getUriFromPath(tempPath),
          title: `${APP_NAME} · ${profileName}`,
          description: Str.get($r('app.string.keys_share_desc'), keyCount),
        });
      } else {
        // 无二维码：分享文本
        shareData = new systemShare.SharedData({
          utd: 'general.plain-text',
          content: this.shareJson,
          title: `${APP_NAME} · ${profileName}`,
        });
      }

      const controller = new systemShare.ShareController(shareData);
      await controller.show(context, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DEFAULT,
      });
    } catch (e) {
      Logger.error('CustomKeyOverlay', '[CustomKeyOverlay] 分享失败:', JSON.stringify(e));
      ToastQueue.show({ message: Str.get($r('app.string.keys_share_failed')), duration: 1500 });
    }
  }

  @SuppressWarnings({ rules: [SuppressWarningsType.COMPATIBILITY] })
  @Builder
  ShareCardBuilder(qrPixel: image.PixelMap, profileName: string, keyCount: number) {
    Stack() {
      // ── 装饰背景层 ──
      // 主渐变背景
      Column()
        .width('100%').height('100%')
        .linearGradient({
          angle: 135,
          colors: [['#FF0F1628', 0], ['#FF162040', 0.35], ['#FF1A1040', 0.65], ['#FF10101E', 1]],
        })

      // 右上角装饰光晕
      Circle()
        .width(180).height(180)
        .fill('#00000000')
        .radialGradient({
          center: [90, 90],
          radius: 90,
          colors: [['#18A8D8EA', 0], ['#00A8D8EA', 1]],
        })
        .position({ right: -40, top: -40 })

      // 左下角装饰光晕
      Circle()
        .width(140).height(140)
        .fill('#00000000')
        .radialGradient({
          center: [70, 70],
          radius: 70,
          colors: [['#128060C0', 0], ['#008060C0', 1]],
        })
        .position({ left: -30, bottom: -30 })

      // ── 内容层 ──
      Column() {
        // 顶部品牌区
        Row({ space: 10 }) {
          Image($r('app.media.app_icon'))
            .width(36).height(36)
            .borderRadius(8)
          Column({ space: 2 }) {
            Text(APP_NAME)
              .fontSize(18).fontColor('#FFA8D8EA').fontWeight(FontWeight.Bold)
            Text(Str.get($r('app.string.keys_share_card_title')))
              .fontSize(11).fontColor('#80FFFFFF')
          }
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: 24, right: 24, top: 24, bottom: 16 })

        // 二维码区域 — 带渐变边框和内阴影效果
        Stack() {
          // 外层渐变边框
          Column()
            .width(244).height(244)
            .borderRadius(18)
            .linearGradient({
              angle: 135,
              colors: [['#40A8D8EA', 0], ['#208060C0', 0.5], ['#30A8D8EA', 1]],
            })

          // 白色内容区
          Column() {
            Image(qrPixel)
              .width(200).height(200)
              .objectFit(ImageFit.Contain)
          }
          .width(236).height(236)
          .justifyContent(FlexAlign.Center)
          .backgroundColor('#FFFFFFFF')
          .borderRadius(16)
        }
        .alignContent(Alignment.Center)

        // 配置名称 + 按键数
        Column({ space: 6 }) {
          Text(profileName)
            .fontSize(16).fontColor('#FFFFFFFF').fontWeight(FontWeight.Bold)
            .textAlign(TextAlign.Center)
          Row({ space: 6 }) {
            Text(`${keyCount}`)
              .fontSize(13).fontColor('#FFA8D8EA').fontWeight(FontWeight.Bold)
            Text(Str.get($r('app.string.keys_keys_unit')))
              .fontSize(12).fontColor('#99A8D8EA')
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 16, bottom: 14 })

        // 底部提示
        Divider().color('#20A8D8EA').width('60%')
        Text(Str.get($r('app.string.keys_share_card_hint'), APP_NAME))
          .fontSize(11).fontColor('#60FFFFFF')
          .textAlign(TextAlign.Center)
          .padding({ top: 10, bottom: 24 })
      }
    }
    .width(320)
    .height(420)
    .borderRadius(20)
    .border({ width: 1, color: '#25A8D8EA' })
    .clip(true)
  }

  /** 从剪贴板粘贴导入 */
  private async ensureClipboardReadPermissionGranted(): Promise<boolean> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const atManager = abilityAccessCtrl.createAtManager();
      const bundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
      );
      const tokenId = bundleInfo.appInfo.accessTokenId;
      const permission: Permissions = 'ohos.permission.READ_PASTEBOARD';

      let granted = atManager.checkAccessTokenSync(tokenId, permission) ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;

      if (!granted) {
        const result = await atManager.requestPermissionsFromUser(context, [permission]);
        granted = result.authResults.length > 0 &&
          result.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      }

      return granted;
    } catch (error) {
      Logger.error('CustomKeyOverlay', '[CustomKeyOverlay] 检查剪贴板权限失败:', JSON.stringify(error));
      return false;
    }
  }

  @SuppressWarnings({ rules: [SuppressWarningsType.PERMISSION] })
  private async pasteFromClipboard(): Promise<void> {
    try {
      const granted = await this.ensureClipboardReadPermissionGranted();
      if (!granted) {
        ToastQueue.show({ message: Str.get($r('app.string.keys_clipboard_denied')), duration: 1500 });
        return;
      }

      const sysBoard = pasteboard.getSystemPasteboard();
      const pasteData = await sysBoard.getData();
      const text = pasteData.getPrimaryText();
      if (!text) {
        ToastQueue.show({ message: Str.get($r('app.string.keys_clipboard_empty')), duration: 1500 });
        return;
      }
      await this.handleImportJson(text);
    } catch (_e) {
      ToastQueue.show({ message: Str.get($r('app.string.keys_clipboard_failed')), duration: 1500 });
    }
  }

  /** 调用系统相机扫码导入 */
  private async scanAndImport(): Promise<void> {
    if (!QrShareService.isScanQrCodeSupported()) {
      ToastQueue.show({
        message: Str.get($r('app.string.keys_scan_use_clipboard'), QrShareService.getScanUnsupportedMessage()),
        duration: 2500
      });
      this.canScanQrCode = false;
      return;
    }

    const result = await QrShareService.scanQrCode();
    if (!result) {
      ToastQueue.show({ message: Str.get($r('app.string.keys_scan_canceled')), duration: 1500 });
      return;
    }
    await this.handleImportJson(result);
  }

  /** 解析 JSON 并显示导入确认（支持压缩和未压缩格式） */
  private async handleImportJson(json: string): Promise<void> {
    const parsed = await QrShareService.deserialize(json);
    if (!parsed) {
      ToastQueue.show({ message: Str.get($r('app.string.keys_invalid_data')), duration: 2000 });
      return;
    }
    this.importPreviewName = parsed[0];
    this.importPreviewKeys = parsed[1];
    this.importPreviewCount = parsed[1].length;
    this.showImportConfirm = true;
  }

  /** 执行替换导入 — 替换当前所有按键 */
  private async doImportReplace(): Promise<void> {
    this.pushUndoState();
    this.keys = this.importPreviewKeys;
    await CustomKeyStore.saveKeys(this.keys);
    this.showImportConfirm = false;
    this.showSharePanel = false;
    ToastQueue.show({
      message: Str.get($r('app.string.keys_imported'), this.importPreviewName, this.importPreviewCount),
      duration: 2000,
    });
  }

  /** 执行合并导入 — 追加到现有按键 */
  private async doImportMerge(): Promise<void> {
    this.pushUndoState();
    const merged = this.keys.slice();
    for (const k of this.importPreviewKeys) {
      merged.push(k);
    }
    this.keys = merged;
    await CustomKeyStore.saveKeys(this.keys);
    this.showImportConfirm = false;
    this.showSharePanel = false;
    ToastQueue.show({
      message: Str.get($r('app.string.keys_merged'), this.importPreviewCount),
      duration: 2000,
    });
  }

  @Builder
  EmptyStateGuide() {
    Column({ space: 12 }) {
      Image($r('app.media.ic_game_controller'))
        .width(36).height(36).fillColor(OV_TEXT_WHITE)
      Text(Str.get($r('app.string.keys_empty_title')))
        .fontSize(15).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
      Text(Str.get($r('app.string.keys_empty_desc')))
        .fontSize(12).fontColor(OV_TEXT_DIM)
      Text(Str.get($r('app.string.keys_add_key')))
        .fontSize(14).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
        .padding({ left: 20, right: 20 }).height(36)
        .borderRadius(18).backgroundColor('#50C080')
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
        .onClick(() => { this.showAddPanel = true; })
    }
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.Transparent)
  }

  @Builder
  AlignmentGuides() {
    // 对齐辅助线 — 拖拽吸附时在对齐位置绘制蓝色参考线
    Stack() {
      if (this.alignGuideX >= 0) {
        Divider()
          .vertical(true)
          .strokeWidth(1)
          .color('#80A8D8EA')
          .height('100%')
          .position({ x: this.alignGuideX, y: 0 })
      }
      if (this.alignGuideY >= 0) {
        Divider()
          .vertical(false)
          .strokeWidth(1)
          .color('#80A8D8EA')
          .width('100%')
          .position({ x: 0, y: this.alignGuideY })
      }
    }
    .width('100%')
    .height('100%')
    .hitTestBehavior(HitTestMode.None)
  }

  @Builder
  ThemePanel() {
    Column() {
      // 标题栏
      Row() {
        Text(Str.get($r('app.string.keys_smart_colors'))).fontSize(16).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
        Blank()
        Text('✕').fontSize(14).fontColor('#99FFFFFF')
          .width(28).height(28).textAlign(TextAlign.Center)
          .borderRadius(14).backgroundColor(OV_BG_TRACK)
          .onClick(() => { this.showThemePanel = false; })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 8 })

      Scroll() {
        Column({ space: 12 }) {
          // ── 从画面取色 ──
          Column({ space: 8 }) {
            Text(Str.get($r('app.string.keys_sample_title')))
              .fontSize(13).fontColor(OV_TEXT_MEDIUM)
            Text(Str.get($r('app.string.keys_sample_desc')))
              .fontSize(11).fontColor(OV_TEXT_DIM)
            Row({ space: 12 }) {
              if (this.themeExtracting) {
                Row({ space: 8 }) {
                  LoadingProgress()
                    .width(16).height(16).color(OV_ACCENT_BLUE)
                  Text(Str.get($r('app.string.keys_sample_busy')))
                    .fontSize(12).fontColor(OV_TEXT_MEDIUM)
                }
              } else {
                Text(Str.get($r('app.string.keys_sample_button')))
                  .fontSize(13).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
                  .padding({ left: 16, right: 16 }).height(34)
                  .borderRadius(17).backgroundColor('#C07050')
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                  .onClick(() => { this.extractColorsFromScreen(); })
              }
              if (this.extractedAccentColor) {
                Row({ space: 6 }) {
                  Text('').width(20).height(20).borderRadius(10)
                    .backgroundColor(this.extractedAccentColor)
                    .border({ width: 1, color: '#40FFFFFF' })
                  Text(Str.get($r('app.string.keys_sample_last')))
                    .fontSize(11).fontColor(OV_TEXT_DIM)
                }
              }
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16 })

          Divider().color('#20FFFFFF').width('90%')

          // ── 预设主题 ──
          Column({ space: 8 }) {
            Text(Str.get($r('app.string.keys_theme_presets')))
              .fontSize(13).fontColor(OV_TEXT_MEDIUM)
              .padding({ left: 16 })

            Flex({ wrap: FlexWrap.Wrap,
              space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
              ForEach(COLOR_THEMES, (theme: ColorTheme) => {
                Column({ space: 4 }) {
                  // 预览色卡：模拟按键外观
                  Stack() {
                    Text('A')
                      .fontSize(13).fontColor(theme.textColor).fontWeight(FontWeight.Bold)
                      .textAlign(TextAlign.Center)
                  }
                  .width(40).height(40)
                  .borderRadius(8)
                  .backgroundColor(theme.bgColor)
                  .border({ width: 1, color: theme.normalColor })
                  .alignContent(Alignment.Center)

                  Text(theme.name)
                    .fontSize(10).fontColor(OV_TEXT_DIM)
                }
                .alignItems(HorizontalAlign.Center)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                .onClick(() => { this.applyThemeToAllKeys(theme); })
              })
            }
            .padding({ left: 16, right: 16 })
          }
          .width('100%')

          Divider().color('#20FFFFFF').width('90%')

          // ── 提示 ──
          Text(Str.get($r('app.string.keys_theme_hint')))
            .fontSize(11).fontColor(OV_TEXT_DIM)
            .padding({ left: 16, right: 16 })

          // 间距
          Row().height(8)
        }
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .constraintSize({ maxHeight: '45%' })
    .backgroundColor('#E01A1A2E')
    .backdropBlur(50)
    .borderRadius({ topLeft: 16, topRight: 16 })
    .border({ width: { top: 1, left: 1, right: 1 }, color: '#20FFFFFF' })
    .onTouch((event: TouchEvent) => { event.stopPropagation(); })
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM).animation({ duration: 200 }))
  }

  @Builder
  SharePanel() {
    Column() {
      // 标题栏
      Row() {
        Text(Str.get($r('app.string.keys_share_import'))).fontSize(16).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
        Blank()
        Text('✕').fontSize(14).fontColor('#99FFFFFF')
          .width(28).height(28).textAlign(TextAlign.Center)
          .borderRadius(14).backgroundColor(OV_BG_TRACK)
          .onClick(() => {
            this.showSharePanel = false;
            this.showImportConfirm = false;
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 8 })

      if (this.showImportConfirm) {
        // ── 导入确认视图 ──
        Column({ space: 12 }) {
          Text(Str.get($r('app.string.keys_import_profile'), this.importPreviewName))
            .fontSize(14).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
          Text(Str.get($r('app.string.keys_import_count'), this.importPreviewCount))
            .fontSize(13).fontColor(OV_TEXT_MEDIUM)

          Row({ space: 12 }) {
            Text(Str.get($r('app.string.keys_import_replace')))
              .fontSize(13).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
              .padding({ left: 16, right: 16 }).height(36)
              .borderRadius(18).backgroundColor('#D06060')
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.doImportReplace(); })
            Text(Str.get($r('app.string.keys_import_merge')))
              .fontSize(13).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
              .padding({ left: 16, right: 16 }).height(36)
              .borderRadius(18).backgroundColor('#50C080')
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.doImportMerge(); })
            Text(Str.get($r('app.string.keys_cancel')))
              .fontSize(13).fontColor(OV_TEXT_MEDIUM)
              .padding({ left: 16, right: 16 }).height(36)
              .borderRadius(18).backgroundColor(OV_BG_TRACK)
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.showImportConfirm = false; })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 16 })
      } else {
        // ── 分享 + 导入主视图 ──
        Scroll() {
          Row({ space: 16 }) {
            // 左侧：二维码
            Column({ space: 8 }) {
              Text(Str.get($r('app.string.keys_qr_title')))
                .fontSize(12).fontColor(OV_TEXT_MEDIUM)
              if (this.qrLoading) {
                LoadingProgress()
                  .width(120).height(120)
                  .color(OV_ACCENT_BLUE)
              } else if (this.qrTooLarge) {
                Column({ space: 4 }) {
                  Text('⚠')
                    .fontSize(28)
                  Text(Str.get($r('app.string.keys_qr_too_many')))
                    .fontSize(12).fontColor('#FFFFD700')
                  Text(Str.get($r('app.string.keys_qr_too_large')))
                    .fontSize(11).fontColor(OV_TEXT_DIM)
                  Text(Str.get($r('app.string.keys_qr_use_clipboard')))
                    .fontSize(11).fontColor(OV_TEXT_DIM)
                }
                .width(200).height(200)
                .justifyContent(FlexAlign.Center)
                .borderRadius(8).backgroundColor('#20FFFFFF')
                .border({ width: 1, color: '#30FFD700' })
              } else if (this.qrPixelMap) {
                Image(this.qrPixelMap)
                  .width(200).height(200)
                  .backgroundColor(Color.White)
                  .objectFit(ImageFit.Contain)
                  .interpolation(ImageInterpolation.None)
              } else {
                Column({ space: 4 }) {
                  Text('⚠')
                    .fontSize(28)
                  Text(Str.get($r('app.string.keys_qr_failed')))
                    .fontSize(11).fontColor(OV_TEXT_DIM)
                  Text(Str.get($r('app.string.keys_qr_use_clipboard')))
                    .fontSize(11).fontColor(OV_TEXT_DIM)
                  if (this.qrError) {
                    Text(this.qrError)
                      .fontSize(9).fontColor(OV_TEXT_SUBTLE)
                      .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }
                .width(200).height(200)
                .justifyContent(FlexAlign.Center)
                .borderRadius(8).backgroundColor('#20FFFFFF')
                .border({ width: 1, color: '#20FFFFFF' })
              }
              // 操作按钮
              Row({ space: 8 }) {
                Text(Str.get($r('app.string.keys_copy')))
                  .fontSize(12).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
                  .padding({ left: 10, right: 10 }).height(30)
                  .borderRadius(15).backgroundColor('#506080A0')
                  .border({ width: 1, color: '#306080A0' })
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                  .onClick(() => { this.copyToClipboard(); })
                Text(Str.get($r('app.string.keys_share')))
                  .fontSize(12).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
                  .padding({ left: 10, right: 10 }).height(30)
                  .borderRadius(15).backgroundColor('#5090B0')
                  .border({ width: 1, color: '#306090B0' })
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                  .onClick(() => { this.shareToFriend(); })
              }

              Text(Str.get($r('app.string.keys_qr_stats'), this.keys.length, this.qrDataLen))
                .fontSize(10).fontColor(OV_TEXT_DIM)
            }

            // 右侧：导入选项
            Column({ space: 10 }) {
              Text(Str.get($r('app.string.keys_import_title')))
                .fontSize(12).fontColor(OV_TEXT_MEDIUM)

              if (this.canScanQrCode) {
                Text(Str.get($r('app.string.keys_import_scan')))
                  .fontSize(13).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
                  .width(130).height(36).textAlign(TextAlign.Center)
                  .borderRadius(18).backgroundColor('#6098C0')
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                  .onClick(() => { this.scanAndImport(); })
              }

              Text(Str.get($r('app.string.keys_import_clipboard')))
                .fontSize(13).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
                .width(130).height(36).textAlign(TextAlign.Center)
                .borderRadius(18).backgroundColor('#7060A0')
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                .onClick(() => { this.pasteFromClipboard(); })

              Divider().color('#20FFFFFF').width(100).margin({ top: 4, bottom: 4 })

              if (this.canScanQrCode) {
                Text(Str.get($r('app.string.keys_import_scan_hint_1')))
                  .fontSize(10).fontColor(OV_TEXT_DIM)
                Text(Str.get($r('app.string.keys_import_scan_hint_2')))
                  .fontSize(10).fontColor(OV_TEXT_DIM)
              } else {
                Text(Str.get($r('app.string.keys_import_clip_hint_1')))
                  .fontSize(10).fontColor(OV_TEXT_DIM)
                Text(Str.get($r('app.string.keys_import_clip_hint_2')))
                  .fontSize(10).fontColor(OV_TEXT_DIM)
              }
            }
          }
          .padding({ left: 16, right: 16, top: 8, bottom: 16 })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .constraintSize({ maxHeight: '55%' })
    .backgroundColor('#E01A1A2E')
    .backdropBlur(50)
    .borderRadius({ topLeft: 16, topRight: 16 })
    .border({ width: { top: 1, left: 1, right: 1 }, color: '#20FFFFFF' })
    .onTouch((event: TouchEvent) => { event.stopPropagation(); })
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM).animation({ duration: 200 }))
  }

  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  // 缩放手柄
  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  private static readonly RESIZE_HANDLE_SIZE = 20;
  private static readonly MIN_KEY_SIZE = 24;
  private static readonly MAX_KEY_SIZE = 400;

  @Builder
  ResizeHandle() {
    if (this.getSelectedKey()) {
      Stack() {
        Text('⤡')
          .fontSize(12)
          .fontColor(Color.White)
          .textAlign(TextAlign.Center)
          .width('100%')
          .height('100%')
          .lineHeight(CustomKeyOverlay.RESIZE_HANDLE_SIZE)
      }
      .width(CustomKeyOverlay.RESIZE_HANDLE_SIZE)
      .height(CustomKeyOverlay.RESIZE_HANDLE_SIZE)
      .borderRadius(CustomKeyOverlay.RESIZE_HANDLE_SIZE / 2)
      .backgroundColor('#C0FF6040')
      .border({ width: 1, color: '#E0FFFFFF', style: BorderStyle.Solid })
      .shadow({ radius: 4, color: '#40000000', offsetY: 1 })
      .alignContent(Alignment.Center)
      .translate({ x: this.resizeDragDX, y: this.resizeDragDY })
      .position({
        x: this.getSelectedKey()!.xPercent * this.screenWidthVp
           + this.getSelectedKey()!.width / 2
           - CustomKeyOverlay.RESIZE_HANDLE_SIZE / 2,
        y: this.getSelectedKey()!.yPercent * this.screenHeightVp
           + this.getSelectedKey()!.height / 2
           - CustomKeyOverlay.RESIZE_HANDLE_SIZE / 2,
      })
      .hitTestBehavior(HitTestMode.Block)
      .onTouch((event: TouchEvent) => {
        event.stopPropagation();
        this.handleResizeTouch(event);
      })
    }
  }

  private handleResizeTouch(event: TouchEvent): void {
    const touch = event.touches[0];
    if (!touch) return;

    switch (event.type) {
      case TouchType.Down: {
        const sel = this.getSelectedKey();
        if (!sel) return;
        this.pushUndoState();
        this.resizeStartX = touch.windowX;
        this.resizeStartY = touch.windowY;
        this.resizeOrigWidth = sel.width;
        this.resizeOrigHeight = sel.height;
        this.resizing = true;
        this.resizeDragDX = 0;
        this.resizeDragDY = 0;
        break;
      }
      case TouchType.Move: {
        if (!this.resizing) return;
        const dx = touch.windowX - this.resizeStartX;
        const dy = touch.windowY - this.resizeStartY;
        this.resizeDragDX = dx;
        this.resizeDragDY = dy;
        // 实时预览：更新按键尺寸
        const minS = CustomKeyOverlay.MIN_KEY_SIZE;
        const isMouseLook = this.getSelectedKey()?.action.type === 'mouseLook';
        const maxW = isMouseLook ? this.screenWidthVp : CustomKeyOverlay.MAX_KEY_SIZE;
        const maxH = isMouseLook ? this.screenHeightVp : CustomKeyOverlay.MAX_KEY_SIZE;
        const newW = Math.max(minS, Math.min(maxW, this.resizeOrigWidth + dx));
        const newH = Math.max(minS, Math.min(maxH, this.resizeOrigHeight + dy));
        this.applyResize(newW, newH);
        break;
      }
      case TouchType.Up:
      case TouchType.Cancel: {
        if (this.resizing) {
          this.resizing = false;
          this.resizeDragDX = 0;
          this.resizeDragDY = 0;
          CustomKeyStore.saveKeys(this.keys);
        }
        break;
      }
    }
  }

  /** 直接更新选中按键的宽高（不推 undo，缩放结束时由 touch up 保存） */
  private applyResize(newWidth: number, newHeight: number): void {
    const idx = this.keys.findIndex(k => k.id === this.selectedKeyId);
    if (idx === -1) return;
    const updated = this.toCustomMouseLookLayout(this.keys[idx]);
    if (updated.shape === 'circle') {
      // 圆形按键：保持等比
      const s = Math.max(newWidth, newHeight);
      updated.width = s;
      updated.height = s;
    } else {
      updated.width = newWidth;
      updated.height = newHeight;
    }
    const newKeys: CustomKeyDef[] = this.keys.slice();
    newKeys[idx] = updated;
    this.keys = newKeys;
  }

  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
  // Builders: 面板
  // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  @Builder
  AddKeyPanel() {
    Column() {
      // 标题栏
      Row() {
        Text(Str.get($r('app.string.keys_add_key'))).fontSize(16).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
        Blank()
        Text('✕').fontSize(14).fontColor('#99FFFFFF')
          .width(28).height(28).textAlign(TextAlign.Center)
          .borderRadius(14).backgroundColor(OV_BG_TRACK)
          .onClick(() => { this.showAddPanel = false; })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 6 })

      // 水平分类标签
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.presetCategories, (category: KeyPresetCategory, index: number) => {
            Text(category.name)
              .fontSize(12)
              .fontColor(this.addPanelCategoryIdx === index ? OV_TEXT_WHITE : '#80FFFFFF')
              .fontWeight(this.addPanelCategoryIdx === index ? FontWeight.Bold : FontWeight.Normal)
              .padding({ left: 12, right: 12 })
              .height(30)
              .borderRadius(15)
              .backgroundColor(this.addPanelCategoryIdx === index ? '#50A8D8EA' : '#20FFFFFF')
              .border({
                width: 1,
                color: this.addPanelCategoryIdx === index ? '#60A8D8EA' : '#00000000',
              })
              .onClick(() => { this.addPanelCategoryIdx = index; })
          })
        }
        .padding({ left: 16, right: 16 })
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')
      .height(38)

      // 选中分类的按键网格
      Scroll() {
        Flex({ wrap: FlexWrap.Wrap,
          space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
          if (this.isGroupCategory()) {
            // "按键组" 分类：显示多种蜂窝排列模板
            Text(Str.get($r('app.string.keys_hex_row3')))
              .fontSize(12).fontColor(OV_TEXT_BRIGHT).fontWeight(FontWeight.Bold)
              .constraintSize({ minWidth: 42 })
              .padding({ left: 8, right: 8 })
              .height(36).textAlign(TextAlign.Center)
              .borderRadius(8).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.addHoneycombCluster('row3'); })

            Text(Str.get($r('app.string.keys_hex_honeycomb7')))
              .fontSize(12).fontColor(OV_TEXT_BRIGHT).fontWeight(FontWeight.Bold)
              .constraintSize({ minWidth: 42 })
              .padding({ left: 8, right: 8 })
              .height(36).textAlign(TextAlign.Center)
              .borderRadius(8).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.addHoneycombCluster('hex7'); })

            Text(Str.get($r('app.string.keys_hex_2rows')))
              .fontSize(12).fontColor(OV_TEXT_BRIGHT).fontWeight(FontWeight.Bold)
              .constraintSize({ minWidth: 42 })
              .padding({ left: 8, right: 8 })
              .height(36).textAlign(TextAlign.Center)
              .borderRadius(8).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.addHoneycombCluster('grid2x3'); })
          }
          ForEach(this.getSelectedCategoryPresets(), (preset: KeyPreset) => {
            Text(preset.label)
              .fontSize(12).fontColor(OV_TEXT_BRIGHT).fontWeight(FontWeight.Bold)
              .constraintSize({ minWidth: 42 })
              .padding({ left: 6, right: 6 })
              .height(36).textAlign(TextAlign.Center)
              .borderRadius(8).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.addKeyFromPreset(preset); })
          })


        }
        .padding({ left: 16, right: 16, top: 8, bottom: 16 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('40%')
    .backgroundColor('#E01A1A2E')
    .backdropBlur(50)
    .borderRadius({ topLeft: 16, topRight: 16 })
    .border({ width: { top: 1, left: 1, right: 1 }, color: '#20FFFFFF' })
    .onTouch((event: TouchEvent) => { event.stopPropagation(); })
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM).animation({ duration: 200 }))
  }

  @Builder
  AiPanel() {
    Column({ space: 8 }) {
      // 标题栏
      Row() {
        Text(Str.get($r('app.string.keys_ai_title'))).fontSize(16).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
        Blank()
        Text('✕').fontSize(14).fontColor('#99FFFFFF')
          .width(28).height(28).textAlign(TextAlign.Center)
          .borderRadius(14).backgroundColor(OV_BG_TRACK)
          .onClick(() => {
            this.showAiPanel = false;
            this.aiError = '';
            this.aiPreviewKeys = [];
            this.aiDescription = '';
            this.aiTerminalLogs = [];
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 0 })

      // 输入区
      Row({ space: 8 }) {
        TextInput({ placeholder: Str.get($r('app.string.keys_ai_placeholder')), text: this.aiGameInput })
          .layoutWeight(1)
          .height(36)
          .fontSize(13)
          .fontColor(OV_TEXT_WHITE)
          .placeholderColor('#60FFFFFF')
          .backgroundColor('#30FFFFFF')
          .borderRadius(18)
          .padding({ left: 14, right: 14 })
          .enabled(!this.aiLoading)
          .opacity(this.aiLoading ? 0.5 : 1)
          .onChange((value: string) => { this.aiGameInput = value; })
          .onSubmit(() => { this.requestAiRecommendation(); })

        Button(this.aiLoading ? '...' : Str.get($r('app.string.keys_ai_generate')))
          .height(36)
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .backgroundColor(this.aiLoading ? '#40FFFFFF' : '#9060D0')
          .borderRadius(18)
          .enabled(!this.aiLoading && this.aiGameInput.trim().length > 0)
          .onClick(() => { this.requestAiRecommendation(); })
      }
      .width('100%')
      .padding({ left: 16, right: 16 })

      // 可滚动内容区
      Scroll() {
        Column({ space: 8 }) {
          // 错误提示
          if (this.aiError) {
            Text(this.aiError)
              .fontSize(12)
              .fontColor('#FFD06060')
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: 16, right: 16 })
          }

          // 执行日志
          if (this.aiLoading || (this.aiTerminalLogs.length > 0 && this.aiPreviewKeys.length === 0)) {
            Column() {
              ForEach(this.aiTerminalLogs, (log: string, idx: number) => {
                Text(log)
                  .fontSize(11)
                  .fontColor(log.includes('✓') ? '#60D060' : (log.includes('✗') ? '#FF6060' : '#80FFFFFF'))
                  .width('100%')
                  .padding({ top: 1, bottom: 1 })
                  .opacity(idx === this.aiTerminalLogs.length - 1 ? 1 : 0.6)
              }, (log: string, idx: number) => `${idx}_${log}`)
              if (this.aiLoading) {
                Row({ space: 6 }) {
                  LoadingProgress().width(14).height(14).color('#9060D0')
                  Text(`${this.aiElapsedSec}s`).fontSize(11).fontColor('#60FFFFFF')
                }
                .padding({ top: 4 })
              }
            }
            .width('100%')
            .padding({ left: 16, right: 16 })
            .alignItems(HorizontalAlign.Start)
          }

          // 结果预览
          if (this.aiPreviewKeys.length > 0) {
            Column({ space: 8 }) {
              if (this.aiDescription) {
                Text(this.aiDescription)
                  .fontSize(12)
                  .fontColor('#B0FFFFFF')
                  .maxLines(3)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .padding({ left: 16, right: 16 })
              }

              // 按键预览网格
              Flex({ wrap: FlexWrap.Wrap,
                space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
                ForEach(this.aiPreviewKeys, (key: CustomKeyDef) => {
                  Text(key.label)
                    .fontSize(12).fontColor(OV_TEXT_BRIGHT).fontWeight(FontWeight.Bold)
                    .constraintSize({ minWidth: 42 })
                    .padding({ left: 6, right: 6 })
                    .height(32).textAlign(TextAlign.Center)
                    .borderRadius(8).backgroundColor(OV_BG_TRACK)
                    .border({ width: 1, color: '#20FFFFFF' })
                }, (key: CustomKeyDef) => key.id)
              }
              .padding({ left: 16, right: 16 })

              // 应用按钮
              Row({ space: 12 }) {
                Button(Str.get($r('app.string.keys_ai_replace')))
                  .height(32).fontSize(12).fontWeight(FontWeight.Bold)
                  .backgroundColor('#D06060')
                  .borderRadius(16)
                  .onClick(() => { this.applyAiKeys(true); })

                Button(Str.get($r('app.string.keys_ai_append')))
                  .height(32).fontSize(12).fontWeight(FontWeight.Bold)
                  .backgroundColor('#50C080')
                  .borderRadius(16)
                  .onClick(() => { this.applyAiKeys(false); })
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
              .padding({ left: 16, right: 16, bottom: 8 })
            }
          }
        }
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .constraintSize({ maxHeight: '55%' })
    .backgroundColor('#E01A1A2E')
    .backdropBlur(50)
    .borderRadius({ topLeft: 16, topRight: 16 })
    .border({ width: { top: 1, left: 1, right: 1 }, color: '#20FFFFFF' })
    .onTouch((event: TouchEvent) => { event.stopPropagation(); })
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM).animation({ duration: 200 }))
  }

  @Builder
  PropertyPanel() {
    Column() {
      Row() {
        Text(this.getSelectedKey()?.action.type === 'keyMenu' ? Str.get($r('app.string.keys_props_menu')) :
          (this.getSelectedKey()?.action.type === 'mouseLook' ? Str.get($r('app.string.keys_props_look')) : Str.get($r('app.string.keys_props_key'))))
          .fontSize(16).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
        Blank()
        Text('✕').fontSize(14).fontColor('#99FFFFFF')
          .width(28).height(28).textAlign(TextAlign.Center)
          .borderRadius(14).backgroundColor(OV_BG_TRACK)
          .onClick(() => { this.showPropertyPanel = false; this.propActionPickerOpen = false; this.propIconPickerOpen = false; })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 8 })

      Scroll() {
        Column({ space: 8 }) {
          // 标签编辑
          Row() {
            Text(Str.get($r('app.string.keys_prop_label'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).maxLines(1).constraintSize({ minWidth: 36 }).padding({ right: 6 })
            TextInput({ text: this.getSelectedKey()?.label ?? '' })
              .layoutWeight(1).height(32).fontSize(OV_FONT_LG)
              .fontColor(OV_TEXT_WHITE).backgroundColor(OV_BG_CARD_LIGHTER)
              .borderRadius(8).padding({ left: 8, right: 8 })
              .maxLength(KEY_LABEL_MAX_LENGTH)
              .onChange((value: string) => { this.updateSelectedKeyProp('label', value); })
          }
          .width('100%').padding({ left: 4, right: 4 })

          // 图标编辑（可选，设置后优先于标签显示）
          Column({ space: 4 }) {
            Row({ space: 6 }) {
              Text(Str.get($r('app.string.keys_prop_icon'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).maxLines(1).constraintSize({ minWidth: 36 }).padding({ right: 6 })
              if (this.getSelectedKey()?.icon && getButtonIconResource(this.getSelectedKey()!.icon!)) {
                Image(getButtonIconResource(this.getSelectedKey()!.icon!)!)
                  .width(22).height(22)
                  .fillColor(OV_TEXT_WHITE)
                  .objectFit(ImageFit.Contain)
                  .padding(3)
                  .borderRadius(6).backgroundColor(OV_BG_CARD_LIGHTER)
              }
              Text(this.getSelectedKey()?.icon ? Str.get($r('app.string.keys_icon_change')) : Str.get($r('app.string.keys_icon_set')))
                .fontSize(11).fontColor(OV_ACCENT_BLUE).fontWeight(FontWeight.Medium)
                .padding({ left: 8, right: 8 }).height(28)
                .borderRadius(14).backgroundColor('#15FFFFFF')
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                .onClick(() => { this.propIconPickerOpen = !this.propIconPickerOpen; })
              if (this.getSelectedKey()?.icon) {
                Text(Str.get($r('app.string.keys_icon_clear')))
                  .fontSize(11).fontColor('#FF8080').fontWeight(FontWeight.Medium)
                  .padding({ left: 8, right: 8 }).height(28)
                  .borderRadius(14).backgroundColor('#15FFFFFF')
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                  .onClick(() => { this.updateSelectedKeyProp('icon', ''); })
              }
            }
            .width('100%')

            if (this.propIconPickerOpen) {
              this.IconPicker()
            }
          }
          .width('100%').padding({ left: 4, right: 4 })

          // 键值编辑（变更按键绑定的动作）
          if (this.getSelectedKey()?.action.type !== 'keyMenu') {
            Column({ space: 4 }) {
              Row() {
                Text(Str.get($r('app.string.keys_prop_value'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).maxLines(1).constraintSize({ minWidth: 36 }).padding({ right: 6 })
                Text(getActionDisplayName(this.getSelectedKey()?.action ?? { type: 'keyboard', vk: 0 } as KeyboardAction))
                  .fontSize(12).fontColor(OV_ACCENT_BLUE).fontWeight(FontWeight.Medium)
                  .layoutWeight(1).maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(this.propActionPickerOpen ? Str.get($r('app.string.keys_collapse')) : Str.get($r('app.string.keys_change')))
                  .fontSize(11).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
                  .padding({ left: 8, right: 8 }).height(28)
                  .borderRadius(14).backgroundColor(OV_BG_TRACK)
                  .border({ width: 1, color: '#20FFFFFF' })
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                  .onClick(() => {
                    this.propActionPickerOpen = !this.propActionPickerOpen;
                    this.propActionCategoryIdx = 0;
                  })
              }
              .width('100%')

              if (this.propActionPickerOpen) {
                this.PropActionPicker()
              }
            }
            .width('100%').padding({ left: 4, right: 4 })
          }

          if (this.getSelectedKey()?.action.type === 'keyMenu') {
            Row({ space: 8 }) {
              Text(Str.get($r('app.string.keys_after_run'))).fontSize(12).fontColor(OV_TEXT_MEDIUM)
              Button((this.getSelectedKey()?.action as KeyMenuAction).autoClose !== false ? Str.get($r('app.string.keys_auto_close_on')) : Str.get($r('app.string.keys_auto_close')))
                .fontSize(12).height(32).backgroundColor(OV_BG_TRACK).fontColor(OV_TEXT_WHITE)
                .onClick(() => { this.updateKeyMenuAutoClose(this.selectedKeyId, true); })
              Button((this.getSelectedKey()?.action as KeyMenuAction).autoClose === false ? Str.get($r('app.string.keys_keep_open_on')) : Str.get($r('app.string.keys_keep_open')))
                .fontSize(12).height(32).backgroundColor(OV_BG_TRACK).fontColor(OV_TEXT_WHITE)
                .onClick(() => { this.updateKeyMenuAutoClose(this.selectedKeyId, false); })
            }
            .width('100%').padding({ left: 4, right: 4 })
            Text(Str.get($r('app.string.keys_menu_hint')))
              .fontSize(11).fontColor(OV_TEXT_DIM).width('100%')
          }

          if (this.getSelectedKey()?.action.type === 'mouseLook') {
            this.MouseLookProperties()
          }

          // 尺寸/样式 滑块 — 两列紧凑排列
          Row({ space: 12 }) {
            this.PropertySliderCompact(Str.get($r('app.string.keys_prop_width')), 30, this.getSelectedKey()?.action.type === 'mouseLook' ? Math.max(30, this.screenWidthVp) : 200, this.getSelectedKey()?.width ?? 60, 'width')
            this.PropertySliderCompact(Str.get($r('app.string.keys_prop_height')), 30, this.getSelectedKey()?.action.type === 'mouseLook' ? Math.max(30, this.screenHeightVp) : 200, this.getSelectedKey()?.height ?? 60, 'height')
          }
          .width('100%').padding({ left: 4, right: 4 })

          Row({ space: 12 }) {
            this.PropertySliderCompact(Str.get($r('app.string.keys_prop_opacity')), 10, 100, this.getSelectedKey()?.opacity ?? 80, 'opacity')
            this.PropertySliderCompact(Str.get($r('app.string.keys_prop_font')), 8, 30, this.getSelectedKey()?.fontSize ?? 14, 'fontSize')
          }
          .width('100%').padding({ left: 4, right: 4 })

          Row({ space: 12 }) {
            this.PropertySliderCompact(Str.get($r('app.string.keys_prop_border')), 0, 6, this.getSelectedKey()?.borderWidth ?? 1, 'borderWidth')
            this.PropertySliderCompact(Str.get($r('app.string.keys_prop_radius')), 0, 60, this.getSelectedKey()?.borderRadius ?? 12, 'borderRadius')
          }
          .width('100%').padding({ left: 4, right: 4 })

          // 位置微调
          Row({ space: 8 }) {
            Text(Str.get($r('app.string.keys_prop_nudge'))).fontSize(11).fontColor(OV_TEXT_MEDIUM).maxLines(1).constraintSize({ minWidth: 28 })
            Text('←')
              .fontSize(14).fontColor(OV_TEXT_WHITE)
              .width(28).height(28).textAlign(TextAlign.Center)
              .borderRadius(6).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.nudgeSelectedKey(-2, 0); })
            Text('→')
              .fontSize(14).fontColor(OV_TEXT_WHITE)
              .width(28).height(28).textAlign(TextAlign.Center)
              .borderRadius(6).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.nudgeSelectedKey(2, 0); })
            Text('↑')
              .fontSize(14).fontColor(OV_TEXT_WHITE)
              .width(28).height(28).textAlign(TextAlign.Center)
              .borderRadius(6).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.nudgeSelectedKey(0, -2); })
            Text('↓')
              .fontSize(14).fontColor(OV_TEXT_WHITE)
              .width(28).height(28).textAlign(TextAlign.Center)
              .borderRadius(6).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
              .onClick(() => { this.nudgeSelectedKey(0, 2); })
            Text(`${((this.getSelectedKey()?.xPercent ?? 0) * 100).toFixed(0)}%, ${((this.getSelectedKey()?.yPercent ?? 0) * 100).toFixed(0)}%`)
              .fontSize(10).fontColor(OV_TEXT_DIM)
          }
          .width('100%').padding({ left: 4, right: 4 })

          if (this.getSelectedKey()?.action.type !== 'mouseLook') {
            Row({ space: 12 }) {
              // 形状 + 模式 — 紧凑行内
              Row({ space: 6 }) {
                this.ShapeChip(Str.get($r('app.string.keys_shape_rect')), 'rect')
                this.ShapeChip(Str.get($r('app.string.keys_shape_circle')), 'circle')
                this.ShapeChip('⬡', 'hexagon')
                Text('|').fontSize(10).fontColor('#30FFFFFF')
                if (this.getSelectedKey()?.action.type !== 'keyMenu') {
                  this.BehaviorChip(Str.get($r('app.string.keys_behavior_tap')), 'momentary')
                  this.BehaviorChip(Str.get($r('app.string.keys_behavior_toggle')), 'toggle')
                }
              }
              .justifyContent(FlexAlign.End)
            }
            .width('100%').padding({ left: 4, right: 4 })
          }

          // 颜色行 — 底色 + 字色 并排
          Row({ space: 16 }) {
            Row() {
              Text(Str.get($r('app.string.keys_prop_bg'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).margin({ right: 6 })
              Row({ space: 5 }) {
                ForEach(BG_COLOR_PRESETS, (color: string) => {
                  Text('')
                    .width(20).height(20).borderRadius(10)
                    .backgroundColor(color)
                    .border({
                      width: this.getSelectedKey()?.bgColor === color ? 2 : 1,
                      color: this.getSelectedKey()?.bgColor === color ? '#FFFFD700' : '#30FFFFFF',
                    })
                    .onClick(() => { this.updateSelectedKeyProp('bgColor', color); })
                })
              }
            }

            Row() {
              Text(Str.get($r('app.string.keys_prop_text_color'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).margin({ right: 6 })
              Row({ space: 5 }) {
                ForEach(TEXT_COLOR_PRESETS, (color: string) => {
                  Text('')
                    .width(20).height(20).borderRadius(10)
                    .backgroundColor(color)
                    .border({
                      width: this.getSelectedKey()?.textColor === color ? 2 : 1,
                      color: this.getSelectedKey()?.textColor === color ? '#FFFFD700' : '#30FFFFFF',
                    })
                    .onClick(() => { this.updateSelectedKeyProp('textColor', color); })
                })
              }
            }
          }
          .width('100%').padding({ left: 4, right: 4 })

          // 按压色
          Row() {
            Text(Str.get($r('app.string.keys_prop_pressed'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).margin({ right: 6 })
            Row({ space: 5 }) {
              ForEach(PRESSED_COLOR_PRESETS, (color: string) => {
                Text('')
                  .width(20).height(20).borderRadius(10)
                  .backgroundColor(color)
                  .border({
                    width: this.getSelectedKey()?.pressedColor === color ? 2 : 1,
                    color: this.getSelectedKey()?.pressedColor === color ? '#FFFFD700' : '#30FFFFFF',
                  })
                  .onClick(() => { this.updateSelectedKeyProp('pressedColor', color); })
              })
            }
          }
          .width('100%').padding({ left: 4, right: 4 })

          // 振动反馈
          Row({ space: 6 }) {
            Text(Str.get($r('app.string.keys_prop_haptic'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).maxLines(1).constraintSize({ minWidth: 36 })
            ForEach(HAPTIC_OPTIONS, (opt: [string, Resource]) => {
              Text(opt[1])
                .fontSize(12)
                .fontColor((this.getSelectedKey()?.haptic ?? 'light') === opt[0] ? '#FF000000' : OV_TEXT_WHITE)
                .fontWeight(FontWeight.Medium)
                .padding({ left: 10, right: 10 }).height(28)
                .borderRadius(14)
                .backgroundColor((this.getSelectedKey()?.haptic ?? 'light') === opt[0] ? '#FFFFD700' : OV_BG_TRACK)
                .border({ width: 1, color: (this.getSelectedKey()?.haptic ?? 'light') === opt[0] ? '#FFFFD700' : '#20FFFFFF' })
                .onClick(() => { this.updateSelectedKeyProp('haptic', opt[0]); })
            })
          }
          .width('100%').padding({ left: 4, right: 4 })

          // 层级管理
          Row({ space: 8 }) {
            Text(Str.get($r('app.string.keys_prop_layer'))).fontSize(12).fontColor(OV_TEXT_MEDIUM).maxLines(1).constraintSize({ minWidth: 36 })
            Text(`${this.getSelectedKey()?.layer ?? 0}`)
              .fontSize(12).fontColor(OV_TEXT_WHITE).width(24).textAlign(TextAlign.Center)
            Text(Str.get($r('app.string.keys_layer_down')))
              .fontSize(12).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
              .padding({ left: 8, right: 8 }).height(28)
              .borderRadius(14).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .onClick(() => { this.updateSelectedKeyProp('layer', (this.getSelectedKey()?.layer ?? 0) - 1); })
            Text(Str.get($r('app.string.keys_layer_up')))
              .fontSize(12).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
              .padding({ left: 8, right: 8 }).height(28)
              .borderRadius(14).backgroundColor(OV_BG_TRACK)
              .border({ width: 1, color: '#20FFFFFF' })
              .onClick(() => { this.updateSelectedKeyProp('layer', (this.getSelectedKey()?.layer ?? 0) + 1); })
          }
          .width('100%').padding({ left: 4, right: 4 })

          // 复用名称/动作编辑器；轮盘和快捷菜单保留各自的数据和交互。
          if (this.getSelectedKey()?.action.type === 'wheelPad' || this.getSelectedKey()?.action.type === 'keyMenu') {
            Column({ space: 6 }) {
              Row() {
                Text(this.getSelectedKey()?.action.type === 'keyMenu' ? Str.get($r('app.string.keys_menu_items')) : Str.get($r('app.string.keys_wheel_segments')))
                  .fontSize(12).fontColor(OV_TEXT_BRIGHT).fontWeight(FontWeight.Medium)
                Blank()
                Text('+')
                  .fontSize(14).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Bold)
                  .width(24).height(24).textAlign(TextAlign.Center)
                  .borderRadius(12).backgroundColor('#50C080')
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                  .onClick(() => { this.addActionItem(); })
              }
              .width('100%')

              ForEach(this.getActionItems(), (seg: KeyActionItem, index?: number) => {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    Text(`${(index ?? 0) + 1}`)
                      .fontSize(10).fontColor(OV_TEXT_DIM)
                      .width(16).textAlign(TextAlign.Center)
                    TextInput({ text: seg.label })
                      .width(this.getSelectedKey()?.action.type === 'keyMenu' ? 84 : 50).height(28).fontSize(11)
                      .fontColor(OV_TEXT_WHITE).backgroundColor(OV_BG_CARD_LIGHTER)
                      .borderRadius(6).padding({ left: 6, right: 6 })
                      .maxLength(this.getSelectedKey()?.action.type === 'keyMenu' ? KEY_LABEL_MAX_LENGTH : WHEEL_LABEL_MAX_LENGTH)
                      .onChange((value: string) => { this.updateSegmentLabel(index ?? 0, value); })
                    Text(getActionDisplayName(seg.action))
                      .fontSize(11).fontColor(OV_ACCENT_BLUE)
                      .layoutWeight(1).maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    Text(Str.get($r('app.string.keys_edit_short')))
                      .fontSize(11).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
                      .padding({ left: 8, right: 8 }).height(24)
                      .borderRadius(12).backgroundColor(OV_BG_TRACK)
                      .border({ width: 1, color: '#20FFFFFF' })
                      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                      .onClick(() => {
                        this.segmentPickerIndex = (this.segmentPickerIndex === (index ?? 0)) ? -1 : (index ?? 0);
                        this.segmentPickerCategoryIdx = 0;
                      })
                    if (this.getActionItems().length > (this.getSelectedKey()?.action.type === 'keyMenu' ? 1 : 2)) {
                      Text('✕')
                        .fontSize(11).fontColor('#FF8080')
                        .width(22).height(24).textAlign(TextAlign.Center)
                        .borderRadius(12).backgroundColor('#30FF6060')
                        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
                        .onClick(() => { this.removeActionItem(index ?? 0); })
                    }
                  }
                  .width('100%')

                  if (this.getSelectedKey()?.action.type === 'keyMenu') {
                    Button(Str.get($r('app.string.keys_custom_combo')), { type: ButtonType.Normal })
                      .height(30).fontSize(11).fontColor(OV_ACCENT_BLUE)
                      .backgroundColor(OV_BG_TRACK).borderRadius(8)
                      .onClick(() => { this.editMenuShortcut(index ?? 0); })
                  }

                  // 按键选择器（展开时显示）
                  if (this.segmentPickerIndex === (index ?? 0)) {
                    this.SegmentActionPicker(index ?? 0)
                  }
                }
              }, (_seg: KeyActionItem, index?: number) => `seg_${index}_${this.segmentPickerIndex}`)
            }
            .width('100%').padding({ left: 4, right: 4 })
            .backgroundColor('#10FFFFFF')
            .borderRadius(8)
            .padding(8)
          }
        }
        .padding({ left: 16, right: 16, bottom: 16 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('45%')
    .backgroundColor('#E01A1A2E')
    .backdropBlur(50)
    .borderRadius({ topLeft: 16, topRight: 16 })
    .border({ width: { top: 1, left: 1, right: 1 }, color: '#20FFFFFF' })
    .onTouch((event: TouchEvent) => { event.stopPropagation(); })
    .transition(TransitionEffect.move(TransitionEdge.BOTTOM).animation({ duration: 200 }))
  }

  // ── 快捷菜单 / 轮盘条目编辑 ──

  private editMenuShortcut(itemIndex: number): void {
    const key = this.getSelectedKey();
    const item = this.getActionItems()[itemIndex];
    if (!key || key.action.type !== 'keyMenu' || !item) return;
    const keyId = key.id;
    const action = item.action;
    const shortcut: Shortcut = {
      id: keyId, name: item.label,
      keys: action.type === 'shortcut' ? action.keys.slice() :
        (action.type === 'keyboard' ? [action.vk] : []),
      keySequence: action.type === 'shortcut' ? action.keySequence : undefined,
    };
    this.menuShortcutEditor = new CustomDialogController({
      builder: ShortcutEditorDialog({
        editingShortcut: shortcut,
        showAppearanceOptions: false,
        callbacks: {
          onSave: (data: ShortcutEditData): void => {
            if (!this.editMode || this.selectedKeyId !== keyId) return;
            const current = this.getActionItems()[itemIndex];
            if (!current) return;
            this.pushUndoState();
            current.label = data.name.trim().substring(0, KEY_LABEL_MAX_LENGTH) || item.label;
            current.action = {
              type: 'shortcut', keys: data.keys.slice(),
              keySequence: data.keySequence?.map((step: number[]) => step.slice()),
            } as ShortcutAction;
            this.forceRefreshSelectedKey();
          },
          onCancel: (): void => {},
        },
      }),
      alignment: DialogAlignment.Center,
      customStyle: true,
      autoCancel: true,
    });
    this.menuShortcutEditor.open();
  }

  /** 快捷菜单和轮盘复用条目编辑，不复用运行时展开状态。 */
  private getActionItems(): KeyActionItem[] {
    const key = this.getSelectedKey();
    if (key?.action.type === 'keyMenu') return (key.action as KeyMenuAction).items;
    if (key && key.action.type === 'wheelPad') {
      return (key.action as WheelPadAction).segments;
    }
    return [];
  }

  /** 更新分区标签 */
  private updateSegmentLabel(segIndex: number, label: string): void {
    const key = this.getSelectedKey();
    if (!key || (key.action.type !== 'wheelPad' && key.action.type !== 'keyMenu')) return;
    this.pushUndoState();
    const segments = this.getActionItems();
    if (segIndex >= 0 && segIndex < segments.length) {
      segments[segIndex].label = label;
    }
    this.forceRefreshSelectedKey();
  }

  /** 更新分区绑定的按键动作 */
  private updateSegmentAction(segIndex: number, action: KeyAction): void {
    const key = this.getSelectedKey();
    if (!key || (key.action.type !== 'wheelPad' && key.action.type !== 'keyMenu')) return;
    if (key.action.type === 'keyMenu' && !isKeyMenuItemAction(action)) return;
    this.pushUndoState();
    const segments = this.getActionItems();
    if (segIndex >= 0 && segIndex < segments.length) {
      segments[segIndex].action = cloneKeyAction(action);
    }
    this.segmentPickerIndex = -1;
    this.forceRefreshSelectedKey();
  }

  /** 添加新分区 */
  private addActionItem(): void {
    const key = this.getSelectedKey();
    if (!key || (key.action.type !== 'wheelPad' && key.action.type !== 'keyMenu')) return;
    this.pushUndoState();
    const segments = this.getActionItems();
    const idx = segments.length + 1;
    const newSeg: KeyActionItem = {
      label: `${idx}`,
      action: { type: 'keyboard', vk: 0x30 + (idx % 10) } as KeyboardAction,
    };
    segments.push(newSeg);
    this.forceRefreshSelectedKey();
  }

  /** 菜单至少保留 1 项，轮盘至少保留 2 个分区。 */
  private removeActionItem(segIndex: number): void {
    const key = this.getSelectedKey();
    if (!key || (key.action.type !== 'wheelPad' && key.action.type !== 'keyMenu')) return;
    const segments = this.getActionItems();
    if (segments.length <= (key.action.type === 'keyMenu' ? 1 : 2)) return;
    this.pushUndoState();
    segments.splice(segIndex, 1);
    if (this.segmentPickerIndex >= segments.length) {
      this.segmentPickerIndex = -1;
    }
    this.forceRefreshSelectedKey();
  }

  /** 强制刷新选中按键的 UI（触发 @State keys 变更） */
  private forceRefreshSelectedKey(): void {
    const idx = this.keys.findIndex(k => k.id === this.selectedKeyId);
    if (idx >= 0) {
      const newKeys = this.keys.slice();
      newKeys[idx] = cloneKeyDef(this.keys[idx]);
      this.keys = newKeys;
      CustomKeyStore.saveKeys(this.keys);
    }
  }

  /** 用于分区编辑的简化预设列表（排除复合类型） */
  private static readonly SEGMENT_PICKER_CATEGORIES: string[] = [
    KeyPresetCategoryIds.COMMON, KeyPresetCategoryIds.FUNCTION, KeyPresetCategoryIds.MOUSE,
    KeyPresetCategoryIds.GAMEPAD, KeyPresetCategoryIds.DPAD, KeyPresetCategoryIds.LETTERS,
    KeyPresetCategoryIds.NUMBERS, KeyPresetCategoryIds.SYMBOLS, KeyPresetCategoryIds.SHORTCUT,
  ];

  /** 分类 id 对应的显示名称，找不到时退回 id 本身 */
  private categoryLabel(id: string): string {
    const category = findKeyPresetCategory(this.presetCategories, id);
    return category !== undefined ? category.name : id;
  }

  @Builder
  SegmentActionPicker(segIndex: number) {
    Column({ space: 4 }) {
      // 分类选择
      Scroll() {
        Row({ space: 4 }) {
          ForEach(CustomKeyOverlay.SEGMENT_PICKER_CATEGORIES, (catId: string, catIdx?: number) => {
            Text(this.categoryLabel(catId))
              .fontSize(10)
              .fontColor(this.segmentPickerCategoryIdx === (catIdx ?? 0) ? OV_TEXT_WHITE : OV_TEXT_DIM)
              .fontWeight(FontWeight.Medium)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(10)
              .backgroundColor(this.segmentPickerCategoryIdx === (catIdx ?? 0) ? OV_ACCENT_BLUE : '#15FFFFFF')
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => { this.segmentPickerCategoryIdx = catIdx ?? 0; })
          }, (catId: string) => catId)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      // 按键列表
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(4), cross: LengthMetrics.vp(4) } }) {
        ForEach(this.getSegmentPickerPresets(), (preset: KeyPreset) => {
          Text(preset.label)
            .fontSize(10).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .borderRadius(8)
            .backgroundColor(OV_BG_TRACK)
            .border({ width: 1, color: '#20FFFFFF' })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
            .onClick(() => { this.updateSegmentAction(segIndex, preset.action); })
        }, (preset: KeyPreset) => `${preset.label}_${preset.action.type}`)
      }
      .width('100%')
    }
    .width('100%')
    .padding(6)
    .backgroundColor('#15FFFFFF')
    .borderRadius(6)
  }

  /** 获取当前分类下的按键预设 */
  private getSegmentPickerPresets(): KeyPreset[] {
    const catId = CustomKeyOverlay.SEGMENT_PICKER_CATEGORIES[this.segmentPickerCategoryIdx];
    if (!catId) return [];
    const category = findKeyPresetCategory(this.presetCategories, catId);
    if (category === undefined) return [];
    // 过滤掉复合类型（摇杆、十字键、轮盘等不适合作为分区动作的类型）
    return category.presets.filter((p: KeyPreset): boolean => {
      if (this.getSelectedKey()?.action.type === 'keyMenu') return isKeyMenuItemAction(p.action);
      const t = p.action.type;
      return t !== 'mouseLook' && t !== 'analogStick' && t !== 'dpad' && t !== 'wheelPad' && t !== 'digitalStick';
    });
  }

  /** 属性面板用的 action 分类（复用添加面板的分类，排除按键组/数字摇杆等复合类型） */
  private static readonly PROP_ACTION_CATEGORIES: string[] = [
    KeyPresetCategoryIds.COMMON, KeyPresetCategoryIds.FUNCTION, KeyPresetCategoryIds.MOUSE,
    KeyPresetCategoryIds.GAMEPAD, KeyPresetCategoryIds.DPAD, KeyPresetCategoryIds.LETTERS,
    KeyPresetCategoryIds.NUMBERS, KeyPresetCategoryIds.SYMBOLS, KeyPresetCategoryIds.SPECIAL,
    KeyPresetCategoryIds.SHORTCUT,
  ];

  /** 获取属性面板 action 选择器当前分类下的预设 */
  private getPropActionPresets(): KeyPreset[] {
    const catId = CustomKeyOverlay.PROP_ACTION_CATEGORIES[this.propActionCategoryIdx];
    if (!catId) return [];
    const category = findKeyPresetCategory(this.presetCategories, catId);
    if (category === undefined) return [];
    // 连续区域需要独立控件，不能作为普通按钮的按下/释放绑定。
    return category.presets.filter((preset: KeyPreset) => preset.action.type !== 'mouseLook');
  }

  /** 属性面板：键值选择器（复用 presetCategories） */
  @Builder
  PropActionPicker() {
    Column({ space: 4 }) {
      // 分类选择
      Scroll() {
        Row({ space: 4 }) {
          ForEach(CustomKeyOverlay.PROP_ACTION_CATEGORIES, (catId: string, catIdx?: number) => {
            Text(this.categoryLabel(catId))
              .fontSize(10)
              .fontColor(this.propActionCategoryIdx === (catIdx ?? 0) ? OV_TEXT_WHITE : OV_TEXT_DIM)
              .fontWeight(FontWeight.Medium)
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(10)
              .backgroundColor(this.propActionCategoryIdx === (catIdx ?? 0) ? OV_ACCENT_BLUE : '#15FFFFFF')
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
              .onClick(() => { this.propActionCategoryIdx = catIdx ?? 0; })
          }, (catId: string) => catId)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      // 按键列表
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(4), cross: LengthMetrics.vp(4) } }) {
        ForEach(this.getPropActionPresets(), (preset: KeyPreset) => {
          Text(preset.label)
            .fontSize(10).fontColor(OV_TEXT_WHITE).fontWeight(FontWeight.Medium)
            .padding({ left: 8, right: 8, top: 4, bottom: 4 })
            .borderRadius(8)
            .backgroundColor(OV_BG_TRACK)
            .border({ width: 1, color: '#20FFFFFF' })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
            .onClick(() => {
              this.updateSelectedKeyProp('action', preset.action);
              this.propActionPickerOpen = false;
            })
        }, (preset: KeyPreset) => `prop_${preset.label}_${preset.action.type}`)
      }
      .width('100%')
    }
    .width('100%')
    .padding(6)
    .backgroundColor('#15FFFFFF')
    .borderRadius(6)
  }

  /** 属性面板：图标选择器（Phosphor Bold SVG） */
  @Builder
  IconPicker() {
    Column({ space: 4 }) {
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(4), cross: LengthMetrics.vp(4) } }) {
        ForEach(BUTTON_ICON_PRESETS, (preset: ButtonIconPreset) => {
          Column() {
            Image(preset.resource)
              .width(20).height(20)
              .fillColor(this.getSelectedKey()?.icon === preset.key ? OV_TEXT_WHITE : '#B0FFFFFF')
              .objectFit(ImageFit.Contain)
            Text(preset.label)
              .fontSize(9).fontColor(this.getSelectedKey()?.icon === preset.key ? OV_TEXT_WHITE : OV_TEXT_DIM)
              .maxLines(1)
          }
          .width(44).height(42)
          .justifyContent(FlexAlign.Center)
          .borderRadius(8)
          .backgroundColor(this.getSelectedKey()?.icon === preset.key ? '#50A8D8EA' : '#15FFFFFF')
          .border({
            width: 1,
            color: this.getSelectedKey()?.icon === preset.key ? '#80A8D8EA' : '#10FFFFFF',
          })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
          .onClick(() => {
            this.updateSelectedKeyProp('icon', preset.key);
            this.propIconPickerOpen = false;
          })
        }, (preset: ButtonIconPreset) => preset.key)
      }
      .width('100%')
    }
    .width('100%')
    .padding(6)
    .backgroundColor('#15FFFFFF')
    .borderRadius(6)
  }

  private getMouseLookAction(): MouseLookAction {
    const key = this.getSelectedKey();
    return key?.action.type === 'mouseLook' ? key.action as MouseLookAction : { type: 'mouseLook' } as MouseLookAction;
  }

  @Builder
  MouseLookRegionChip(label: string, region: string) {
    Text(label)
      .fontSize(12).fontColor(OV_TEXT_WHITE)
      .padding({ left: 10, right: 10, top: 6, bottom: 6 })
      .height(40)
      .textAlign(TextAlign.Center)
      .borderRadius(8)
      .backgroundColor((this.getMouseLookAction().region ?? 'rightHalf') === region ? OV_ACCENT_BLUE : OV_BG_TRACK)
      .onClick(() => {
        this.updateMouseLookOptions(region, this.getMouseLookAction().sensitivity ?? 1.5, this.getMouseLookAction().invertY ?? false);
      })
  }

  @Builder
  MouseLookProperties() {
    Column({ space: 8 }) {
      Text(Str.get($r('app.string.keys_look_hint')))
        .fontSize(12).fontColor(OV_TEXT_MEDIUM)
      Text(this.getMouseLookAction().region === 'custom'
        ? Str.get($r('app.string.keys_look_custom_hint'))
        : Str.get($r('app.string.keys_look_half_hint')))
        .fontSize(11).fontColor(OV_TEXT_DIM)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Row({ space: 8 }) {
        this.MouseLookRegionChip(Str.get($r('app.string.keys_look_left')), 'leftHalf')
        this.MouseLookRegionChip(Str.get($r('app.string.keys_look_right')), 'rightHalf')
        this.MouseLookRegionChip(Str.get($r('app.string.keys_look_custom')), 'custom')
      }
      Row({ space: 8 }) {
        Text(Str.get($r('app.string.keys_sensitivity'))).fontSize(12).fontColor(OV_TEXT_MEDIUM)
        Slider({ value: this.getMouseLookAction().sensitivity ?? 1.5, min: 0.1, max: 5, step: 0.1 })
          .layoutWeight(1).blockColor(OV_ACCENT_BLUE)
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode !== SliderChangeMode.End && mode !== SliderChangeMode.Click) return;
            this.updateMouseLookOptions(this.getMouseLookAction().region ?? 'rightHalf', Math.round(value * 10) / 10, this.getMouseLookAction().invertY ?? false);
          })
        Text(`${(this.getMouseLookAction().sensitivity ?? 1.5).toFixed(1)}x`)
          .fontSize(11).fontColor(OV_TEXT_DIM)
      }
      Text(Str.get($r('app.string.keys_sensitivity_scale')))
        .fontSize(10).fontColor(OV_TEXT_DIM)
        .width('100%')
        .textAlign(TextAlign.Center)
      Row() {
        Text(Str.get($r('app.string.keys_invert_y'))).fontSize(12).fontColor(OV_TEXT_MEDIUM)
        Blank()
        Toggle({ type: ToggleType.Switch, isOn: this.getMouseLookAction().invertY ?? false })
          .onChange((value: boolean) => {
            this.updateMouseLookOptions(this.getMouseLookAction().region ?? 'rightHalf', this.getMouseLookAction().sensitivity ?? 1.5, value);
          })
      }
    }
    .width('100%').padding(8).backgroundColor(OV_BG_CARD_LIGHTER).borderRadius(8)
  }

  @Builder
  PropertySliderCompact(label: string, min: number, max: number, value: number, propName: string) {
    Row() {
      Text(label).fontSize(11).fontColor(OV_TEXT_MEDIUM).maxLines(1).constraintSize({ minWidth: 28 }).padding({ right: 4 })
      Slider({ value: value, min: min, max: max, step: 1, style: SliderStyle.OutSet })
        .layoutWeight(1)
        .blockColor(OV_ACCENT_BLUE).blockSize({ width: 12, height: 12 })
        .trackColor(OV_BG_TRACK).selectedColor(OV_ACCENT_BLUE).trackThickness(2)
        .sliderInteractionMode(SliderInteraction.SLIDE_ONLY)
        .onChange((v: number) => { this.updateSelectedKeyProp(propName, Math.round(v)); })
      Text(Math.round(value).toString())
        .fontSize(OV_FONT_SM).fontColor(OV_TEXT_DIM).width(26).textAlign(TextAlign.End)
    }
    .layoutWeight(1)
  }

  @Builder
  PropertySlider(label: string, min: number, max: number, value: number, propName: string) {
    Row() {
      Text(label).fontSize(12).fontColor(OV_TEXT_MEDIUM).width(50)
      Slider({ value: value, min: min, max: max, step: 1, style: SliderStyle.OutSet })
        .layoutWeight(1)
        .blockColor(OV_ACCENT_BLUE).blockSize({ width: 14, height: 14 })
        .trackColor(OV_BG_TRACK).selectedColor(OV_ACCENT_BLUE).trackThickness(3)
        .sliderInteractionMode(SliderInteraction.SLIDE_ONLY)
        .onChange((v: number) => { this.updateSelectedKeyProp(propName, Math.round(v)); })
      Text(Math.round(value).toString())
        .fontSize(OV_FONT_MD).fontColor(OV_TEXT_DIM).width(30).textAlign(TextAlign.End)
    }
    .width('100%')
  }

  @Builder
  BehaviorChip(label: string, behavior: KeyBehavior) {
    Text(label)
      .fontSize(OV_FONT_MD)
      .fontColor(this.getSelectedKey()?.behavior === behavior ? OV_TEXT_WHITE : '#80FFFFFF')
      .padding({ left: 10, right: 10 }).height(26).borderRadius(13)
      .backgroundColor(this.getSelectedKey()?.behavior === behavior ? '#50A8D8EA' : '#20FFFFFF')
      .border({
        width: 1,
        color: this.getSelectedKey()?.behavior === behavior ? '#80A8D8EA' : '#00000000',
      })
      .onClick(() => { this.updateSelectedKeyProp('behavior', behavior); })
  }

  @Builder
  ShapeChip(label: string, shape: string) {
    Text(label)
      .fontSize(OV_FONT_MD)
      .fontColor(this.getSelectedKey()?.shape === shape ? OV_TEXT_WHITE : '#80FFFFFF')
      .padding({ left: 10, right: 10 }).height(26).borderRadius(13)
      .backgroundColor(this.getSelectedKey()?.shape === shape ? '#50A8D8EA' : '#20FFFFFF')
      .border({
        width: 1,
        color: this.getSelectedKey()?.shape === shape ? '#80A8D8EA' : '#00000000',
      })
      .onClick(() => { this.updateSelectedKeyProp('shape', shape); })
  }
}
