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
 * 设置项的持久化值 ID，使存储值与界面显示文字（多语言）解耦。
 *
 * - ID 发布后只能追加，不能修改或删除，否则会破坏老用户的设置；
 * - 为避免循环依赖，本文件不 import 任何模块，MigratedValueKeys 需与 SettingsKeys 保持同步。
 */

/** 视频编码格式（settings_video_format） */
export enum VideoFormatIds {
  AUTO = 'auto',
  H264 = 'h264',
  HEVC = 'hevc',
  AV1 = 'av1'
}

/** 音频声道配置（settings_audio_config） */
export enum AudioConfigIds {
  STEREO = 'stereo',
  SURROUND_51 = 'surround51',
  SURROUND_71 = 'surround71'
}

/** 屏幕组合模式（settings_screen_combination_mode） */
export enum ScreenCombinationModeIds {
  HOST_DEFAULT = 'host_default',
  NO_OPERATION = 'no_operation',
  ENSURE_ACTIVE = 'ensure_active',
  ENSURE_PRIMARY = 'ensure_primary',
  ENSURE_ONLY_DISPLAY = 'ensure_only_display'
}

/** 振动模式（settings_vibration_mode） */
export enum VibrationModeIds {
  AUTO = 'auto',
  GAMEPAD_ONLY = 'gamepad_only',
  DEVICE_ONLY = 'device_only',
  COOP = 'coop'
}

/** 音频振动场景（settings_audio_vibration_scene_mode） */
export enum AudioVibrationSceneIds {
  GAME_MOVIE = 'game_movie',
  MUSIC_RHYTHM = 'music_rhythm',
  AUTO = 'auto'
}

/** 性能覆盖层方向（settings_perf_overlay_orientation） */
export enum PerfOverlayOrientationIds {
  HORIZONTAL = 'horizontal',
  VERTICAL = 'vertical'
}

/**
 * 九宫格位置 ID：性能覆盖层位置与画面位置共用同一套取值
 *
 * 与 PerformanceOverlayManager 的 SnapPosition 取值相近但不是同一个东西：
 * 这里是存储层的取值，SnapPosition 是覆盖层组件的渲染位置，两者的映射见
 * StreamViewModel.parseOverlayPosition()。存储层不应依赖 components/ 下的类型。
 */
export enum GridPositionIds {
  TOP_LEFT = 'top_left',
  TOP = 'top',
  TOP_RIGHT = 'top_right',
  CENTER_LEFT = 'center_left',
  CENTER = 'center',
  CENTER_RIGHT = 'center_right',
  BOTTOM_LEFT = 'bottom_left',
  BOTTOM = 'bottom',
  BOTTOM_RIGHT = 'bottom_right'
}

/**
 * 帧率取值（settings_fps / settings_remote_fps）
 *
 * 预设值形如 '60 FPS'，本身已是 ASCII，保持不变；
 * 自定义帧率历史上存成 '自定义:90'，现改为 'custom:90'。
 */
export class FpsValues {
  /** 自定义帧率前缀 */
  static readonly CUSTOM_PREFIX: string = 'custom:';
  /** 历史（中文）自定义帧率前缀，仅用于迁移与兼容读取 */
  static readonly LEGACY_CUSTOM_PREFIX: string = '自定义:';

  /** 组装自定义帧率的存储值 */
  static makeCustom(fps: number): string {
    return FpsValues.CUSTOM_PREFIX + fps.toString();
  }

  /** 判断是否为自定义帧率（同时兼容历史中文前缀） */
  static isCustom(value: string): boolean {
    return value.startsWith(FpsValues.CUSTOM_PREFIX)
      || value.startsWith(FpsValues.LEGACY_CUSTOM_PREFIX);
  }

  /** 取出自定义帧率的数值；非自定义或无法解析时返回 0 */
  static parseCustom(value: string): number {
    if (!FpsValues.isCustom(value)) {
      return 0;
    }
    const parsed = parseInt(value.split(':')[1]);
    return isNaN(parsed) ? 0 : parsed;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// 历史值（中文显示文字）→ ID 的映射
// ─────────────────────────────────────────────────────────────────────────────

/** 存储值需要迁移的设置 key（键名与 SettingsKeys 同步） */
export class MigratedValueKeys {
  static readonly VIDEO_FORMAT: string = 'settings_video_format';
  static readonly AUDIO_CONFIG: string = 'settings_audio_config';
  static readonly SCREEN_COMBINATION_MODE: string = 'settings_screen_combination_mode';
  static readonly VIBRATION_MODE: string = 'settings_vibration_mode';
  static readonly AUDIO_VIBRATION_SCENE_MODE: string = 'settings_audio_vibration_scene_mode';
  static readonly PERF_OVERLAY_ORIENTATION: string = 'settings_perf_overlay_orientation';
  static readonly PERF_OVERLAY_POSITION: string = 'settings_perf_overlay_position';
  static readonly SCREEN_POSITION: string = 'settings_screen_position';
  static readonly FPS: string = 'settings_fps';
  static readonly REMOTE_FPS: string = 'settings_remote_fps';

  /** 迁移时需要遍历的全部 key */
  static all(): string[] {
    return [
      MigratedValueKeys.VIDEO_FORMAT,
      MigratedValueKeys.AUDIO_CONFIG,
      MigratedValueKeys.SCREEN_COMBINATION_MODE,
      MigratedValueKeys.VIBRATION_MODE,
      MigratedValueKeys.AUDIO_VIBRATION_SCENE_MODE,
      MigratedValueKeys.PERF_OVERLAY_ORIENTATION,
      MigratedValueKeys.PERF_OVERLAY_POSITION,
      MigratedValueKeys.SCREEN_POSITION,
      MigratedValueKeys.FPS,
      MigratedValueKeys.REMOTE_FPS
    ];
  }
}

function buildLegacyValueMaps(): Map<string, Map<string, string>> {
  const maps = new Map<string, Map<string, string>>();

  const videoFormat = new Map<string, string>();
  videoFormat.set('自动', VideoFormatIds.AUTO);
  videoFormat.set('H.264', VideoFormatIds.H264);
  videoFormat.set('HEVC', VideoFormatIds.HEVC);
  // 解析端历史上只认带后缀的写法，一并归一化
  videoFormat.set('HEVC (H.265)', VideoFormatIds.HEVC);
  videoFormat.set('AV1', VideoFormatIds.AV1);
  maps.set(MigratedValueKeys.VIDEO_FORMAT, videoFormat);

  const audioConfig = new Map<string, string>();
  audioConfig.set('立体声', AudioConfigIds.STEREO);
  // 界面写入的是「5.1 环绕」，解析端却只认「5.1 环绕声」，历史上两种都可能落库
  audioConfig.set('5.1 环绕', AudioConfigIds.SURROUND_51);
  audioConfig.set('5.1 环绕声', AudioConfigIds.SURROUND_51);
  audioConfig.set('7.1 环绕', AudioConfigIds.SURROUND_71);
  audioConfig.set('7.1 环绕声', AudioConfigIds.SURROUND_71);
  maps.set(MigratedValueKeys.AUDIO_CONFIG, audioConfig);

  const screenCombination = new Map<string, string>();
  screenCombination.set('主机默认', ScreenCombinationModeIds.HOST_DEFAULT);
  screenCombination.set('不修改', ScreenCombinationModeIds.NO_OPERATION);
  screenCombination.set('确保开启', ScreenCombinationModeIds.ENSURE_ACTIVE);
  screenCombination.set('设为主屏', ScreenCombinationModeIds.ENSURE_PRIMARY);
  screenCombination.set('仅此屏幕', ScreenCombinationModeIds.ENSURE_ONLY_DISPLAY);
  maps.set(MigratedValueKeys.SCREEN_COMBINATION_MODE, screenCombination);

  const vibrationMode = new Map<string, string>();
  vibrationMode.set('自动', VibrationModeIds.AUTO);
  vibrationMode.set('仅手柄', VibrationModeIds.GAMEPAD_ONLY);
  vibrationMode.set('仅设备', VibrationModeIds.DEVICE_ONLY);
  vibrationMode.set('协同', VibrationModeIds.COOP);
  maps.set(MigratedValueKeys.VIBRATION_MODE, vibrationMode);

  const sceneMode = new Map<string, string>();
  sceneMode.set('游戏/电影', AudioVibrationSceneIds.GAME_MOVIE);
  sceneMode.set('音乐/节奏', AudioVibrationSceneIds.MUSIC_RHYTHM);
  sceneMode.set('自动', AudioVibrationSceneIds.AUTO);
  maps.set(MigratedValueKeys.AUDIO_VIBRATION_SCENE_MODE, sceneMode);

  const orientation = new Map<string, string>();
  orientation.set('水平', PerfOverlayOrientationIds.HORIZONTAL);
  orientation.set('垂直', PerfOverlayOrientationIds.VERTICAL);
  maps.set(MigratedValueKeys.PERF_OVERLAY_ORIENTATION, orientation);

  const overlayPosition = new Map<string, string>();
  overlayPosition.set('左上角', GridPositionIds.TOP_LEFT);
  overlayPosition.set('顶部', GridPositionIds.TOP);
  overlayPosition.set('右上角', GridPositionIds.TOP_RIGHT);
  overlayPosition.set('左侧', GridPositionIds.CENTER_LEFT);
  overlayPosition.set('居中', GridPositionIds.CENTER);
  overlayPosition.set('右侧', GridPositionIds.CENTER_RIGHT);
  overlayPosition.set('左下角', GridPositionIds.BOTTOM_LEFT);
  overlayPosition.set('底部', GridPositionIds.BOTTOM);
  overlayPosition.set('右下角', GridPositionIds.BOTTOM_RIGHT);
  maps.set(MigratedValueKeys.PERF_OVERLAY_POSITION, overlayPosition);

  const screenPosition = new Map<string, string>();
  screenPosition.set('左上', GridPositionIds.TOP_LEFT);
  screenPosition.set('上', GridPositionIds.TOP);
  screenPosition.set('右上', GridPositionIds.TOP_RIGHT);
  screenPosition.set('左', GridPositionIds.CENTER_LEFT);
  screenPosition.set('居中', GridPositionIds.CENTER);
  screenPosition.set('右', GridPositionIds.CENTER_RIGHT);
  screenPosition.set('左下', GridPositionIds.BOTTOM_LEFT);
  screenPosition.set('下', GridPositionIds.BOTTOM);
  screenPosition.set('右下', GridPositionIds.BOTTOM_RIGHT);
  maps.set(MigratedValueKeys.SCREEN_POSITION, screenPosition);

  return maps;
}

const LEGACY_VALUE_MAPS: Map<string, Map<string, string>> = buildLegacyValueMaps();

/**
 * 把某个设置 key 的历史中文值归一化为 ID
 *
 * 纯函数且幂等：传入已经是 ID 的值会原样返回。持久化迁移（SettingsMigration）
 * 与读取路径都走这里，因此即便迁移尚未落盘，读取端也能拿到正确的 ID。
 *
 * @param key 设置项 key
 * @param value 当前存储值
 * @returns 归一化后的值；无需迁移时返回原值
 */
export function normalizeSettingValue(key: string, value: string): string {
  if (!value) {
    return value;
  }
  if (key === MigratedValueKeys.FPS || key === MigratedValueKeys.REMOTE_FPS) {
    if (value.startsWith(FpsValues.LEGACY_CUSTOM_PREFIX)) {
      return FpsValues.CUSTOM_PREFIX + value.substring(FpsValues.LEGACY_CUSTOM_PREFIX.length);
    }
    return value;
  }
  const map = LEGACY_VALUE_MAPS.get(key);
  if (map === undefined) {
    return value;
  }
  const mapped = map.get(value);
  return mapped !== undefined ? mapped : value;
}
