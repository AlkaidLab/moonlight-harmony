/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { Str } from '../common/Str';

/**
 * 性能覆盖层管理器
 * 与 Android 版本对齐，支持：
 * - 可拖动（8个预设位置吸附）
 * - 可点击（显示项目详情）
 * - 双击切换布局
 * - 项目可选
 * - 锁定模式
 */

/**
 * Phosphor Bold 矢量图标资源引用
 * SVG 文件位于 resources/base/media/，通过 Image + fillColor 渲染
 */
export class PerfSymbols {
  static readonly PACKET_LOSS: Resource = $r('app.media.perf_signal');
  static readonly BITRATE: Resource = $r('app.media.perf_gauge');
  static readonly NETWORK: Resource = $r('app.media.perf_wifi');
  static readonly DECODE_NORMAL: Resource = $r('app.media.perf_timer');
  static readonly HOST: Resource = $r('app.media.perf_monitor');
  static readonly BATTERY: Resource = $r('app.media.perf_battery');
  static readonly BATTERY_FULL: Resource = $r('app.media.perf_battery_full');
  static readonly BATTERY_MID: Resource = $r('app.media.perf_battery_mid');
  static readonly BATTERY_LOW: Resource = $r('app.media.perf_battery_low');
  static readonly BATTERY_EMPTY: Resource = $r('app.media.perf_battery_empty');
  static readonly CHARGING: Resource = $r('app.media.perf_charging');
}

// 性能项目名称常量类 - 统一管理所有显示名称
export class PerfLabels {
  static get RESOLUTION(): string { return Str.get($r('app.string.stream_perf_resolution')); }
  static get DECODER(): string { return Str.get($r('app.string.stream_perf_decoder')); }
  static get FPS(): string { return Str.get($r('app.string.stream_perf_fps')); }
  static get PACKET_LOSS(): string { return Str.get($r('app.string.stream_perf_loss')); }
  static get BITRATE(): string { return Str.get($r('app.string.stream_perf_bandwidth')); }
  static get NETWORK(): string { return Str.get($r('app.string.stream_perf_network')); }
  static get DECODE(): string { return Str.get($r('app.string.stream_perf_decode')); }
  static get HOST(): string { return Str.get($r('app.string.stream_perf_host')); }
  static get BATTERY(): string { return Str.get($r('app.string.stream_perf_battery')); }
}

// 性能项目枚举
export enum PerformanceItem {
  RESOLUTION = 'resolution',
  DECODER = 'decoder',
  RENDER_FPS = 'render_fps',
  PACKET_LOSS = 'packet_loss',
  BITRATE = 'bitrate',          // 码率
  NETWORK_LATENCY = 'network_latency',  // 网络延迟（RTT）
  DECODE_LATENCY = 'decode_latency',
  HOST_LATENCY = 'host_latency',
  BATTERY = 'battery'
}

// 吸附位置枚举
export enum SnapPosition {
  TOP_LEFT = 'top_left',
  TOP_CENTER = 'top_center',
  TOP_RIGHT = 'top_right',
  CENTER_LEFT = 'center_left',
  CENTER = 'center',
  CENTER_RIGHT = 'center_right',
  BOTTOM_LEFT = 'bottom_left',
  BOTTOM_CENTER = 'bottom_center',
  BOTTOM_RIGHT = 'bottom_right'
}

// 性能数据类
export class PerformanceData {
  streamWidth: number = 0;
  streamHeight: number = 0;
  targetFps: number = 0;
  receivedFps: number = 0;
  renderedFps: number = 0;
  codec: string = '';
  isHdr: boolean = false;
  packetLoss: number = 0;
  bitrate: number = 0;
  decodeLatency: number = 0;
  networkLatency: number = 0;
  hostLatency: number = 0;
  batteryLevel: number = 100;
  isCharging: boolean = false;
}

// 覆盖层配置类（@Observed 以便解锁后覆盖层图标等 UI 能响应更新）
@Observed
export class OverlayConfig {
  isVertical: boolean = true;          // 是否垂直布局
  isLocked: boolean = false;           // 是否锁定（不可拖动）
  position: SnapPosition = SnapPosition.TOP_RIGHT;  // 当前位置（默认右上角）
  enabledItems: Set<string> = new Set<string>();   // 启用的项目（使用 string 类型）
  bgOpacity: number = 0.53;                        // 背景透明度（0.0-1.0）
  verticalPadding: number = 12;                    // 上下背景内边距（vp）
  fontSize: number = 12;                           // 正文字号（fp）
}

// 性能项目信息类
export class PerformanceItemInfo {
  title: string;
  description: string;
  icon?: Resource;
  
  constructor(title: string, description: string, icon?: Resource) {
    this.title = title;
    this.description = description;
    this.icon = icon;
  }
}

// 坐标类
export class Position {
  x: number;
  y: number;
  
  constructor(x: number, y: number) {
    this.x = x;
    this.y = y;
  }
}

// 默认配置
export function getDefaultOverlayConfig(): OverlayConfig {
  const config = new OverlayConfig();
  config.isVertical = true;   // 默认竖向布局
  config.isLocked = false;
  config.position = SnapPosition.TOP_RIGHT;  // 默认右上角
  config.enabledItems = new Set<string>([
    PerformanceItem.RESOLUTION,
    PerformanceItem.DECODER,
    PerformanceItem.RENDER_FPS,
    PerformanceItem.PACKET_LOSS,
    PerformanceItem.BITRATE,
    PerformanceItem.NETWORK_LATENCY,
    PerformanceItem.DECODE_LATENCY,
    PerformanceItem.HOST_LATENCY
  ]);
  return config;
}

// 获取性能项目信息
export function getPerformanceItemInfo(item: PerformanceItem): PerformanceItemInfo {
  switch (item) {
    case PerformanceItem.RESOLUTION:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_resolution')),
        Str.get($r('app.string.stream_perf_resolution_desc')),
        $r('app.media.perf_resolution')
      );
    case PerformanceItem.DECODER:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_decoder')),
        Str.get($r('app.string.stream_perf_decoder_desc')),
        $r('app.media.perf_decoder')
      );
    case PerformanceItem.RENDER_FPS:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_fps')),
        Str.get($r('app.string.stream_perf_fps_desc')),
        $r('app.media.perf_fps')
      );
    case PerformanceItem.PACKET_LOSS:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_loss')),
        Str.get($r('app.string.stream_perf_loss_desc')),
        $r('app.media.perf_signal')
      );
    case PerformanceItem.BITRATE:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_bitrate')),
        Str.get($r('app.string.stream_perf_bitrate_desc')),
        $r('app.media.perf_gauge')
      );
    case PerformanceItem.NETWORK_LATENCY:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_latency')),
        Str.get($r('app.string.stream_perf_latency_desc')),
        $r('app.media.perf_wifi')
      );
    case PerformanceItem.DECODE_LATENCY:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_decode')),
        Str.get($r('app.string.stream_perf_decode_desc')),
        $r('app.media.perf_timer')
      );
    case PerformanceItem.HOST_LATENCY:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_host')),
        Str.get($r('app.string.stream_perf_host_desc')),
        $r('app.media.perf_monitor')
      );
    case PerformanceItem.BATTERY:
      return new PerformanceItemInfo(
        Str.get($r('app.string.stream_perf_battery')),
        Str.get($r('app.string.stream_perf_battery_desc')),
        $r('app.media.perf_battery')
      );
    default:
      return new PerformanceItemInfo(Str.get($r('app.string.stream_unknown')), '');
  }
}

/**
 * 获取月相图标
 */
export function getMoonPhaseIcon(locked: boolean = false): string {
  // 锁定时显示图钉代替月相
  if (locked) {
    return '📌';
  }

  // 简化的月相计算（基于朔望月周期 29.53 天）
  const date = new Date();
  const lp = 2551443; // 月相周期（秒）
  const newMoon = new Date(1970, 0, 7, 20, 35, 0); // 已知新月时间
  const phase = ((date.getTime() - newMoon.getTime()) / 1000) % lp;
  const phaseIndex = Math.floor(phase / (lp / 8));

  const icons = ['🌑', '🌒', '🌓', '🌔', '🌕', '🌖', '🌗', '🌘'];
  return icons[phaseIndex] || '🌙';
}

/**
 * 格式化数据流量显示（从码率 bps 转换为每秒数据量）
 * 码率 (bps) 转换为字节/秒 需要除以 8
 */
export function formatDataRate(bps: number): string {
  const bytesPerSec = bps / 8;  // 从 bits 转换为 bytes
  
  if (bytesPerSec >= 1024 * 1024) {
    return `${(bytesPerSec / (1024 * 1024)).toFixed(1)} MB/s`;
  } else if (bytesPerSec >= 1024) {
    return `${(bytesPerSec / 1024).toFixed(0)} KB/s`;
  }
  return `${bytesPerSec.toFixed(0)} B/s`;
}

/**
 * 获取解码器显示字符串
 */
export function getDecoderString(codec: string, isHdr: boolean,
  hdrMode: number, hdrVivid: boolean): string {
  let result = codec.toUpperCase();
  if (result.includes('HEVC') || result.includes('H265')) {
    result = 'HEVC';
  } else if (result.includes('AVC') || result.includes('H264')) {
    result = 'AVC';
  } else if (result.includes('AV1')) {
    result = 'AV1';
  }
  if (isHdr) {
    if (hdrVivid) {
      result += ' HDR Vivid';
    } else if (hdrMode === 2) {
      result += ' HDR HLG';
    } else {
      result += ' HDR PQ';
    }
  }
  return result;
}

/**
 * 获取丢包率颜色
 */
export function getPacketLossColor(loss: number): string {
  if (loss < 1.0) return '#7D9D7D';  // 绿色 - 优秀
  if (loss < 5.0) return '#D4A574';  // 橙色 - 可接受
  return '#B57D7D';  // 红色 - 差
}

/**
 * 获取延迟颜色
 */
export function getLatencyColor(ms: number): string {
  if (ms < 0) return '#64FFDA';    // 青色 - 负延迟™
  if (ms < 10) return '#7D9D7D';   // 绿色 - 优秀
  if (ms < 20) return '#D597E3';   // 紫色 - 正常
  return '#B57D7D';  // 红色 - 差
}

/**
 * 愚人节彩蛋：负延迟串流™
 */
export function isAprilFools(): boolean {
  const now = new Date();
  return now.getMonth() === 3 && now.getDate() === 1;
}

/**
 * 获取电池颜色
 */
export function getBatteryColor(level: number): string {
  if (level > 50) return '#90EE90';  // 浅绿色 - 充足
  if (level > 20) return '#FFA500';  // 橙色 - 偏低
  return '#FF6B6B';  // 红色 - 不足
}

/**
 * 根据电量等级获取对应的电池图标
 */
export function getBatteryIcon(level: number): Resource {
  if (level > 75) return PerfSymbols.BATTERY_FULL;
  if (level > 50) return PerfSymbols.BATTERY_MID;
  if (level > 20) return PerfSymbols.BATTERY_LOW;
  return PerfSymbols.BATTERY_EMPTY;
}

/**
 * 计算吸附位置坐标（完全贴边，0 padding）
 */
export function calculateSnapPosition(
  position: SnapPosition,
  screenWidth: number,
  screenHeight: number,
  overlayWidth: number,
  overlayHeight: number
): Position {
  let x: number;
  let y: number;
  
  switch (position) {
    case SnapPosition.TOP_LEFT:
      x = 0;
      y = 0;
      break;
    case SnapPosition.TOP_CENTER:
      x = (screenWidth - overlayWidth) / 2;
      y = 0;
      break;
    case SnapPosition.TOP_RIGHT:
      x = screenWidth - overlayWidth;
      y = 0;
      break;
    case SnapPosition.CENTER_LEFT:
      x = 0;
      y = (screenHeight - overlayHeight) / 2;
      break;
    case SnapPosition.CENTER:
      x = (screenWidth - overlayWidth) / 2;
      y = (screenHeight - overlayHeight) / 2;
      break;
    case SnapPosition.CENTER_RIGHT:
      x = screenWidth - overlayWidth;
      y = (screenHeight - overlayHeight) / 2;
      break;
    case SnapPosition.BOTTOM_LEFT:
      x = 0;
      y = screenHeight - overlayHeight;
      break;
    case SnapPosition.BOTTOM_CENTER:
      x = (screenWidth - overlayWidth) / 2;
      y = screenHeight - overlayHeight;
      break;
    case SnapPosition.BOTTOM_RIGHT:
      x = screenWidth - overlayWidth;
      y = screenHeight - overlayHeight;
      break;
    default:
      x = 0;
      y = 0;
  }
  
  return new Position(x, y);
}

/**
 * 根据吸附位置获取圆角（仅不贴边方向有圆角）
 */
export function getSnapBorderRadius(position: SnapPosition, radius: number = 12): BorderRadiuses {
  // 贴边方向圆角为 0，不贴边方向保留圆角
  switch (position) {
    case SnapPosition.TOP_LEFT:
      return { topLeft: 0, topRight: 0, bottomLeft: 0, bottomRight: radius };
    case SnapPosition.TOP_CENTER:
      return { topLeft: 0, topRight: 0, bottomLeft: radius, bottomRight: radius };
    case SnapPosition.TOP_RIGHT:
      return { topLeft: 0, topRight: 0, bottomLeft: radius, bottomRight: 0 };
    case SnapPosition.CENTER_LEFT:
      return { topLeft: 0, topRight: radius, bottomLeft: 0, bottomRight: radius };
    case SnapPosition.CENTER:
      return { topLeft: radius, topRight: radius, bottomLeft: radius, bottomRight: radius };
    case SnapPosition.CENTER_RIGHT:
      return { topLeft: radius, topRight: 0, bottomLeft: radius, bottomRight: 0 };
    case SnapPosition.BOTTOM_LEFT:
      return { topLeft: 0, topRight: radius, bottomLeft: 0, bottomRight: 0 };
    case SnapPosition.BOTTOM_CENTER:
      return { topLeft: radius, topRight: radius, bottomLeft: 0, bottomRight: 0 };
    case SnapPosition.BOTTOM_RIGHT:
      return { topLeft: radius, topRight: 0, bottomLeft: 0, bottomRight: 0 };
    default:
      return { topLeft: radius, topRight: radius, bottomLeft: radius, bottomRight: radius };
  }
}

// 所有吸附位置列表
const ALL_SNAP_POSITIONS: SnapPosition[] = [
  SnapPosition.TOP_LEFT,
  SnapPosition.TOP_CENTER,
  SnapPosition.TOP_RIGHT,
  SnapPosition.CENTER_LEFT,
  SnapPosition.CENTER,
  SnapPosition.CENTER_RIGHT,
  SnapPosition.BOTTOM_LEFT,
  SnapPosition.BOTTOM_CENTER,
  SnapPosition.BOTTOM_RIGHT
];

/**
 * 找到最近的吸附位置
 */
export function findNearestSnapPosition(
  currentX: number,
  currentY: number,
  screenWidth: number,
  screenHeight: number,
  overlayWidth: number,
  overlayHeight: number
): SnapPosition {
  let nearestPosition = SnapPosition.TOP_LEFT;
  let minDistance = Infinity;
  
  for (let i = 0; i < ALL_SNAP_POSITIONS.length; i++) {
    const pos = ALL_SNAP_POSITIONS[i];
    const snapPos = calculateSnapPosition(pos, screenWidth, screenHeight, overlayWidth, overlayHeight);
    const distance = Math.sqrt(Math.pow(currentX - snapPos.x, 2) + Math.pow(currentY - snapPos.y, 2));
    
    if (distance < minDistance) {
      minDistance = distance;
      nearestPosition = pos;
    }
  }
  
  return nearestPosition;
}
