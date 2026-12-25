/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { APP_NAME } from '../common/AppBrand';
import { BrightnessDiagnostics } from '../components/BrightnessDiagnostics';
import { display } from '@kit.ArkUI';
import { AppNav } from '../common/AppNav';
import { LengthMetrics, ColorMetrics } from '@kit.ArkUI';
import { common, Want, bundleManager, abilityAccessCtrl } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { getSupportedDisplayRates } from '../utils/DisplayFrameRate';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { AppColors, AppSizes, AppSpacing, AppAnimation, AppShadows } from '../common/Theme';
import { StreamingSession, DecoderCapabilities } from '../service/streaming/StreamingSession';
import {
  getRecommendedBitrate,
  GAME_VIBRATION_STRENGTH_DEFAULT,
  GAME_VIBRATION_STRENGTH_MAX,
  GAME_VIBRATION_STRENGTH_MIN,
  GAME_VIBRATION_STRENGTH_ORIGINAL,
  GAME_VIBRATION_STRENGTH_STEP,
  normalizeGameVibrationStrength,
  normalizeVideoFecPercentage,
  VIDEO_FEC_HOST,
  VIDEO_FEC_AUTOMATIC
} from '../model/StreamConfig';
import { PerfLabels } from '../components/PerformanceOverlayManager';
import { PerformanceOverlayPreview } from '../components/PerformanceOverlayPreview';
import { SettingSlider, SettingSliderConfig, LogarithmicSlider } from '../components/SettingSlider';
import { SettingsBackupService } from '../service/SettingsBackupService';
import { OptionPickerDialog, OptionPickerDialogConfig, OptionItem as DialogOptionItem } from '../components/dialogs/OptionPickerDialog';
import { MultiOptionPickerDialog, MultiOptionPickerDialogConfig, MultiOptionItem as DialogMultiOptionItem } from '../components/dialogs/MultiOptionPickerDialog';
import { DialogCloseButton } from '../components/dialogs/DialogCloseButton';
import { BackgroundImageUtil, BackgroundImageType } from '../utils/BackgroundImageUtil';
import { InputInterceptorService } from '../service/input/InputInterceptorService';
import { GamepadManager } from '../service/input/GamepadManager';
import { SettingsKeys, SettingsService, UiSettings } from '../service/SettingsService';
import {
  AudioConfigIds,
  AudioVibrationSceneIds,
  FpsValues,
  GridPositionIds,
  PerfOverlayOrientationIds,
  ScreenCombinationModeIds,
  VibrationModeIds,
  VideoFormatIds,
  normalizeSettingValue
} from '../model/SettingValueIds';
import { AppearanceSettingsWriter, OverlayAppearanceValues } from '../service/OverlayAppearanceSettings';
import { loadChangelog, ChangelogEntry, ChangeItem, getChangeTypeConfig } from '../common/Changelog';
import { InlineSegmentPicker } from '../components/InlineSegmentPicker';
import { isAihdrSupported } from '../components/AihdrModifier';
import { DevKeyVerifier } from '../utils/DevKeyVerifier';
import { DeveloperUnlockResult, DeveloperUnlockService, DeveloperUnlockStatus } from '../service/DeveloperUnlockService';
import { GitHubDeviceCode } from '../utils/GitHubStarVerifier';
import { EasyTierDirectService } from '../service/easytier/EasyTierDirectService';
import { ToastQueue } from '../utils/ToastQueue';
import { ComputerManager } from '../service/ComputerManager';
import { parseStoredUsbSubnets, parseUsbSubnetList } from '../service/network/ComputerNetworkPolicy';
import { UsbTetherMonitor } from '../service/network/UsbTetherMonitor';
import { METERED_BANDWIDTH_PROBE_MAX_BYTES } from '../service/network/BandwidthProbeService';
import { GYRO_SENSITIVITY_MIN, GYRO_SENSITIVITY_MAX } from '../service/input/GyroAssistService';
import { Logger } from '../common/Logger';
import { StringUtil } from '../utils/StringUtil';
import { Str } from '../common/Str';

/**
 * 选择器选项接口
 */
interface PickerOption {
  title: string;
  subtitle?: string;
  value: string | number;
}

/**
 * 性能覆盖层项目选项
 */
class PerfOverlayItemOption {
  key: string;
  title: string;
  
  constructor(key: string, title: string) {
    this.key = key;
    this.title = title;
  }
}

class ResolutionPreset {
  label: string;
  w: string;
  h: string;
  constructor(label: string, w: string, h: string) {
    this.label = label;
    this.w = w;
    this.h = h;
  }
}

/**
 * 选择器配置接口
 */
interface PickerConfig {
  title: string;
  subtitle?: string;
  options: PickerOption[];
  selectedValue: string | number;
  onSelect: (option: PickerOption) => void;
}

/**
 * 设置项数据
 */
interface SettingItem {
  title: string;
  wrapDescription?: boolean;
  subtitle?: string;
  tooltip?: string;
  type: 'toggle' | 'select' | 'input' | 'action' | 'slider' | 'segment' | 'grid' | 'overlayPreview';
  key?: string;
  value?: string | boolean | number;
  options?: string[];
  action?: () => void;
  disabled?: boolean;  // 是否禁用
  isPro?: boolean;     // 是否为 Pro 功能（需要开发者模式）
  visible?: boolean;   // 是否可见（用于条件显示子选项，默认 true）
  isRemoteChild?: boolean; // 远程设置的子项
  // Slider 专用属性
  min?: number;
  max?: number;
  step?: number;
  unit?: string;
  onSliderChange?: (value: number) => void;
  snapValues?: number[];  // 吸附的关键数值
  snapThreshold?: number; // 吸附阈值，默认为 step 的一半
  isLogarithmic?: boolean; // 是否使用对数刻度（适用于大范围值如码率）
  formatValue?: (value: number) => string;  // 自定义值格式化函数
  // Segment 分段按钮专用属性
  segmentLabels?: string[];   // 分段按钮显示文字
  segmentValues?: string[];   // 分段按钮对应的实际值（可选，默认与 labels 相同）
  onSegmentChange?: (value: string) => void;  // 选择变化回调
  // Grid 九宫格专用属性
  gridLabels?: string[];       // 九宫格按钮标签（按行排列，如 3x3 = 9 个）
  gridValues?: string[];       // 九宫格按钮对应值
  gridColumns?: number;        // 列数（默认 3）
  onGridSelect?: (value: string) => void;  // 选中回调
}

/**
 * 设置分组
 */
interface SettingGroup {
  id: string;      // 分组唯一标识
  icon: Resource;  // 分组图标
  title: string;
  items: SettingItem[];
}

/**
 * 侧边栏分组元数据（用于宽屏侧边导航）
 */
interface SidebarGroupMeta {
  id: string;
  icon: Resource;
  title: string;
}

/**
 * 设置页面 (现代化版本)
 */
@Component
struct SettingsPageV2 {
  @StorageProp('topSafeHeight') topSafeHeight: number = 56;  // 动态状态栏安全区高度
  // 视频设置
  @State resolution: string = '1080p';
  @State customResolutions: string[] = [];  // 自定义分辨率列表，格式如 "1920x1080"
  @State fps: string = '60 FPS';
  @State customFps: number = 0;  // 自定义帧率值 (0 表示使用预设)
  @State bitrate: number = 20;
  @State remoteStreamEnabled: boolean = false;
  @State remoteResolution: string = '';
  @State remoteFps: string = '';
  @State remoteBitrate: number = -1;
  // 异地直连（EasyTier 严格直连）总开关
  @State easyTierDirectEnabled: boolean = true;
  private customResolutionForRemote: boolean = false;
  private customFpsForRemote: boolean = false;
  @State bandwidthProbeEnabled: boolean = false;
  @State meteredBandwidthProbeEnabled: boolean = false;
  @State adaptiveBitrate: boolean = false;
  @State hostScale: number = 100;
  @State enableHdr: boolean = false;
  @State hdrMode: string = 'HDR10';  // 'HDR10' or 'HLG'
  @State enableHdrHighBrightness: boolean = false;
  @State autoReportHdrBrightness: boolean = false;
  @State hdrBrightnessOverride: boolean = false;
  @State hdrPeakBrightnessNits: number = 1000;
  @State videoFormat: string = VideoFormatIds.AUTO;
  @State videoFecPercentage: number = VIDEO_FEC_HOST;
  @State fixedVideoFecPercentage: number = 20;
  @State stretchVideo: boolean = false;
  @State screenPosition: string = GridPositionIds.CENTER;
  @State screenOffsetX: number = 0;
  @State screenOffsetY: number = 0;
  @State fullRange: boolean = false;
  @State reverseResolution: boolean = false;
  @State rotableScreen: boolean = false;
  
  // 音频设置
  @State audioConfig: string = AudioConfigIds.STEREO;
  @State enableLocalAudio: boolean = false;
  @State enableSpatializer: boolean = false;
  @State controlOnly: boolean = false;
  @State enableMic: boolean = false;
  @State micBitrate: number = 64;
  @State audioCompatMode: boolean = false;
  
  // 剪贴板同步（Sunshine only）
  @State enableClipboardSyncText: boolean = false;
  @State enableClipboardSyncImage: boolean = false;
  
  // 输入 - 手柄设置
  @State enableVibration: boolean = true;
  @State vibrationMode: string = VibrationModeIds.AUTO;  // 取值见 VibrationModeIds
  @State gameVibrationStrength: number = GAME_VIBRATION_STRENGTH_DEFAULT;
  @State enableAudioVibration: boolean = false;
  @State audioVibrationStrength: number = 60;
  @State audioVibrationSceneMode: string = AudioVibrationSceneIds.GAME_MOVIE;
  @State multiController: boolean = true;
  @State flipFaceButtons: boolean = false;
  @State deadzone: number = 7;
  @State dualSenseGckMapping: boolean = true;
  @State gamepadMotionSensors: boolean = true;
  @State gamepadMotionFallback: boolean = false;
  @State gamepadTouchpadMouse: boolean = false;
  @State enableStartKeyMenu: boolean = true;
  @State enableKeyInterceptor: boolean = false;
  @State keyInterceptorAvailable: boolean = false;  // 按键注入 API 是否可用（API 13+ 才支持按键直通）
  @State gcButtonHomeMapping: string = 'guide';  // 2313键（Guide/Mode 兼容键）动作映射
  @State usbDriverEnabled: boolean = false;  // 默认关闭 USB 手柄驱动
  @State forceUsbDriverOnly: boolean = false;  // 强制纯 USB 驱动模式
  @State ddkHighSpeedPolling: boolean = false;  // USB 驱动高速轮询
  @State usbForwardingEnabled: boolean = false;  // USB/IP 反向隧道转发
  @State usbDualSenseMic: boolean | undefined = undefined;
  @State usbDualSenseMicSaving: boolean = false;
  
  // 输入 - 屏幕控制器
  @State enableOnscreenControls: boolean = false;
  @State enableOnscreenKeyboard: boolean = false;
  @State onlyL3R3: boolean = false;
  @State showGuideButton: boolean = true;
  @State halfHeightOscPortrait: boolean = true;
  @State oscOpacity: number = 90;
  @State vibrateOsc: boolean = true;
  
  // 输入 - 鼠标/触控
  @State showLocalCursor: boolean = false;   // 显示本地指针（双光标模式）
  @State touchscreenTrackpad: boolean = false;
  @State enableThreeFingerIme: boolean = true;
  @State lowLatencyTouch: boolean = false;
  @State enableDoubleClickDrag: boolean = false;
  @State doubleTapTimeThreshold: number = 125;
  @State mouseNavButtons: boolean = false;
  @State gameMouseMode: boolean = false;   // 游戏鼠标模式（相对模式+光标回弹）
  
  // 体感助手设置
  @State gyroAssistEnabled: boolean = false;
  @State gyroSensitivity: number = 1.0;
  @State gyroInvertX: boolean = false;
  @State gyroInvertY: boolean = false;
  @State gyroActivationKey: number = -1;
  
  // 主机设置
  @State enableSops: boolean = true;
  @State screenCombinationMode: string = ScreenCombinationModeIds.HOST_DEFAULT;
  @State lockScreenAfterDisconnect: boolean = false;
  
  // 高级设置
  @State decoderBufferCount: number = 0;
  @State enableSyncDecode: boolean = false;  // 同步解码模式，默认禁用
  @State enableVrr: boolean = false;  // VRR 可变刷新率，默认禁用
  @State enableVsync: boolean = false;
  @State timestampImmediateFrames: boolean = false;
  @State enableHostPacedPresentation: boolean = true;
  @State enablePostProcess: boolean = false;  // 后处理滤镜（暗区抖动补偿）
  @State upscaleMode: number = 0;             // 超分辨率模式
  @State upscaleSharpness: number = 50;       // 超分锐度 (0-100)
  @State sdrToHdr: boolean = false;            // SDR→HDR（派生自 sdrToHdrMode===1）
  @State sdrToHdrMode: number = 0;             // HDR 增强模式 (0=关闭,1=自研shader,2=AIHDR)
  @State aihdrSupported: boolean = false;      // 设备是否支持 AIHDR
  @State sdrToHdrPeakNits: number = 500;       // SDR→HDR 峰值亮度
  @State sdrToHdrSaturation: number = 130;     // SDR→HDR 色彩饱和度 (50-200)
  @State sdrToHdrContrast: number = 100;       // SDR→HDR 对比度 (50-200)
  @State performanceMode: boolean = false;  // 性能模式，默认禁用
  @State enablePerfOverlay: boolean = false;
  @State perfOverlayOrientation: string = PerfOverlayOrientationIds.VERTICAL;
  @State perfOverlayPosition: string = GridPositionIds.TOP_RIGHT;
  @State perfOverlayLocked: boolean = false;
  @State perfOverlayVerticalPadding: number = 12;
  @State perfOverlayFontSize: number = 12;
  @State appearanceSettingsReady: boolean = false;
  @State perfOverlayBgOpacity: number = 47;
  @State perfOverlayItems: string[] = ['resolution', 'decoder', 'render_fps', 'packet_loss', 'bitrate', 'network_latency', 'decode_latency'];
  @State latencyToast: boolean = false;
  @State disableWarnings: boolean = false;
  @State enableStun: boolean = false;
  // USB 共享网络的自定义候选网段（逗号分隔的 CIDR），空串表示只用内置默认网段
  @State usbSubnetsText: string = '';
  // 已存的网段是否读到过：页面刚打开、读取还没完成时，输入框里的值不是从存储读出来的
  private usbSubnetsLoaded: boolean = false;
  // USB 网段最近一次读取失败：此时显示的值不可信，不可编辑，点按重试
  @State usbSubnetsReadFailed: boolean = false;
  @State enableEscMenu: boolean = true;
  @State escMenuKey: string = 'ESC';
  @State enableBackgroundTask: boolean = true;  // 后台保活，默认开启
  
  // 备份
  @State autoBackupEnabled: boolean = false;
  
  // UI 设置
  @StorageLink('smallIconMode') smallIconMode: boolean = false;
  @State backgroundImageType: string = 'default';
  @State backgroundImageUrl: string = '';
  @State resumeStream: boolean = false;
  @State private showBrightnessDiagnostics: boolean = false;
  @State developerMode: boolean = false;  // 开发者模式
  @State developerUnlockBusy: boolean = false;
  private devKeyActivated: boolean = false;  // 激活码已验证过
  private developerPendingDialogVisible: boolean = false;
  private developerPendingResumeBusy: boolean = false;
  
  // 应用版本
  @State appVersion: string = '';
  @State activePopupKey: string = '';  // 当前显示气泡提示的设置项 key
  
  // 加载状态
  @State isLoading: boolean = true;
  
  // 当前展开的分组（默认展开视频分组）
  @State expandedGroup: string = 'video';
  
  // 宽屏模式（横屏时使用左导航+右内容布局）
  @State isWideScreen: boolean = false;
  
  // 侧边栏分组元数据
  private sidebarGroups: SidebarGroupMeta[] = [
    { id: 'video', icon: $r('sys.symbol.video_fill'), title: Str.get($r('app.string.settings_video')) },
    { id: 'audio', icon: $r('sys.symbol.speaker_wave_2_fill'), title: Str.get($r('app.string.settings_audio')) },
    { id: 'vibration', icon: $r('sys.symbol.waveform'), title: Str.get($r('app.string.settings_vibration')) },
    { id: 'gamepad', icon: $r('sys.symbol.gamecontroller_fill'), title: Str.get($r('app.string.settings_gamepad')) },
    { id: 'usb_driver', icon: $r('sys.symbol.charg_cable'), title: Str.get($r('app.string.settings_usb_driver')) },
    { id: 'osc', icon: $r('sys.symbol.gamecontroller'), title: Str.get($r('app.string.settings_osc')) },
    { id: 'mouse', icon: $r('sys.symbol.mouse'), title: Str.get($r('app.string.settings_mouse_touch')) },
    { id: 'host', icon: $r('sys.symbol.computer_host_fill'), title: Str.get($r('app.string.settings_host')) },
    { id: 'post_process', icon: $r('sys.symbol.wand_and_stars'), title: Str.get($r('app.string.settings_post_process')) },
    { id: 'performance', icon: $r('sys.symbol.slider_horizontal_2'), title: Str.get($r('app.string.settings_performance_debug')) },
    { id: 'ui', icon: $r('sys.symbol.display'), title: Str.get($r('app.string.settings_ui')) },
    { id: 'backup', icon: $r('sys.symbol.share'), title: Str.get($r('app.string.settings_backup')) },
    { id: 'about', icon: $r('sys.symbol.info_circle_fill'), title: Str.get($r('app.string.settings_about')) },
  ];
  
  // 解码器能力
  @State decoderCapabilities: DecoderCapabilities | null = null;
  
  // 文本输入弹窗状态
  @State showTextInputDialog: boolean = false;
  @State textInputTitle: string = '';
  @State textInputPlaceholder: string = '';
  @State textInputValue: string = '';
  private textInputCallback: ((value: string) => void) | null = null;
  private textInputDismissCallback: (() => void) | null = null;
  
  // 自定义分辨率输入弹窗状态
  @State customResWidth: string = '';
  @State customResHeight: string = '';
  @State customResAspectRatio: string = '';
  
  // 底部弹窗类型: 'text' = 文本输入, 'resolution' = 自定义分辨率
  private bottomSheetType: string = 'text';
  
  // OptionPickerDialog 配置
  private optionPickerDialogConfig: OptionPickerDialogConfig = {
    title: '',
    options: [],
    onSelect: () => {}
  };
  
  // MultiOptionPickerDialog 配置
  private multiOptionPickerDialogConfig: MultiOptionPickerDialogConfig = {
    title: '',
    options: [],
    selectedKeys: [],
    minSelected: 1,
    onSelectionChange: () => {}
  };
  
  // CustomDialogController
  private optionPickerDialogController: CustomDialogController | null = null;
  private multiOptionPickerDialogController: CustomDialogController | null = null;
  private appearanceSettingsWriter: AppearanceSettingsWriter = AppearanceSettingsWriter.getInstance();
  private appearanceWriterOwner: number = 0;
  private settingsPageVisible: boolean = false;
  private licensesDialogController: CustomDialogController | null = null;
  private privacyDialogController: CustomDialogController | null = null;
  private changelogDialogController: CustomDialogController | null = null;
  
  // 本地分辨率
  private nativeWidth: number = 0;
  private nativeHeight: number = 0;

  aboutToAppear(): void {
    this.settingsPageVisible = true;
    this.loadVersionInfo();
    this.loadNativeResolution();
    this.loadSettings();
    this.loadDecoderCapabilities();
  }

  aboutToDisappear(): void {
    this.settingsPageVisible = false;
    this.appearanceSettingsReady = false;
    this.appearanceSettingsWriter.detach(this.appearanceWriterOwner);
  }

  onPageShow(): void {
    setTimeout(() => {
      this.resumeDeveloperPendingUnlock();
    }, 250);
  }

  private loadVersionInfo(): void {
    try {
      const bundleInfo = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.appVersion = bundleInfo.versionName;
    } catch (e) {
      this.appVersion = Str.get($r('app.string.settings_unknown'));
    }
  }
  
  /**
   * 获取设备本地分辨率（始终转换为横屏格式：宽 > 高）
   */
  private loadNativeResolution(): void {
    try {
      const displayInfo = display.getDefaultDisplaySync();
      // 确保始终是横屏格式（宽 > 高）
      if (displayInfo.width >= displayInfo.height) {
        this.nativeWidth = displayInfo.width;
        this.nativeHeight = displayInfo.height;
      } else {
        // 竖屏状态下交换宽高
        this.nativeWidth = displayInfo.height;
        this.nativeHeight = displayInfo.width;
      }
      Logger.info('SettingsPageV2', `本地分辨率 (横屏): ${this.nativeWidth}x${this.nativeHeight}`);
    } catch (e) {
      Logger.error('SettingsPageV2', `获取本地分辨率失败: ${e}`);
      this.nativeWidth = 0;
      this.nativeHeight = 0;
    }
  }
  
  /**
   * 显示 Toast 提示
   * @param message 提示消息
   * @param duration 持续时间（毫秒），默认 2000ms
   */
  private showToast(message: string, duration: number = 2000): void {
    ToastQueue.show({
      message: message,
      duration: duration
    });
  }
  
  private loadDecoderCapabilities(): void {
    try {
      this.decoderCapabilities = StreamingSession.getDecoderCapabilities();
      Logger.info('SettingsPageV2', `解码器能力: H264=${this.decoderCapabilities.supportsH264}, HEVC=${this.decoderCapabilities.supportsHEVC}, AV1=${this.decoderCapabilities.supportsAV1}`);
    } catch (e) {
      Logger.error('SettingsPageV2', `获取解码器能力失败: ${e}`);
      // 默认假设只支持 H.264
      this.decoderCapabilities = {
        supportsH264: true,
        supportsHEVC: false,
        supportsAV1: false,
        maxWidth: 1920,
        maxHeight: 1080,
        maxFps: 60,
        supportsLowLatency: false,
        supports4K60: false,
        supports4K120: false,
        supports1080p120: false,
        maxInstances: 1
      };
    }
  }

  private formatResolution(value: string): string {
    return value === 'native' ? Str.get($r('app.string.settings_resolution_native_value'), this.nativeWidth, this.nativeHeight) : value;
  }

  private formatFps(value: string): string {
    return FpsValues.isCustom(value) ? Str.get($r('app.string.settings_fps_custom_value'), FpsValues.parseCustom(value)) : value;
  }

  private remoteBitrateDescription(): string {
    if (this.remoteBitrate < 0) {
      return this.bitrate === 0 ? Str.get($r('app.string.settings_remote_bitrate_follow_auto')) :
        Str.get($r('app.string.settings_remote_bitrate_follow'), this.bitrate);
    }
    return this.remoteBitrate === 0 ? Str.get($r('app.string.settings_auto_recommended')) : this.remoteBitrate.toString() + ' Mbps';
  }

  /**
   * 获取当前设置的推荐码率（Mbps）
   */
  private getRecommendedBitrateForCurrentSettings(): number {
    // 解析当前分辨率
    let width = 1920;
    let height = 1080;
    switch (this.resolution) {
      case '720p': width = 1280; height = 720; break;
      case '1080p': width = 1920; height = 1080; break;
      case '1440p': width = 2560; height = 1440; break;
      case '4K': width = 3840; height = 2160; break;
      case 'native':
        // 本机分辨率：始终横屏方向
        if (this.nativeWidth > 0 && this.nativeHeight > 0) {
          width = Math.max(this.nativeWidth, this.nativeHeight);
          height = Math.min(this.nativeWidth, this.nativeHeight);
        }
        break;
      default:
        // 尝试解析自定义分辨率格式 WIDTHxHEIGHT
        const match = this.resolution.match(/^(\d+)x(\d+)$/);
        if (match) {
          width = parseInt(match[1]);
          height = parseInt(match[2]);
        }
    }
    
    // 应用缩放
    if (this.hostScale !== 100) {
      width = Math.round(width * this.hostScale / 100);
      height = Math.round(height * this.hostScale / 100);
    }
    
    // 解析帧率
    let fps = 60;
    if (FpsValues.isCustom(this.fps)) {
      // 自定义帧率
      fps = FpsValues.parseCustom(this.fps) || 60;
    } else {
      switch (this.fps) {
        case '30 FPS': fps = 30; break;
        case '60 FPS': fps = 60; break;
        case '90 FPS': fps = 90; break;
        case '119.88 FPS': fps = 120; break;
        case '120 FPS': fps = 120; break;
        default: fps = 60; break;
      }
    }
    
    // 计算推荐码率（返回 Mbps）
    return Math.round(getRecommendedBitrate(width, height, fps) / 1000);
  }

  private async loadSettings(): Promise<void> {
    this.isLoading = true;
    this.usbDualSenseMic = undefined;
    try {
      // 视频设置
      this.resolution = await PreferencesUtil.get<string>(SettingsKeys.RESOLUTION, '1080p');
      // 加载自定义分辨率列表
      const customResStr = await PreferencesUtil.get<string>(SettingsKeys.CUSTOM_RESOLUTIONS, '');
      this.customResolutions = customResStr ? customResStr.split(',').filter(s => s.length > 0) : [];
      this.fps = await this.getEnumSetting(SettingsKeys.FPS, '60 FPS');
      this.customFps = await PreferencesUtil.get<number>(SettingsKeys.CUSTOM_FPS, 0);
      this.bitrate = await PreferencesUtil.get<number>(SettingsKeys.BITRATE, 0);
      this.remoteStreamEnabled = await this.loadBoolean(SettingsKeys.REMOTE_STREAM_ENABLED, false);
      this.remoteResolution = await PreferencesUtil.get<string>(SettingsKeys.REMOTE_RESOLUTION, '');
      this.remoteFps = await this.getEnumSetting(SettingsKeys.REMOTE_FPS, '');
      this.remoteBitrate = await PreferencesUtil.get<number>(SettingsKeys.REMOTE_BITRATE, -1);
      this.easyTierDirectEnabled = await this.loadBoolean(SettingsKeys.EASYTIER_DIRECT_ENABLED, true);
      this.bandwidthProbeEnabled = await this.loadBoolean(SettingsKeys.BANDWIDTH_PROBE_ENABLED, false);
      this.meteredBandwidthProbeEnabled = await this.loadBoolean(
        SettingsKeys.METERED_BANDWIDTH_PROBE_ENABLED, false);
      this.adaptiveBitrate = await this.loadBoolean(SettingsKeys.ADAPTIVE_BITRATE, false);
      this.videoFecPercentage = normalizeVideoFecPercentage(
        await PreferencesUtil.get<number>(SettingsKeys.VIDEO_FEC_PERCENTAGE, VIDEO_FEC_HOST));
      const fixedFec = normalizeVideoFecPercentage(
        await PreferencesUtil.get<number>(SettingsKeys.VIDEO_FEC_FIXED_PERCENTAGE, 20));
      this.fixedVideoFecPercentage = this.videoFecPercentage >= 0 ? this.videoFecPercentage : fixedFec >= 0 ? fixedFec : 20;
      this.hostScale = await PreferencesUtil.get<number>(SettingsKeys.HOST_SCALE, 100);
      this.enableHdr = await this.loadBoolean(SettingsKeys.ENABLE_HDR, false);
      this.hdrMode = await PreferencesUtil.get<string>(SettingsKeys.HDR_MODE, 'HDR10');
      this.enableHdrHighBrightness = await this.loadBoolean(SettingsKeys.ENABLE_HDR_HIGH_BRIGHTNESS, false);
      this.autoReportHdrBrightness = await this.loadBoolean(SettingsKeys.AUTO_REPORT_HDR_BRIGHTNESS, false);
      this.hdrBrightnessOverride = await this.loadBoolean(SettingsKeys.HDR_BRIGHTNESS_OVERRIDE, false);
      this.hdrPeakBrightnessNits = await PreferencesUtil.get<number>(SettingsKeys.HDR_PEAK_BRIGHTNESS_NITS, 1000);
      this.videoFormat = await this.getEnumSetting(SettingsKeys.VIDEO_FORMAT, VideoFormatIds.AUTO);
      this.stretchVideo = await this.loadBoolean(SettingsKeys.STRETCH_VIDEO, false);
      this.screenPosition = await this.getEnumSetting(SettingsKeys.SCREEN_POSITION, GridPositionIds.CENTER);
      this.screenOffsetX = await PreferencesUtil.get<number>(SettingsKeys.SCREEN_OFFSET_X, 0);
      this.screenOffsetY = await PreferencesUtil.get<number>(SettingsKeys.SCREEN_OFFSET_Y, 0);
      this.fullRange = await this.loadBoolean(SettingsKeys.FULL_RANGE, false);
      this.reverseResolution = await this.loadBoolean(SettingsKeys.REVERSE_RESOLUTION, false);
      this.rotableScreen = await this.loadBoolean(SettingsKeys.ROTABLE_SCREEN, false);
      
      // 音频设置
      this.audioConfig = await this.getEnumSetting(SettingsKeys.AUDIO_CONFIG, AudioConfigIds.STEREO);
      this.enableLocalAudio = await this.loadBoolean(SettingsKeys.ENABLE_LOCAL_AUDIO, false);
      this.enableSpatializer = await this.loadBoolean(SettingsKeys.ENABLE_SPATIALIZER, false);
      this.controlOnly = await this.loadBoolean(SettingsKeys.CONTROL_ONLY, false);
      this.enableMic = await this.loadBoolean(SettingsKeys.ENABLE_MIC, false);
      this.micBitrate = await PreferencesUtil.get<number>(SettingsKeys.MIC_BITRATE, 64);
      this.audioCompatMode = await this.loadBoolean(SettingsKeys.AUDIO_COMPAT_MODE, false);
      
      // 剪贴板同步设置
      this.enableClipboardSyncText = await this.loadBoolean(SettingsKeys.ENABLE_CLIPBOARD_SYNC_TEXT, false);
      this.enableClipboardSyncImage = await this.loadBoolean(SettingsKeys.ENABLE_CLIPBOARD_SYNC_IMAGE, false);
      
      // 输入 - 手柄设置
      this.enableVibration = await this.loadBoolean(SettingsKeys.ENABLE_VIBRATION, true);
      this.vibrationMode = await this.getEnumSetting(SettingsKeys.VIBRATION_MODE, VibrationModeIds.AUTO);
      this.gameVibrationStrength = await this.loadGameVibrationStrength();
      this.enableAudioVibration = await this.loadBoolean(SettingsKeys.ENABLE_AUDIO_VIBRATION, false);
      this.audioVibrationStrength = await PreferencesUtil.get<number>(SettingsKeys.AUDIO_VIBRATION_STRENGTH, 60);
      this.audioVibrationSceneMode = await this.getEnumSetting(SettingsKeys.AUDIO_VIBRATION_SCENE_MODE, AudioVibrationSceneIds.GAME_MOVIE);
      this.multiController = await this.loadBoolean(SettingsKeys.MULTI_CONTROLLER, true);
      this.flipFaceButtons = await this.loadBoolean(SettingsKeys.FLIP_FACE_BUTTONS, false);
      this.deadzone = await PreferencesUtil.get<number>(SettingsKeys.DEADZONE, 7);
      this.dualSenseGckMapping = await this.loadBoolean(SettingsKeys.DUALSENSE_GCK_MAPPING, true);
      this.gamepadMotionSensors = await this.loadBoolean(SettingsKeys.GAMEPAD_MOTION_SENSORS, true);
      this.gamepadMotionFallback = await this.loadBoolean(SettingsKeys.GAMEPAD_MOTION_FALLBACK, false);
      this.gamepadTouchpadMouse = await this.loadBoolean(SettingsKeys.GAMEPAD_TOUCHPAD_MOUSE, false);
      this.enableStartKeyMenu = await this.loadBoolean(SettingsKeys.ENABLE_START_KEY_MENU, true);
      this.enableKeyInterceptor = await this.loadBoolean(SettingsKeys.ENABLE_KEY_INTERCEPTOR, false);
      // 检查按键注入 API 是否可用（API 13+），不可用则强制禁用按键直通
      this.keyInterceptorAvailable = InputInterceptorService.getInstance().isInjectApiAvailable();
      if (!this.keyInterceptorAvailable && this.enableKeyInterceptor) {
        this.enableKeyInterceptor = false;
        this.saveSetting(SettingsKeys.ENABLE_KEY_INTERCEPTOR, false);
      }
      this.gcButtonHomeMapping = await PreferencesUtil.get<string>(SettingsKeys.GC_BUTTON_HOME_MAPPING, 'guide');
      this.usbDriverEnabled = await this.loadBoolean(SettingsKeys.USB_DRIVER_ENABLED, false);
      this.forceUsbDriverOnly = await this.loadBoolean(SettingsKeys.FORCE_USB_DRIVER_ONLY, false);
      this.ddkHighSpeedPolling = await this.loadBoolean(SettingsKeys.DDK_HIGH_SPEED_POLLING, false);
      this.usbForwardingEnabled = await this.loadBoolean(SettingsKeys.USB_FORWARDING_ENABLED, false);
      this.usbDualSenseMic = await SettingsService.readDualSenseMic();
      
      // 输入 - 屏幕控制器
      this.enableOnscreenControls = await this.loadBoolean(SettingsKeys.ENABLE_ONSCREEN_CONTROLS, false);
      this.enableOnscreenKeyboard = await this.loadBoolean(SettingsKeys.ENABLE_ONSCREEN_KEYBOARD, false);
      this.onlyL3R3 = await this.loadBoolean(SettingsKeys.ONLY_L3_R3, false);
      this.showGuideButton = await this.loadBoolean(SettingsKeys.SHOW_GUIDE_BUTTON, true);
      this.halfHeightOscPortrait = await this.loadBoolean(SettingsKeys.HALF_HEIGHT_OSC_PORTRAIT, true);
      this.oscOpacity = await PreferencesUtil.get<number>(SettingsKeys.OSC_OPACITY, 90);
      this.vibrateOsc = await this.loadBoolean(SettingsKeys.VIBRATE_OSC, true);
      
      // 输入 - 鼠标/触控
      this.showLocalCursor = await this.loadBoolean(SettingsKeys.SHOW_LOCAL_CURSOR, false);
      this.touchscreenTrackpad = await this.loadBoolean(SettingsKeys.TOUCHSCREEN_TRACKPAD, false);
      this.enableThreeFingerIme = await this.loadBoolean(SettingsKeys.ENABLE_THREE_FINGER_IME, true);
      this.lowLatencyTouch = await this.loadBoolean(SettingsKeys.LOW_LATENCY_TOUCH, false);
      this.enableDoubleClickDrag = await this.loadBoolean(SettingsKeys.ENABLE_DOUBLE_CLICK_DRAG, false);
      this.doubleTapTimeThreshold = await PreferencesUtil.get<number>(SettingsKeys.DOUBLE_TAP_TIME_THRESHOLD, 125);
      this.mouseNavButtons = await this.loadBoolean(SettingsKeys.MOUSE_NAV_BUTTONS, false);
      this.gameMouseMode = await this.loadBoolean(SettingsKeys.GAME_MOUSE_MODE, false);
      
      // 体感助手设置
      this.gyroAssistEnabled = await this.loadBoolean(SettingsKeys.GYRO_ASSIST_ENABLED, false);
      this.gyroSensitivity = await PreferencesUtil.get<number>(SettingsKeys.GYRO_SENSITIVITY, 1.0);
      this.gyroInvertX = await this.loadBoolean(SettingsKeys.GYRO_INVERT_X, false);
      this.gyroInvertY = await this.loadBoolean(SettingsKeys.GYRO_INVERT_Y, false);
      this.gyroActivationKey = await PreferencesUtil.get<number>(SettingsKeys.GYRO_ACTIVATION_KEY, -1);
      
      // 主机设置
      this.enableSops = await this.loadBoolean(SettingsKeys.ENABLE_SOPS, true);
      this.screenCombinationMode = await this.getEnumSetting(SettingsKeys.SCREEN_COMBINATION_MODE, ScreenCombinationModeIds.HOST_DEFAULT);
      this.lockScreenAfterDisconnect = await this.loadBoolean(SettingsKeys.LOCK_SCREEN_AFTER_DISCONNECT, false);
      
      // 高级设置
      this.decoderBufferCount = await PreferencesUtil.get<number>(SettingsKeys.DECODER_BUFFER_COUNT, 0);
      this.enableSyncDecode = await this.loadBoolean(SettingsKeys.ENABLE_SYNC_DECODE, false);  // 默认禁用
      this.enableVrr = await this.loadBoolean(SettingsKeys.ENABLE_VRR, false);  // VRR 默认禁用
      this.enableVsync = await this.loadBoolean(SettingsKeys.ENABLE_VSYNC, false);
      this.timestampImmediateFrames = await this.loadBoolean(SettingsKeys.TIMESTAMP_IMMEDIATE_FRAMES, false);
      this.enableHostPacedPresentation = await this.loadBoolean(
        SettingsKeys.ENABLE_HOST_PACED_PRESENTATION, true);
      this.enablePostProcess = await this.loadBoolean(SettingsKeys.ENABLE_POST_PROCESS, false);
      this.upscaleMode = await PreferencesUtil.get<number>(SettingsKeys.UPSCALE_MODE, 0);
      this.upscaleSharpness = await PreferencesUtil.get<number>(SettingsKeys.UPSCALE_SHARPNESS, 50);
      const legacySdrToHdr = await this.loadBoolean(SettingsKeys.SDR_TO_HDR, false);
      this.sdrToHdrMode = await PreferencesUtil.get<number>(SettingsKeys.SDR_TO_HDR_MODE, legacySdrToHdr ? 1 : 0);
      this.sdrToHdr = (this.sdrToHdrMode === 1);
      this.aihdrSupported = isAihdrSupported();
      this.sdrToHdrPeakNits = await PreferencesUtil.get<number>(SettingsKeys.SDR_TO_HDR_PEAK_NITS, 500);
      this.sdrToHdrSaturation = await PreferencesUtil.get<number>(SettingsKeys.SDR_TO_HDR_SATURATION, 130);
      this.sdrToHdrContrast = await PreferencesUtil.get<number>(SettingsKeys.SDR_TO_HDR_CONTRAST, 100);
      this.performanceMode = await this.loadBoolean(SettingsKeys.PERFORMANCE_MODE, false);  // 性能模式默认禁用
      this.enablePerfOverlay = await this.loadBoolean(SettingsKeys.ENABLE_PERF_OVERLAY, false);
      this.perfOverlayOrientation = await this.getEnumSetting(SettingsKeys.PERF_OVERLAY_ORIENTATION, PerfOverlayOrientationIds.VERTICAL);
      this.perfOverlayPosition = await this.getEnumSetting(SettingsKeys.PERF_OVERLAY_POSITION, GridPositionIds.TOP_RIGHT);
      this.perfOverlayLocked = await this.loadBoolean(SettingsKeys.PERF_OVERLAY_LOCKED, false);
      await this.appearanceSettingsWriter.load();
      if (!this.settingsPageVisible) return;
      this.appearanceWriterOwner = this.appearanceSettingsWriter.attach(
        (saved: number): void => {
          this.perfOverlayVerticalPadding = saved;
          if (this.settingsPageVisible) this.showToast(Str.get($r('app.string.settings_overlay_save_failed')));
        },
        (saved: number): void => {
          this.perfOverlayFontSize = saved;
          if (this.settingsPageVisible) this.showToast(Str.get($r('app.string.settings_overlay_save_failed')));
        }, (): void => { SettingsBackupService.scheduleAutoSave(); });
      const appearance: OverlayAppearanceValues = this.appearanceSettingsWriter.snapshot();
      this.perfOverlayVerticalPadding = appearance.padding;
      this.perfOverlayFontSize = appearance.fontSize;
      this.appearanceSettingsReady = true;
      this.perfOverlayBgOpacity = 100 - Math.round(Math.max(0, Math.min(1,
        await PreferencesUtil.get<number>(SettingsKeys.PERF_OVERLAY_BG_OPACITY, 0.53))) * 100);
      const itemsStr = await PreferencesUtil.get<string>(SettingsKeys.PERF_OVERLAY_ITEMS, 'resolution,decoder,render_fps,packet_loss,bitrate,network_latency,decode_latency');
      this.perfOverlayItems = itemsStr.split(',').filter(item => item.length > 0);
      this.latencyToast = await this.loadBoolean(SettingsKeys.LATENCY_TOAST, false);
      this.disableWarnings = await this.loadBoolean(SettingsKeys.DISABLE_WARNINGS, false);
      this.enableStun = await this.loadBoolean(SettingsKeys.ENABLE_STUN, false);
      await this.loadUsbSubnetsText(); // 自己处理读取失败，不影响其余设置项的加载
      this.enableEscMenu = await this.loadBoolean(SettingsKeys.ENABLE_ESC_MENU, true);
      this.escMenuKey = await PreferencesUtil.get<string>(SettingsKeys.ESC_MENU_KEY, 'ESC');
      this.enableBackgroundTask = await this.loadBoolean(SettingsKeys.ENABLE_BACKGROUND_TASK, true);
      
      // UI 设置
      // smallIconMode 由 UiSettings 统一管理（由 EntryAbility 在启动时预加载到 AppStorage）
      this.backgroundImageType = await PreferencesUtil.get<string>(SettingsKeys.BACKGROUND_IMAGE_TYPE, 'default');
      this.backgroundImageUrl = await PreferencesUtil.get<string>(SettingsKeys.BACKGROUND_IMAGE_URL, '');
      this.resumeStream = await this.loadBoolean(SettingsKeys.RESUME_STREAM, false);
      this.developerMode = await this.loadBoolean(SettingsKeys.DEVELOPER_MODE, false);
      this.devKeyActivated = await this.loadBoolean(SettingsKeys.DEV_KEY_ACTIVATED, false);
      await DeveloperUnlockService.restorePendingDeviceCode();
      
      // 备份
      this.autoBackupEnabled = await SettingsBackupService.isAutoBackupEnabled();
    } catch (error) {
      Logger.error('SettingsPageV2', 'Failed to load settings:', error);
      if (!this.appearanceSettingsReady && this.settingsPageVisible) {
        this.showToast(Str.get($r('app.string.settings_overlay_load_failed')));
      }
    } finally {
      this.isLoading = false;
      setTimeout(() => {
        this.resumeDeveloperPendingUnlock();
      }, 250);
    }
  }
  
  /**
   * 获取 Guide/Mode 键动作描述
   */
  private getHomeButtonActionDescription(): string {
    switch (this.gcButtonHomeMapping) {
      case 'guide': return Str.get($r('app.string.settings_home_send_guide'));
      case 'select': return Str.get($r('app.string.settings_home_send_select'));
      case 'toggle_mouse': return Str.get($r('app.string.settings_home_toggle_mouse'));
      case 'toggle_perf': return Str.get($r('app.string.settings_home_toggle_perf'));
      case 'show_menu': return Str.get($r('app.string.settings_home_show_menu'));
      case 'none': return Str.get($r('app.string.settings_home_none'));
      default: return Str.get($r('app.string.settings_home_send_guide'));
    }
  }

  private async loadBoolean(key: string, defaultVal: boolean): Promise<boolean> {
    const val = await PreferencesUtil.get<boolean>(key, defaultVal);
    if (typeof val === 'boolean') return val;
    return String(val) === 'true';
  }

  private async loadGameVibrationStrength(): Promise<number> {
    const rawValue = await PreferencesUtil.get<number | string>(
      SettingsKeys.VIBRATE_FALLBACK_STRENGTH,
      GAME_VIBRATION_STRENGTH_DEFAULT.toString()
    );
    let parsedValue = GAME_VIBRATION_STRENGTH_DEFAULT;
    let shouldRepair = false;

    if (typeof rawValue === 'number') {
      parsedValue = Number.isFinite(rawValue) ? rawValue : GAME_VIBRATION_STRENGTH_DEFAULT;
      shouldRepair = parsedValue !== rawValue;
    } else {
      const trimmedValue = rawValue.trim();
      if (trimmedValue.length === 0) {
        shouldRepair = true;
      } else {
        const numberValue = Number(trimmedValue);
        if (Number.isFinite(numberValue)) {
          parsedValue = numberValue;
        } else {
          shouldRepair = true;
        }
      }
    }

    const normalizedValue = normalizeGameVibrationStrength(parsedValue);
    if (shouldRepair || normalizedValue !== parsedValue) {
      this.saveSetting(SettingsKeys.VIBRATE_FALLBACK_STRENGTH, normalizedValue);
    }
    return normalizedValue;
  }

  /**
   * 读取枚举类设置
   *
   * 这类设置的存储值是 SettingValueIds 里的 ASCII ID，但老版本存的是中文显示
   * 文字。SettingsMigration 会在启动时改写，这里再归一化一次以防迁移尚未落盘。
   */
  private async getEnumSetting(key: string, defaultValue: string): Promise<string> {
    const stored = await PreferencesUtil.get<string>(key, defaultValue);
    return normalizeSettingValue(key, stored);
  }

  private async toggleDualSenseMic(): Promise<void> {
    if (this.isLoading || this.usbDualSenseMic === undefined || this.usbDualSenseMicSaving) return;
    this.usbDualSenseMicSaving = true;
    try {
      const enabled = !this.usbDualSenseMic;
      if (enabled) {
        try {
          const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
          const grant = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(
            context, ['ohos.permission.MICROPHONE']);
          if (grant.authResults[0] !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
            ToastQueue.show({ message: Str.get($r('app.string.settings_usb_dualsense_mic_perm_denied')), duration: 2500 });
            return;
          }
        } catch {
          ToastQueue.show({ message: Str.get($r('app.string.settings_usb_dualsense_mic_perm_error')), duration: 2500 });
          return;
        }
      }
      if (await this.saveSetting(SettingsKeys.USB_DUALSENSE_MIC, enabled)) {
        this.usbDualSenseMic = enabled;
      } else {
        // put() may have changed the live cache before flush() failed.
        this.usbDualSenseMic = await SettingsService.readDualSenseMic();
      }
    } finally {
      this.usbDualSenseMicSaving = false;
    }
  }

  private async saveSetting(key: string, value: string | boolean | number): Promise<boolean> {
    try {
      await PreferencesUtil.put(key, value);
    } catch (error) {
      Logger.error('SettingsPageV2', 'Failed to save setting:', error);
      this.showToast(Str.get($r('app.string.settings_save_failed')));
      return false;
    }
    SettingsBackupService.scheduleAutoSave();
    return true;
  }

  /**
   * 读取「USB 共享网络网段」。这一项不能像其他设置那样把读取失败当成空值：
   * 输入框会显示为空，用户一保存就把已存的网段覆盖掉。
   * 失败时保留上一次读到的值并标记为读取失败，设置项改为点按重试。返回是否读取成功。
   */
  private async loadUsbSubnetsText(): Promise<boolean> {
    try {
      const stored = await PreferencesUtil.getStrict<string>(SettingsKeys.USB_TETHER_SUBNETS, '');
      this.usbSubnetsText = parseStoredUsbSubnets(stored).join(', ');
      this.usbSubnetsLoaded = true;
      this.usbSubnetsReadFailed = false;
      return true;
    } catch (error) {
      Logger.warn('SettingsPageV2', 'Failed to load USB subnets:', error);
      this.usbSubnetsReadFailed = true;
      return false;
    }
  }

  /** 输入框里的网段是否来自最近一次成功的读取；否则拿它去保存会覆盖已存的网段 */
  private usbSubnetsTextIsStored(): boolean {
    return this.usbSubnetsLoaded && !this.usbSubnetsReadFailed;
  }

  /** USB 网段设置项副标题：未自定义时说明当前使用的是哪个内置网段 */
  private getUsbSubnetsSubtitle(): string {
    if (this.usbSubnetsReadFailed) {
      return Str.get($r('app.string.settings_usb_subnets_tap_retry'));
    }
    const extra = parseUsbSubnetList(this.usbSubnetsText).valid;
    if (extra.length === 0) {
      return Str.get($r('app.string.settings_usb_subnets_default'), UsbTetherMonitor.getDefaultSubnets().join(', '));
    }
    return extra.join(', ');
  }

  private async showUsbSubnetsInput(): Promise<void> {
    // 页面刚打开还没读完、或上次读取失败：输入框里的值不是已存的网段，保存会把它覆盖掉。先读一次，读不到就不打开输入框
    if (!this.usbSubnetsTextIsStored() && !(await this.loadUsbSubnetsText())) {
      this.showToast(Str.get($r('app.string.settings_usb_subnets_read_failed')));
      return;
    }
    // 等待读取期间用户已经离开，或者打开了别的底部输入框：不把它换成这一个，否则正在编辑的内容会丢
    if (!this.settingsPageVisible || this.showTextInputDialog) {
      return;
    }
    this.textInputTitle = Str.get($r('app.string.settings_usb_subnets_title'));
    this.textInputPlaceholder = Str.get($r('app.string.settings_usb_subnets_placeholder'));
    this.textInputValue = this.usbSubnetsText;
    this.textInputCallback = (value: string) => {
      this.applyUsbSubnets(value);
    };
    this.bottomSheetType = 'text';
    this.showTextInputDialog = true;
  }

  private async applyUsbSubnets(value: string): Promise<void> {
    if (!this.usbSubnetsTextIsStored()) {
      // 输入框打开之后设置被重新加载且读取失败：显示的值不可信，不拿它覆盖已存的网段
      this.showToast(Str.get($r('app.string.settings_usb_subnets_read_failed')));
      return;
    }
    const parsed = parseUsbSubnetList(value);
    try {
      // 以探测器规范化、去重后的结果回显，保证输入框与实际生效的列表一致
      const saved = await ComputerManager.getInstance().getUsbTetherMonitor().setExtraSubnets(parsed.valid);
      this.usbSubnetsText = saved.join(', ');
      SettingsBackupService.scheduleAutoSave();
    } catch (error) {
      Logger.error('SettingsPageV2', 'Failed to save USB subnets:', error);
      this.showToast(Str.get($r('app.string.settings_usb_subnets_save_failed')));
      return;
    }
    if (parsed.invalid.length > 0) {
      this.showToast(Str.get($r('app.string.settings_usb_subnets_ignored'), parsed.invalid.join(', ')));
    }
  }
  
  /**
   * 显示自定义选择器弹窗 - 使用 CustomDialogController
   */
  private showPicker(config: PickerConfig): void {
    Logger.info('SettingsPageV2', `SettingsPageV2: showPicker 被调用, title=${config.title}`);
    Logger.info('SettingsPageV2', `SettingsPageV2: options count = ${config.options?.length}`);
    
    // 转换为 DialogOptionItem 格式
    const options: DialogOptionItem[] = config.options.map((option: PickerOption) => {
      return {
        title: option.title,
        subtitle: option.subtitle,
        value: option.value
      } as DialogOptionItem;
    });
    
    // 配置弹窗
    this.optionPickerDialogConfig = {
      title: config.title,
      subtitle: config.subtitle,
      options: options,
      selectedValue: config.selectedValue,
      onSelect: (option: DialogOptionItem) => {
        Logger.info('SettingsPageV2', `SettingsPageV2: 选中了 ${option.title}`);
        const pickerOption: PickerOption = {
          title: option.title,
          subtitle: option.subtitle,
          value: option.value
        };
        config.onSelect(pickerOption);
      }
    };
    
    // 创建并打开弹窗
    this.optionPickerDialogController = new CustomDialogController({
      builder: OptionPickerDialog({
        config: this.optionPickerDialogConfig
      }),
      alignment: DialogAlignment.Bottom,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    
    this.optionPickerDialogController.open();
  }
  
  /**
   * 统一底部弹窗内容
   */
  private getBottomSheetTitle(): string {
    return this.bottomSheetType === 'resolution' ? Str.get($r('app.string.settings_custom_res_add_title')) : this.textInputTitle;
  }

  @Builder
  BottomSheetContent() {
    if (this.bottomSheetType === 'resolution') {
      this.CustomResolutionSheet()
    } else {
      this.TextInputSheet()
    }
  }

  /**
   * 文本输入弹窗
   */
  @Builder
  TextInputSheet() {
    // 标题 / 关闭钮 / 拖拽条由系统半模态面板提供（见 bindSheet 的 title）
    Column({ space: AppSpacing.Large }) {
      // 输入框
      TextInput({ text: this.textInputValue, placeholder: this.textInputPlaceholder })
        .width('100%')
        .height(48)
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextPrimary)
        // 白底面板上 Surface 几乎不可见，加描边区分输入区
        .backgroundColor(AppColors.Surface)
        .borderRadius(AppSizes.RadiusMedium)
        .borderWidth(1)
        .borderColor(AppColors.CardBorder)
        .padding({ left: AppSpacing.Medium, right: AppSpacing.Medium })
        .margin({ left: AppSpacing.Large, right: AppSpacing.Large })
        .onChange((value: string) => {
          this.textInputValue = value;
        })
      
      // 按钮行
      Row({ space: AppSpacing.Medium }) {
        Button(Str.get($r('app.string.settings_clear')))
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.Error)
          .backgroundColor(Color.Transparent)
          .layoutWeight(1)
          .height(48)
          .onClick(() => {
            this.textInputValue = '';
            if (this.textInputCallback) {
              this.textInputCallback('');
            }
            this.showTextInputDialog = false;
          })
        
        Button(Str.get($r('app.string.settings_cancel')))
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .backgroundColor(Color.Transparent)
          .layoutWeight(1)
          .height(48)
          .onClick(() => {
            this.showTextInputDialog = false;
          })
        
        Button(Str.get($r('app.string.settings_ok')))
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextOnPrimary)
          .backgroundColor(AppColors.Primary)
          .layoutWeight(1)
          .height(48)
          .borderRadius(AppSizes.RadiusMedium)
          .onClick(() => {
            if (this.textInputCallback) {
              this.textInputCallback(this.textInputValue);
            }
            this.showTextInputDialog = false;
          })
      }
      .width('100%')
      .padding({ left: AppSpacing.Large, right: AppSpacing.Large })
    }
    .width('100%')
    .padding({ top: AppSpacing.Small, bottom: AppSpacing.Large })
  }

  /**
   * 计算宽高比的友好描述
   */
  private calcAspectRatio(w: number, h: number): string {
    if (w <= 0 || h <= 0) return '';
    const gcd = (a: number, b: number): number => b === 0 ? a : gcd(b, a % b);
    const d = gcd(w, h);
    const rw = w / d;
    const rh = h / d;
    // 常见宽高比映射
    const ratio = w / h;
    if (Math.abs(ratio - 16 / 9) < 0.02) return '16:9';
    if (Math.abs(ratio - 16 / 10) < 0.02) return '16:10';
    if (Math.abs(ratio - 21 / 9) < 0.05) return Str.get($r('app.string.settings_ratio_21_9'));
    if (Math.abs(ratio - 32 / 9) < 0.05) return Str.get($r('app.string.settings_ratio_32_9'));
    if (Math.abs(ratio - 4 / 3) < 0.02) return '4:3';
    if (Math.abs(ratio - 3 / 2) < 0.02) return '3:2';
    if (Math.abs(ratio - 5 / 4) < 0.02) return '5:4';
    return `${rw}:${rh}`;
  }

  /**
   * 自定义分辨率输入弹窗 — 分离宽高输入 + 快捷预设
   */
  @Builder
  CustomResolutionSheet() {
    // 标题 / 关闭钮 / 拖拽条由系统半模态面板提供
    Column({ space: AppSpacing.Medium }) {
      // 宽度 × 高度 输入行
      Row({ space: AppSpacing.Small }) {
        TextInput({ text: this.customResWidth, placeholder: Str.get($r('app.string.settings_width')) })
          .type(InputType.Number)
          .width(0)
          .layoutWeight(1)
          .height(48)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextPrimary)
          .backgroundColor(AppColors.Surface)
          .borderRadius(AppSizes.RadiusMedium)
          .borderWidth(1)
          .borderColor(AppColors.CardBorder)
          .textAlign(TextAlign.Center)
          .onChange((value: string) => {
            this.customResWidth = value;
            const w = parseInt(value) || 0;
            const h = parseInt(this.customResHeight) || 0;
            this.customResAspectRatio = this.calcAspectRatio(w, h);
          })

        Text('×')
          .fontSize(20)
          .fontColor(AppColors.TextSecondary)
          .fontWeight(FontWeight.Bold)

        TextInput({ text: this.customResHeight, placeholder: Str.get($r('app.string.settings_height')) })
          .type(InputType.Number)
          .width(0)
          .layoutWeight(1)
          .height(48)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextPrimary)
          .backgroundColor(AppColors.Surface)
          .borderRadius(AppSizes.RadiusMedium)
          .borderWidth(1)
          .borderColor(AppColors.CardBorder)
          .textAlign(TextAlign.Center)
          .onChange((value: string) => {
            this.customResHeight = value;
            const w = parseInt(this.customResWidth) || 0;
            const h = parseInt(value) || 0;
            this.customResAspectRatio = this.calcAspectRatio(w, h);
          })
      }
      .width('100%')
      .padding({ left: AppSpacing.Large, right: AppSpacing.Large })

      // 宽高比提示 + 验证提示
      if (this.customResAspectRatio.length > 0) {
        Text(Str.get($r('app.string.settings_aspect_ratio'), this.customResAspectRatio))
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.Primary)
          .width('100%')
          .textAlign(TextAlign.Center)
      }

      // 常用分辨率快捷按钮
      Text(Str.get($r('app.string.settings_quick_select')))
        .fontSize(AppSizes.FontCaption)
        .fontColor(AppColors.TextSecondary)
        .width('100%')
        .padding({ left: AppSpacing.Large })

      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(8) } }) {
        ForEach([
          new ResolutionPreset(Str.get($r('app.string.settings_uw_2k')), '2560', '1080'),
          new ResolutionPreset(Str.get($r('app.string.settings_uw_qhd')), '3440', '1440'),
          new ResolutionPreset('1920×1200', '1920', '1200'),
          new ResolutionPreset('2560×1600', '2560', '1600'),
          new ResolutionPreset('1280×1024', '1280', '1024'),
          new ResolutionPreset('5120×1440', '5120', '1440'),
          new ResolutionPreset('5K', '5120', '2880'),
          new ResolutionPreset('8K', '7680', '4320'),
        ] as ResolutionPreset[], (item: ResolutionPreset) => {
          Button(item.label)
            .fontSize(AppSizes.FontCaption)
            .fontColor(AppColors.TextPrimary)
            .backgroundColor(AppColors.Surface)
            .height(32)
            .borderRadius(16)
            .borderWidth(1)
            .borderColor(AppColors.CardBorder)
            .padding({ left: 12, right: 12 })
            .onClick(() => {
              this.customResWidth = item.w;
              this.customResHeight = item.h;
              const w = parseInt(item.w);
              const h = parseInt(item.h);
              this.customResAspectRatio = this.calcAspectRatio(w, h);
            })
        })
      }
      .width('100%')
      .padding({ left: AppSpacing.Large, right: AppSpacing.Large })

      // 按钮行
      Row({ space: AppSpacing.Medium }) {
        Button(Str.get($r('app.string.settings_cancel')))
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .backgroundColor(Color.Transparent)
          .layoutWeight(1)
          .height(48)
          .onClick(() => {
            this.showTextInputDialog = false;
          })
        
        Button(Str.get($r('app.string.settings_add')))
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextOnPrimary)
          .backgroundColor(AppColors.Primary)
          .layoutWeight(1)
          .height(48)
          .borderRadius(AppSizes.RadiusMedium)
          .onClick(() => {
            const w = this.customResWidth.trim();
            const h = this.customResHeight.trim();
            if (w.length > 0 && h.length > 0) {
              this.addCustomResolution(`${w}x${h}`);
            } else {
              this.showToast(Str.get($r('app.string.settings_custom_res_enter_both')));
            }
            this.showTextInputDialog = false;
          })
      }
      .width('100%')
      .padding({ left: AppSpacing.Large, right: AppSpacing.Large })
    }
    .width('100%')
    .padding({ top: AppSpacing.Small, bottom: AppSpacing.Large })
  }

  build() {
    NavDestination() {
    Column() {
      // 标题栏
      if (this.isWideScreen) {
        this.TitleBar()
      } else {
        GridRow({ columns: 12 }) {
          GridCol({ span: { sm: 12, md: 10, lg: 8 }, offset: { sm: 0, md: 1, lg: 2 } }) {
            this.TitleBar()
          }
        }
      }
      
      // 宽屏：左导航 + 右内容 ；窄屏：垂直滚动列表
      Row() {
        if (this.isWideScreen) {
          this.SettingsSidebar()
        }
        
        // 设置列表
        Scroll() {
          GridRow({ columns: 12 }) {
            GridCol({
              span: this.isWideScreen ? 12 : { sm: 12, md: 10, lg: 8 },
              offset: this.isWideScreen ? 0 : { sm: 0, md: 1, lg: 2 }
            }) {
              Column() {
          // 视频设置
          this.SettingsGroup({
            id: 'video',
            icon: $r('sys.symbol.video_fill'),
            title: Str.get($r('app.string.settings_video')),
            items: [
              {
                title: Str.get($r('app.string.settings_resolution')),
                subtitle: this.resolution === 'native'
                  ? Str.get($r('app.string.settings_resolution_native_value'), this.nativeWidth, this.nativeHeight)
                  : this.resolution,
                type: 'select',
                action: () => this.showResolutionPicker()
              },
              {
                title: Str.get($r('app.string.settings_fps')),
                subtitle: FpsValues.isCustom(this.fps)
                  ? Str.get($r('app.string.settings_fps_custom_value'), FpsValues.parseCustom(this.fps))
                  : this.fps,
                type: 'select',
                action: () => this.showFpsPicker()
              },
              {
                title: Str.get($r('app.string.settings_bitrate_max')),
                subtitle: this.bitrate === 0 
                  ? Str.get($r('app.string.settings_bitrate_auto_recommended'), this.getRecommendedBitrateForCurrentSettings()) 
                  : (this.bandwidthProbeEnabled || this.adaptiveBitrate)
                    ? Str.get($r('app.string.settings_bitrate_max_auto_desc')) : Str.get($r('app.string.settings_bitrate_max_desc')),
                type: 'slider',
                value: this.bitrate,
                min: 1,  // 对数滑块最小值为1（0单独处理为"自动"）
                max: 800,  // 最高800 Mbps，对齐Android
                step: 1,
                unit: ' Mbps',
                isLogarithmic: true,  // 使用对数刻度，低码率精细调整，高码率粗调
                // 常用码率吸附值（会自动在对数转换后应用）
                snapValues: [5, 10, 15, 20, 30, 40, 50, 60, 80, 100, 120, 150, 200, 300, 400, 500],
                snapThreshold: 8,  // 比例阈值 8%（对数滑块自动按比例计算吸附范围）
                formatValue: (v: number) => v === 0 ? Str.get($r('app.string.settings_auto')) : `${Math.round(v)} Mbps`,
                onSliderChange: (value: number) => {
                  this.bitrate = value;
                  this.saveSetting(SettingsKeys.BITRATE, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_remote_enable')),
                subtitle: Str.get($r('app.string.settings_remote_enable_desc')),
                type: 'toggle',
                value: this.remoteStreamEnabled,
                action: () => {
                  this.remoteStreamEnabled = !this.remoteStreamEnabled;
                  this.saveSetting(SettingsKeys.REMOTE_STREAM_ENABLED, this.remoteStreamEnabled);
                }
              },
              {
                title: Str.get($r('app.string.settings_remote_resolution')),
                isRemoteChild: true,
                subtitle: this.remoteResolution === '' ? Str.get($r('app.string.settings_follow_global_value'), this.formatResolution(this.resolution)) :
                  this.formatResolution(this.remoteResolution),
                type: 'select',
                visible: this.remoteStreamEnabled,
                action: () => this.showResolutionPicker(true)
              },
              {
                title: Str.get($r('app.string.settings_remote_fps')),
                isRemoteChild: true,
                subtitle: this.remoteFps === '' ? Str.get($r('app.string.settings_follow_global_value'), this.formatFps(this.fps)) :
                  this.formatFps(this.remoteFps),
                type: 'select',
                visible: this.remoteStreamEnabled,
                action: () => this.showFpsPicker(true)
              },
              {
                title: Str.get($r('app.string.settings_remote_bitrate_max')),
                isRemoteChild: true,
                subtitle: this.remoteBitrateDescription(),
                type: 'select',
                visible: this.remoteStreamEnabled,
                action: () => this.showRemoteBitratePicker()
              },
              {
                title: Str.get($r('app.string.settings_remote_bitrate_value')),
                isRemoteChild: true,
                subtitle: Str.get($r('app.string.settings_remote_bitrate_value_desc')),
                type: 'slider',
                value: this.remoteBitrate > 0 ? this.remoteBitrate : 20,
                min: 1,
                max: 800,
                step: 1,
                unit: ' Mbps',
                isLogarithmic: true,
                snapValues: [5, 10, 15, 20, 30, 40, 50, 60, 80, 100, 120, 150, 200, 300, 400, 500],
                snapThreshold: 8,
                visible: this.remoteStreamEnabled && this.remoteBitrate > 0,
                onSliderChange: (value: number) => {
                  this.remoteBitrate = value;
                  this.saveSetting(SettingsKeys.REMOTE_BITRATE, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_probe')),
                subtitle: this.bandwidthProbeEnabled ? Str.get($r('app.string.settings_probe_on_desc')) : Str.get($r('app.string.settings_probe_off_desc')),
                type: 'toggle',
                value: this.bandwidthProbeEnabled,
                action: () => {
                  this.bandwidthProbeEnabled = !this.bandwidthProbeEnabled;
                  this.saveSetting(SettingsKeys.BANDWIDTH_PROBE_ENABLED, this.bandwidthProbeEnabled);
                }
              },
              {
                title: Str.get($r('app.string.settings_probe_metered')),
                subtitle: Str.get($r('app.string.settings_probe_metered_desc'), METERED_BANDWIDTH_PROBE_MAX_BYTES / 1024),
                type: 'toggle',
                value: this.meteredBandwidthProbeEnabled,
                visible: this.bandwidthProbeEnabled,
                action: () => {
                  this.meteredBandwidthProbeEnabled = !this.meteredBandwidthProbeEnabled;
                  this.saveSetting(SettingsKeys.METERED_BANDWIDTH_PROBE_ENABLED,
                    this.meteredBandwidthProbeEnabled);
                }
              },
              {
                title: Str.get($r('app.string.settings_abr')),
                subtitle: this.adaptiveBitrate ? Str.get($r('app.string.settings_abr_on_desc')) : Str.get($r('app.string.settings_abr_off_desc')),
                tooltip: Str.get($r('app.string.settings_abr_tip')),
                type: 'toggle',
                value: this.adaptiveBitrate,
                action: () => {
                  this.adaptiveBitrate = !this.adaptiveBitrate;
                  this.saveSetting(SettingsKeys.ADAPTIVE_BITRATE, this.adaptiveBitrate);
                }
              },
              {
                title: Str.get($r('app.string.settings_fec')),
                subtitle: this.videoFecPercentage === VIDEO_FEC_HOST ? Str.get($r('app.string.settings_fec_host')) :
                  this.videoFecPercentage === VIDEO_FEC_AUTOMATIC ? Str.get($r('app.string.settings_fec_auto_desc')) :
                  Str.get($r('app.string.settings_fec_fixed_desc'), this.videoFecPercentage),
                tooltip: Str.get($r('app.string.settings_fec_tip')),
                type: 'select',
                action: () => this.showVideoFecPicker()
              },
              {
                title: Str.get($r('app.string.settings_fec_ratio')),
                subtitle: Str.get($r('app.string.settings_fec_ratio_desc')),
                type: 'slider',
                visible: this.videoFecPercentage >= 0,
                value: this.fixedVideoFecPercentage,
                min: 0,
                max: 100,
                step: 1,
                unit: '%',
                onSliderChange: (value: number) => {
                  this.fixedVideoFecPercentage = Math.round(value);
                  this.videoFecPercentage = this.fixedVideoFecPercentage;
                  this.saveSetting(SettingsKeys.VIDEO_FEC_PERCENTAGE, this.videoFecPercentage);
                  this.saveSetting(SettingsKeys.VIDEO_FEC_FIXED_PERCENTAGE, this.fixedVideoFecPercentage);
                }
              },
              {
                title: Str.get($r('app.string.settings_host_scale')),
                subtitle: Str.get($r('app.string.settings_host_scale_desc')),
                type: 'slider',
                value: this.hostScale,
                min: 50,   // Android: 50-400%, step 10
                max: 400,
                step: 10,
                unit: '%',
                // 常用缩放比例吸附值
                snapValues: [50, 75, 100, 125, 150, 200, 300, 400],
                snapThreshold: 5,
                formatValue: (v: number) => `${v}%`,
                onSliderChange: (value: number) => {
                  this.hostScale = value;
                  this.saveSetting(SettingsKeys.HOST_SCALE, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_video_format')),
                type: 'segment',
                value: this.videoFormat,
                segmentLabels: [Str.get($r('app.string.settings_auto')), 'H.264', 'HEVC', 'AV1'],
                segmentValues: [
                  VideoFormatIds.AUTO, VideoFormatIds.H264, VideoFormatIds.HEVC, VideoFormatIds.AV1
                ],
                onSegmentChange: (value: string) => {
                  if ((value === VideoFormatIds.HEVC && !(this.decoderCapabilities?.supportsHEVC)) ||
                      (value === VideoFormatIds.AV1 && !(this.decoderCapabilities?.supportsAV1)) ||
                      (value === VideoFormatIds.H264 && !(this.decoderCapabilities?.supportsH264 ?? true))) {
                    this.showToast(Str.get($r('app.string.settings_codec_unsupported_warning'), this.getVideoFormatLabel(value)), 3000);
                  }
                  this.videoFormat = value;
                  this.saveSetting(SettingsKeys.VIDEO_FORMAT, value);
                  if (value === VideoFormatIds.H264 && this.enableHdr) {
                    this.enableHdr = false;
                    this.hdrBrightnessOverride = false;
                    this.saveSetting(SettingsKeys.ENABLE_HDR, false);
                    this.saveSetting(SettingsKeys.HDR_BRIGHTNESS_OVERRIDE, false);
                    this.showToast(Str.get($r('app.string.settings_hdr_auto_off_h264')));
                  }
                }
              },
              {
                title: Str.get($r('app.string.settings_hdr')),
                subtitle: this.videoFormat === VideoFormatIds.H264 
                  ? Str.get($r('app.string.settings_h264_no_hdr')) 
                  : Str.get($r('app.string.settings_hdr_needs_display')),
                type: 'toggle',
                value: this.enableHdr,
                disabled: this.videoFormat === VideoFormatIds.H264,
                action: () => {
                  if (this.videoFormat === VideoFormatIds.H264) {
                    this.showToast(Str.get($r('app.string.settings_h264_no_hdr_choose')));
                    return;
                  }
                  this.enableHdr = !this.enableHdr;
                  this.saveSetting(SettingsKeys.ENABLE_HDR, this.enableHdr);
                  if (!this.enableHdr && this.hdrBrightnessOverride) {
                    this.hdrBrightnessOverride = false;
                    this.saveSetting(SettingsKeys.HDR_BRIGHTNESS_OVERRIDE, false);
                  }
                }
              },
              {
                title: Str.get($r('app.string.settings_hdr_mode')),
                tooltip: this.hdrMode === 'HLG'
                  ? Str.get($r('app.string.settings_hdr_hlg_tip'))
                  : Str.get($r('app.string.settings_hdr_pq_tip')),
                type: 'segment',
                value: this.hdrMode,
                visible: this.enableHdr,
                disabled: this.videoFormat === VideoFormatIds.H264 || !this.enableHdr,
                segmentLabels: ['HDR10 (PQ)', 'HLG'],
                segmentValues: ['HDR10', 'HLG'],
                onSegmentChange: (value: string) => {
                  this.hdrMode = value;
                  this.saveSetting(SettingsKeys.HDR_MODE, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_hdr_boost')),
                subtitle: this.videoFormat === VideoFormatIds.H264
                  ? Str.get($r('app.string.settings_needs_hevc_av1'))
                  : Str.get($r('app.string.settings_hdr_boost_desc')),
                type: 'toggle',
                visible: this.enableHdr,
                value: this.enableHdrHighBrightness,
                disabled: this.videoFormat === VideoFormatIds.H264 || !this.enableHdr,
                action: () => {
                  if (this.videoFormat === VideoFormatIds.H264) {
                    this.showToast(Str.get($r('app.string.settings_h264_codec_no_hdr')));
                    return;
                  }
                  this.enableHdrHighBrightness = !this.enableHdrHighBrightness;
                  this.saveSetting(SettingsKeys.ENABLE_HDR_HIGH_BRIGHTNESS, this.enableHdrHighBrightness);
                }
              },
              {
                title: Str.get($r('app.string.settings_hdr_peak_override')),
                subtitle: this.hdrBrightnessOverride
                  ? Str.get($r('app.string.settings_hdr_peak_override_desc'), this.hdrPeakBrightnessNits)
                  : (this.developerMode && this.autoReportHdrBrightness
                    ? Str.get($r('app.string.settings_hdr_peak_auto_desc'))
                    : Str.get($r('app.string.settings_hdr_peak_host_desc'))),
                type: 'toggle',
                visible: this.enableHdr,
                value: this.hdrBrightnessOverride,
                disabled: this.videoFormat === VideoFormatIds.H264 || !this.enableHdr,
                action: () => {
                  if (this.videoFormat === VideoFormatIds.H264) {
                    this.showToast(Str.get($r('app.string.settings_h264_codec_no_hdr')));
                    return;
                  }
                  this.hdrBrightnessOverride = !this.hdrBrightnessOverride;
                  this.saveSetting(SettingsKeys.HDR_BRIGHTNESS_OVERRIDE, this.hdrBrightnessOverride);
                }
              },
              {
                title: Str.get($r('app.string.settings_hdr_peak')),
                subtitle: Str.get($r('app.string.settings_hdr_peak_desc')),
                type: 'slider',
                visible: this.enableHdr && this.hdrBrightnessOverride,
                value: this.hdrPeakBrightnessNits,
                min: 300,
                max: 4000,
                step: 50,
                unit: ' nits',
                disabled: this.videoFormat === VideoFormatIds.H264 || !this.enableHdr || !this.hdrBrightnessOverride,
                snapValues: [300, 500, 800, 1000, 1500, 2000, 4000],
                snapThreshold: 25,
                formatValue: (v: number) => v.toString() + ' nits',
                onSliderChange: (value: number) => {
                  this.hdrPeakBrightnessNits = value;
                  this.saveSetting(SettingsKeys.HDR_PEAK_BRIGHTNESS_NITS, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_stretch')),
                subtitle: Str.get($r('app.string.settings_stretch_desc')),
                type: 'toggle',
                value: this.stretchVideo,
                action: () => {
                  this.stretchVideo = !this.stretchVideo;
                  this.saveSetting(SettingsKeys.STRETCH_VIDEO, this.stretchVideo);
                }
              },
              {
                title: Str.get($r('app.string.settings_screen_position')),
                subtitle: Str.get($r('app.string.settings_screen_position_desc')),
                type: 'grid',
                visible: !this.stretchVideo,
                value: this.screenPosition,
                gridLabels: [Str.get($r('app.string.settings_pos_top_left')), Str.get($r('app.string.settings_pos_top')), Str.get($r('app.string.settings_pos_top_right')), Str.get($r('app.string.settings_pos_left')), Str.get($r('app.string.settings_pos_center')), Str.get($r('app.string.settings_pos_right')), Str.get($r('app.string.settings_pos_bottom_left')), Str.get($r('app.string.settings_pos_bottom')), Str.get($r('app.string.settings_pos_bottom_right'))],
                gridValues: [
                  GridPositionIds.TOP_LEFT, GridPositionIds.TOP, GridPositionIds.TOP_RIGHT,
                  GridPositionIds.CENTER_LEFT, GridPositionIds.CENTER, GridPositionIds.CENTER_RIGHT,
                  GridPositionIds.BOTTOM_LEFT, GridPositionIds.BOTTOM, GridPositionIds.BOTTOM_RIGHT
                ],
                gridColumns: 3,
                onGridSelect: (value: string) => {
                  this.screenPosition = value;
                  this.saveSetting(SettingsKeys.SCREEN_POSITION, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_offset_x')),
                subtitle: Str.get($r('app.string.settings_offset_x_desc')),
                type: 'slider',
                visible: !this.stretchVideo,
                value: this.screenOffsetX,
                min: -100,
                max: 100,
                step: 1,
                unit: '%',
                snapValues: [0],
                snapThreshold: 3,
                formatValue: (v: number) => `${v}%`,
                onSliderChange: (value: number) => {
                  this.screenOffsetX = value;
                  this.saveSetting(SettingsKeys.SCREEN_OFFSET_X, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_offset_y')),
                subtitle: Str.get($r('app.string.settings_offset_y_desc')),
                type: 'slider',
                visible: !this.stretchVideo,
                value: this.screenOffsetY,
                min: -100,
                max: 100,
                step: 1,
                unit: '%',
                snapValues: [0],
                snapThreshold: 3,
                formatValue: (v: number) => `${v}%`,
                onSliderChange: (value: number) => {
                  this.screenOffsetY = value;
                  this.saveSetting(SettingsKeys.SCREEN_OFFSET_Y, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_full_range')),
                subtitle: this.enableHdr
                  ? Str.get($r('app.string.settings_full_range_hdr_desc'))
                  : Str.get($r('app.string.settings_full_range_desc')),
                tooltip: Str.get($r('app.string.settings_full_range_tip')),
                type: 'toggle',
                value: this.fullRange,
                action: () => {
                  this.fullRange = !this.fullRange;
                  this.saveSetting(SettingsKeys.FULL_RANGE, this.fullRange);
                }
              },
              {
                title: Str.get($r('app.string.settings_reverse_res')),
                subtitle: Str.get($r('app.string.settings_reverse_res_desc')),
                type: 'toggle',
                value: this.reverseResolution,
                action: () => {
                  this.reverseResolution = !this.reverseResolution;
                  this.saveSetting(SettingsKeys.REVERSE_RESOLUTION, this.reverseResolution);
                }
              },
              {
                title: Str.get($r('app.string.settings_rotable')),
                subtitle: Str.get($r('app.string.settings_rotable_desc')),
                tooltip: Str.get($r('app.string.settings_rotable_tip')),
                type: 'toggle',
                value: this.rotableScreen,
                action: () => {
                  this.rotableScreen = !this.rotableScreen;
                  this.saveSetting(SettingsKeys.ROTABLE_SCREEN, this.rotableScreen);
                }
              }
            ]
          })
          
          // 音频设置
          this.SettingsGroup({
            id: 'audio',
            icon: $r('sys.symbol.speaker_wave_2_fill'),
            title: Str.get($r('app.string.settings_audio')),
            items: [
              {
                title: Str.get($r('app.string.settings_audio_config')),
                tooltip: Str.get($r('app.string.settings_audio_config_tip')),
                type: 'segment',
                value: this.audioConfig,
                segmentLabels: [Str.get($r('app.string.settings_audio_stereo')), Str.get($r('app.string.settings_audio_51_short')), Str.get($r('app.string.settings_audio_71_short'))],
                segmentValues: [
                  AudioConfigIds.STEREO, AudioConfigIds.SURROUND_51, AudioConfigIds.SURROUND_71
                ],
                onSegmentChange: (value: string) => {
                  this.audioConfig = value;
                  this.saveSetting(SettingsKeys.AUDIO_CONFIG, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_local_audio')),
                subtitle: Str.get($r('app.string.settings_local_audio_desc')),
                type: 'toggle',
                value: this.enableLocalAudio,
                action: () => {
                  this.enableLocalAudio = !this.enableLocalAudio;
                  this.saveSetting(SettingsKeys.ENABLE_LOCAL_AUDIO, this.enableLocalAudio);
                }
              },
              {
                title: Str.get($r('app.string.settings_spatial_audio')),
                subtitle: Str.get($r('app.string.settings_spatial_audio_desc')),
                type: 'toggle',
                value: this.enableSpatializer,
                action: () => {
                  this.enableSpatializer = !this.enableSpatializer;
                  this.saveSetting(SettingsKeys.ENABLE_SPATIALIZER, this.enableSpatializer);
                }
              },
              {
                title: Str.get($r('app.string.settings_audio_compat')),
                subtitle: Str.get($r('app.string.settings_audio_compat_desc')),
                type: 'toggle',
                value: this.audioCompatMode,
                action: () => {
                  this.audioCompatMode = !this.audioCompatMode;
                  this.saveSetting(SettingsKeys.AUDIO_COMPAT_MODE, this.audioCompatMode);
                }
              },
              {
                title: Str.get($r('app.string.settings_mic')),
                subtitle: this.developerMode ? Str.get($r('app.string.settings_mic_desc')) : Str.get($r('app.string.settings_needs_dev_mode')),
                type: 'toggle',
                value: this.enableMic,
                isPro: true,
                disabled: !this.developerMode,
                action: () => {
                  if (this.developerMode) {
                    this.enableMic = !this.enableMic;
                    this.saveSetting(SettingsKeys.ENABLE_MIC, this.enableMic);
                  }
                }
              },
              {
                title: Str.get($r('app.string.settings_mic_bitrate')),
                subtitle: this.developerMode ? Str.get($r('app.string.settings_mic_bitrate_desc')) : Str.get($r('app.string.settings_needs_dev_mode')),
                type: 'slider',
                visible: this.enableMic,
                value: this.micBitrate,
                min: 16,
                max: 256,
                step: 16,
                unit: ' kbps',
                isPro: true,
                disabled: !this.developerMode,
                onSliderChange: (value: number) => {
                  if (this.developerMode) {
                    this.micBitrate = value;
                    this.saveSetting(SettingsKeys.MIC_BITRATE, value);
                  }
                }
              }
            ]
          })

          // 振动设置：游戏振动与音频触感汇入同一组执行器，集中配置
          this.SettingsGroup({
            id: 'vibration',
            icon: $r('sys.symbol.waveform'),
            title: Str.get($r('app.string.settings_vibration')),
            items: [
              {
                title: Str.get($r('app.string.settings_rumble')),
                subtitle: Str.get($r('app.string.settings_rumble_desc')),
                type: 'toggle',
                value: this.enableVibration,
                action: () => {
                  this.enableVibration = !this.enableVibration;
                  this.saveSetting(SettingsKeys.ENABLE_VIBRATION, this.enableVibration);
                }
              },
              {
                title: Str.get($r('app.string.settings_rumble_strength')),
                subtitle: this.gameVibrationStrength > GAME_VIBRATION_STRENGTH_ORIGINAL ?
                  Str.get($r('app.string.settings_rumble_strength_over_desc')) :
                  Str.get($r('app.string.settings_rumble_strength_desc')),
                type: 'slider',
                visible: this.enableVibration,
                value: this.gameVibrationStrength,
                min: GAME_VIBRATION_STRENGTH_MIN,
                max: GAME_VIBRATION_STRENGTH_MAX,
                step: GAME_VIBRATION_STRENGTH_STEP,
                unit: '%',
                onSliderChange: (value: number) => {
                  this.gameVibrationStrength = normalizeGameVibrationStrength(value);
                  this.saveSetting(SettingsKeys.VIBRATE_FALLBACK_STRENGTH, this.gameVibrationStrength);
                }
              },
              {
                title: Str.get($r('app.string.settings_audio_haptics')),
                subtitle: Str.get($r('app.string.settings_audio_haptics_desc')),
                type: 'toggle',
                value: this.enableAudioVibration,
                action: () => {
                  this.enableAudioVibration = !this.enableAudioVibration;
                  this.saveSetting(SettingsKeys.ENABLE_AUDIO_VIBRATION, this.enableAudioVibration);
                }
              },
              {
                title: Str.get($r('app.string.settings_audio_haptics_strength')),
                subtitle: Str.get($r('app.string.settings_audio_haptics_strength_desc')),
                type: 'slider',
                visible: this.enableAudioVibration,
                value: this.audioVibrationStrength,
                min: 10,
                max: 100,
                step: 5,
                unit: '%',
                onSliderChange: (value: number) => {
                  this.audioVibrationStrength = value;
                  this.saveSetting(SettingsKeys.AUDIO_VIBRATION_STRENGTH, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_audio_haptics_scene')),
                type: 'segment',
                value: this.audioVibrationSceneMode,
                visible: this.enableAudioVibration,
                segmentLabels: [Str.get($r('app.string.settings_scene_game_movie_short')), Str.get($r('app.string.settings_scene_music_short')), Str.get($r('app.string.settings_auto'))],
                segmentValues: [
                  AudioVibrationSceneIds.GAME_MOVIE,
                  AudioVibrationSceneIds.MUSIC_RHYTHM,
                  AudioVibrationSceneIds.AUTO
                ],
                onSegmentChange: (value: string) => {
                  this.audioVibrationSceneMode = value;
                  this.saveSetting(SettingsKeys.AUDIO_VIBRATION_SCENE_MODE, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_rumble_mode')),
                subtitle: this.getVibrationModeSubtitle(),
                type: 'segment',
                value: this.vibrationMode,
                visible: this.enableVibration || this.enableAudioVibration,
                segmentLabels: [Str.get($r('app.string.settings_auto')), Str.get($r('app.string.settings_rumble_mode_gamepad')), Str.get($r('app.string.settings_rumble_mode_device')), Str.get($r('app.string.settings_rumble_mode_coop'))],
                segmentValues: [
                  VibrationModeIds.AUTO, VibrationModeIds.GAMEPAD_ONLY,
                  VibrationModeIds.DEVICE_ONLY, VibrationModeIds.COOP
                ],
                onSegmentChange: (value: string) => {
                  this.vibrationMode = value;
                  this.saveSetting(SettingsKeys.VIBRATION_MODE, value);
                }
              }
            ]
          })

          // 手柄设置
          this.SettingsGroup({
            id: 'gamepad',
            icon: $r('sys.symbol.gamecontroller_fill'),
            title: Str.get($r('app.string.settings_gamepad')),
            items: [
              {
                title: Str.get($r('app.string.settings_multi_controller')),
                subtitle: Str.get($r('app.string.settings_multi_controller_desc')),
                type: 'toggle',
                value: this.multiController,
                action: () => {
                  this.multiController = !this.multiController;
                  this.saveSetting(SettingsKeys.MULTI_CONTROLLER, this.multiController);
                }
              },
              {
                title: Str.get($r('app.string.settings_flip_buttons')),
                subtitle: Str.get($r('app.string.settings_flip_buttons_desc')),
                type: 'toggle',
                value: this.flipFaceButtons,
                action: () => {
                  this.flipFaceButtons = !this.flipFaceButtons;
                  this.saveSetting(SettingsKeys.FLIP_FACE_BUTTONS, this.flipFaceButtons);
                }
              },
              {
                title: Str.get($r('app.string.settings_deadzone')),
                subtitle: Str.get($r('app.string.settings_deadzone_desc')),
                type: 'slider',
                value: this.deadzone,
                min: 0,
                max: 50,
                step: 1,
                unit: '%',
                onSliderChange: (value: number) => {
                  this.deadzone = value;
                  this.saveSetting(SettingsKeys.DEADZONE, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_dualsense_gck_mapping')),
                subtitle: Str.get($r('app.string.settings_dualsense_gck_mapping_desc')),
                type: 'toggle',
                value: this.dualSenseGckMapping,
                action: () => {
                  this.dualSenseGckMapping = !this.dualSenseGckMapping;
                  this.saveSetting(SettingsKeys.DUALSENSE_GCK_MAPPING, this.dualSenseGckMapping);
                }
              },
              {
                title: Str.get($r('app.string.settings_gamepad_motion')),
                subtitle: Str.get($r('app.string.settings_gamepad_motion_desc')),
                type: 'toggle',
                value: this.gamepadMotionSensors,
                action: () => {
                  this.gamepadMotionSensors = !this.gamepadMotionSensors;
                  this.saveSetting(SettingsKeys.GAMEPAD_MOTION_SENSORS, this.gamepadMotionSensors);
                }
              },
              {
                title: Str.get($r('app.string.settings_gyro_assist')),
                subtitle: Str.get($r('app.string.settings_gyro_assist_desc')),
                type: 'toggle',
                value: this.gyroAssistEnabled,
                action: () => {
                  this.gyroAssistEnabled = !this.gyroAssistEnabled;
                  this.saveSetting(SettingsKeys.GYRO_ASSIST_ENABLED, this.gyroAssistEnabled);
                }
              },
              {
                title: Str.get($r('app.string.settings_gyro_sensitivity')),
                subtitle: Str.get($r('app.string.settings_gyro_sensitivity_desc')),
                type: 'slider',
                visible: this.gyroAssistEnabled,
                value: this.gyroSensitivity,
                min: GYRO_SENSITIVITY_MIN,
                max: GYRO_SENSITIVITY_MAX,
                step: 0.1,
                formatValue: (v: number) => `${v.toFixed(1)}x`,
                onSliderChange: (value: number) => {
                  this.gyroSensitivity = Math.round(value * 10) / 10;
                  this.saveSetting(SettingsKeys.GYRO_SENSITIVITY, this.gyroSensitivity);
                }
              },
              {
                title: Str.get($r('app.string.settings_gyro_invert_x')),
                type: 'toggle',
                visible: this.gyroAssistEnabled,
                value: this.gyroInvertX,
                action: () => {
                  this.gyroInvertX = !this.gyroInvertX;
                  this.saveSetting(SettingsKeys.GYRO_INVERT_X, this.gyroInvertX);
                }
              },
              {
                title: Str.get($r('app.string.settings_gyro_invert_y')),
                type: 'toggle',
                visible: this.gyroAssistEnabled,
                value: this.gyroInvertY,
                action: () => {
                  this.gyroInvertY = !this.gyroInvertY;
                  this.saveSetting(SettingsKeys.GYRO_INVERT_Y, this.gyroInvertY);
                }
              },
              {
                title: Str.get($r('app.string.settings_gyro_activation')),
                subtitle: Str.get($r('app.string.settings_gyro_activation_desc')),
                type: 'segment',
                visible: this.gyroAssistEnabled,
                value: String(this.gyroActivationKey),
                segmentLabels: [Str.get($r('app.string.settings_gyro_always')), 'LT', 'RT'],
                segmentValues: ['-1', '0', '1'],
                onSegmentChange: (value: string) => {
                  this.gyroActivationKey = Math.round(Number(value));
                  this.saveSetting(SettingsKeys.GYRO_ACTIVATION_KEY, this.gyroActivationKey);
                }
              },
              {
                title: Str.get($r('app.string.settings_motion_fallback')),
                subtitle: Str.get($r('app.string.settings_motion_fallback_desc')),
                type: 'toggle',
                visible: this.gamepadMotionSensors,
                value: this.gamepadMotionFallback,
                action: () => {
                  this.gamepadMotionFallback = !this.gamepadMotionFallback;
                  this.saveSetting(SettingsKeys.GAMEPAD_MOTION_FALLBACK, this.gamepadMotionFallback);
                }
              },
              {
                title: Str.get($r('app.string.settings_gamepad_touchpad_mouse')),
                subtitle: Str.get($r('app.string.settings_gamepad_touchpad_mouse_desc')),
                type: 'toggle',
                value: this.gamepadTouchpadMouse,
                action: () => {
                  this.gamepadTouchpadMouse = !this.gamepadTouchpadMouse;
                  this.saveSetting(SettingsKeys.GAMEPAD_TOUCHPAD_MOUSE, this.gamepadTouchpadMouse);
                }
              },
              {
                title: Str.get($r('app.string.settings_start_menu')),
                subtitle: Str.get($r('app.string.settings_start_menu_desc')),
                type: 'toggle',
                value: this.enableStartKeyMenu,
                action: () => {
                  this.enableStartKeyMenu = !this.enableStartKeyMenu;
                  this.saveSetting(SettingsKeys.ENABLE_START_KEY_MENU, this.enableStartKeyMenu);
                }
              },
              {
                title: Str.get($r('app.string.settings_intercept')),
                subtitle: Str.get($r('app.string.settings_intercept_desc')),
                type: 'toggle',
                value: this.enableKeyInterceptor,
                visible: this.keyInterceptorAvailable,
                action: () => {
                  this.enableKeyInterceptor = !this.enableKeyInterceptor;
                  this.saveSetting(SettingsKeys.ENABLE_KEY_INTERCEPTOR, this.enableKeyInterceptor);
                }
              },
              {
                title: Str.get($r('app.string.settings_home_action')),
                subtitle: this.getHomeButtonActionDescription(),
                type: 'select',
                value: this.gcButtonHomeMapping,
                action: () => {
                  this.showHomeButtonActionPicker();
                }
              }
            ]
          })
          
          // USB 手柄驱动
          this.SettingsGroup({
            id: 'usb_driver',
            icon: $r('sys.symbol.charg_cable'),
            title: Str.get($r('app.string.settings_usb_driver')),
            items: [
              {
                title: Str.get($r('app.string.settings_usb_rumble_led')),
                subtitle: Str.get($r('app.string.settings_usb_rumble_led_desc')),
                type: 'toggle',
                value: this.usbDriverEnabled,
                action: () => {
                  this.usbDriverEnabled = !this.usbDriverEnabled;
                  this.saveSetting(SettingsKeys.USB_DRIVER_ENABLED, this.usbDriverEnabled);
                  // 关闭 USB 驱动时，同步关闭强制模式
                  if (!this.usbDriverEnabled && this.forceUsbDriverOnly) {
                    this.forceUsbDriverOnly = false;
                    this.saveSetting(SettingsKeys.FORCE_USB_DRIVER_ONLY, false);
                  }
                  ToastQueue.show({
                    message: Str.get($r('app.string.settings_next_stream_effect')),
                    duration: 2500
                  });
                }
              },
              {
                title: Str.get($r('app.string.settings_usb_force')),
                subtitle: Str.get($r('app.string.settings_usb_force_desc')),
                type: 'toggle',
                value: this.forceUsbDriverOnly,
                visible: this.usbDriverEnabled,
                action: () => {
                  this.forceUsbDriverOnly = !this.forceUsbDriverOnly;
                  this.saveSetting(SettingsKeys.FORCE_USB_DRIVER_ONLY, this.forceUsbDriverOnly);
                  ToastQueue.show({
                    message: Str.get($r('app.string.settings_next_stream_effect')),
                    duration: 2500
                  });
                }
              },
              {
                title: Str.get($r('app.string.settings_usb_ddk')),
                subtitle: Str.get($r('app.string.settings_usb_ddk_desc')),
                type: 'toggle',
                value: this.ddkHighSpeedPolling,
                visible: this.usbDriverEnabled,
                action: () => {
                  this.ddkHighSpeedPolling = !this.ddkHighSpeedPolling;
                  this.saveSetting(SettingsKeys.DDK_HIGH_SPEED_POLLING, this.ddkHighSpeedPolling);
                  ToastQueue.show({
                    message: Str.get($r('app.string.settings_next_stream_effect')),
                    duration: 2500
                  });
                }
              },
              {
                title: Str.get($r('app.string.settings_usb_forward')),
                wrapDescription: true,
                subtitle: Str.get($r('app.string.settings_usb_forward_desc')),
                type: 'toggle',
                value: this.usbForwardingEnabled,
                action: () => {
                  this.usbForwardingEnabled = !this.usbForwardingEnabled;
                  this.saveSetting(SettingsKeys.USB_FORWARDING_ENABLED, this.usbForwardingEnabled);
                  ToastQueue.show({
                    message: Str.get($r('app.string.settings_next_stream_effect')),
                    duration: 2500
                  });
                }
              },
              {
                title: Str.get($r('app.string.settings_usb_dualsense_mic')),
                subtitle: this.isLoading ? Str.get($r('app.string.settings_usb_dualsense_mic_loading'))
                  : this.usbDualSenseMic === undefined
                    ? Str.get($r('app.string.settings_usb_dualsense_mic_read_failed'))
                    : Str.get($r('app.string.settings_usb_dualsense_mic_desc')),
                type: this.isLoading || this.usbDualSenseMic === undefined ? 'action' : 'toggle',
                value: this.usbDualSenseMic,
                disabled: this.isLoading || this.usbDualSenseMic === undefined || this.usbDualSenseMicSaving,
                action: () => { this.toggleDualSenseMic(); }
              },
              {
                title: Str.get($r('app.string.settings_gamepad_test')),
                subtitle: Str.get($r('app.string.settings_gamepad_test_desc')),
                type: 'action',
                action: () => {
                  AppNav.push('ControllerTestPage');
                }
              }
            ]
          })
          
          // 屏幕控制器设置
          this.SettingsGroup({
            id: 'osc',
            icon: $r('sys.symbol.gamecontroller'),
            title: Str.get($r('app.string.settings_osc')),
            items: [
              {
                title: Str.get($r('app.string.settings_osc_show')),
                subtitle: Str.get($r('app.string.settings_osc_show_desc')),
                type: 'toggle',
                value: this.enableOnscreenControls,
                action: () => {
                  this.enableOnscreenControls = !this.enableOnscreenControls;
                  this.saveSetting(SettingsKeys.ENABLE_ONSCREEN_CONTROLS, this.enableOnscreenControls);
                }
              },
              {
                title: Str.get($r('app.string.settings_osk_show')),
                subtitle: Str.get($r('app.string.settings_osk_show_desc')),
                type: 'toggle',
                value: this.enableOnscreenKeyboard,
                action: () => {
                  this.enableOnscreenKeyboard = !this.enableOnscreenKeyboard;
                  this.saveSetting(SettingsKeys.ENABLE_ONSCREEN_KEYBOARD, this.enableOnscreenKeyboard);
                }
              },
              {
                title: Str.get($r('app.string.settings_osc_l3r3')),
                subtitle: Str.get($r('app.string.settings_osc_l3r3_desc')),
                type: 'toggle',
                visible: this.enableOnscreenControls,
                value: this.onlyL3R3,
                action: () => {
                  this.onlyL3R3 = !this.onlyL3R3;
                  this.saveSetting(SettingsKeys.ONLY_L3_R3, this.onlyL3R3);
                }
              },
              {
                title: Str.get($r('app.string.settings_osc_guide')),
                subtitle: Str.get($r('app.string.settings_osc_guide_desc')),
                type: 'toggle',
                visible: this.enableOnscreenControls,
                value: this.showGuideButton,
                action: () => {
                  this.showGuideButton = !this.showGuideButton;
                  this.saveSetting(SettingsKeys.SHOW_GUIDE_BUTTON, this.showGuideButton);
                }
              },
              {
                title: Str.get($r('app.string.settings_osc_half')),
                subtitle: Str.get($r('app.string.settings_osc_half_desc')),
                type: 'toggle',
                visible: this.enableOnscreenControls,
                value: this.halfHeightOscPortrait,
                action: () => {
                  this.halfHeightOscPortrait = !this.halfHeightOscPortrait;
                  this.saveSetting(SettingsKeys.HALF_HEIGHT_OSC_PORTRAIT, this.halfHeightOscPortrait);
                }
              },
              {
                title: Str.get($r('app.string.settings_osc_opacity')),
                subtitle: Str.get($r('app.string.settings_osc_opacity_desc')),
                type: 'slider',
                visible: this.enableOnscreenControls,
                value: this.oscOpacity,
                min: 10,
                max: 100,
                step: 5,
                unit: '%',
                onSliderChange: (value: number) => {
                  this.oscOpacity = value;
                  this.saveSetting(SettingsKeys.OSC_OPACITY, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_osc_rumble')),
                subtitle: Str.get($r('app.string.settings_osc_rumble_desc')),
                type: 'toggle',
                visible: this.enableOnscreenControls,
                value: this.vibrateOsc,
                action: () => {
                  this.vibrateOsc = !this.vibrateOsc;
                  this.saveSetting(SettingsKeys.VIBRATE_OSC, this.vibrateOsc);
                }
              }
            ]
          })
          
          // 鼠标和触控设置
          this.SettingsGroup({
            id: 'mouse',
            icon: $r('sys.symbol.mouse'),
            title: Str.get($r('app.string.settings_mouse_and_touch')),
            items: [
              {
                title: Str.get($r('app.string.settings_local_cursor')),
                subtitle: Str.get($r('app.string.settings_local_cursor_desc')),
                type: 'toggle',
                value: this.showLocalCursor,
                action: () => {
                  this.showLocalCursor = !this.showLocalCursor;
                  this.saveSetting(SettingsKeys.SHOW_LOCAL_CURSOR, this.showLocalCursor);
                }
              },
              {
                title: Str.get($r('app.string.settings_touchpad')),
                subtitle: Str.get($r('app.string.settings_touchpad_desc')),
                type: 'toggle',
                value: this.touchscreenTrackpad,
                action: () => {
                  this.touchscreenTrackpad = !this.touchscreenTrackpad;
                  this.saveSetting(SettingsKeys.TOUCHSCREEN_TRACKPAD, this.touchscreenTrackpad);
                  // 清除菜单中选择的触摸模式，使设置页的选项在下次串流时生效
                  this.saveSetting(SettingsKeys.LAST_TOUCH_MODE, '');
                }
              },
              {
                title: Str.get($r('app.string.settings_three_finger_ime')),
                subtitle: Str.get($r('app.string.settings_three_finger_ime_desc')),
                type: 'toggle',
                value: this.enableThreeFingerIme,
                action: () => {
                  this.enableThreeFingerIme = !this.enableThreeFingerIme;
                  this.saveSetting(SettingsKeys.ENABLE_THREE_FINGER_IME, this.enableThreeFingerIme);
                }
              },
              {
                title: Str.get($r('app.string.settings_low_latency_touch')),
                subtitle: Str.get($r('app.string.settings_low_latency_touch_desc')),
                type: 'toggle',
                value: this.lowLatencyTouch,
                action: () => {
                  this.lowLatencyTouch = !this.lowLatencyTouch;
                  this.saveSetting(SettingsKeys.LOW_LATENCY_TOUCH, this.lowLatencyTouch);
                }
              },
              {
                title: Str.get($r('app.string.settings_double_tap_drag')),
                subtitle: Str.get($r('app.string.settings_double_tap_drag_desc')),
                type: 'toggle',
                value: this.enableDoubleClickDrag,
                action: () => {
                  this.enableDoubleClickDrag = !this.enableDoubleClickDrag;
                  this.saveSetting(SettingsKeys.ENABLE_DOUBLE_CLICK_DRAG, this.enableDoubleClickDrag);
                }
              },
              {
                title: Str.get($r('app.string.settings_double_tap_time')),
                subtitle: Str.get($r('app.string.settings_double_tap_time_desc')),
                type: 'slider',
                visible: this.enableDoubleClickDrag,
                value: this.doubleTapTimeThreshold,
                min: 100,
                max: 500,
                step: 50,
                unit: ' ms',
                onSliderChange: (value: number) => {
                  this.doubleTapTimeThreshold = value;
                  this.saveSetting(SettingsKeys.DOUBLE_TAP_TIME_THRESHOLD, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_mouse_nav')),
                subtitle: Str.get($r('app.string.settings_mouse_nav_desc')),
                type: 'toggle',
                value: this.mouseNavButtons,
                action: () => {
                  this.mouseNavButtons = !this.mouseNavButtons;
                  this.saveSetting(SettingsKeys.MOUSE_NAV_BUTTONS, this.mouseNavButtons);
                }
              },
              {
                title: Str.get($r('app.string.settings_game_mouse')),
                subtitle: Str.get($r('app.string.settings_game_mouse_desc')),
                type: 'toggle',
                value: this.gameMouseMode,
                action: () => {
                  this.gameMouseMode = !this.gameMouseMode;
                  this.saveSetting(SettingsKeys.GAME_MOUSE_MODE, this.gameMouseMode);
                }
              }
            ]
          })
          
          // 主机设置
          this.SettingsGroup({
            id: 'host',
            icon: $r('sys.symbol.computer_host_fill'),
            title: Str.get($r('app.string.settings_host')),
            items: [
              {
                title: Str.get($r('app.string.settings_sops')),
                subtitle: Str.get($r('app.string.settings_sops_desc')),
                type: 'toggle',
                value: this.enableSops,
                action: () => {
                  this.enableSops = !this.enableSops;
                  this.saveSetting(SettingsKeys.ENABLE_SOPS, this.enableSops);
                }
              },
              {
                title: Str.get($r('app.string.settings_screen_mode')),
                tooltip: Str.get($r('app.string.settings_screen_mode_tip')),
                type: 'segment',
                value: this.screenCombinationMode,
                segmentLabels: [Str.get($r('app.string.settings_default')), Str.get($r('app.string.settings_screen_mode_keep')), Str.get($r('app.string.settings_screen_mode_on')), Str.get($r('app.string.settings_screen_mode_primary_short')), Str.get($r('app.string.settings_screen_mode_only_short'))],
                segmentValues: [
                  ScreenCombinationModeIds.HOST_DEFAULT, ScreenCombinationModeIds.NO_OPERATION,
                  ScreenCombinationModeIds.ENSURE_ACTIVE, ScreenCombinationModeIds.ENSURE_PRIMARY,
                  ScreenCombinationModeIds.ENSURE_ONLY_DISPLAY
                ],
                onSegmentChange: (value: string) => {
                  this.screenCombinationMode = value;
                  this.saveSetting(SettingsKeys.SCREEN_COMBINATION_MODE, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_lock_after')),
                subtitle: Str.get($r('app.string.settings_lock_after_desc')),
                type: 'toggle',
                value: this.lockScreenAfterDisconnect,
                action: () => {
                  this.lockScreenAfterDisconnect = !this.lockScreenAfterDisconnect;
                  this.saveSetting(SettingsKeys.LOCK_SCREEN_AFTER_DISCONNECT, this.lockScreenAfterDisconnect);
                }
              },
              {
                title: Str.get($r('app.string.settings_clip_text')),
                subtitle: Str.get($r('app.string.settings_clip_text_desc')),
                type: 'toggle',
                value: this.enableClipboardSyncText,
                action: () => {
                  this.enableClipboardSyncText = !this.enableClipboardSyncText;
                  this.saveSetting(SettingsKeys.ENABLE_CLIPBOARD_SYNC_TEXT, this.enableClipboardSyncText);
                }
              },
              {
                title: Str.get($r('app.string.settings_clip_image')),
                subtitle: Str.get($r('app.string.settings_clip_image_desc')),
                type: 'toggle',
                value: this.enableClipboardSyncImage,
                action: () => {
                  this.enableClipboardSyncImage = !this.enableClipboardSyncImage;
                  this.saveSetting(SettingsKeys.ENABLE_CLIPBOARD_SYNC_IMAGE, this.enableClipboardSyncImage);
                }
              },
              {
                title: Str.get($r('app.string.settings_control_only')),
                subtitle: Str.get($r('app.string.settings_control_only_desc')),
                type: 'toggle',
                value: this.controlOnly,
                action: () => {
                  this.controlOnly = !this.controlOnly;
                  this.saveSetting(SettingsKeys.CONTROL_ONLY, this.controlOnly);
                }
              },
              {
                title: Str.get($r('app.string.settings_stun')),
                subtitle: Str.get($r('app.string.settings_stun_desc')),
                type: 'toggle',
                value: this.enableStun,
                action: () => {
                  this.enableStun = !this.enableStun;
                  this.saveSetting(SettingsKeys.ENABLE_STUN, this.enableStun);
                }
              },
              {
                title: Str.get($r('app.string.settings_direct_connect')),
                subtitle: Str.get($r('app.string.settings_direct_connect_desc')),
                type: 'toggle',
                value: this.easyTierDirectEnabled,
                action: () => {
                  this.easyTierDirectEnabled = !this.easyTierDirectEnabled;
                  this.saveSetting(SettingsKeys.EASYTIER_DIRECT_ENABLED, this.easyTierDirectEnabled);
                  if (!this.easyTierDirectEnabled) {
                    try {
                      EasyTierDirectService.getInstance().disable();
                    } catch (err) {
                      this.showToast(Str.get($r('app.string.main_direct_stop_failed')));
                    }
                  }
                }
              },
              {
                title: Str.get($r('app.string.settings_usb_subnets_title')),
                subtitle: this.getUsbSubnetsSubtitle(),
                tooltip: Str.get($r('app.string.settings_usb_tether_desc')) + '\n' +
                  Str.get($r('app.string.settings_usb_subnets_tip')),
                type: 'select',
                action: () => {
                  this.showUsbSubnetsInput();
                }
              }
            ]
          })

          // 后处理
          this.SettingsGroup({
            id: 'post_process',
            icon: $r('sys.symbol.wand_and_stars'),
            title: Str.get($r('app.string.settings_post_process')),
            items: [
              {
                title: Str.get($r('app.string.settings_oled_dark')),
                subtitle: Str.get($r('app.string.settings_oled_dark_desc')),
                type: 'toggle',
                value: this.enablePostProcess,
                action: () => {
                  this.enablePostProcess = !this.enablePostProcess;
                  this.saveSetting(SettingsKeys.ENABLE_POST_PROCESS, this.enablePostProcess);
                }
              },
              {
                title: Str.get($r('app.string.settings_upscale')),
                subtitle: [Str.get($r('app.string.settings_off')), Str.get($r('app.string.settings_upscale_xengine')), Str.get($r('app.string.settings_upscale_fsr')), Str.get($r('app.string.settings_upscale_auto'))][this.upscaleMode] ?? Str.get($r('app.string.settings_off')),
                type: 'select',
                action: () => this.showUpscaleModePicker()
              },
              {
                title: Str.get($r('app.string.settings_upscale_sharpness')),
                subtitle: this.upscaleSharpness <= 20 ? Str.get($r('app.string.settings_sharp_soft')) : (this.upscaleSharpness <= 50 ? Str.get($r('app.string.settings_sharp_medium')) : Str.get($r('app.string.settings_sharp_strong'))),
                type: 'slider',
                visible: this.upscaleMode !== 0,
                tooltip: Str.get($r('app.string.settings_sharp_tip')),
                value: this.upscaleSharpness,
                min: 0,
                max: 100,
                step: 5,
                unit: '%',
                formatValue: (v: number) => `${v}%`,
                onSliderChange: (value: number) => {
                  this.upscaleSharpness = value;
                  this.saveSetting(SettingsKeys.UPSCALE_SHARPNESS, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_hdr_enhance')),
                subtitle: [Str.get($r('app.string.settings_off')), Str.get($r('app.string.settings_hdr_enhance_shader_desc')), Str.get($r('app.string.settings_hdr_enhance_aihdr_desc'))][this.sdrToHdrMode] ?? Str.get($r('app.string.settings_off')),
                type: 'select',
                action: () => this.showSdrToHdrModePicker()
              },
              {
                title: Str.get($r('app.string.settings_sdr_hdr_nits')),
                subtitle: Str.get($r('app.string.settings_sdr_hdr_nits_desc')),
                type: 'slider',
                visible: this.sdrToHdrMode === 1,
                value: this.sdrToHdrPeakNits,
                min: 200,
                max: 2000,
                step: 50,
                unit: ' nits',
                formatValue: (v: number) => `${v} nits`,
                onSliderChange: (value: number) => {
                  this.sdrToHdrPeakNits = value;
                  this.saveSetting(SettingsKeys.SDR_TO_HDR_PEAK_NITS, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_sdr_hdr_saturation')),
                subtitle: Str.get($r('app.string.settings_sdr_hdr_saturation_desc')),
                type: 'slider',
                visible: this.sdrToHdrMode === 1,
                value: this.sdrToHdrSaturation,
                min: 50,
                max: 200,
                step: 5,
                unit: '%',
                formatValue: (v: number) => `${v}%`,
                onSliderChange: (value: number) => {
                  this.sdrToHdrSaturation = value;
                  this.saveSetting(SettingsKeys.SDR_TO_HDR_SATURATION, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_sdr_hdr_contrast')),
                subtitle: Str.get($r('app.string.settings_sdr_hdr_contrast_desc')),
                type: 'slider',
                visible: this.sdrToHdrMode === 1,
                value: this.sdrToHdrContrast,
                min: 50,
                max: 200,
                step: 5,
                unit: '%',
                formatValue: (v: number) => `${v}%`,
                onSliderChange: (value: number) => {
                  this.sdrToHdrContrast = value;
                  this.saveSetting(SettingsKeys.SDR_TO_HDR_CONTRAST, value);
                }
              }
            ]
          })
          
          // 性能与调试
          this.SettingsGroup({
            id: 'performance',
            icon: $r('sys.symbol.slider_horizontal_2'),
            title: Str.get($r('app.string.settings_performance_debug')),
            items: [
              {
                title: Str.get($r('app.string.settings_decoder_queue')),
                subtitle: Str.get($r('app.string.settings_decoder_queue_desc')),
                type: 'slider',
                value: this.decoderBufferCount,
                min: 0,
                max: 8,
                step: 1,
                unit: this.decoderBufferCount === 0 ? Str.get($r('app.string.settings_unit_auto')) : ' ' + Str.get($r('app.string.settings_unit_buffers')),
                onSliderChange: (value: number) => {
                  // 跳过 1，因为单缓冲不可用
                  if (value === 1) {
                    value = this.decoderBufferCount > 1 ? 0 : 2;
                  }
                  this.decoderBufferCount = value;
                  this.saveSetting(SettingsKeys.DECODER_BUFFER_COUNT, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_sync_decode')),
                subtitle: Str.get($r('app.string.settings_sync_decode_desc')),
                type: 'toggle',
                value: this.enableSyncDecode,
                action: () => {
                  this.enableSyncDecode = !this.enableSyncDecode;
                  this.saveSetting(SettingsKeys.ENABLE_SYNC_DECODE, this.enableSyncDecode);
                }
              },
              {
                title: Str.get($r('app.string.settings_vrr')),
                subtitle: Str.get($r('app.string.settings_vrr_desc')),
                type: 'toggle',
                value: this.enableVrr,
                action: () => {
                  this.enableVrr = !this.enableVrr;
                  this.saveSetting(SettingsKeys.ENABLE_VRR, this.enableVrr);
                }
              },
              {
                title: Str.get($r('app.string.settings_vsync')),
                subtitle: Str.get($r('app.string.settings_vsync_desc')),
                type: 'toggle',
                value: this.enableVsync,
                action: () => {
                  this.enableVsync = !this.enableVsync;
                  this.saveSetting(SettingsKeys.ENABLE_VSYNC, this.enableVsync);
                }
              },
              {
                title: Str.get($r('app.string.settings_phase')),
                subtitle: Str.get($r('app.string.settings_phase_desc')),
                type: 'toggle',
                value: this.enableHostPacedPresentation,
                action: () => {
                  this.enableHostPacedPresentation = !this.enableHostPacedPresentation;
                  this.saveSetting(SettingsKeys.ENABLE_HOST_PACED_PRESENTATION,
                    this.enableHostPacedPresentation);
                }
              },
              {
                title: Str.get($r('app.string.settings_perf_mode')),
                subtitle: Str.get($r('app.string.settings_perf_mode_desc')),
                type: 'toggle',
                value: this.performanceMode,
                action: () => {
                  this.performanceMode = !this.performanceMode;
                  this.saveSetting(SettingsKeys.PERFORMANCE_MODE, this.performanceMode);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay')),
                subtitle: Str.get($r('app.string.settings_overlay_desc')),
                type: 'toggle',
                value: this.enablePerfOverlay,
                action: () => {
                  this.enablePerfOverlay = !this.enablePerfOverlay;
                  this.saveSetting(SettingsKeys.ENABLE_PERF_OVERLAY, this.enablePerfOverlay);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay_orientation')),
                type: 'segment',
                value: this.perfOverlayOrientation,
                visible: this.enablePerfOverlay,
                segmentLabels: [Str.get($r('app.string.settings_horizontal')), Str.get($r('app.string.settings_vertical'))],
                segmentValues: [
                  PerfOverlayOrientationIds.HORIZONTAL, PerfOverlayOrientationIds.VERTICAL
                ],
                onSegmentChange: (value: string) => {
                  this.perfOverlayOrientation = value;
                  this.saveSetting(SettingsKeys.PERF_OVERLAY_ORIENTATION, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay_position')),
                type: 'grid',
                visible: this.enablePerfOverlay,
                value: this.perfOverlayPosition,
                gridLabels: [Str.get($r('app.string.settings_overlay_pos_top_left')), Str.get($r('app.string.settings_overlay_pos_top')), Str.get($r('app.string.settings_overlay_pos_top_right')), Str.get($r('app.string.settings_overlay_pos_left')), Str.get($r('app.string.settings_pos_center')), Str.get($r('app.string.settings_overlay_pos_right')), Str.get($r('app.string.settings_overlay_pos_bottom_left')), Str.get($r('app.string.settings_overlay_pos_bottom')), Str.get($r('app.string.settings_overlay_pos_bottom_right'))],
                gridValues: [
                  GridPositionIds.TOP_LEFT, GridPositionIds.TOP, GridPositionIds.TOP_RIGHT,
                  GridPositionIds.CENTER_LEFT, GridPositionIds.CENTER, GridPositionIds.CENTER_RIGHT,
                  GridPositionIds.BOTTOM_LEFT, GridPositionIds.BOTTOM, GridPositionIds.BOTTOM_RIGHT
                ],
                gridColumns: 3,
                onGridSelect: (value: string) => {
                  this.perfOverlayPosition = value;
                  this.saveSetting(SettingsKeys.PERF_OVERLAY_POSITION, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay_lock')),
                subtitle: Str.get($r('app.string.settings_overlay_lock_desc')),
                type: 'toggle',
                visible: this.enablePerfOverlay,
                value: this.perfOverlayLocked,
                action: () => {
                  this.perfOverlayLocked = !this.perfOverlayLocked;
                  this.saveSetting(SettingsKeys.PERF_OVERLAY_LOCKED, this.perfOverlayLocked);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay_items')),
                subtitle: Str.get($r('app.string.settings_overlay_items_count'), this.perfOverlayItems.length),
                type: 'select',
                visible: this.enablePerfOverlay,
                action: () => this.showPerfOverlayItemsPicker()
              },
              {
                title: Str.get($r('app.string.settings_overlay_preview')),
                type: 'overlayPreview',
                visible: this.enablePerfOverlay
              },
              {
                title: Str.get($r('app.string.settings_overlay_padding')),
                subtitle: Str.get($r('app.string.settings_overlay_padding_desc')),
                type: 'slider',
                visible: this.enablePerfOverlay && this.appearanceSettingsReady,
                value: this.perfOverlayVerticalPadding,
                min: 0,
                max: 32,
                step: 1,
                unit: '',
                onSliderChange: (value: number) => {
                  this.perfOverlayVerticalPadding = value;
                  this.appearanceSettingsWriter.savePadding(value);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay_size')),
                type: 'slider',
                visible: this.enablePerfOverlay && this.appearanceSettingsReady,
                value: this.perfOverlayFontSize,
                min: 8,
                max: 24,
                step: 1,
                unit: '',
                onSliderChange: (value: number) => {
                  this.perfOverlayFontSize = value;
                  this.appearanceSettingsWriter.saveFontSize(value);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay_transparency')),
                subtitle: Str.get($r('app.string.settings_overlay_transparency_desc')),
                type: 'slider',
                visible: this.enablePerfOverlay,
                value: this.perfOverlayBgOpacity,
                min: 0,
                max: 100,
                step: 1,
                unit: '%',
                onSliderChange: (value: number) => {
                  this.perfOverlayBgOpacity = value;
                  this.saveSetting(SettingsKeys.PERF_OVERLAY_BG_OPACITY, 1 - value / 100);
                }
              },
              {
                title: Str.get($r('app.string.settings_overlay_reset')),
                subtitle: Str.get($r('app.string.settings_overlay_reset_desc')),
                type: 'action',
                visible: this.enablePerfOverlay && this.appearanceSettingsReady,
                action: () => {
                  this.perfOverlayVerticalPadding = 12;
                  this.perfOverlayFontSize = 12;
                  this.perfOverlayBgOpacity = 47;
                  this.appearanceSettingsWriter.savePadding(12);
                  this.appearanceSettingsWriter.saveFontSize(12);
                  this.saveSetting(SettingsKeys.PERF_OVERLAY_BG_OPACITY, 0.53);
                }
              },
              {
                title: Str.get($r('app.string.settings_latency_toast')),
                subtitle: Str.get($r('app.string.settings_latency_toast_desc')),
                type: 'toggle',
                value: this.latencyToast,
                action: () => {
                  this.latencyToast = !this.latencyToast;
                  this.saveSetting(SettingsKeys.LATENCY_TOAST, this.latencyToast);
                }
              },
              {
                title: Str.get($r('app.string.settings_disable_warnings')),
                subtitle: Str.get($r('app.string.settings_disable_warnings_desc')),
                type: 'toggle',
                value: this.disableWarnings,
                action: () => {
                  this.disableWarnings = !this.disableWarnings;
                  this.saveSetting(SettingsKeys.DISABLE_WARNINGS, this.disableWarnings);
                }
              },
              {
                title: Str.get($r('app.string.settings_dev_mode')),
                subtitle: this.getDeveloperModeSubtitle(),
                type: 'toggle',
                value: this.developerMode,
                action: () => {
                  this.toggleDeveloperMode();
                }
              },
              {
                title: Str.get($r('app.string.settings_timestamp_immediate')),
                subtitle: Str.get($r('app.string.settings_timestamp_immediate_desc')),
                type: 'toggle',
                visible: this.developerMode,
                value: this.timestampImmediateFrames,
                action: () => {
                  this.timestampImmediateFrames = !this.timestampImmediateFrames;
                  this.saveSetting(SettingsKeys.TIMESTAMP_IMMEDIATE_FRAMES, this.timestampImmediateFrames);
                }
              },
              {
                title: Str.get($r('app.string.settings_auto_report_hdr')),
                subtitle: this.hdrBrightnessOverride
                  ? Str.get($r('app.string.settings_auto_report_hdr_override_desc'))
                  : Str.get($r('app.string.settings_auto_report_hdr_desc')),
                type: 'toggle',
                visible: this.developerMode,
                value: this.autoReportHdrBrightness,
                action: () => {
                  this.autoReportHdrBrightness = !this.autoReportHdrBrightness;
                  this.saveSetting(SettingsKeys.AUTO_REPORT_HDR_BRIGHTNESS, this.autoReportHdrBrightness);
                }
              },
              {
                title: Str.get($r('app.string.stream_brightness_diag')),
                subtitle: Str.get($r('app.string.settings_brightness_diag_desc')),
                type: 'action',
                visible: this.developerMode,
                action: () => { this.showBrightnessDiagnostics = true; }
              }
            ]
          })
          
          // UI 设置
          this.SettingsGroup({
            id: 'ui',
            icon: $r('sys.symbol.display'),
            title: Str.get($r('app.string.settings_ui')),
            items: [
              {
                title: Str.get($r('app.string.settings_small_icons')),
                subtitle: Str.get($r('app.string.settings_small_icons_desc')),
                type: 'toggle',
                value: this.smallIconMode,
                action: () => {
                  UiSettings.setSmallIconMode(!this.smallIconMode);
                }
              },
              {
                title: Str.get($r('app.string.settings_bg_image')),
                subtitle: this.getBackgroundImageTypeLabel(),
                type: 'select',
                action: () => this.showBackgroundImageTypePicker()
              },
              {
                title: Str.get($r('app.string.settings_bg_image_url')),
                subtitle: this.backgroundImageUrl || Str.get($r('app.string.settings_bg_image_default_api')),
                type: 'action',
                action: () => this.showBackgroundImageUrlInput()
              },
              {
                title: Str.get($r('app.string.settings_resume_stream')),
                subtitle: Str.get($r('app.string.settings_resume_stream_desc')),
                type: 'toggle',
                value: this.resumeStream,
                action: () => {
                  this.resumeStream = !this.resumeStream;
                  this.saveSetting(SettingsKeys.RESUME_STREAM, this.resumeStream);
                }
              },
              {
                title: Str.get($r('app.string.settings_esc_menu')),
                subtitle: Str.get($r('app.string.settings_esc_menu_desc')),
                type: 'toggle',
                value: this.enableEscMenu,
                action: () => {
                  this.enableEscMenu = !this.enableEscMenu;
                  this.saveSetting(SettingsKeys.ENABLE_ESC_MENU, this.enableEscMenu);
                }
              },
              {
                title: Str.get($r('app.string.settings_esc_menu_key')),
                type: 'segment',
                value: this.escMenuKey,
                visible: this.enableEscMenu,
                segmentLabels: ['ESC', 'F1', 'F12', '~'],
                onSegmentChange: (value: string) => {
                  this.escMenuKey = value;
                  this.saveSetting(SettingsKeys.ESC_MENU_KEY, value);
                }
              },
              {
                title: Str.get($r('app.string.settings_keep_alive')),
                subtitle: Str.get($r('app.string.settings_keep_alive_desc')),
                type: 'toggle',
                value: this.enableBackgroundTask,
                action: () => {
                  this.enableBackgroundTask = !this.enableBackgroundTask;
                  this.saveSetting(SettingsKeys.ENABLE_BACKGROUND_TASK, this.enableBackgroundTask);
                }
              }
            ]
          })
          
          // 备份与恢复
          this.SettingsGroup({
            id: 'backup',
            icon: $r('sys.symbol.share'),
            title: Str.get($r('app.string.settings_backup_restore')),
            items: [
              {
                title: Str.get($r('app.string.settings_auto_backup')),
                subtitle: this.autoBackupEnabled ? Str.get($r('app.string.settings_auto_backup_on_desc')) : Str.get($r('app.string.settings_auto_backup_off_desc')),
                type: 'toggle',
                value: this.autoBackupEnabled,
                action: async () => {
                  if (!this.autoBackupEnabled) {
                    const ok = await SettingsBackupService.enableAutoBackup();
                    this.autoBackupEnabled = ok;
                  } else {
                    await SettingsBackupService.disableAutoBackup();
                    this.autoBackupEnabled = false;
                  }
                }
              } as SettingItem,
              {
                title: Str.get($r('app.string.settings_export')),
                subtitle: Str.get($r('app.string.settings_export_desc')),
                type: 'action',
                action: () => {
                  SettingsBackupService.exportToFile();
                }
              } as SettingItem,
              {
                title: Str.get($r('app.string.settings_import')),
                subtitle: Str.get($r('app.string.settings_import_desc')),
                type: 'action',
                disabled: this.isLoading || this.usbDualSenseMicSaving,
                action: async () => {
                  if (this.isLoading || this.usbDualSenseMicSaving) return;
                  this.usbDualSenseMicSaving = true;
                  try {
                    if (await SettingsBackupService.importFromFile()) {
                      // 避免再次编辑时用导入前的网段覆盖新列表。
                      await this.loadUsbSubnetsText();
                    }
                  } finally {
                    // 导入也可能在清空旧值后失败，始终以当前偏好为准。
                    this.usbDualSenseMic = await SettingsService.readDualSenseMic();
                    this.usbDualSenseMicSaving = false;
                  }
                }
              } as SettingItem,
              {
                title: Str.get($r('app.string.settings_reset')),
                subtitle: Str.get($r('app.string.settings_reset_desc')),
                disabled: this.isLoading || this.usbDualSenseMicSaving,
                type: 'action',
                action: () => {
                  this.confirmResetSettings();
                }
              } as SettingItem
            ]
          })
          
          // 关于
          this.SettingsGroup({
            id: 'about',
            icon: $r('sys.symbol.info_circle_fill'),
            title: Str.get($r('app.string.settings_about')),
            items: [
              {
                title: Str.get($r('app.string.settings_version')),
                subtitle: this.appVersion,
                type: 'action',
                action: () => {
                  const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.appVersion);
                  pasteboard.getSystemPasteboard().setDataSync(pasteData);
                  this.showToast(Str.get($r('app.string.settings_version_copied'), this.appVersion));
                }
              },
              {
                title: Str.get($r('app.string.settings_last_diag')),
                subtitle: Str.get($r('app.string.settings_last_diag_desc')),
                type: 'action',
                action: async () => {
                  await this.copyLastStreamDiagnostics();
                }
              },
              {
                title: Str.get($r('app.string.settings_changelog')),
                subtitle: Str.get($r('app.string.settings_changelog_desc')),
                type: 'action',
                action: () => {
                  this.showChangelog();
                }
              },
              {
                title: Str.get($r('app.string.settings_open_source')),
                subtitle: 'github.com/AlkaidLab/moonlight-harmony',
                type: 'action',
                action: () => {
                  this.openUrl('https://github.com/AlkaidLab/moonlight-harmony');
                }
              },
              {
                title: 'Foundation Sunshine',
                subtitle: Str.get($r('app.string.settings_streaming_host')),
                type: 'action',
                action: () => {
                  this.openUrl('https://github.com/qiin2333/foundation-sunshine');
                }
              },
              {
                title: Str.get($r('app.string.settings_feedback')),
                subtitle: Str.get($r('app.string.settings_feedback_desc')),
                type: 'action',
                action: () => {
                  this.openUrl('https://github.com/AlkaidLab/moonlight-harmony/issues/new');
                }
              },
              {
                title: Str.get($r('app.string.settings_licenses')),
                subtitle: Str.get($r('app.string.settings_licenses_desc')),
                type: 'action',
                action: () => {
                  this.showOpenSourceLicenses();
                }
              },
              {
                title: Str.get($r('app.string.settings_privacy')),
                subtitle: Str.get($r('app.string.settings_privacy_desc')),
                type: 'action',
                action: () => {
                  this.showPrivacyPolicy();
                }
              }
            ]
          })

          
          // 底部间距
          Column()
            .height(AppSpacing.XXLarge)
              }
              .width('100%')
              .padding({ left: AppSpacing.Large, right: AppSpacing.Large })
            }
          }
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .align(Alignment.Top)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Top)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppColors.Background)
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      const width = newValue.width as number;
      this.isWideScreen = width > 840;
    })
    .bindSheet($$this.showTextInputDialog, this.BottomSheetContent(), {
      height: SheetSize.FIT_CONTENT,
      // 沉浸光感：半透明底 + 系统模糊
      backgroundColor: AppColors.CardBackground,
      blurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
      // 标题、关闭按钮、拖拽条由系统提供；不指定 preferType，形态跟随设备
      title: { title: this.getBottomSheetTitle() },
      onDisappear: () => {
        if (this.textInputDismissCallback) {
          this.textInputDismissCallback();
          this.textInputDismissCallback = null;
        }
      }
    } as SheetOptions)
    }
    .hideTitleBar(true)
    .bindSheet($$this.showBrightnessDiagnostics, this.BrightnessSheet(), {
      title: { title: Str.get($r('app.string.stream_brightness_diag')) },
      height: SheetSize.LARGE,
      backgroundColor: AppColors.Background
    } as SheetOptions)
    .onShown(() => this.onPageShow())
  }

  @Builder
  BrightnessSheet() {
    BrightnessDiagnostics()
  }

  @Builder
  TitleBar() {
    Row() {
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.ic_back'))
          .width(AppSizes.IconMedium)
          .height(AppSizes.IconMedium)
          .fillColor(AppColors.Primary)
      }
      .width(40)
      .height(40)
      .backgroundColor(AppColors.Surface)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)
      .onClick(() => AppNav.pop())

      Column() {
        Text(Str.get($r('app.string.settings_page_title')))
          .fontSize(AppSizes.FontTitle)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.Primary)
        Text(Str.get($r('app.string.settings_subtitle')))
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.TextSecondary)
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .margin({ left: AppSpacing.Medium })

      Blank()
    }
    .width('100%')
    .padding({
      left: AppSpacing.Large,
      right: AppSpacing.Large,
      top: this.topSafeHeight,
      bottom: AppSpacing.Large
    })
  }

  /** 九宫格当前值的显示文字：存储值是 ID，需换成对应格子的标签 */
  private getGridValueLabel(item: SettingItem): string {
    const value = item.value as string;
    const index = item.gridValues?.indexOf(value) ?? -1;
    return item.gridLabels?.[index] ?? value;
  }

  @Builder
  SettingsSidebar() {
    Scroll() {
      Column({ space: 4 }) {
        ForEach(this.sidebarGroups, (meta: SidebarGroupMeta) => {
          Row() {
            // 分组图标
            Column() {
              SymbolGlyph(meta.icon)
                .fontSize(16)
                .fontColor([this.expandedGroup === meta.id ? AppColors.Primary : AppColors.TextSecondary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
            }
            .width(24)
            .height(24)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)

            Text(meta.title)
              .fontSize(AppSizes.FontCaption)
              .fontWeight(this.expandedGroup === meta.id ? FontWeight.Bold : FontWeight.Normal)
              .fontColor(this.expandedGroup === meta.id ? AppColors.Primary : AppColors.TextPrimary)
              .margin({ left: AppSpacing.Small })
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .height(44)
          .padding({ left: AppSpacing.Medium, right: AppSpacing.Medium })
          .borderRadius(AppSizes.RadiusMedium)
          .backgroundColor(this.expandedGroup === meta.id ? AppColors.Surface : Color.Transparent)
          .borderWidth(this.expandedGroup === meta.id ? 1 : 0)
          .borderColor(this.expandedGroup === meta.id ? AppColors.CardBorder : Color.Transparent)
          .onClick(() => {
            this.expandedGroup = meta.id;
          })
        })
      }
      .width('100%')
      .padding({ left: AppSpacing.Medium, right: AppSpacing.Small, top: AppSpacing.Medium })
    }
    .width(208)
    .height('100%')
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .align(Alignment.Top)
  }

  @Builder
  SettingsGroup(group: SettingGroup) {
    // 宽屏模式：仅渲染当前选中的分组（侧边栏负责导航），不显示分组标题
    if (this.isWideScreen) {
      if (this.expandedGroup === group.id) {
        Column() {
          // 设置项列表 - 直接展示
          Column() {
            ForEach(group.items.filter((item: SettingItem) => item.visible !== false), (item: SettingItem, index: number) => {
              this.SettingItemView(item)

              if (index < group.items.filter((i: SettingItem) => i.visible !== false).length - 1) {
                Divider()
                  .color(AppColors.CardBorder)
                  .margin({ left: AppSpacing.Medium, right: AppSpacing.Medium })
              }
            }, (item: SettingItem) => `${item.title}_${item.value}_${item.subtitle}_${item.disabled}_${item.visible}`)
          }
          .width('100%')
          .backgroundColor(AppColors.CardBackground)
          .borderRadius(AppSizes.RadiusLarge)
          .borderWidth(1)
          .borderColor(AppColors.CardBorder)
        }
        .width('100%')
      }
    } else {
      // 窄屏模式：分组标题 + 可折叠内容
      Column() {
        // 分组标题 - 带图标的霍虹风格（可点击展开/折叠）
        Row() {
          // 分组图标
          Column() {
            SymbolGlyph(group.icon)
              .fontSize(18)
              .fontColor([AppColors.Primary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
          }
          .width(28)
          .height(28)
          .borderRadius(8)
          .backgroundColor(AppColors.Surface)
          .borderWidth(1)
          .borderColor(AppColors.CardBorder)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .margin({ right: AppSpacing.Small })

          Text(group.title.toUpperCase())
            .fontSize(AppSizes.FontCaption)
            .fontWeight(FontWeight.Bold)
            .fontColor(AppColors.Primary)
          
          Blank()
          
          // 展开/折叠箭头
          Image($r('app.media.ic_arrow_right'))
            .width(16)
            .height(16)
            .fillColor(AppColors.Primary)
            .rotate({ angle: this.expandedGroup === group.id ? 90 : 0 })
            .animation({ duration: AppAnimation.Fast, curve: Curve.EaseInOut })
        }
        .width('100%')
        .height(40)
        .alignItems(VerticalAlign.Center)
        .padding({ left: AppSpacing.Small, right: AppSpacing.Medium })
        .backgroundColor(this.expandedGroup === group.id ? AppColors.Surface : Color.Transparent)
        .borderRadius(AppSizes.RadiusMedium)
        .focusable(true)
        .focusOnTouch(true)
        .focusBox({
          margin: LengthMetrics.vp(1),
          strokeColor: ColorMetrics.rgba(0, 212, 255, 0.8),
          strokeWidth: LengthMetrics.vp(1.5)
        })
        .onKeyEvent((event: KeyEvent) => {
          if (event.type === KeyType.Down && (event.keyCode === 2054 || event.keyCode === 2050)) {
            if (this.expandedGroup === group.id) {
              this.expandedGroup = '';
            } else {
              this.expandedGroup = group.id;
            }
            return true;
          }
          return false;
        })
        .onClick(() => {
          if (this.expandedGroup === group.id) {
            this.expandedGroup = '';
          } else {
            this.expandedGroup = group.id;
          }
        })

        // 设置项容器 - 深色卡片（可折叠）
        if (this.expandedGroup === group.id) {
          Column() {
            ForEach(group.items.filter((item: SettingItem) => item.visible !== false), (item: SettingItem, index: number) => {
              this.SettingItemView(item)

              if (index < group.items.filter((i: SettingItem) => i.visible !== false).length - 1) {
                Divider()
                  .color(AppColors.CardBorder)
                  .margin({ left: AppSpacing.Medium, right: AppSpacing.Medium })
              }
            }, (item: SettingItem) => `${item.title}_${item.value}_${item.subtitle}_${item.disabled}_${item.visible}`)
          }
          .width('100%')
          .backgroundColor(AppColors.CardBackground)
          .borderRadius(AppSizes.RadiusLarge)
          .borderWidth(1)
          .borderColor(AppColors.CardBorder)
          .margin({ top: AppSpacing.Small })
          .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Fast }))
        }
      }
      .width('100%')
      .margin({ bottom: AppSpacing.Medium })
    }
  }

  @Builder
  SettingItemView(item: SettingItem) {
    if (item.type === 'overlayPreview') {
      Column() {
        PerformanceOverlayPreview({
          fontSize: this.perfOverlayFontSize,
          verticalPadding: this.perfOverlayVerticalPadding,
          backgroundTransparency: this.perfOverlayBgOpacity,
          isVertical: this.perfOverlayOrientation === PerfOverlayOrientationIds.VERTICAL
        })
      }
      .width('100%')
      .padding({ left: AppSpacing.Medium, right: AppSpacing.Medium, top: AppSpacing.Medium, bottom: AppSpacing.Medium })
    } else if (item.type === 'segment') {
      // 分段按钮布局 - 参考系统设置风格：标题 + 居中分段按钮 + 辅助说明
      Column() {
        // 标题行
        Row() {
          Text(item.title)
            .fontSize(AppSizes.FontBody)
            .fontColor(item.disabled ? AppColors.TextSecondary : AppColors.TextPrimary)

          if (item.tooltip) {
            SymbolGlyph($r('sys.symbol.info_circle'))
              .fontSize(14)
              .fontColor([item.disabled ? AppColors.TextSecondary : AppColors.TextTertiary])
              .renderingStrategy(SymbolRenderingStrategy.SINGLE)
              .margin({ left: 6 })
              .onClick(() => {
                const popupId = item.key ?? item.title
                this.activePopupKey = this.activePopupKey === popupId ? '' : popupId
              })
              .bindPopup(this.activePopupKey === (item.key ?? item.title), {
                message: item.tooltip as string,
                placement: Placement.Top,
                enableArrow: true,
                onStateChange: (e) => {
                  if (!e.isVisible) {
                    this.activePopupKey = ''
                  }
                }
              })
          }

          // Pro 标记
          if (item.isPro) {
            Text('Pro')
              .fontSize(10)
              .fontColor(AppColors.TextOnPrimary)
              .backgroundColor(AppColors.PrimaryDark)
              .borderRadius(4)
              .padding({ left: 4, right: 4, top: 1, bottom: 1 })
              .margin({ left: 6 })
          }
        }
        .alignItems(VerticalAlign.Center)
        .width('100%')

        // 分段选择器 - 居中显示，宽屏下受 maxWidth 448vp 约束
        Column() {
          InlineSegmentPicker({
            labels: item.segmentLabels ?? [],
            selectedValue: item.value as string ?? '',
            values: item.segmentValues ?? [],
            disabled: item.disabled ?? false,
            onValueChange: (value: string) => {
              if (item.onSegmentChange) {
                item.onSegmentChange(value);
              }
            }
          })
        }
          .margin({ top: AppSpacing.Medium })

        // 辅助说明文字（置于分段按钮下方，作为脚注）
        if (item.subtitle) {
          Text(item.subtitle)
            .fontSize(AppSizes.FontCaption)
            .fontColor(AppColors.TextTertiary)
            .margin({ top: AppSpacing.XSmall })
            .width('100%')
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ left: AppSpacing.Medium, right: AppSpacing.Medium, top: AppSpacing.Medium, bottom: AppSpacing.Medium })
    } else if (item.type === 'grid') {
      // 九宫格位置选择器 — 独占一行，模拟屏幕 + 位置圆点
      Column({ space: AppSpacing.Small }) {
        // 标题行
        Row() {
          Text(item.title)
            .fontSize(AppSizes.FontBody)
            .fontColor(item.disabled ? AppColors.TextSecondary : AppColors.TextPrimary)
          Blank()
          // 显示当前选中值
          Text(this.getGridValueLabel(item))
            .fontSize(AppSizes.FontCaption)
            .fontColor(AppColors.Primary)
        }
        .width('100%')

        // 模拟屏幕 — 深色矩形内 3×3 圆点
        Grid() {
          ForEach(item.gridLabels ?? [], (label: string, idx: number) => {
            GridItem() {
              Column()
                .width((item.value as string) === (item.gridValues ? item.gridValues[idx] : label) ? 14 : 8)
                .height((item.value as string) === (item.gridValues ? item.gridValues[idx] : label) ? 14 : 8)
                .borderRadius(7)
                .backgroundColor(
                  (item.value as string) === (item.gridValues ? item.gridValues[idx] : label)
                    ? AppColors.Primary : 'transparent'
                )
                .borderWidth(1.5)
                .borderColor(
                  (item.value as string) === (item.gridValues ? item.gridValues[idx] : label)
                    ? AppColors.Primary : AppColors.TextTertiary
                )
                .shadow(
                  (item.value as string) === (item.gridValues ? item.gridValues[idx] : label)
                    ? { radius: 6, color: AppColors.PrimaryGlow, offsetX: 0, offsetY: 0 }
                    : { radius: 0, color: 'transparent', offsetX: 0, offsetY: 0 }
                )
            }
            .onClick(() => {
              if (!item.disabled && item.onGridSelect) {
                item.onGridSelect(item.gridValues ? item.gridValues[idx] : label);
              }
            })
          }, (label: string, idx: number) => `grid_${label}_${idx}_${item.value}`)
        }
        .columnsTemplate('1fr 1fr 1fr')
        .rowsTemplate('1fr '.repeat(Math.ceil((item.gridLabels?.length ?? 9) / (item.gridColumns ?? 3))).trim())
        .width('100%')
        .constraintSize({ maxWidth: 280 })
        .height(100)
        .backgroundColor(AppColors.SurfaceDark)
        .borderRadius(12)
        .borderWidth(1)
        .borderColor(AppColors.CardBorder)
        .padding(12)

        // 辅助说明
        if (item.subtitle) {
          Text(item.subtitle)
            .fontSize(AppSizes.FontCaption)
            .fontColor(AppColors.TextTertiary)
            .width('100%')
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .padding({ left: AppSpacing.Medium, right: AppSpacing.Medium, top: AppSpacing.Medium, bottom: AppSpacing.Medium })
    } else {
      // 原有布局：标题左侧 + 控件右侧
      Row() {
        // 文字内容
        Column() {
          Row() {
            Text(item.title)
              .fontSize(AppSizes.FontBody)
              .fontColor(item.disabled ? AppColors.TextSecondary : AppColors.TextPrimary)

            if (item.tooltip) {
              SymbolGlyph($r('sys.symbol.info_circle'))
                .fontSize(14)
                .fontColor([item.disabled ? AppColors.TextSecondary : AppColors.TextTertiary])
                .renderingStrategy(SymbolRenderingStrategy.SINGLE)
                .margin({ left: 6 })
                .onClick(() => {
                  const popupId = item.key ?? item.title
                  this.activePopupKey = this.activePopupKey === popupId ? '' : popupId
                })
                .bindPopup(this.activePopupKey === (item.key ?? item.title), {
                  message: item.tooltip as string,
                  placement: Placement.Top,
                  enableArrow: true,
                  onStateChange: (e) => {
                    if (!e.isVisible) {
                      this.activePopupKey = ''
                    }
                  }
                })
            }
            
            // Pro 标记
            if (item.isPro) {
              Text('Pro')
                .fontSize(10)
                .fontColor(AppColors.TextOnPrimary)
                .backgroundColor(AppColors.PrimaryDark)
                .borderRadius(4)
                .padding({ left: 4, right: 4, top: 1, bottom: 1 })
                .margin({ left: 6 })
            }
          }
          .alignItems(VerticalAlign.Center)

          if (item.subtitle) {
            Text(item.subtitle)
              .fontSize(AppSizes.FontCaption)
              .fontColor(AppColors.TextSecondary)
              .margin({ top: 2 })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        // 右侧控件
        if (item.type === 'toggle') {
          Toggle({ type: ToggleType.Switch, isOn: item.value as boolean })
            .selectedColor(AppColors.Primary)
            .enabled(!item.disabled)
            .onChange(() => {
              if (item.action && !item.disabled) {
                item.action();
              }
            })
        } else if (item.type === 'slider') {
          // 使用公共滑块组件
          Column() {
            SettingSlider({
              config: {
                value: item.value as number,
                min: item.min ?? 0,
                max: item.max ?? 100,
                step: item.step,
                unit: item.unit,
                isLogarithmic: item.isLogarithmic,
                snapValues: item.snapValues,
                snapThreshold: item.snapThreshold,
                formatValue: item.formatValue,
                onChange: (value: number) => {
                  if (item.onSliderChange) {
                    item.onSliderChange(value);
                  }
                }
              }
            })
          }
            .width(210)
            .opacity(item.disabled ? 0.5 : 1.0)
        } else if (item.type === 'select' || item.type === 'action') {
          Image($r('app.media.ic_arrow_right'))
            .width(16)
            .height(16)
            .fillColor(item.disabled ? AppColors.TextSecondary : AppColors.Primary)
        }
      }
      .width('100%')
      .constraintSize({ minHeight: item.type === 'slider' ? 70 : 60 })
      .padding({
        left: item.isRemoteChild ? AppSpacing.Medium + 16 : AppSpacing.Medium, right: AppSpacing.Medium,
        top: item.wrapDescription ? AppSpacing.Small : 0, bottom: item.wrapDescription ? AppSpacing.Small : 0
      })
      .backgroundColor(item.isRemoteChild ? AppColors.SurfaceDark : Color.Transparent)
      .focusable(!item.disabled)
      .focusOnTouch(true)
      .focusBox({
        margin: LengthMetrics.vp(1),
        strokeColor: ColorMetrics.rgba(74, 222, 128, 0.8),
        strokeWidth: LengthMetrics.vp(1.5)
      })
      .onKeyEvent((event: KeyEvent) => {
        if (event.type === KeyType.Down && !item.disabled) {
          // A键/回车 → 触发操作
          if (event.keyCode === 2054 || event.keyCode === 2050) {
            if (item.type === 'toggle' && item.action) {
              item.action();
            } else if (item.action) {
              item.action();
            }
            return true;
          }
        }
        return false;
      })
      .onClick(() => {
        if (item.disabled) return;
        Logger.info('SettingsPageV2', `SettingsPageV2: 点击设置项 ${item.title}, type=${item.type}, hasAction=${!!item.action}`);
        if (item.type !== 'toggle' && item.action) {
          Logger.info('SettingsPageV2', `SettingsPageV2: 执行 action`);
          item.action();
        }
      })
    }
  }

  private showUpscaleModePicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_off')), subtitle: Str.get($r('app.string.settings_upscale_off_desc')), value: 0 } as PickerOption,
      { title: Str.get($r('app.string.settings_upscale_xengine')), subtitle: Str.get($r('app.string.settings_upscale_xengine_desc')), value: 1 } as PickerOption,
      { title: Str.get($r('app.string.settings_upscale_fsr')), subtitle: Str.get($r('app.string.settings_upscale_fsr_desc')), value: 2 } as PickerOption,
      { title: Str.get($r('app.string.settings_auto')), subtitle: Str.get($r('app.string.settings_upscale_auto_desc')), value: 3 } as PickerOption,
    ];

    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_upscale_mode')),
      subtitle: Str.get($r('app.string.settings_upscale_mode_desc')),
      selectedValue: this.upscaleMode,
      options: options,
      onSelect: (option: PickerOption) => {
        const value = option.value as number;
        this.upscaleMode = value;
        this.saveSetting(SettingsKeys.UPSCALE_MODE, value);
      }
    };
    this.showPicker(config);
  }

  private showSdrToHdrModePicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_off')), subtitle: Str.get($r('app.string.settings_hdr_enhance_off_desc')), value: 0 } as PickerOption,
      { title: Str.get($r('app.string.settings_hdr_enhance_shader')), subtitle: Str.get($r('app.string.settings_hdr_enhance_shader_opt')), value: 1 } as PickerOption,
    ];
    if (this.aihdrSupported) {
      options.push({ title: 'AIHDR', subtitle: Str.get($r('app.string.settings_hdr_enhance_aihdr_opt')), value: 2 } as PickerOption);
    }

    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_hdr_enhance')),
      subtitle: this.aihdrSupported ? Str.get($r('app.string.settings_hdr_enhance_picker_desc')) : Str.get($r('app.string.settings_hdr_enhance_picker_no_ai')),
      selectedValue: this.sdrToHdrMode,
      options: options,
      onSelect: (option: PickerOption) => {
        const value = option.value as number;
        this.sdrToHdrMode = value;
        this.sdrToHdr = (value === 1);
        this.saveSetting(SettingsKeys.SDR_TO_HDR_MODE, value);
        this.saveSetting(SettingsKeys.SDR_TO_HDR, this.sdrToHdr);
      }
    };
    this.showPicker(config);
  }

  private showResolutionPicker(remote: boolean = false): void {
    this.customResolutionForRemote = remote;
    // 预设分辨率（对齐Android）
    const presetOptions: PickerOption[] = [
      { title: '720p', subtitle: '1280×720', value: '720p' } as PickerOption,
      { title: '1080p', subtitle: '1920×1080', value: '1080p' } as PickerOption,
      { title: '1440p', subtitle: '2560×1440', value: '1440p' } as PickerOption,
      { title: '4K', subtitle: '3840×2160', value: '4K' } as PickerOption
    ];
    
    // 添加本地分辨率选项（如果有效且不与预设重复）
    const nativeOptions: PickerOption[] = [];
    if (this.nativeWidth > 0 && this.nativeHeight > 0) {
      // 检查是否与预设分辨率重复
      const isPreset = presetOptions.some(opt => {
        const val = opt.value as string;
        switch (val) {
          case '720p': return this.nativeWidth === 1280 && this.nativeHeight === 720;
          case '1080p': return this.nativeWidth === 1920 && this.nativeHeight === 1080;
          case '1440p': return this.nativeWidth === 2560 && this.nativeHeight === 1440;
          case '4K': return this.nativeWidth === 3840 && this.nativeHeight === 2160;
          default: return false;
        }
      });
      
      if (!isPreset) {
        nativeOptions.push({
          title: Str.get($r('app.string.settings_native_res')),
          subtitle: `${this.nativeWidth}×${this.nativeHeight}`,
          value: 'native'
        } as PickerOption);
      }
    }
    
    // 添加自定义分辨率
    const customOptions: PickerOption[] = this.customResolutions
      .filter(res => {
        // 排除与本地分辨率重复的自定义分辨率
        const nativeValue = `${this.nativeWidth}x${this.nativeHeight}`;
        return res !== nativeValue;
      })
      .map(res => {
        const parts = res.split('x');
        return { 
          title: res, 
          subtitle: Str.get($r('app.string.settings_custom_res_value'), parts[0], parts[1]), 
          value: res 
        } as PickerOption;
      });
    
    // 添加"自定义..."选项
    const customActionOption: PickerOption = {
      title: Str.get($r('app.string.settings_custom_more')),
      subtitle: Str.get($r('app.string.settings_custom_res_any')),
      value: 'custom_input'
    } as PickerOption;
    
    // 添加"管理自定义"选项（仅已有自定义分辨率时显示）
    const manageOptions: PickerOption[] = [];
    if (this.customResolutions.length > 0) {
      manageOptions.push(
        { title: Str.get($r('app.string.settings_custom_res_manage')), subtitle: Str.get($r('app.string.settings_custom_res_manage_desc'), this.customResolutions.length), value: 'manage_custom' } as PickerOption
      );
    }
    
    const inheritOptions: PickerOption[] = remote ? [
      { title: Str.get($r('app.string.settings_follow_global')), subtitle: Str.get($r('app.string.settings_current_value'), this.formatResolution(this.resolution)), value: '' } as PickerOption
    ] : [];
    const allOptions = [...inheritOptions, ...presetOptions, ...nativeOptions, ...customOptions,
      customActionOption, ...manageOptions];
    
    const config: PickerConfig = {
      title: remote ? Str.get($r('app.string.settings_select_remote_res')) : Str.get($r('app.string.settings_select_res')),
      subtitle: Str.get($r('app.string.settings_select_res_desc')),
      selectedValue: remote ? this.remoteResolution : this.resolution,
      options: allOptions,
      onSelect: (option: PickerOption) => {
        const value = option.value as string;
        if (value === 'custom_input') {
          // 延迟打开输入框，等待 picker dialog 关闭动画完成
          this.customResolutionForRemote = remote;
          setTimeout(() => this.showAddResolutionInput(), 200);
        } else if (value === 'manage_custom') {
          setTimeout(() => this.showCustomResolutionDialog(), 200);
        } else {
          if (remote) {
            this.remoteResolution = value;
            this.saveSetting(SettingsKeys.REMOTE_RESOLUTION, value);
          } else {
            this.resolution = value;
            this.saveSetting(SettingsKeys.RESOLUTION, value);
          }
        }
      }
    };
    this.showPicker(config);
  }

  /**
   * 显示自定义分辨率管理对话框 — 支持逐个删除和添加
   */
  private showCustomResolutionDialog(): void {
    // 将已有的自定义分辨率显示为可删除的选项
    const existingOptions: PickerOption[] = this.customResolutions.map(res => {
      const parts = res.split('x');
      const w = parseInt(parts[0]) || 0;
      const h = parseInt(parts[1]) || 0;
      const ratio = this.calcAspectRatio(w, h);
      return {
        title: `${parts[0]}×${parts[1]}`,
        subtitle: ratio ? Str.get($r('app.string.settings_custom_res_tap_delete_ratio'), ratio) : Str.get($r('app.string.settings_custom_res_tap_delete')),
        value: `delete:${res}`
      } as PickerOption;
    });

    // 添加操作选项
    const actionOptions: PickerOption[] = [
      { title: Str.get($r('app.string.settings_custom_res_add_new')), subtitle: Str.get($r('app.string.settings_custom_res_enter')), value: 'action:add' } as PickerOption,
    ];
    if (this.customResolutions.length > 0) {
      actionOptions.push(
        { title: Str.get($r('app.string.settings_custom_res_clear')), subtitle: Str.get($r('app.string.settings_custom_res_clear_desc'), this.customResolutions.length), value: 'action:clear' } as PickerOption
      );
    }

    const allOptions = [...existingOptions, ...actionOptions];
    
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_custom_res_manage_title')),
      subtitle: this.customResolutions.length > 0 ? Str.get($r('app.string.settings_custom_res_count'), this.customResolutions.length) : Str.get($r('app.string.settings_custom_res_none')),
      selectedValue: '',
      options: allOptions,
      onSelect: (option: PickerOption) => {
        const value = option.value as string;
        if (value === 'action:add') {
          // 延迟打开输入框，等待 picker dialog 关闭动画完成
          setTimeout(() => this.showAddResolutionInput(), 200);
        } else if (value === 'action:clear') {
          this.clearAllCustomResolutions();
        } else if (value.startsWith('delete:')) {
          const res = value.substring(7);
          this.removeCustomResolution(res);
        }
      }
    };
    this.showPicker(config);
  }

  /**
   * 显示添加分辨率输入框 - 使用文本输入弹窗
   */
  private showAddResolutionInput(): void {
    this.customResWidth = '';
    this.customResHeight = '';
    this.customResAspectRatio = '';
    this.bottomSheetType = 'resolution';
    this.showTextInputDialog = true;
  }

  /**
   * 显示预定义的常用自定义分辨率供选择（备用）
   */
  private showPredefinedCustomResolutions(): void {
    const predefinedResolutions: PickerOption[] = [
      { title: Str.get($r('app.string.settings_uw21_2k')), subtitle: '2560×1080', value: '2560x1080' } as PickerOption,
      { title: Str.get($r('app.string.settings_uw21_qhd')), subtitle: '3440×1440', value: '3440x1440' } as PickerOption,
      { title: Str.get($r('app.string.settings_uw21_4k')), subtitle: '5120×2160', value: '5120x2160' } as PickerOption,
      { title: Str.get($r('app.string.settings_uw32_1080')), subtitle: '3840×1080', value: '3840x1080' } as PickerOption,
      { title: Str.get($r('app.string.settings_uw32_1440')), subtitle: '5120×1440', value: '5120x1440' } as PickerOption,
      { title: '16:10 WUXGA', subtitle: '1920×1200', value: '1920x1200' } as PickerOption,
      { title: '16:10 WQXGA', subtitle: '2560×1600', value: '2560x1600' } as PickerOption,
      { title: '4:3 XGA', subtitle: '1024×768', value: '1024x768' } as PickerOption,
      { title: '4:3 SXGA', subtitle: '1280×1024', value: '1280x1024' } as PickerOption,
      { title: '5K', subtitle: '5120×2880', value: '5120x2880' } as PickerOption,
      { title: '8K UHD', subtitle: '7680×4320', value: '7680x4320' } as PickerOption,
    ].filter(opt => !this.customResolutions.includes(opt.value as string));

    if (predefinedResolutions.length === 0) {
      this.showToast(Str.get($r('app.string.settings_custom_res_all_added')));
      return;
    }

    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_custom_res_select')),
      subtitle: Str.get($r('app.string.settings_custom_res_select_desc')),
      selectedValue: '',
      options: predefinedResolutions,
      onSelect: (option: PickerOption) => {
        this.addCustomResolution(option.value as string);
      }
    };
    this.showPicker(config);
  }

  /**
   * 添加自定义分辨率
   */
  private addCustomResolution(resolution: string): void {
    // 验证格式
    const match = resolution.match(/^(\d+)x(\d+)$/);
    if (!match) {
      this.showToast(Str.get($r('app.string.settings_custom_res_bad_format')));
      return;
    }

    const width = parseInt(match[1]);
    const height = parseInt(match[2]);

    // 验证范围
    if (width < 320 || width > 7680) {
      this.showToast(Str.get($r('app.string.settings_custom_res_width_range')));
      return;
    }
    if (height < 240 || height > 4320) {
      this.showToast(Str.get($r('app.string.settings_custom_res_height_range')));
      return;
    }
    
    // 验证偶数并提供修正建议
    if (width % 2 !== 0 || height % 2 !== 0) {
      const correctedWidth = width % 2 !== 0 ? width + 1 : width;
      const correctedHeight = height % 2 !== 0 ? height + 1 : height;
      this.showToast(Str.get($r('app.string.settings_custom_res_even'), correctedWidth, correctedHeight), 3000);
      return;
    }

    // 检查是否已存在
    if (this.customResolutions.includes(resolution)) {
      if (this.customResolutionForRemote) {
        this.remoteResolution = resolution;
        this.saveSetting(SettingsKeys.REMOTE_RESOLUTION, resolution);
        this.customResolutionForRemote = false;
        this.showToast(Str.get($r('app.string.settings_remote_res_selected'), resolution));
      } else {
        this.showToast(Str.get($r('app.string.settings_custom_res_exists')));
      }
      return;
    }

    // 添加并保存
    this.customResolutions = [...this.customResolutions, resolution];
    this.saveCustomResolutions();
    if (this.customResolutionForRemote) {
      this.remoteResolution = resolution;
      this.saveSetting(SettingsKeys.REMOTE_RESOLUTION, resolution);
      this.customResolutionForRemote = false;
    }
    this.showToast(Str.get($r('app.string.settings_custom_res_added'), resolution));
  }

  /**
   * 删除单个自定义分辨率
   */
  private removeCustomResolution(resolution: string): void {
    const idx = this.customResolutions.indexOf(resolution);
    if (idx === -1) {
      this.showToast(Str.get($r('app.string.settings_custom_res_missing')));
      return;
    }
    this.customResolutions = this.customResolutions.filter(r => r !== resolution);
    this.saveCustomResolutions();
    if (this.remoteResolution === resolution) {
      this.remoteResolution = '';
      this.saveSetting(SettingsKeys.REMOTE_RESOLUTION, '');
    }
    // 如果当前正在使用被删除的分辨率，回退到 1080p
    if (this.resolution === resolution) {
      this.resolution = '1080p';
      this.saveSetting(SettingsKeys.RESOLUTION, '1080p');
      this.showToast(Str.get($r('app.string.settings_custom_res_deleted_fallback'), resolution));
    } else {
      this.showToast(Str.get($r('app.string.settings_custom_res_deleted'), resolution));
    }
  }

  /**
   * 清空所有自定义分辨率
   */
  private clearAllCustomResolutions(): void {
    if (this.customResolutions.length === 0) {
      this.showToast(Str.get($r('app.string.settings_custom_res_nothing_to_clear')));
      return;
    }

    try {
      // 官方替代 API：UIContext 作用域的 showDialog（全局 promptAction.showDialog 已废弃）
      this.getUIContext().getPromptAction().showDialog({
        title: Str.get($r('app.string.settings_custom_res_clear_confirm')),
        message: Str.get($r('app.string.settings_custom_res_clear_confirm_msg'), this.customResolutions.length),
        buttons: [
          { text: Str.get($r('app.string.settings_ok')), color: AppColors.Error },
          { text: Str.get($r('app.string.settings_cancel')), color: AppColors.TextSecondary }
        ]
      }).then((result) => {
        if (result.index === 0) {
          this.customResolutions = [];
          this.saveCustomResolutions();
          if (/^\d+x\d+$/.test(this.remoteResolution)) {
            this.remoteResolution = '';
            this.saveSetting(SettingsKeys.REMOTE_RESOLUTION, '');
          }
          this.showToast(Str.get($r('app.string.settings_custom_res_cleared')));
        }
      }).catch((err: Error) => {
        Logger.warn('SettingsPageV2', `清空自定义分辨率弹窗交互失败: ${err.message}`);
      });
    } catch (e) {
      // 弹窗唤起失败仅记录日志，不影响页面其它功能
      Logger.warn('SettingsPageV2', `清空自定义分辨率确认弹窗唤起失败: ${e}`);
    }
  }

  /**
   * 确认还原默认设置
   */
  private confirmResetSettings(): void {
    if (this.isLoading || this.usbDualSenseMicSaving) return;
    try {
      this.getUIContext().getPromptAction().showDialog({
        title: Str.get($r('app.string.settings_reset')),
        message: Str.get($r('app.string.settings_reset_confirm_msg')),
        buttons: [
          { text: Str.get($r('app.string.settings_reset_confirm_button')), color: AppColors.Error },
          { text: Str.get($r('app.string.settings_cancel')), color: AppColors.TextSecondary }
        ]
      }).then(async (result) => {
        if (result.index === 0) {
          if (this.isLoading || this.usbDualSenseMicSaving) {
            this.showToast(Str.get($r('app.string.settings_busy_retry')));
            return;
          }
          this.isLoading = true;
          const appearanceWasReady = this.appearanceSettingsReady;
          try {
            const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
            this.appearanceSettingsReady = false;
            const appearance: OverlayAppearanceValues = { padding: 12, fontSize: 12 };
            // 清空排进 USB 网段的写入队列（withSubnetsReplaced）：在途的网段保存先落盘再被清空，
            // 清空期间新提交的保存排在还原之后生效。空值不写入：偏好已经清空，
            // 键不在就是默认网段；多写一次只会在存储失败时让已经还原成功的设置仍显示旧值
            await this.appearanceSettingsWriter.replacePreferences((): Promise<void> =>
              ComputerManager.getInstance().getUsbTetherMonitor().withSubnetsReplaced(
                (): Promise<void> => PreferencesUtil.clear(context), ''), appearance);
            await this.loadSettings();
            this.showToast(Str.get($r('app.string.settings_reset_done')));
          } catch (e) {
            this.usbDualSenseMic = await SettingsService.readDualSenseMic();
            this.isLoading = false;
            this.appearanceSettingsReady = appearanceWasReady;
            this.showToast(Str.get($r('app.string.settings_reset_failed')));
          }
        }
      }).catch((err: Error) => {
        Logger.warn('SettingsPageV2', `还原默认设置弹窗交互失败: ${err.message}`);
      });
    } catch (e) {
      // 弹窗唤起失败仅记录日志，不影响页面其它功能
      Logger.warn('SettingsPageV2', `还原默认设置确认弹窗唤起失败: ${e}`);
    }
  }

  /**
   * 保存自定义分辨率到存储
   */
  private saveCustomResolutions(): void {
    const resStr = this.customResolutions.join(',');
    this.saveSetting(SettingsKeys.CUSTOM_RESOLUTIONS, resStr);
  }

  private showFpsPicker(remote: boolean = false): void {
    this.customFpsForRemote = remote;
    const supportedRates = getSupportedDisplayRates();
    // Older systems may not expose capabilities. Keep standard choices available.
    const deviceRefreshRate = supportedRates.length > 0 ? Math.max(...supportedRates) : 144;
    const matchedRate: number = Math.round(deviceRefreshRate);

    // 基础帧率选项（所有设备通用）
    const presetOptions: PickerOption[] = [
      { title: '30 FPS', subtitle: Str.get($r('app.string.settings_fps_30_desc')), value: '30 FPS' } as PickerOption,
      { title: '60 FPS', subtitle: Str.get($r('app.string.settings_fps_60_desc')), value: '60 FPS' } as PickerOption,
    ];

    // 根据设备刷新率动态添加高帧率选项
    if (matchedRate >= 90) {
      presetOptions.push({ title: '90 FPS', subtitle: Str.get($r('app.string.settings_fps_90_desc')), value: '90 FPS' } as PickerOption);
    }
    if (matchedRate >= 120) {
      presetOptions.push(
        { title: '119.88 FPS', subtitle: Str.get($r('app.string.settings_fps_ntsc_desc')), value: '119.88 FPS' } as PickerOption,
        { title: '120 FPS', subtitle: Str.get($r('app.string.settings_fps_120_desc')), value: '120 FPS' } as PickerOption
      );
    }
    if (matchedRate >= 144) {
      presetOptions.push({ title: '144 FPS', subtitle: Str.get($r('app.string.settings_fps_144_desc')), value: '144 FPS' } as PickerOption);
    }
    // 如果设备刷新率不在预设中（如 165Hz, 240Hz 等），动态添加
    const knownRates: number[] = [30, 60, 90, 120, 144];
    if (matchedRate > 60 && matchedRate <= 360 && !knownRates.includes(matchedRate)) {
      presetOptions.push({
        title: matchedRate.toString() + ' FPS',
        subtitle: Str.get($r('app.string.settings_fps_match_screen'), deviceRefreshRate),
        value: matchedRate.toString() + ' FPS'
      } as PickerOption);
    }
    
    // 如果有自定义帧率，添加到选项中
    const customOptions: PickerOption[] = [];
    if (this.customFps > 0) {
      customOptions.push({
        title: `${this.customFps} FPS`,
        subtitle: Str.get($r('app.string.settings_custom_fps')),
        value: FpsValues.makeCustom(this.customFps)
      } as PickerOption);
    }
    if (!remote && FpsValues.isCustom(this.fps) &&
      this.fps !== FpsValues.makeCustom(this.customFps)) {
      customOptions.push({
        title: this.fps.split(':')[1] + ' FPS',
        subtitle: Str.get($r('app.string.settings_custom_fps_global')),
        value: this.fps
      });
    }
    if (remote && FpsValues.isCustom(this.remoteFps) &&
      this.remoteFps !== FpsValues.makeCustom(this.customFps)) {
      customOptions.push({
        title: `${this.remoteFps.split(':')[1]} FPS`,
        subtitle: Str.get($r('app.string.settings_custom_fps_remote')),
        value: this.remoteFps
      } as PickerOption);
    }
    
    // 添加"自定义..."选项
    const customActionOption: PickerOption = {
      title: Str.get($r('app.string.settings_custom_more')),
      subtitle: Str.get($r('app.string.settings_custom_fps_any')),
      value: 'custom_input'
    } as PickerOption;
    
    const inheritOptions: PickerOption[] = remote ? [
      { title: Str.get($r('app.string.settings_follow_global')), subtitle: Str.get($r('app.string.settings_current_value'), this.formatFps(this.fps)), value: '' } as PickerOption
    ] : [];
    const options = [...inheritOptions, ...presetOptions, ...customOptions, customActionOption];
    
    const config: PickerConfig = {
      title: remote ? Str.get($r('app.string.settings_select_remote_fps')) : Str.get($r('app.string.settings_select_fps')),
      subtitle: supportedRates.length > 0 ? Str.get($r('app.string.settings_select_fps_desc'), deviceRefreshRate) : Str.get($r('app.string.settings_select_fps_unknown_desc')),
      selectedValue: remote ? this.remoteFps : this.fps,
      options: options,
      onSelect: (option: PickerOption) => {
        const value = option.value as string;
        if (value === 'custom_input') {
          // 延迟打开输入框，等待 picker dialog 关闭动画完成
          setTimeout(() => this.showCustomFpsInput(), 200);
        } else {
          if (remote) {
            this.remoteFps = value;
            this.saveSetting(SettingsKeys.REMOTE_FPS, value);
          } else {
            this.fps = value;
            this.saveSetting(SettingsKeys.FPS, value);
          }
        }
      }
    };
    this.showPicker(config);
  }

  /**
   * 显示 Guide/Mode 键动作选择器
   */
  private showHomeButtonActionPicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_home_send_guide')), subtitle: 'Xbox Guide / PS Home / Mode', value: 'guide' } as PickerOption,
      { title: Str.get($r('app.string.settings_home_send_select')), subtitle: Str.get($r('app.string.settings_home_select_desc')), value: 'select' } as PickerOption,
      { title: Str.get($r('app.string.settings_home_toggle_mouse')), subtitle: Str.get($r('app.string.settings_home_toggle_mouse_desc')), value: 'toggle_mouse' } as PickerOption,
      { title: Str.get($r('app.string.settings_home_toggle_perf')), subtitle: Str.get($r('app.string.settings_home_toggle_perf_desc')), value: 'toggle_perf' } as PickerOption,
      { title: Str.get($r('app.string.settings_home_show_menu')), subtitle: Str.get($r('app.string.settings_home_show_menu_desc')), value: 'show_menu' } as PickerOption,
      { title: Str.get($r('app.string.settings_home_none')), subtitle: Str.get($r('app.string.settings_home_none_desc')), value: 'none' } as PickerOption,
    ];

    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_home_action')),
      subtitle: Str.get($r('app.string.settings_home_picker_desc')),
      selectedValue: this.gcButtonHomeMapping,
      options: options,
      onSelect: (option: PickerOption) => {
        const value = option.value as string;
        this.gcButtonHomeMapping = value;
        this.saveSetting(SettingsKeys.GC_BUTTON_HOME_MAPPING, value);
        // 通知 GamepadManager 更新映射
        GamepadManager.getInstance().updateGCButton2313Action(value as 'guide' | 'select' | 'toggle_mouse' | 'toggle_perf' | 'show_menu' | 'none');
      }
    };
    this.showPicker(config);
  }

  /**
   * 显示自定义帧率输入框
   */
  private showCustomFpsInput(): void {
    this.textInputTitle = Str.get($r('app.string.settings_custom_fps'));
    this.textInputPlaceholder = Str.get($r('app.string.settings_custom_fps_placeholder'));
    this.textInputValue = this.customFpsForRemote && FpsValues.isCustom(this.remoteFps) ?
      this.remoteFps.split(':')[1] : this.customFps > 0 ? this.customFps.toString() : '';
    this.textInputCallback = (value: string) => {
      if (value && value.trim()) {
        this.setCustomFps(value.trim());
      }
    };
    this.bottomSheetType = 'text';
    this.showTextInputDialog = true;
  }

  /**
   * 设置自定义帧率
   */
  private setCustomFps(value: string): void {
    const fps = parseInt(value);
    
    // 验证帧率值
    if (!/^\d+$/.test(value) || isNaN(fps)) {
      this.showToast(Str.get($r('app.string.settings_custom_fps_invalid')));
      return;
    }
    
    if (fps < 10 || fps > 360) {
      this.showToast(Str.get($r('app.string.settings_custom_fps_range')));
      return;
    }
    
    // 远程帧率保存在独立设置中，避免覆盖全局的自定义选项。
    if (this.customFpsForRemote) {
      this.remoteFps = FpsValues.makeCustom(fps);
      this.saveSetting(SettingsKeys.REMOTE_FPS, this.remoteFps);
      this.customFpsForRemote = false;
    } else {
      this.customFps = fps;
      this.saveSetting(SettingsKeys.CUSTOM_FPS, fps);
      this.fps = FpsValues.makeCustom(fps);
      this.saveSetting(SettingsKeys.FPS, this.fps);
    }
    
    this.showToast(Str.get($r('app.string.settings_custom_fps_set'), fps));
  }

  // 已转换为 Slider，保留空方法以防未来需要
  private showBitratePicker(): void { }

  private showRemoteBitratePicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_follow_global')), subtitle: this.bitrate === 0 ? Str.get($r('app.string.settings_remote_bitrate_auto')) :
        this.bitrate.toString() + ' Mbps', value: -1 } as PickerOption,
      { title: Str.get($r('app.string.settings_auto_recommended')), subtitle: Str.get($r('app.string.settings_remote_bitrate_auto_desc')), value: 0 } as PickerOption,
      { title: Str.get($r('app.string.settings_manual')), subtitle: Str.get($r('app.string.settings_remote_bitrate_manual_desc')), value: 1 } as PickerOption
    ];
    this.showPicker({
      title: Str.get($r('app.string.settings_remote_bitrate_max')),
      selectedValue: this.remoteBitrate > 0 ? 1 : this.remoteBitrate,
      options: options,
      onSelect: (option: PickerOption) => {
        const value = option.value as number;
        this.remoteBitrate = value > 0
          ? (this.remoteBitrate > 0 ? this.remoteBitrate : this.bitrate > 0 ? this.bitrate : 20)
          : value;
        this.saveSetting(SettingsKeys.REMOTE_BITRATE, this.remoteBitrate);
      }
    });
  }

  private showAudioConfigPicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_audio_stereo')), subtitle: Str.get($r('app.string.settings_audio_stereo_desc')), value: AudioConfigIds.STEREO } as PickerOption,
      { title: Str.get($r('app.string.settings_audio_51')), subtitle: Str.get($r('app.string.settings_audio_51_desc')), value: AudioConfigIds.SURROUND_51 } as PickerOption,
      { title: Str.get($r('app.string.settings_audio_71')), subtitle: Str.get($r('app.string.settings_audio_71_desc')), value: AudioConfigIds.SURROUND_71 } as PickerOption
    ];
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_audio')),
      subtitle: Str.get($r('app.string.settings_select_audio_desc')),
      selectedValue: this.audioConfig,
      options: options,
      onSelect: (option: PickerOption) => {
        this.audioConfig = option.value as string;
        this.saveSetting(SettingsKeys.AUDIO_CONFIG, option.value as string);
      }
    };
    this.showPicker(config);
  }

  private showVideoFecPicker(): void {
    this.showPicker({
      title: Str.get($r('app.string.settings_fec')),
      subtitle: Str.get($r('app.string.settings_fec_picker_desc')),
      selectedValue: this.videoFecPercentage,
      options: [
        { title: Str.get($r('app.string.settings_fec_host')), subtitle: Str.get($r('app.string.settings_fec_host_desc')), value: VIDEO_FEC_HOST } as PickerOption,
        { title: Str.get($r('app.string.settings_auto')), subtitle: Str.get($r('app.string.settings_fec_auto_opt')), value: VIDEO_FEC_AUTOMATIC } as PickerOption,
        { title: Str.get($r('app.string.settings_fec_fixed')), subtitle: Str.get($r('app.string.settings_fec_fixed_opt')), value: this.fixedVideoFecPercentage } as PickerOption
      ],
      onSelect: (option: PickerOption) => {
        this.videoFecPercentage = option.value as number;
        this.saveSetting(SettingsKeys.VIDEO_FEC_PERCENTAGE, this.videoFecPercentage);
      }
    });
  }

  private showVideoFormatPicker(): void {
    const caps = this.decoderCapabilities;
    const h264Supported = caps?.supportsH264 ?? true;
    const hevcSupported = caps?.supportsHEVC ?? false;
    const av1Supported = caps?.supportsAV1 ?? false;
    
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_auto')), subtitle: Str.get($r('app.string.settings_codec_auto_desc')), value: VideoFormatIds.AUTO } as PickerOption,
      { 
        title: 'H.264', 
        subtitle: h264Supported ? Str.get($r('app.string.settings_codec_h264_desc')) : Str.get($r('app.string.settings_codec_unsupported')), 
        value: VideoFormatIds.H264 
      } as PickerOption,
      { 
        title: 'HEVC', 
        subtitle: hevcSupported ? Str.get($r('app.string.settings_codec_hevc_desc')) : Str.get($r('app.string.settings_codec_unsupported_emulator')), 
        value: VideoFormatIds.HEVC 
      } as PickerOption,
      { 
        title: 'AV1', 
        subtitle: av1Supported ? Str.get($r('app.string.settings_codec_av1_desc')) : Str.get($r('app.string.settings_codec_unsupported')), 
        value: VideoFormatIds.AV1 
      } as PickerOption
    ];
    
    // 生成能力信息提示
    const supportedCodecs: string[] = [];
    if (h264Supported) supportedCodecs.push('H.264');
    if (hevcSupported) supportedCodecs.push('HEVC');
    if (av1Supported) supportedCodecs.push('AV1');
    const codecList = supportedCodecs.length > 0 ? supportedCodecs.join(', ') : Str.get($r('app.string.settings_codec_none'));
    const supportInfo = Str.get($r('app.string.settings_codec_supported'), codecList);
    
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_codec')),
      subtitle: supportInfo,
      selectedValue: this.videoFormat,
      options: options,
      onSelect: (option: PickerOption) => {
        const value = option.value as string;
        // 警告用户选择了不支持的编码
        if ((value === VideoFormatIds.HEVC && !hevcSupported) ||
            (value === VideoFormatIds.AV1 && !av1Supported) ||
            (value === VideoFormatIds.H264 && !h264Supported)) {
          this.showToast(Str.get($r('app.string.settings_codec_unsupported_warning'), this.getVideoFormatLabel(value)), 3000);
        }
        this.videoFormat = value;
        this.saveSetting(SettingsKeys.VIDEO_FORMAT, value);
        // H.264 不支持 HDR，自动禁用
        if (value === VideoFormatIds.H264 && this.enableHdr) {
          this.enableHdr = false;
          this.saveSetting(SettingsKeys.ENABLE_HDR, false);
          ToastQueue.show({
            message: Str.get($r('app.string.settings_hdr_auto_off_h264')),
            duration: 2000
          });
        }
      }
    };
    this.showPicker(config);
  }

  private showHdrModePicker(): void {
    const options: PickerOption[] = [
      { 
        title: 'HDR10 (PQ)', 
        subtitle: Str.get($r('app.string.settings_hdr_pq_desc')), 
        value: 'HDR10' 
      } as PickerOption,
      { 
        title: 'HLG', 
        subtitle: Str.get($r('app.string.settings_hdr_hlg_desc')), 
        value: 'HLG' 
      } as PickerOption
    ];
    
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_hdr_mode')),
      subtitle: Str.get($r('app.string.settings_select_hdr_mode_desc')),
      selectedValue: this.hdrMode,
      options: options,
      onSelect: (option: PickerOption) => {
        const value = option.value as string;
        this.hdrMode = value;
        this.saveSetting(SettingsKeys.HDR_MODE, value);
      }
    };
    this.showPicker(config);
  }

  /**
   * 显示开源库说明对话框
   */
  private showOpenSourceLicenses(): void {
    this.licensesDialogController = new CustomDialogController({
      builder: OpenSourceLicensesDialog(),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.licensesDialogController.open();
  }

  /**
   * 显示更新日志对话框
   */
  private async showChangelog(): Promise<void> {
    // getContext 已废弃，改用 UIContext 获取宿主 Context
    const context = this.getUIContext().getHostContext() as common.Context;
    const entries = await loadChangelog(context);
    this.changelogDialogController = new CustomDialogController({
      builder: ChangelogDialog({ entries: entries }),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.changelogDialogController.open();
  }

  /**
   * 显示隐私政策对话框
   */
  private showPrivacyPolicy(): void {
    this.privacyDialogController = new CustomDialogController({
      builder: PrivacyPolicyDialog(),
      alignment: DialogAlignment.Center,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.privacyDialogController.open();
  }

  /**
   * 使用系统浏览器打开 URL
   */
  private openUrl(url: string): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: url
      };
      context.startAbility(want);
    } catch (err) {
      Logger.error('SettingsPageV2', '打开链接失败:', err);
      ToastQueue.show({ message: Str.get($r('app.string.settings_open_link_failed')), duration: 2000 });
    }
  }

  // 已转换为 Slider
  private showDeadzonePicker(): void { }
  private showOscOpacityPicker(): void { }
  
  // 已转换为 Slider
  private showHostScalePicker(): void { }
  private showMicBitratePicker(): void { }
  private showVibrateFallbackStrengthPicker(): void { }
  private showDoubleTapThresholdPicker(): void { }
  private showEnhancedTouchZoneDividerPicker(): void { }
  private showPointerVelocityFactorPicker(): void { }
  
  /** 振动模式分段项下方的说明文字，随所选模式变化。 */
  private getVibrationModeSubtitle(): string {
    switch (this.vibrationMode) {
      case VibrationModeIds.GAMEPAD_ONLY: return Str.get($r('app.string.settings_rumble_gamepad_desc'));
      case VibrationModeIds.DEVICE_ONLY: return Str.get($r('app.string.settings_rumble_device_desc'));
      case VibrationModeIds.COOP: return Str.get($r('app.string.settings_rumble_coop_desc'));
      case VibrationModeIds.AUTO:
      default: return Str.get($r('app.string.settings_rumble_auto_desc'));
    }
  }

  /** 视频编码格式 ID 对应的显示文字 */
  private getVideoFormatLabel(formatId: string): string {
    switch (formatId) {
      case VideoFormatIds.H264: return 'H.264';
      case VideoFormatIds.HEVC: return 'HEVC';
      case VideoFormatIds.AV1: return 'AV1';
      case VideoFormatIds.AUTO:
      default: return Str.get($r('app.string.settings_auto'));
    }
  }
  private showAudioVibrationSceneModePicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_scene_game_movie')), subtitle: Str.get($r('app.string.settings_scene_game_movie_desc')), value: AudioVibrationSceneIds.GAME_MOVIE } as PickerOption,
      { title: Str.get($r('app.string.settings_scene_music')), subtitle: Str.get($r('app.string.settings_scene_music_desc')), value: AudioVibrationSceneIds.MUSIC_RHYTHM } as PickerOption,
      { title: Str.get($r('app.string.settings_auto')), subtitle: Str.get($r('app.string.settings_scene_auto_desc')), value: AudioVibrationSceneIds.AUTO } as PickerOption
    ];
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_scene')),
      subtitle: Str.get($r('app.string.settings_select_scene_desc')),
      selectedValue: this.audioVibrationSceneMode,
      options: options,
      onSelect: (option: PickerOption) => {
        this.audioVibrationSceneMode = option.value as string;
        this.saveSetting(SettingsKeys.AUDIO_VIBRATION_SCENE_MODE, option.value as string);
      }
    };
    this.showPicker(config);
  }
  private showLongPressFlatRegionPicker(): void { }
  
  private showScreenCombinationModePicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_screen_mode_default')), subtitle: Str.get($r('app.string.settings_screen_mode_default_desc')), value: ScreenCombinationModeIds.HOST_DEFAULT } as PickerOption,
      { title: Str.get($r('app.string.settings_screen_mode_keep')), subtitle: Str.get($r('app.string.settings_screen_mode_keep_desc')), value: ScreenCombinationModeIds.NO_OPERATION } as PickerOption,
      { title: Str.get($r('app.string.settings_screen_mode_on')), subtitle: Str.get($r('app.string.settings_screen_mode_on_desc')), value: ScreenCombinationModeIds.ENSURE_ACTIVE } as PickerOption,
      { title: Str.get($r('app.string.settings_screen_mode_primary')), subtitle: Str.get($r('app.string.settings_screen_mode_primary_desc')), value: ScreenCombinationModeIds.ENSURE_PRIMARY } as PickerOption,
      { title: Str.get($r('app.string.settings_screen_mode_only')), subtitle: Str.get($r('app.string.settings_screen_mode_only_desc')), value: ScreenCombinationModeIds.ENSURE_ONLY_DISPLAY } as PickerOption
    ];
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_screen_mode')),
      subtitle: Str.get($r('app.string.settings_select_screen_mode_desc')),
      selectedValue: this.screenCombinationMode,
      options: options,
      onSelect: (option: PickerOption) => {
        this.screenCombinationMode = option.value as string;
        this.saveSetting(SettingsKeys.SCREEN_COMBINATION_MODE, option.value as string);
      }
    };
    this.showPicker(config);
  }
  
  private showPerfOverlayOrientationPicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_horizontal')), value: PerfOverlayOrientationIds.HORIZONTAL } as PickerOption,
      { title: Str.get($r('app.string.settings_vertical')), value: PerfOverlayOrientationIds.VERTICAL } as PickerOption
    ];
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_overlay_orientation')),
      subtitle: Str.get($r('app.string.settings_select_orientation')),
      selectedValue: this.perfOverlayOrientation,
      options: options,
      onSelect: (option: PickerOption) => {
        this.perfOverlayOrientation = option.value as string;
        this.saveSetting(SettingsKeys.PERF_OVERLAY_ORIENTATION, option.value as string);
      }
    };
    this.showPicker(config);
  }
  
  private showPerfOverlayItemsPicker(): void {
    // 所有可用项目 - 使用常量
    const allItems: PerfOverlayItemOption[] = [
      new PerfOverlayItemOption('resolution', PerfLabels.RESOLUTION),
      new PerfOverlayItemOption('decoder', PerfLabels.DECODER),
      new PerfOverlayItemOption('render_fps', PerfLabels.FPS),
      new PerfOverlayItemOption('packet_loss', PerfLabels.PACKET_LOSS),
      new PerfOverlayItemOption('bitrate', PerfLabels.BITRATE),
      new PerfOverlayItemOption('network_latency', PerfLabels.NETWORK),
      new PerfOverlayItemOption('decode_latency', PerfLabels.DECODE),
      new PerfOverlayItemOption('host_latency', PerfLabels.HOST),
      new PerfOverlayItemOption('battery', PerfLabels.BATTERY)
    ];
    
    // 转换为 DialogMultiOptionItem 格式
    const options: DialogMultiOptionItem[] = allItems.map((item: PerfOverlayItemOption): DialogMultiOptionItem => {
      return {
        key: item.key,
        title: item.title
      } as DialogMultiOptionItem;
    });
    
    this.multiOptionPickerDialogConfig = {
      title: Str.get($r('app.string.settings_select_overlay_items')),
      subtitle: Str.get($r('app.string.settings_select_overlay_items_desc')),
      options: options,
      selectedKeys: [...this.perfOverlayItems],
      minSelected: 1,
      onSelectionChange: (selectedKeys: string[]) => {
        this.perfOverlayItems = selectedKeys;
        this.saveSetting(SettingsKeys.PERF_OVERLAY_ITEMS, this.perfOverlayItems.join(','));
      }
    };
    
    // 创建并打开弹窗
    this.multiOptionPickerDialogController = new CustomDialogController({
      builder: MultiOptionPickerDialog({
        config: this.multiOptionPickerDialogConfig
      }),
      alignment: DialogAlignment.Bottom,
      customStyle: true,
      backgroundColor: Color.Transparent
    });
    this.multiOptionPickerDialogController.open();
  }
  
  private showEscMenuKeyPicker(): void {
    const options: PickerOption[] = [
      { title: 'ESC', value: 'ESC' } as PickerOption,
      { title: 'F1', value: 'F1' } as PickerOption,
      { title: 'F12', value: 'F12' } as PickerOption,
      { title: '~', value: '~' } as PickerOption
    ];
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_esc_key')),
      subtitle: Str.get($r('app.string.settings_select_esc_key_desc')),
      selectedValue: this.escMenuKey,
      options: options,
      onSelect: (option: PickerOption) => {
        this.escMenuKey = option.value as string;
        this.saveSetting(SettingsKeys.ESC_MENU_KEY, option.value as string);
      }
    };
    this.showPicker(config);
  }
  
  private getBackgroundImageTypeLabel(): string {
    switch (this.backgroundImageType) {
      case 'default':
      case 'pipw':
        return Str.get($r('app.string.settings_bg_pipw_default'));
      case 'picsum':
        return Str.get($r('app.string.settings_bg_picsum'));
      case 'api':
        return Str.get($r('app.string.settings_bg_custom_url'));
      case 'none':
        return Str.get($r('app.string.settings_off'));
      default:
        return Str.get($r('app.string.settings_bg_pipw_default'));
    }
  }
  
  private showBackgroundImageTypePicker(): void {
    const options: PickerOption[] = [
      { title: Str.get($r('app.string.settings_bg_pipw')), subtitle: Str.get($r('app.string.settings_bg_pipw_desc')), value: 'default' } as PickerOption,
      { title: 'Lorem Picsum', subtitle: Str.get($r('app.string.settings_bg_picsum_desc')), value: 'picsum' } as PickerOption,
      { title: Str.get($r('app.string.settings_bg_custom_url')), subtitle: Str.get($r('app.string.settings_bg_custom_desc')), value: 'api' } as PickerOption,
      { title: Str.get($r('app.string.settings_off')), subtitle: Str.get($r('app.string.settings_bg_none_desc')), value: 'none' } as PickerOption
    ];
    const config: PickerConfig = {
      title: Str.get($r('app.string.settings_select_bg_type')),
      subtitle: Str.get($r('app.string.settings_select_bg_type_desc')),
      selectedValue: this.backgroundImageType,
      options: options,
      onSelect: async (option: PickerOption) => {
        this.backgroundImageType = option.value as string;
        const bgUtil = BackgroundImageUtil.getInstance();
        // 通过 BackgroundImageUtil 设置类型（会自动清除缓存、重置状态）
        await bgUtil.setBackgroundImageType(option.value as BackgroundImageType);
        // 选择关闭时，额外清除本地缓存文件
        if (option.value === 'none') {
          await bgUtil.disableBackgroundImage();
        }
        this.showToast(Str.get($r('app.string.settings_bg_type_set'), option.title));
      }
    };
    this.showPicker(config);
  }
  
  private showBackgroundImageUrlInput(): void {
    this.textInputTitle = Str.get($r('app.string.settings_bg_url_title'));
    this.textInputPlaceholder = Str.get($r('app.string.settings_bg_url_placeholder'));
    this.textInputValue = this.backgroundImageUrl;
    this.textInputCallback = async (value: string) => {
      try {
        await BackgroundImageUtil.getInstance().setBackgroundImageUrl(value);
        // saveSetting also schedules the settings backup; going through the
        // util alone would leave auto-backup on a stale value.
        await this.saveSetting(SettingsKeys.BACKGROUND_IMAGE_URL, value);
        await this.saveSetting(SettingsKeys.BACKGROUND_IMAGE_TYPE, value ? 'api' : 'default');
        this.backgroundImageUrl = value;
        this.backgroundImageType = value ? 'api' : 'default';
        this.showToast(value ? Str.get($r('app.string.settings_bg_url_set')) : Str.get($r('app.string.settings_bg_url_reset')));
      } catch (err) {
        Logger.error('SettingsPageV2', 'Failed to save background URL:', err);
        this.showToast(Str.get($r('app.string.settings_set_failed')));
      }
    };
    this.showTextInputDialog = true;
  }

  private getDeveloperModeSubtitle(): string {
    if (this.developerUnlockBusy) {
      return Str.get($r('app.string.settings_dev_verifying'));
    }
    if (this.developerMode) {
      return Str.get($r('app.string.settings_dev_on'));
    }
    if (this.devKeyActivated) {
      return DeveloperUnlockService.isGitHubConfigured() ? Str.get($r('app.string.settings_dev_star_verified')) : Str.get($r('app.string.settings_dev_authorized'));
    }
    if (DeveloperUnlockService.isGitHubConfigured()) {
      return Str.get($r('app.string.settings_dev_star_required'), DeveloperUnlockService.projectFullName());
    }
    return Str.get($r('app.string.settings_dev_code_required'));
  }

  private async toggleDeveloperMode(): Promise<void> {
    if (this.developerUnlockBusy) {
      ToastQueue.show({ message: Str.get($r('app.string.settings_dev_verify_in_progress')), duration: 2000 });
      return;
    }

    if (this.developerMode) {
      this.developerMode = false;
      await this.saveSetting(SettingsKeys.DEVELOPER_MODE, false);
      return;
    }

    if (this.devKeyActivated) {
      this.developerMode = true;
      await this.saveSetting(SettingsKeys.DEVELOPER_MODE, true);
      return;
    }

    if (DeveloperUnlockService.isGitHubConfigured()) {
      this.showDeveloperUnlockDialog();
    } else {
      this.developerMode = true;
      this.showDevKeyActivation();
    }
  }

  private async showDeveloperUnlockDialog(): Promise<void> {
    const pending = await DeveloperUnlockService.restorePendingDeviceCode();
    if (pending) {
      const result = await this.pollDeveloperPendingDeviceCode(false, true);
      if (result.status === DeveloperUnlockStatus.PENDING && result.deviceCode &&
        !this.devKeyActivated && !this.developerMode) {
        this.showDeveloperDeviceCodeDialog(result.deviceCode);
      }
      return;
    }

    try {
      this.getUIContext().getPromptAction().showDialog({
        title: Str.get($r('app.string.settings_dev_activate_title')),
        message: Str.get($r('app.string.settings_dev_activate_msg'), DeveloperUnlockService.projectFullName()),
        buttons: [
          { text: Str.get($r('app.string.settings_dev_verify_star')), color: AppColors.Primary },
          { text: Str.get($r('app.string.settings_dev_open_project')), color: AppColors.TextSecondary },
          { text: Str.get($r('app.string.settings_dev_code')), color: AppColors.TextSecondary }
        ]
      }).then((result) => {
        if (result.index === 0) {
          this.startDeveloperUnlockVerification();
        } else if (result.index === 1) {
          this.openUrl(DeveloperUnlockService.projectUrl());
        } else if (result.index === 2) {
          this.developerMode = true;
          this.showDevKeyActivation();
        }
      }).catch((err: Error) => {
        Logger.warn('SettingsPageV2', `开发者模式激活弹窗交互失败: ${err.message}`);
      });
    } catch (e) {
      // 弹窗唤起失败仅记录日志，不影响页面其它功能
      Logger.warn('SettingsPageV2', `开发者模式激活弹窗唤起失败: ${e}`);
    }
  }

  private async startDeveloperUnlockVerification(): Promise<void> {
    if (this.developerUnlockBusy) {
      ToastQueue.show({ message: Str.get($r('app.string.settings_dev_verify_in_progress')), duration: 2000 });
      return;
    }

    await this.requestDeveloperDeviceCode();
  }

  private async resumeDeveloperPendingUnlock(): Promise<void> {
    if (this.isLoading || !DeveloperUnlockService.isGitHubConfigured() || this.developerMode || this.devKeyActivated ||
      this.developerUnlockBusy || this.developerPendingResumeBusy || this.developerPendingDialogVisible) {
      return;
    }

    this.developerPendingResumeBusy = true;
    try {
      const pending = await DeveloperUnlockService.restorePendingDeviceCode();
      if (!pending) {
        return;
      }

      const result = await this.pollDeveloperPendingDeviceCode(false, true);
      if (result.status === DeveloperUnlockStatus.PENDING && result.deviceCode &&
        !this.devKeyActivated && !this.developerMode) {
        this.showDeveloperDeviceCodeDialog(result.deviceCode);
      }
    } finally {
      this.developerPendingResumeBusy = false;
    }
  }

  private async requestDeveloperDeviceCode(): Promise<void> {
    this.developerUnlockBusy = true;
    ToastQueue.show({ message: Str.get($r('app.string.settings_dev_requesting_auth')), duration: 2000 });
    try {
      const result = await DeveloperUnlockService.requestDeviceCode();
      await this.applyDeveloperUnlockResult(result, true);
    } finally {
      this.developerUnlockBusy = false;
    }
  }

  private showDeveloperDeviceCodeDialog(deviceCode: GitHubDeviceCode): void {
    if (this.developerPendingDialogVisible) {
      return;
    }

    this.developerPendingDialogVisible = true;
    try {
      this.getUIContext().getPromptAction().showDialog({
        title: Str.get($r('app.string.settings_dev_star_title')),
        message: Str.get($r('app.string.settings_dev_star_steps'), deviceCode.userCode, DeveloperUnlockService.projectFullName(), deviceCode.verificationUri),
        buttons: [
          { text: Str.get($r('app.string.settings_dev_open_auth')), color: AppColors.Primary },
          { text: Str.get($r('app.string.settings_dev_done_auth')), color: AppColors.Primary },
          { text: Str.get($r('app.string.settings_dev_open_project')), color: AppColors.TextSecondary }
        ]
      }).then((result) => {
        this.developerPendingDialogVisible = false;
        if (result.index === 0) {
          this.openUrl(deviceCode.verificationUriComplete ?? deviceCode.verificationUri);
        } else if (result.index === 1) {
          this.pollDeveloperPendingDeviceCode(true, false);
        } else if (result.index === 2) {
          this.openUrl(DeveloperUnlockService.projectUrl());
        }
      }).catch((err: Error) => {
        this.developerPendingDialogVisible = false;
        Logger.warn('SettingsPageV2', `DeveloperUnlockService: 授权弹窗已关闭: ${err}`);
      });
    } catch (e) {
      // 唤起失败时复位标志，避免阻塞后续弹窗
      this.developerPendingDialogVisible = false;
      Logger.warn('SettingsPageV2', `GitHub 授权引导弹窗唤起失败: ${e}`);
    }
  }

  private async pollDeveloperPendingDeviceCode(
    showPendingToast: boolean,
    enforceThrottle: boolean
  ): Promise<DeveloperUnlockResult> {
    this.developerUnlockBusy = true;
    try {
      const result = await DeveloperUnlockService.pollPendingDeviceCode(enforceThrottle);
      await this.applyDeveloperUnlockResult(result, showPendingToast);
      return result;
    } finally {
      this.developerUnlockBusy = false;
    }
  }

  private async applyDeveloperUnlockResult(
    result: DeveloperUnlockResult,
    showPendingToast: boolean
  ): Promise<void> {
    switch (result.status) {
      case DeveloperUnlockStatus.REQUESTED:
        if (result.deviceCode) {
          this.showDeveloperDeviceCodeDialog(result.deviceCode);
        }
        break;
      case DeveloperUnlockStatus.PENDING:
        if (showPendingToast) {
          ToastQueue.show({ message: Str.get($r('app.string.settings_dev_auth_pending')), duration: 2500 });
          if (result.deviceCode && !this.devKeyActivated && !this.developerMode) {
            this.showDeveloperDeviceCodeDialog(result.deviceCode);
          }
        }
        break;
      case DeveloperUnlockStatus.VERIFIED:
        await this.activateDeveloperMode(result.login);
        break;
      case DeveloperUnlockStatus.NOT_STARRED:
        await this.showDeveloperNotStarredDialog();
        break;
      case DeveloperUnlockStatus.EXPIRED:
        if (showPendingToast) {
          ToastQueue.show({ message: result.message ?? Str.get($r('app.string.settings_dev_auth_expired')), duration: 2500 });
        }
        break;
      case DeveloperUnlockStatus.FAILED:
        await this.failDeveloperUnlockVerification(result.message ?? Str.get($r('app.string.settings_dev_auth_failed')));
        break;
    }
  }

  private async activateDeveloperMode(login?: string): Promise<void> {
    this.developerMode = true;
    this.devKeyActivated = true;
    await this.saveSetting(SettingsKeys.DEVELOPER_MODE, true);
    await this.saveSetting(SettingsKeys.DEV_KEY_ACTIVATED, true);
    const message = login ? Str.get($r('app.string.settings_dev_activated_login'), login) : Str.get($r('app.string.settings_dev_activated'));
    ToastQueue.show({ message: message, duration: 2500 });
  }

  private async showDeveloperNotStarredDialog(): Promise<void> {
    this.developerMode = false;
    this.devKeyActivated = false;
    await this.saveSetting(SettingsKeys.DEVELOPER_MODE, false);
    await this.saveSetting(SettingsKeys.DEV_KEY_ACTIVATED, false);
    try {
      this.getUIContext().getPromptAction().showDialog({
        title: Str.get($r('app.string.settings_dev_not_starred')),
        message: Str.get($r('app.string.settings_dev_not_starred_msg'), DeveloperUnlockService.projectFullName()),
        buttons: [
          { text: Str.get($r('app.string.settings_dev_open_project')), color: AppColors.Primary },
          { text: Str.get($r('app.string.settings_cancel')), color: AppColors.TextSecondary }
        ]
      }).then((result) => {
        if (result.index === 0) {
          this.openUrl(DeveloperUnlockService.projectUrl());
        }
      }).catch((err: Error) => {
        Logger.warn('SettingsPageV2', `未 Star 提示弹窗交互失败: ${err.message}`);
      });
    } catch (e) {
      // 弹窗唤起失败仅记录日志，不影响页面其它功能
      Logger.warn('SettingsPageV2', `未 Star 提示弹窗唤起失败: ${e}`);
    }
  }

  private async failDeveloperUnlockVerification(message: string): Promise<void> {
    this.developerMode = false;
    ToastQueue.show({ message: Str.get($r('app.string.settings_dev_verify_failed'), message), duration: 3000 });
  }

  private async copyLastStreamDiagnostics(): Promise<void> {
    try {
      const diagnostics = await PreferencesUtil.get<string>(
        SettingsKeys.LAST_STREAM_DIAGNOSTICS, '');
      if (diagnostics.length === 0) {
        this.showToast(Str.get($r('app.string.settings_diag_none')));
        return;
      }
      const pasteData = pasteboard.createData(
        pasteboard.MIMETYPE_TEXT_PLAIN, diagnostics);
      pasteboard.getSystemPasteboard().setDataSync(pasteData);
      this.showToast(Str.get($r('app.string.settings_diag_copied')));
    } catch (err) {
      Logger.error('SettingsPageV2', '[SettingsPage] 复制串流诊断失败:', JSON.stringify(err));
      this.showToast(Str.get($r('app.string.settings_diag_copy_failed')));
    }
  }

  /**
   * 显示开发者模式激活码输入
   */
  private showDevKeyActivation(): void {
    // getContext 已废弃，改用 UIContext 获取宿主 Context
    const context = this.getUIContext().getHostContext() as common.Context;
    const deviceId = DevKeyVerifier.getDeviceId(context);
    if (!deviceId) {
      this.developerMode = false;
      ToastQueue.show({ message: Str.get($r('app.string.settings_dev_no_device_id')), duration: 3000 });
      return;
    }
    const displayId = deviceId.toUpperCase();
    // 自动复制设备 ID 到剪贴板（复制失败不阻断激活流程，但标题不再声称已复制）
    let copySuffix = Str.get($r('app.string.settings_dev_copied'));
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, displayId);
      pasteboard.getSystemPasteboard().setDataSync(pasteData);
    } catch (e) {
      copySuffix = Str.get($r('app.string.settings_dev_copy_failed'));
      Logger.warn('SettingsPageV2', `复制设备 ID 到剪贴板失败: ${e}`);
    }
    this.textInputTitle = Str.get($r('app.string.settings_dev_code_title'), displayId, copySuffix);
    this.textInputPlaceholder = Str.get($r('app.string.settings_dev_code_placeholder'));
    this.textInputValue = '';
    this.textInputCallback = (value: string) => {
      // 确定按钮点击，清除 dismiss 回调以免重复触发
      this.textInputDismissCallback = null;
      if (!value) {
        this.developerMode = false;
        return;
      }
      if (DevKeyVerifier.verify(deviceId, value)) {
        this.developerMode = true;
        this.devKeyActivated = true;
        this.saveSetting(SettingsKeys.DEVELOPER_MODE, true);
        this.saveSetting(SettingsKeys.DEV_KEY_ACTIVATED, true);
        ToastQueue.show({ message: Str.get($r('app.string.settings_dev_activated')), duration: 2000 });
      } else {
        this.developerMode = false;
        ToastQueue.show({ message: Str.get($r('app.string.settings_dev_code_invalid')), duration: 2000 });
      }
    };
    // 弹窗被取消/滑动关闭时回退 Toggle
    this.textInputDismissCallback = () => {
      this.developerMode = false;
    };
    this.showTextInputDialog = true;
  }
}

/**
 * 开源库信息接口
 */
interface OpenSourceLibrary {
  name: string;
  license: string;
  licenseType: string;
  desc: string;
  url: string;
  showInAbout: boolean;
}

interface OpenSourceManifest {
  schemaVersion: number;
  libraries: OpenSourceLibrary[];
}

function loadOpenSourceLibraries(context: common.Context): OpenSourceLibrary[] {
  try {
    const rawData = context.resourceManager.getRawFileContentSync(
      'open_source_libraries.json');
    const manifest = JSON.parse(
      StringUtil.uint8ArrayToString(rawData)) as OpenSourceManifest;
    if (manifest.schemaVersion !== 1) {
      Logger.error('SettingsPageV2', 
        `[OpenSource] 不支持的清单版本: ${manifest.schemaVersion}`);
      return [];
    }
    return manifest.libraries.filter(
      (library: OpenSourceLibrary): boolean => library.showInAbout);
  } catch (error) {
    Logger.error('SettingsPageV2', `[OpenSource] 加载开源库清单失败: ${error}`);
    return [];
  }
}

/** 开源库简介：按库名取本地化文案，未登记的库回退到清单里的原文 */
function getLibraryDescription(library: OpenSourceLibrary): string {
  switch (library.name) {
    case 'Moonlight':
      return Str.get($r('app.string.settings_lib_moonlight'));
    case 'moonlight-common-c':
      return Str.get($r('app.string.settings_lib_common_c'));
    case 'ENet':
      return Str.get($r('app.string.settings_lib_enet'));
    case 'OpenSSL':
      return Str.get($r('app.string.settings_lib_openssl'));
    case 'ohos-openssl':
      return Str.get($r('app.string.settings_lib_ohos_openssl'));
    case 'Reed-Solomon':
      return Str.get($r('app.string.settings_lib_reed_solomon'));
    case 'Moonlight Audio Haptics SDK':
      return Str.get($r('app.string.settings_lib_audio_haptics'));
    case 'libfvad / WebRTC VAD':
      return Str.get($r('app.string.settings_lib_webrtc_vad'));
    case 'AOSP HapticGenerator':
      return Str.get($r('app.string.settings_lib_haptic_generator'));
    case 'SDL GameControllerDB':
      return Str.get($r('app.string.settings_lib_controller_db'));
    default:
      return library.desc;
  }
}

/**
 * 隐私政策章节接口
 */
interface PrivacySection {
  title: string;
  content: string;
}

/**
 * 开源库说明对话框
 */
@CustomDialog
struct OpenSourceLicensesDialog {
  controller: CustomDialogController;

  @State private libraries: OpenSourceLibrary[] = [];

  aboutToAppear(): void {
    // getContext 已废弃，改用 UIContext 获取宿主 Context
    const context = this.getUIContext().getHostContext() as common.Context;
    this.libraries = loadOpenSourceLibraries(context);
  }

  build() {
    Column() {
      // 标题栏
      Row() {
        Text(Str.get($r('app.string.settings_licenses')))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
        Blank()
        DialogCloseButton({ onTap: () => { this.controller.close(); } })
      }
      .width('100%')
      .padding({ left: 24, right: 24, top: 20, bottom: 12 })

      // 说明文字
      Text(Str.get($r('app.string.settings_licenses_intro')))
        .fontSize(14)
        .fontColor(AppColors.TextSecondary)
        .padding({ left: 24, right: 24, bottom: 12 })
        .width('100%')

      // 库列表
      List({ space: 8 }) {
        ForEach(this.libraries, (lib: OpenSourceLibrary) => {
          ListItem() {
            Column({ space: 4 }) {
              Row() {
                Text(lib.name)
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(AppColors.TextPrimary)
                Blank()
                Text(lib.license)
                  .fontSize(12)
                  .fontColor(AppColors.Primary)
                  .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                  .backgroundColor(AppColors.PrimaryGlow)
                  .borderRadius(4)
              }
              .width('100%')

              Text(getLibraryDescription(lib))
                .fontSize(13)
                .fontColor(AppColors.TextSecondary)
                .width('100%')

              if (lib.url.length > 0) {
                Text(lib.url)
                  .fontSize(12)
                  .fontColor(AppColors.TextTertiary)
                  .width('100%')
              }
            }
            .width('100%')
            .padding(12)
            .backgroundColor(AppColors.CardBackground)
            .borderRadius(8)
          }
        })
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: 24, right: 24 })
      .scrollBar(BarState.Off)

      // 底部说明
      Text(Str.get($r('app.string.settings_licenses_footer')))
        .fontSize(12)
        .fontColor(AppColors.TextTertiary)
        .padding({ left: 24, right: 24, top: 20, bottom: 20 })
        .width('100%')
        .textAlign(TextAlign.Center)
    }
    .width('90%')
    .height('70%')
    .backgroundColor(AppColors.Background)
    .borderRadius(32)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })))
  }
}

/**
 * 隐私政策对话框
 */
@CustomDialog
struct PrivacyPolicyDialog {
  controller: CustomDialogController;

  // 隐私政策章节
  private sections: PrivacySection[] = [
    { 
      title: Str.get($r('app.string.settings_privacy_collect_title')), 
      content: Str.get($r('app.string.settings_privacy_collect'))
    } as PrivacySection,
    { 
      title: Str.get($r('app.string.settings_privacy_network_title')), 
      content: Str.get($r('app.string.settings_privacy_network'))
    } as PrivacySection,
    { 
      title: Str.get($r('app.string.settings_privacy_permissions_title')), 
      content: Str.get($r('app.string.settings_privacy_permissions'))
    } as PrivacySection,
    { 
      title: Str.get($r('app.string.settings_privacy_third_title')), 
      content: Str.get($r('app.string.settings_privacy_third'))
    } as PrivacySection,
    { 
      title: Str.get($r('app.string.settings_privacy_license_title')), 
      content: Str.get($r('app.string.settings_privacy_license'))
    } as PrivacySection
  ];

  build() {
    Column() {
      // 标题栏
      Row() {
        Text(Str.get($r('app.string.settings_privacy')))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
        Blank()
        DialogCloseButton({ onTap: () => { this.controller.close(); } })
      }
      .width('100%')
      .padding({ left: 24, right: 24, top: 20, bottom: 12 })

      // 概述
      Text(Str.get($r('app.string.settings_privacy_intro'), APP_NAME))
        .fontSize(14)
        .fontColor(AppColors.TextSecondary)
        .padding({ left: 24, right: 24, bottom: 12 })
        .width('100%')

      // 政策章节列表
      List({ space: 12 }) {
        ForEach(this.sections, (section: PrivacySection) => {
          ListItem() {
            Column({ space: 8 }) {
              Text(section.title)
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor(AppColors.TextPrimary)
                .width('100%')

              Text(section.content)
                .fontSize(14)
                .fontColor(AppColors.TextSecondary)
                .width('100%')
                .lineHeight(20)
            }
            .width('100%')
            .padding(12)
            .backgroundColor(AppColors.CardBackground)
            .borderRadius(8)
          }
        })
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: 24, right: 24 })
      .scrollBar(BarState.Off)

      // 底部说明
      Text(Str.get($r('app.string.settings_privacy_footer')))
        .fontSize(12)
        .fontColor(AppColors.TextTertiary)
        .padding({ left: 24, right: 24, top: 20, bottom: 20 })
        .width('100%')
        .textAlign(TextAlign.Center)
    }
    .width('90%')
    .height('70%')
    .backgroundColor(AppColors.Background)
    .borderRadius(32)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })))
  }
}

/**
 * 更新日志对话框
 */
@CustomDialog
struct ChangelogDialog {
  controller: CustomDialogController;
  entries: ChangelogEntry[] = [];

  build() {
    Column() {
      // 标题栏
      Row() {
        Text(Str.get($r('app.string.settings_changelog')))
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
        Blank()
        DialogCloseButton({ onTap: () => { this.controller.close(); } })
      }
      .width('100%')
      .padding({ left: 24, right: 24, top: 20, bottom: 12 })

      // 版本列表
      List({ space: 16 }) {
        ForEach(this.entries, (entry: ChangelogEntry, index: number) => {
          ListItem() {
            Column({ space: 8 }) {
              // 版本号 + 日期 + 标记
              Row() {
                Text(`v${entry.version}`)
                  .fontSize(18)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(AppColors.TextPrimary)
                if (index === 0) {
                  Text(Str.get($r('app.string.settings_latest')))
                    .fontSize(11)
                    .fontColor(AppColors.Primary)
                    .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    .backgroundColor(AppColors.PrimaryGlow)
                    .borderRadius(4)
                    .margin({ left: 8 })
                }
                Blank()
                Text(entry.date)
                  .fontSize(13)
                  .fontColor(AppColors.TextTertiary)
              }
              .width('100%')

              // 版本摘要
              if (entry.summary !== undefined && entry.summary!.length > 0) {
                Text(entry.summary!)
                  .fontSize(14)
                  .fontColor(AppColors.TextSecondary)
                  .width('100%')
              }

              // 变更列表
              Column({ space: 6 }) {
                ForEach(entry.changes, (change: ChangeItem) => {
                  Row({ space: 8 }) {
                    Text(getChangeTypeConfig(change.type).label)
                      .fontSize(11)
                      .fontColor('#FFFFFF')
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                      .backgroundColor(getChangeTypeConfig(change.type).color)
                      .borderRadius(4)
                      .flexShrink(0)
                    Text(change.text)
                      .fontSize(14)
                      .fontColor(AppColors.TextPrimary)
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Top)
                })
              }
              .width('100%')
            }
            .width('100%')
            .padding(12)
            .backgroundColor(AppColors.CardBackground)
            .borderRadius(8)
          }
        })
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: 24, right: 24 })
      .scrollBar(BarState.Off)

      // 底部提示
      Text(Str.get($r('app.string.settings_changelog_more')))
        .fontSize(12)
        .fontColor(AppColors.TextTertiary)
        .padding({ left: 24, right: 24, top: 20, bottom: 20 })
        .width('100%')
        .textAlign(TextAlign.Center)
    }
    .width('90%')
    .height('70%')
    .backgroundColor(AppColors.Background)
    .borderRadius(32)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })))
  }
}


@Builder
export function SettingsPageV2Builder() {
  SettingsPageV2()
}
