/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2026 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

/**
 * 串流结束战报
 *
 * 轻量分析本次串流统计，展示可爱的结论、改进建议，并生成可分享 PNG 卡片。
 */
import { APP_NAME } from '../common/AppBrand';
import { display } from '@kit.ArkUI';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';
import { common, bundleManager } from '@kit.AbilityKit';
import { deviceInfo, pasteboard } from '@kit.BasicServicesKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { systemShare } from '@kit.ShareKit';
import { ToastQueue } from '../utils/ToastQueue';
import { StreamConfig } from '../model/StreamConfig';
import { Logger } from '../common/Logger';
import { UI } from '../common/UI';
import { Str } from '../common/Str';

const COLOR_GOOD = '#FF8BC34A';
const COLOR_WARN = '#FFFFB74D';
const COLOR_BAD = '#FFFF7043';
const COLOR_ACCENT = '#FFA8D8EA';
const COLOR_GRADE_S = '#FFFFD166';
const COLOR_GRADE_C = '#FFFF8A80';

const SHARE_CARD_WIDTH = 390;
const SHARE_CARD_HEIGHT = 720;
const REPORT_MAX_WIDTH = 420;
const REPORT_DESIGN_HEIGHT_VP = 740;
const REPORT_SAFE_EDGE_VP = 20;
const REPORT_MIN_FIT_SCALE = 0.82;

export class StreamReportStats {
  fps: number = 0;
  codecOutputFps: number = 0;
  renderedFps: number = 0;
  bitrate: number = 0;
  latency: number = 0;
  hostLatency: number = 0;
  networkLatency: number = 0;
  packetLoss: number = 0;
  decodedFrames: number = 0;
  codecOutputFrames: number = 0;
  droppedFrames: number = 0;
  framesLost: number = 0;
  totalFrames: number = 0;
  globalAvgDecodeLatency: number = 0;
  globalAvgHostLatency: number = 0;
  globalAvgFps: number = 0;
  droppedByL1: number = 0;
  droppedByL2: number = 0;
  droppedByL3: number = 0;
  droppedByL4: number = 0;
  droppedByL5: number = 0;
  droppedByQueueOverflow: number = 0;
  droppedByTimeout: number = 0;
  syncDrainEvents: number = 0;
  syncDrainFrames: number = 0;
  syncDecode: boolean = false;
  hostPacedPresentationActive: boolean = false;
  presentationPrepared: number = 0;
  presentationScheduled: number = 0;
  presentationExpired: number = 0;
  presentationMissing: number = 0;
  presentationFuture: number = 0;
  presentationNonMonotonicDrops: number = 0;
  presentationRenderFallbacks: number = 0;
  immediateFrames: number = 0;
  immediateAtTimeCalls: number = 0;
  immediateFallbacks: number = 0;
  presentationLeadUnder1Ms: number = 0;
  presentationLeadLateOver2Ms: number = 0;
  presentationLeadLateUpTo2Ms: number = 0;
  presentationLeadUnder500Us: number = 0;
  presentationLead500UsTo1Ms: number = 0;
  presentationLead1To2Ms: number = 0;
  presentationLead2To4Ms: number = 0;
  presentationLead4To8Ms: number = 0;
  presentationLeadAtLeast8Ms: number = 0;
  presentationPendingHighWater: number = 0;
  phoneSdrNits: number = 0;
  phonePeakNits: number = 0;
  hostMaxLuminance: number = 0;
  hostMaxFullFrame: number = 0;
  hdrMode: number = 0;
  hdrBrightnessSource: string = 'static';
  hdrBrightnessOverride: boolean = false;
  measuredSdrNits: number = 0;
  measuredPeakNits: number = 0;
  measuredFullFrameNits: number = 0;
  sentSdrWhiteNits: number = 0;
  sentPeakNits: number = 0;
  sentFullFrameNits: number = 0;
}

export interface StreamReportMetric {
  label: string;
  value: string;
  hint: string;
  color: string;
  progress: number;
}

export enum StreamReportAiStatus {
  NONE = 0,
  LOADING = 1,
  READY = 2
}

export class StreamReportConfigSnapshot {
  width: number = 0;
  height: number = 0;
  fps: number = 0;
  bitrate: number = 0;
  codec: string = 'Auto';
  hdr: boolean = false;
  clientRefreshRateX100: number = 0;
  decoderBufferCount: number = 0;
  syncDecode: boolean = false;
  vsync: boolean = false;
  timestampImmediateFrames: boolean = false;
  hostPacedPresentation: boolean = false;
  vrr: boolean = false;
}

export interface StreamReportData {
  appName: string;
  title: string;
  subtitle: string;
  grade: string;
  gradeColor: string;
  score: number;
  conclusion: string;
  moodIcon: Resource;
  durationText: string;
  durationTease: string;
  metrics: StreamReportMetric[];
  suggestions: string[];
  configLine: string;
  generatedAt: string;
  aiStatus: StreamReportAiStatus;
  aiBadgeText: string;
  phoneSdrNits: number;
  phonePeakNits: number;
  hostMaxLuminance: number;
  hostMaxFullFrame: number;
  hdr: boolean;
  hdrMode: number;
  hdrBrightnessSource: string;
  hdrBrightnessOverride: boolean;
  measuredSdrNits: number;
  measuredPeakNits: number;
  measuredFullFrameNits: number;
  sentSdrWhiteNits: number;
  sentPeakNits: number;
  sentFullFrameNits: number;
}

export function createStreamReportConfigSnapshot(config: StreamConfig | null | undefined): StreamReportConfigSnapshot | null {
  if (!config) {
    return null;
  }
  const snapshot = new StreamReportConfigSnapshot();
  snapshot.width = config.width;
  snapshot.height = config.height;
  snapshot.fps = config.fps;
  snapshot.bitrate = config.bitrate;
  snapshot.codec = config.codec;
  snapshot.hdr = config.hdr;
  snapshot.clientRefreshRateX100 = config.clientRefreshRateX100;
  snapshot.decoderBufferCount = config.decoderBufferCount;
  snapshot.syncDecode = config.enableSyncDecode;
  snapshot.vsync = config.enableVsync;
  snapshot.timestampImmediateFrames = config.timestampImmediateFrames ?? false;
  snapshot.hostPacedPresentation = config.enableHostPacedPresentation;
  snapshot.vrr = config.enableVrr;
  return snapshot;
}

export function createEmptyStreamReport(): StreamReportData {
  return {
    appName: Str.get($r('app.string.stream_remote_game')),
    title: Str.get($r('app.string.stream_report')),
    subtitle: Str.get($r('app.string.stream_report_preparing')),
    grade: 'A',
    gradeColor: COLOR_ACCENT,
    score: 85,
    conclusion: Str.get($r('app.string.stream_report_default_conclusion')),
    moodIcon: $r('app.media.report_ribbon_star'),
    durationText: '—',
    durationTease: Str.get($r('app.string.stream_report_default_tease')),
    metrics: [],
    suggestions: [Str.get($r('app.string.stream_report_default_tip'))],
    configLine: APP_NAME,
    generatedAt: '',
    aiStatus: StreamReportAiStatus.NONE,
    aiBadgeText: '',
    phoneSdrNits: 0,
    phonePeakNits: 0,
    hostMaxLuminance: 0,
    hostMaxFullFrame: 0,
    hdr: false,
    hdrMode: 0,
    hdrBrightnessSource: 'static',
    hdrBrightnessOverride: false,
    measuredSdrNits: 0,
    measuredPeakNits: 0,
    measuredFullFrameNits: 0,
    sentSdrWhiteNits: 0,
    sentPeakNits: 0,
    sentFullFrameNits: 0
  };
}

export function copyStreamReportWithAiMeta(data: StreamReportData, aiStatus: StreamReportAiStatus,
  aiBadgeText: string): StreamReportData {
  const suggestions: string[] = [];
  for (const item of data.suggestions) {
    suggestions.push(item);
  }

  const metrics: StreamReportMetric[] = [];
  for (const item of data.metrics) {
    metrics.push({
      label: item.label,
      value: item.value,
      hint: item.hint,
      color: item.color,
      progress: item.progress
    });
  }

  return {
    appName: data.appName,
    title: data.title,
    subtitle: data.subtitle,
    grade: data.grade,
    gradeColor: data.gradeColor,
    score: data.score,
    conclusion: data.conclusion,
    moodIcon: data.moodIcon,
    durationText: data.durationText,
    durationTease: data.durationTease,
    metrics,
    suggestions,
    configLine: data.configLine,
    generatedAt: data.generatedAt,
    aiStatus,
    aiBadgeText,
    phoneSdrNits: data.phoneSdrNits,
    phonePeakNits: data.phonePeakNits,
    hostMaxLuminance: data.hostMaxLuminance,
    hostMaxFullFrame: data.hostMaxFullFrame,
    hdr: data.hdr,
    hdrMode: data.hdrMode,
    hdrBrightnessSource: data.hdrBrightnessSource,
    hdrBrightnessOverride: data.hdrBrightnessOverride,
    measuredSdrNits: data.measuredSdrNits,
    measuredPeakNits: data.measuredPeakNits,
    measuredFullFrameNits: data.measuredFullFrameNits,
    sentSdrWhiteNits: data.sentSdrWhiteNits,
    sentPeakNits: data.sentPeakNits,
    sentFullFrameNits: data.sentFullFrameNits
  };
}

export function markStreamReportAiLoading(data: StreamReportData): StreamReportData {
  return copyStreamReportWithAiMeta(data, StreamReportAiStatus.LOADING, Str.get($r('app.string.stream_report_ai_loading')));
}

function clamp(value: number, min: number, max: number): number {
  return Math.max(min, Math.min(max, value));
}

function safeNumber(value: number | undefined, fallback: number = 0): number {
  if (value === undefined || value === null || isNaN(value)) return fallback;
  return value;
}

function formatMs(value: number, digits: number = 0): string {
  if (value <= 0) return '—';
  return `${value.toFixed(digits)}ms`;
}

function formatPercent(value: number, digits: number = 2): string {
  return `${Math.max(0, value).toFixed(digits)}%`;
}

function formatBitrateBps(bps: number): string {
  if (bps <= 0) return '—';
  const kbps = bps / 1000;
  if (kbps < 1000) return `${Math.round(kbps)}Kbps`;
  const mbps = kbps / 1000;
  return `${mbps >= 100 ? Math.round(mbps).toString() : mbps.toFixed(1)}Mbps`;
}

function formatConfigBitrate(kbps: number): string {
  if (kbps <= 0) return Str.get($r('app.string.stream_auto'));
  return formatBitrateBps(kbps * 1000);
}

function formatDuration(durationMs: number): string {
  if (durationMs <= 0) return '—';
  const totalSeconds = Math.max(1, Math.round(durationMs / 1000));
  const hours = Math.floor(totalSeconds / 3600);
  const minutes = Math.floor((totalSeconds % 3600) / 60);
  const seconds = totalSeconds % 60;
  if (hours > 0) {
    return Str.get($r('app.string.stream_duration_hm'), hours, minutes.toString().padStart(2, '0'));
  }
  if (minutes > 0) {
    return Str.get($r('app.string.stream_duration_ms'), minutes, seconds.toString().padStart(2, '0'));
  }
  return Str.get($r('app.string.stream_duration_s'), seconds);
}

function buildDurationTease(durationMs: number, durationText: string): string {
  if (durationMs <= 0) return Str.get($r('app.string.stream_tease_unknown'));
  const totalSeconds = Math.max(1, Math.round(durationMs / 1000));
  if (totalSeconds < 60) return Str.get($r('app.string.stream_tease_under_1m'), durationText);
  if (totalSeconds < 5 * 60) return Str.get($r('app.string.stream_tease_under_5m'), durationText);
  if (totalSeconds < 30 * 60) return Str.get($r('app.string.stream_tease_under_30m'), durationText);
  if (totalSeconds < 2 * 3600) return Str.get($r('app.string.stream_tease_under_2h'), durationText);
  if (totalSeconds < 4 * 3600) return Str.get($r('app.string.stream_tease_under_4h'), durationText);
  return Str.get($r('app.string.stream_tease_long'), durationText);
}

function getNowText(): string {
  const now = new Date();
  const month = (now.getMonth() + 1).toString().padStart(2, '0');
  const day = now.getDate().toString().padStart(2, '0');
  const hour = now.getHours().toString().padStart(2, '0');
  const minute = now.getMinutes().toString().padStart(2, '0');
  return `${month}-${day} ${hour}:${minute}`;
}

function formatDiagnosticFps(value: number): string {
  return Math.max(0, safeNumber(value, 0)).toFixed(1);
}

function formatBrightnessNits(value: number): string {
  return Number.isFinite(value) && value > 0 ? Math.round(value).toString() + ' nit' : Str.get($r('app.string.stream_unknown'));
}

function formatDiagnosticBrightnessNits(value: number): string {
  return Number.isFinite(value) && value > 0 ? Math.round(value).toString() + ' nit' : 'unknown';
}

function formatDiagnosticCount(value: number): string {
  return Math.max(0, Math.round(safeNumber(value, 0))).toString();
}

function getDiagnosticBuildText(): string {
  try {
    const bundleInfo = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    return bundleInfo.versionName + ' (' + bundleInfo.versionCode.toString() + ')';
  } catch (_) {
    return 'unknown';
  }
}

// hdrMode 记录实际进入过的 HDR 模式，config.hdr 会随主机切换。退出前切回 SDR 仍保留 HDR 诊断。
export function hasStreamReportHdr(stats: StreamReportStats,
  config: StreamReportConfigSnapshot | null | undefined): boolean {
  return stats.hdrMode > 0 || config?.hdr === true;
}

export function buildStreamDiagnosticsText(stats: StreamReportStats,
  config: StreamReportConfigSnapshot | null | undefined, appName: string, durationMs: number): string {
  const durationSeconds = Math.max(0, durationMs) / 1000;
  const receivedAvgFps = durationSeconds > 0 ? stats.totalFrames / durationSeconds : stats.fps;
  const outputAvgFps = durationSeconds > 0 ? stats.codecOutputFrames / durationSeconds : stats.codecOutputFps;
  const submittedAvgFps = stats.globalAvgFps > 0 ? stats.globalAvgFps : stats.renderedFps;
  const deviceName = deviceInfo.marketName || deviceInfo.productModel || 'unknown';
  const streamText = config
    ? config.width.toString() + 'x' + config.height.toString() + '@' + config.fps.toString() + ' ' + config.codec
    : 'unknown';
  const refreshText = config && config.clientRefreshRateX100 > 0
    ? (config.clientRefreshRateX100 / 100).toFixed(2) + 'Hz'
    : 'unknown';
  const bufferText = config
    ? (config.decoderBufferCount > 0 ? config.decoderBufferCount.toString() : 'auto')
    : 'unknown';
  const decodeMode = stats.syncDecode ? 'sync' : 'async';
  const ptsMode = stats.hostPacedPresentationActive
    ? 'active'
    : (config && config.hostPacedPresentation ? 'configured-unavailable' : 'off');
  const vsyncMode = config && config.vsync ? 'on' : 'off';
  const vrrMode = config && config.vrr ? 'on' : 'off';
  const lines: string[] = [];

  lines.push(`${APP_NAME} · 串流诊断`);
  lines.push('build: ' + getDiagnosticBuildText());
  lines.push('device: ' + deviceName);
  lines.push('os: ' + deviceInfo.osFullName + ' / API ' + deviceInfo.sdkApiVersion.toString());
  lines.push('app: ' + (appName || 'unknown'));
  lines.push('stream: ' + streamText + ' / display ' + refreshText);
  lines.push('mode: decode=' + decodeMode + ', pts=' + ptsMode + ', vsync=' + vsyncMode +
    ', vrr=' + vrrMode + ', buffers=' + bufferText);
  lines.push('duration: ' + formatDuration(durationMs));
  if (hasStreamReportHdr(stats, config)) {
    const hdrModeText = stats.hdrMode === 2 ? 'HLG' : (stats.hdrMode === 1 ? 'HDR10/PQ' : 'unknown');
    lines.push('hdr-mode: ' + hdrModeText + ', brightness-source=' + stats.hdrBrightnessSource +
      ', manual-override=' + stats.hdrBrightnessOverride.toString());
    lines.push('hdr-measured: sdr=' + formatDiagnosticBrightnessNits(stats.measuredSdrNits) +
      ', peak=' + formatDiagnosticBrightnessNits(stats.measuredPeakNits) +
      ', full-frame=' + formatDiagnosticBrightnessNits(stats.measuredFullFrameNits));
    if (stats.hdrBrightnessSource === 'not-reported') {
      lines.push('hdr-sent: not-reported');
    } else {
      lines.push('hdr-sent: sdr-white=' + formatDiagnosticBrightnessNits(stats.sentSdrWhiteNits) +
        ', peak=' + formatDiagnosticBrightnessNits(stats.sentPeakNits) +
        ', full-frame=' + formatDiagnosticBrightnessNits(stats.sentFullFrameNits));
    }
    lines.push('hdr-host: peak=' + formatDiagnosticBrightnessNits(stats.hostMaxLuminance) +
      ', full-frame=' + formatDiagnosticBrightnessNits(stats.hostMaxFullFrame));
    lines.push('hdr-display-now: sdr=' + formatDiagnosticBrightnessNits(stats.phoneSdrNits) +
      ', peak=' + formatDiagnosticBrightnessNits(stats.phonePeakNits));
  }
  lines.push('');
  lines.push('fps-avg: rx=' + formatDiagnosticFps(receivedAvgFps) +
    ', output=' + formatDiagnosticFps(outputAvgFps) +
    ', submit=' + formatDiagnosticFps(submittedAvgFps));
  lines.push('fps-window: rx=' + formatDiagnosticFps(stats.fps) +
    ', output=' + formatDiagnosticFps(stats.codecOutputFps) +
    ', submit=' + formatDiagnosticFps(stats.renderedFps));
  lines.push('frames: rx=' + formatDiagnosticCount(stats.totalFrames) +
    ', output=' + formatDiagnosticCount(stats.codecOutputFrames) +
    ', submit=' + formatDiagnosticCount(stats.decodedFrames) +
    ', network-lost=' + formatDiagnosticCount(stats.framesLost));
  lines.push('drops: total=' + formatDiagnosticCount(stats.droppedFrames) +
    ', L1=' + formatDiagnosticCount(stats.droppedByL1) +
    ', L2=' + formatDiagnosticCount(stats.droppedByL2) +
    ', L3=' + formatDiagnosticCount(stats.droppedByL3) +
    ', L4=' + formatDiagnosticCount(stats.droppedByL4) +
    ', L5=' + formatDiagnosticCount(stats.droppedByL5) +
    ', queue=' + formatDiagnosticCount(stats.droppedByQueueOverflow) +
    ', timeout=' + formatDiagnosticCount(stats.droppedByTimeout));
  lines.push('pacing: prepared=' + formatDiagnosticCount(stats.presentationPrepared) +
    ', scheduled=' + formatDiagnosticCount(stats.presentationScheduled) +
    ', expired=' + formatDiagnosticCount(stats.presentationExpired) +
    ', missing=' + formatDiagnosticCount(stats.presentationMissing) +
    ', future=' + formatDiagnosticCount(stats.presentationFuture) +
    ', non-monotonic-drop=' + formatDiagnosticCount(stats.presentationNonMonotonicDrops) +
    ', render-fallback=' + formatDiagnosticCount(stats.presentationRenderFallbacks));
  lines.push('immediate: mode=' + (config ? (config.timestampImmediateFrames ? 'at-time-now' : 'plain') : 'unknown') +
    ', frames=' + formatDiagnosticCount(stats.immediateFrames) +
    ', at-time-calls=' + formatDiagnosticCount(stats.immediateAtTimeCalls) +
    ', fallback=' + formatDiagnosticCount(stats.immediateFallbacks));
  lines.push('target-lead: <1ms=' + formatDiagnosticCount(stats.presentationLeadUnder1Ms) +
    ', 1-2ms=' + formatDiagnosticCount(stats.presentationLead1To2Ms) +
    ', 2-4ms=' + formatDiagnosticCount(stats.presentationLead2To4Ms) +
    ', 4-8ms=' + formatDiagnosticCount(stats.presentationLead4To8Ms) +
    ', >=8ms=' + formatDiagnosticCount(stats.presentationLeadAtLeast8Ms));
  lines.push('target-lead-detail: <-2ms=' + formatDiagnosticCount(stats.presentationLeadLateOver2Ms) +
    ', [-2,0)ms=' + formatDiagnosticCount(stats.presentationLeadLateUpTo2Ms) +
    ', [0,0.5)ms=' + formatDiagnosticCount(stats.presentationLeadUnder500Us) +
    ', [0.5,1)ms=' + formatDiagnosticCount(stats.presentationLead500UsTo1Ms));
  lines.push('sync-drain: events=' + formatDiagnosticCount(stats.syncDrainEvents) +
    ', frames=' + formatDiagnosticCount(stats.syncDrainFrames) +
    ', pending-high-water=' + formatDiagnosticCount(stats.presentationPendingHighWater));
  return lines.join('\n');
}

function buildSuggestions(score: number, networkLatency: number, decodeLatency: number, hostLatency: number,
  packetLoss: number, fpsRatio: number, droppedFrames: number): string[] {
  const suggestions: string[] = [];

  if (packetLoss >= 2 || droppedFrames > 30) {
    suggestions.push(Str.get($r('app.string.stream_tip_loss')));
  }
  if (networkLatency >= 60) {
    suggestions.push(Str.get($r('app.string.stream_tip_rtt')));
  }
  if (decodeLatency >= 16) {
    suggestions.push(Str.get($r('app.string.stream_tip_decode')));
  }
  if (hostLatency >= 18) {
    suggestions.push(Str.get($r('app.string.stream_tip_host')));
  }
  if (fpsRatio > 0 && fpsRatio < 0.85) {
    suggestions.push(Str.get($r('app.string.stream_tip_fps')));
  }
  if (suggestions.length === 0) {
    if (score >= 90) {
      suggestions.push(Str.get($r('app.string.stream_tip_good')));
      suggestions.push(Str.get($r('app.string.stream_tip_push')));
    } else {
      suggestions.push(Str.get($r('app.string.stream_tip_ok')));
    }
  }
  return suggestions.slice(0, 3);
}

class StreamReportGradeMeta {
  grade: string = 'S';
  gradeColor: string = COLOR_GRADE_S;
  title: string = Str.get($r('app.string.stream_grade_s_title'));
  subtitle: string = Str.get($r('app.string.stream_grade_s_subtitle'));
  conclusion: string = Str.get($r('app.string.stream_grade_s_conclusion'));
  moodIcon: Resource = $r('app.media.app_icon_foreground');
}

function buildGradeMeta(score: number): StreamReportGradeMeta {
  const meta = new StreamReportGradeMeta();
  if (score < 60) {
    meta.grade = 'C';
    meta.gradeColor = COLOR_GRADE_C;
    meta.title = Str.get($r('app.string.stream_grade_c_title'));
    meta.subtitle = Str.get($r('app.string.stream_grade_c_subtitle'));
    meta.conclusion = Str.get($r('app.string.stream_grade_c_conclusion'));
    meta.moodIcon = $r('app.media.report_bandage_heart');
    return meta;
  }
  if (score < 75) {
    meta.grade = 'B';
    meta.gradeColor = COLOR_WARN;
    meta.title = Str.get($r('app.string.stream_grade_b_title'));
    meta.subtitle = Str.get($r('app.string.stream_grade_b_subtitle'));
    meta.conclusion = Str.get($r('app.string.stream_grade_b_conclusion'));
    meta.moodIcon = $r('app.media.report_pudding');
    return meta;
  }
  if (score < 90) {
    meta.grade = 'A';
    meta.gradeColor = COLOR_ACCENT;
    meta.title = Str.get($r('app.string.stream_grade_a_title'));
    meta.subtitle = Str.get($r('app.string.stream_grade_a_subtitle'));
    meta.conclusion = Str.get($r('app.string.stream_grade_a_conclusion'));
    meta.moodIcon = $r('app.media.report_ribbon_star');
  }
  return meta;
}

function buildStreamReportMetrics(avgFps: number, targetFps: number, fpsRatio: number, networkLatency: number,
  decodeLatency: number, hostLatency: number, packetLoss: number, bitrateBps: number,
  config: StreamReportConfigSnapshot | null | undefined): StreamReportMetric[] {
  const configuredBitrateBps = Math.max(0, config?.bitrate ?? 0) * 1000;
  const bitrateProgressBase = configuredBitrateBps > 0 ? configuredBitrateBps : bitrateBps;
  return [
    {
      label: Str.get($r('app.string.stream_metric_avg_fps')),
      value: avgFps > 0 ? `${Math.round(avgFps)}fps` : '—',
      hint: targetFps > 0 ? Str.get($r('app.string.stream_metric_target'), targetFps) : Str.get($r('app.string.stream_metric_rendered')),
      color: fpsRatio >= 0.95 ? COLOR_GOOD : (fpsRatio >= 0.8 ? COLOR_WARN : COLOR_BAD),
      progress: clamp(fpsRatio * 100, 0, 100)
    },
    {
      label: Str.get($r('app.string.stream_metric_rtt')),
      value: formatMs(networkLatency, 0),
      hint: networkLatency < 30 ? Str.get($r('app.string.stream_metric_fast')) : (networkLatency < 80 ? Str.get($r('app.string.stream_metric_acceptable')) : Str.get($r('app.string.stream_metric_high'))),
      color: networkLatency < 30 ? COLOR_GOOD : (networkLatency < 80 ? COLOR_WARN : COLOR_BAD),
      progress: clamp(100 - networkLatency, 8, 100)
    },
    {
      label: Str.get($r('app.string.stream_perf_decode')),
      value: formatMs(decodeLatency, 1),
      hint: decodeLatency < 10 ? Str.get($r('app.string.stream_metric_easy')) : (decodeLatency < 16 ? Str.get($r('app.string.stream_metric_normal')) : Str.get($r('app.string.stream_metric_decode_high'))),
      color: decodeLatency < 10 ? COLOR_GOOD : (decodeLatency < 16 ? COLOR_WARN : COLOR_BAD),
      progress: clamp(100 - decodeLatency * 4, 8, 100)
    },
    {
      label: Str.get($r('app.string.stream_perf_host')),
      value: formatMs(hostLatency, 1),
      hint: hostLatency < 12 ? Str.get($r('app.string.stream_metric_encode_smooth')) : (hostLatency < 20 ? Str.get($r('app.string.stream_metric_normal')) : Str.get($r('app.string.stream_metric_host_busy'))),
      color: hostLatency < 12 ? COLOR_GOOD : (hostLatency < 20 ? COLOR_WARN : COLOR_BAD),
      progress: clamp(100 - hostLatency * 3.5, 8, 100)
    },
    {
      label: Str.get($r('app.string.stream_perf_loss')),
      value: formatPercent(packetLoss, 2),
      hint: packetLoss < 0.5 ? Str.get($r('app.string.stream_metric_clean')) : (packetLoss < 2 ? Str.get($r('app.string.stream_metric_wobble')) : Str.get($r('app.string.stream_metric_attention'))),
      color: packetLoss < 0.5 ? COLOR_GOOD : (packetLoss < 2 ? COLOR_WARN : COLOR_BAD),
      progress: clamp(100 - packetLoss * 18, 8, 100)
    },
    {
      label: Str.get($r('app.string.stream_metric_bitrate')),
      value: formatBitrateBps(bitrateBps),
      hint: config?.bitrate ? Str.get($r('app.string.stream_metric_configured'), formatConfigBitrate(config.bitrate)) : Str.get($r('app.string.stream_metric_estimate')),
      color: COLOR_ACCENT,
      progress: clamp((bitrateBps / Math.max(1, bitrateProgressBase)) * 100, 8, 100)
    }
  ];
}

export function buildStreamReportData(stats: StreamReportStats, config: StreamConfig | null | undefined,
  appName: string, durationMs: number = 0): StreamReportData {
  const configSnapshot = createStreamReportConfigSnapshot(config);
  return buildStreamReportDataFromSnapshot(stats, configSnapshot, appName, durationMs);
}

export function buildStreamReportDataFromSnapshot(stats: StreamReportStats,
  config: StreamReportConfigSnapshot | null | undefined, appName: string, durationMs: number = 0): StreamReportData {
  const targetFps = config?.fps ?? 0;
  const avgFps = safeNumber(stats.globalAvgFps, 0) > 0 ? stats.globalAvgFps : safeNumber(stats.renderedFps, 0);
  const decodeLatency = safeNumber(stats.globalAvgDecodeLatency, 0) > 0 ? stats.globalAvgDecodeLatency : safeNumber(stats.latency, 0);
  const hostLatency = safeNumber(stats.globalAvgHostLatency, 0) > 0 ? stats.globalAvgHostLatency : safeNumber(stats.hostLatency, 0);
  const networkLatency = safeNumber(stats.networkLatency, 0);
  const packetLoss = safeNumber(stats.packetLoss, 0);
  const droppedFrames = safeNumber(stats.droppedFrames, 0);
  const decodedFrames = safeNumber(stats.decodedFrames, 0);
  // native 运行时统计是 bps；StreamConfig.bitrate 是 Kbps。战报统一转换成 bps 再展示/计算。
  const bitrateBps = safeNumber(stats.bitrate, 0) > 0 ? stats.bitrate : (Math.max(0, config?.bitrate ?? 0) * 1000);
  const fpsRatio = targetFps > 0 && avgFps > 0 ? avgFps / targetFps : 1;
  const dropRatio = decodedFrames > 0 ? droppedFrames / Math.max(1, decodedFrames + droppedFrames) : 0;

  let score = 100;
  score -= clamp((networkLatency - 25) * 0.55, 0, 22);
  score -= clamp(packetLoss * 8, 0, 28);
  score -= clamp((decodeLatency - 10) * 1.2, 0, 18);
  score -= clamp((hostLatency - 12) * 0.9, 0, 16);
  score -= clamp((1 - clamp(fpsRatio, 0, 1)) * 24, 0, 24);
  score -= clamp(dropRatio * 100, 0, 15);
  score = Math.round(clamp(score, 0, 100));

  const gradeMeta = buildGradeMeta(score);
  const metrics = buildStreamReportMetrics(avgFps, targetFps, fpsRatio, networkLatency, decodeLatency, hostLatency,
    packetLoss, bitrateBps, config);

  const resolution = config ? `${config.width}×${config.height}@${config.fps}` : APP_NAME;
  const codec = config?.codec ?? 'Auto';
  const hdr = hasStreamReportHdr(stats, config);
  const durationText = formatDuration(durationMs);

  return {
    appName: appName || Str.get($r('app.string.stream_remote_game')),
    title: gradeMeta.title,
    subtitle: gradeMeta.subtitle,
    grade: gradeMeta.grade,
    gradeColor: gradeMeta.gradeColor,
    score,
    conclusion: gradeMeta.conclusion,
    moodIcon: gradeMeta.moodIcon,
    durationText,
    durationTease: buildDurationTease(durationMs, durationText),
    metrics,
    suggestions: buildSuggestions(score, networkLatency, decodeLatency, hostLatency, packetLoss, fpsRatio, droppedFrames),
    configLine: `${resolution} · ${codec} · ${hdr ? 'HDR' : 'SDR'}`,
    generatedAt: getNowText(),
    aiStatus: StreamReportAiStatus.NONE,
    aiBadgeText: '',
    phoneSdrNits: safeNumber(stats.phoneSdrNits, 0),
    phonePeakNits: safeNumber(stats.phonePeakNits, 0),
    hostMaxLuminance: safeNumber(stats.hostMaxLuminance, 0),
    hostMaxFullFrame: safeNumber(stats.hostMaxFullFrame, 0),
    hdr: hdr,
    hdrMode: stats.hdrMode,
    hdrBrightnessSource: stats.hdrBrightnessSource,
    hdrBrightnessOverride: stats.hdrBrightnessOverride,
    measuredSdrNits: safeNumber(stats.measuredSdrNits, 0),
    measuredPeakNits: safeNumber(stats.measuredPeakNits, 0),
    measuredFullFrameNits: safeNumber(stats.measuredFullFrameNits, 0),
    sentSdrWhiteNits: safeNumber(stats.sentSdrWhiteNits, 0),
    sentPeakNits: safeNumber(stats.sentPeakNits, 0),
    sentFullFrameNits: safeNumber(stats.sentFullFrameNits, 0)
  };
}

@Component
export struct StreamSessionReport {
  @Prop data: StreamReportData = createEmptyStreamReport();
  @Prop diagnosticsText: string = '';
  onClose?: () => void;

  @State private overlayOpacity: number = 0;
  @State private cardScale: number = 0.92;
  @State private cardOffsetY: number = 28;
  @State private mascotBounce: number = 0;
  @State private metricReveal: number = 0;
  @State private sparkleSpin: number = 0;
  @State private heartScale: number = 1;
  @State private sparkleDrift: number = 0;
  @State private fitScale: number = 1;
  @State private isSharing: boolean = false;

  /** 入场动画定时器，aboutToDisappear 时清理，避免销毁后触发 getUIContext */
  private entranceTimers: number[] = [];

  aboutToDisappear(): void {
    for (const t of this.entranceTimers) {
      clearTimeout(t);
    }
    this.entranceTimers = [];
  }

  aboutToAppear(): void {
    this.fitScale = this.calculateFitScale();
    this.metricReveal = 0;
    this.sparkleSpin = 0;
    this.heartScale = 1;
    this.sparkleDrift = 0;
    this.entranceTimers.push(setTimeout(() => {
      this.getUIContext().animateTo({ duration: 360, curve: Curve.FastOutSlowIn }, () => {
        this.overlayOpacity = 1;
        this.cardScale = 1;
        this.cardOffsetY = 0;
      });
    }, 30));
    this.entranceTimers.push(setTimeout(() => {
      this.getUIContext().animateTo({ duration: 920, curve: Curve.FastOutSlowIn }, () => {
        this.metricReveal = 1;
      });
    }, 260));
    this.entranceTimers.push(setTimeout(() => {
      this.getUIContext().animateTo({ duration: 900, curve: Curve.EaseInOut, iterations: -1, playMode: PlayMode.Alternate }, () => {
        this.mascotBounce = -8;
      });
    }, 420));
    this.entranceTimers.push(setTimeout(() => {
      this.getUIContext().animateTo({ duration: 1100, curve: Curve.EaseInOut, iterations: -1, playMode: PlayMode.Alternate }, () => {
        this.sparkleSpin = 12;
        this.heartScale = 1.18;
        this.sparkleDrift = -10;
      });
    }, 520));
  }

  private calculateFitScale(): number {
    try {
      const info = display.getDefaultDisplaySync();
      const heightVp = Math.min(info.width, info.height) / info.densityPixels;
      // 大屏尽量完整展示，小屏保留可读性；溢出内容交给容器内滚动兜底。
      return clamp((heightVp - REPORT_SAFE_EDGE_VP) / REPORT_DESIGN_HEIGHT_VP, REPORT_MIN_FIT_SCALE, 1);
    } catch (_) {
      return 1;
    }
  }

  private async shareReportImage(): Promise<void> {
    if (this.isSharing) return;
    this.isSharing = true;
    try {
      this.metricReveal = 1;
      ToastQueue.show({ message: Str.get($r('app.string.stream_share_generating')), duration: 1200 });
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      // 改走 UIContext 作用域的 componentSnapshot API
      const cardPixelMap = await UI.get().getComponentSnapshot().createFromBuilder((): void => {
        this.ShareCardBuilder(this.data);
      }, 300, true);

      const tempPath = `${context.tempDir}/vv_stream_report_${Date.now()}.png`;
      const packer = image.createImagePacker();
      const buffer = await packer.packToData(cardPixelMap, { format: 'image/png', quality: 100 });
      packer.release();
      cardPixelMap.release();

      const file = fileIo.openSync(tempPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, buffer);
      fileIo.closeSync(file.fd);

      const shareData = new systemShare.SharedData({
        utd: 'general.png',
        uri: fileUri.getUriFromPath(tempPath),
        title: Str.get($r('app.string.stream_share_title'), APP_NAME, this.data.appName),
        description: Str.get($r('app.string.stream_share_desc'), this.data.grade, this.data.score, this.data.durationTease)
      });

      const controller = new systemShare.ShareController(shareData);
      await controller.show(context, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DEFAULT
      });
    } catch (err) {
      Logger.error('StreamSessionReport', '[StreamSessionReport] 分享战报失败:', JSON.stringify(err));
      ToastQueue.show({ message: Str.get($r('app.string.stream_share_failed')), duration: 1600 });
    } finally {
      this.isSharing = false;
    }
  }

  private copyDiagnostics(): void {
    if (this.diagnosticsText.length === 0) {
      ToastQueue.show({ message: Str.get($r('app.string.stream_diag_none')), duration: 1500 });
      return;
    }
    try {
      const pasteData = pasteboard.createData(
        pasteboard.MIMETYPE_TEXT_PLAIN, this.diagnosticsText);
      pasteboard.getSystemPasteboard().setDataSync(pasteData);
      ToastQueue.show({ message: Str.get($r('app.string.stream_diag_copied')), duration: 1500 });
    } catch (err) {
      Logger.error('StreamSessionReport', '[StreamSessionReport] 复制诊断数据失败:', JSON.stringify(err));
      ToastQueue.show({ message: Str.get($r('app.string.stream_diag_copy_failed')), duration: 1600 });
    }
  }

  @Builder
  MetricRow(metric: StreamReportMetric, snapshotMode: boolean) {
    Column({ space: 5 }) {
      Row() {
        Text(metric.label)
          .fontSize(12)
          .fontColor('#B8FFFFFF')
        Blank()
        Text(metric.value)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(metric.color)
      }
      .width('100%')

      Stack({ alignContent: Alignment.Start }) {
        Column()
          .width('100%')
          .height(7)
          .borderRadius(4)
          .backgroundColor('#22FFFFFF')
        Column()
          .width(`${clamp(metric.progress * (snapshotMode ? 1 : this.metricReveal), 0, 100)}%`)
          .height(7)
          .borderRadius(4)
          .backgroundColor(metric.color)
      }
      .width('100%')
      .height(7)

      Text(metric.hint)
        .fontSize(10)
        .fontColor('#70FFFFFF')
        .alignSelf(ItemAlign.Start)
    }
    .padding({ left: 10, right: 10, top: 8, bottom: 8 })
    .borderRadius(14)
    .backgroundColor('#18FFFFFF')
    .border({ width: 1, color: '#12FFFFFF' })
  }

  @Builder
  SuggestionLine(text: string) {
    Row({ space: 8 }) {
      Text('✦')
        .fontSize(12)
        .fontColor('#FFA8D8EA')
      Text(text)
        .fontSize(12)
        .fontColor('#D8FFFFFF')
        .layoutWeight(1)
    }
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  ReportFooter(data: StreamReportData, showIcon: boolean, fontSize: number, fontColor: string) {
    Row({ space: 8 }) {
      if (showIcon) {
        Image($r('app.media.app_icon'))
          .width(20)
          .height(20)
          .borderRadius(5)
      }
      Text(Str.get($r('app.string.stream_report_header'), APP_NAME))
        .fontSize(fontSize)
        .fontColor(fontColor)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Blank()
      Text(data.generatedAt)
        .fontSize(fontSize)
        .fontColor(fontColor)
        .maxLines(1)
    }
    .width('100%')
  }

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#DD050816')
        .backdropBlur(40)

      Scroll() {
        Column({ space: 8 }) {
          this.ReportCard(false)

          Column() {
            this.ReportFooter(this.data, false, 10, '#70FFFFFF')
          }
          .width('88%')
          .constraintSize({ maxWidth: REPORT_MAX_WIDTH })
          .padding({ left: 2, right: 2 })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
        .padding({ top: 16, bottom: 18 })
      }
      .width('100%')
      .height('100%')
      .scrollable(ScrollDirection.Vertical)
      .edgeEffect(EdgeEffect.Spring)
      .clip(true)
      .scale({ x: this.cardScale * this.fitScale, y: this.cardScale * this.fitScale })
      .translate({ y: this.cardOffsetY })
      .opacity(this.overlayOpacity)
    }
    .width('100%')
    .height('100%')
    .opacity(this.overlayOpacity)
    .transition(TransitionEffect.OPACITY.animation({ duration: 260 }))
  }

  @SuppressWarnings({ rules: [SuppressWarningsType.COMPATIBILITY] })
  @Builder
  ReportCard(snapshotMode: boolean) {
    Stack() {
      // 背景光晕
      Circle()
        .width(240)
        .height(240)
        .fill('#00000000')
        .radialGradient({
          center: [120, 120],
          radius: 120,
          colors: [['#22A8D8EA', 0], ['#00A8D8EA', 1]]
        })
        .position({ right: -72, top: -70 })

      Circle()
        .width(180)
        .height(180)
        .fill('#00000000')
        .radialGradient({
          center: [90, 90],
          radius: 90,
          colors: [['#20D7A574', 0], ['#00D7A574', 1]]
        })
        .position({ left: -60, bottom: -58 })

      Text('♡')
        .fontSize(30)
        .fontColor('#66FFD1DC')
        .scale({ x: snapshotMode ? 1 : this.heartScale, y: snapshotMode ? 1 : this.heartScale })
        .rotate({ angle: snapshotMode ? -8 : -8 + this.sparkleSpin })
        .translate({ y: snapshotMode ? 0 : this.sparkleDrift })
        .position({ right: 30, top: 34 })

      Text('✦')
        .fontSize(22)
        .fontColor('#88A8D8EA')
        .rotate({ angle: snapshotMode ? 10 : 10 - this.sparkleSpin })
        .translate({ y: snapshotMode ? 0 : -this.sparkleDrift })
        .position({ left: 34, top: 72 })

      Text(Str.get($r('app.string.stream_report_stamp')))
        .fontSize(12)
        .fontWeight(FontWeight.Bold)
        .fontColor('#88FFD1DC')
        .scale({ x: snapshotMode ? 1 : this.heartScale, y: snapshotMode ? 1 : this.heartScale })
        .position({ right: 62, top: 72 })

      Column({ space: 12 }) {
        Row({ space: 12 }) {
          Stack() {
            Circle()
              .width(42)
              .height(42)
              .fill('#20FFFFFF')
            if (this.data.grade === 'S') {
              Image(this.data.moodIcon)
                .width(50)
                .height(50)
                .translate({ y: snapshotMode ? 0 : this.mascotBounce })
            } else {
              Image(this.data.moodIcon)
                .width(30)
                .height(30)
                .fillColor(this.data.gradeColor)
                .translate({ y: snapshotMode ? 0 : this.mascotBounce })
            }
          }
          .width(58)
          .height(58)
          .borderRadius(20)
          .backgroundColor('#22FFFFFF')
          .border({ width: 1, color: '#20FFFFFF' })
          .alignContent(Alignment.Center)

          Column({ space: 4 }) {
            Text(this.data.title)
              .fontSize(22)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFFFF')
            Text(this.data.subtitle)
              .fontSize(12)
              .fontColor('#A8FFFFFF')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.data.appName)
              .fontSize(11)
              .fontColor('#80FFFFFF')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Column({ space: 2 }) {
            Text(this.data.grade)
              .fontSize(34)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.data.gradeColor)
            Text(`${this.data.score}`)
              .fontSize(12)
              .fontColor('#A8FFFFFF')
          }
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')

        Column({ space: 6 }) {
          Row() {
            Text(Str.get($r('app.string.stream_report_score')))
              .fontSize(11)
              .fontColor('#90FFFFFF')
            Blank()
            Text(`${this.data.score}/100`)
              .fontSize(12)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.data.gradeColor)
          }
          .width('100%')

          Stack({ alignContent: Alignment.Start }) {
            Column()
              .width('100%')
              .height(8)
              .borderRadius(5)
              .backgroundColor('#22FFFFFF')
            Column()
              .width(`${clamp(this.data.score * (snapshotMode ? 1 : this.metricReveal), 0, 100)}%`)
              .height(8)
              .borderRadius(5)
              .backgroundColor(this.data.gradeColor)
          }
          .width('100%')
          .height(8)
        }
        .width('100%')

        Column({ space: 8 }) {
          Text(this.data.conclusion)
            .fontSize(13)
            .fontColor('#E8FFFFFF')
            .lineHeight(20)
            .width('100%')
          Text(`${this.data.durationTease} · ${this.data.configLine}`)
            .fontSize(11)
            .fontColor('#80FFFFFF')
            .width('100%')
        }
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .borderRadius(16)
        .backgroundColor('#18FFFFFF')
        .border({ width: 1, color: '#12FFFFFF' })

        if (this.data.hdr) {
          Column({ space: 5 }) {
            Text(Str.get($r('app.string.stream_report_hdr')))
              .fontSize(13)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFFFF')
            Text(Str.get($r('app.string.stream_report_phone_nits'),
              formatBrightnessNits(this.data.phoneSdrNits), formatBrightnessNits(this.data.phonePeakNits)))
              .fontSize(11)
              .fontColor('#B8FFFFFF')
            Text(this.data.hdrBrightnessSource === 'not-reported'
              ? Str.get($r('app.string.stream_report_client_not_reported'))
              : Str.get($r('app.string.stream_report_client_nits'),
                formatBrightnessNits(this.data.sentPeakNits), formatBrightnessNits(this.data.sentFullFrameNits)))
              .fontSize(11)
              .fontColor('#B8FFFFFF')
            Text(Str.get($r('app.string.stream_report_host_nits'), formatBrightnessNits(this.data.hostMaxLuminance)))
              .fontSize(11)
              .fontColor('#B8FFFFFF')
          }
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .borderRadius(16)
          .backgroundColor('#16A8D8EA')
          .border({ width: 1, color: '#24A8D8EA' })
        }

        if (this.data.metrics.length >= 6) {
          Column({ space: 10 }) {
            Row({ space: 10 }) {
              Column() {
                this.MetricRow(this.data.metrics[0], snapshotMode)
              }
              .layoutWeight(1)
              Column() {
                this.MetricRow(this.data.metrics[1], snapshotMode)
              }
              .layoutWeight(1)
            }
            .width('100%')

            Row({ space: 10 }) {
              Column() {
                this.MetricRow(this.data.metrics[2], snapshotMode)
              }
              .layoutWeight(1)
              Column() {
                this.MetricRow(this.data.metrics[3], snapshotMode)
              }
              .layoutWeight(1)
            }
            .width('100%')

            Row({ space: 10 }) {
              Column() {
                this.MetricRow(this.data.metrics[4], snapshotMode)
              }
              .layoutWeight(1)
              Column() {
                this.MetricRow(this.data.metrics[5], snapshotMode)
              }
              .layoutWeight(1)
            }
            .width('100%')
          }
          .width('100%')
        }

        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Text(Str.get($r('app.string.stream_report_tips')))
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .fontColor('#FFFFFFFF')
            if (this.data.aiBadgeText.length > 0) {
              Text(this.data.aiBadgeText)
                .fontSize(10)
                .fontColor(this.data.aiStatus === StreamReportAiStatus.READY ? '#FF101828' : '#D8FFFFFF')
                .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                .borderRadius(10)
                .backgroundColor(this.data.aiStatus === StreamReportAiStatus.READY ? '#FFA8D8EA' : '#24FFFFFF')
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            Blank()
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
          ForEach(this.data.suggestions, (item: string) => {
            this.SuggestionLine(item)
          }, (item: string) => item)
        }
        .width('100%')
        .padding({ left: 14, right: 14, top: 12, bottom: 12 })
        .borderRadius(16)
        .backgroundColor('#16A8D8EA')
        .border({ width: 1, color: '#24A8D8EA' })

        if (!snapshotMode) {
          Row({ space: 8 }) {
            Button() {
              Text(Str.get($r('app.string.stream_report_share')))
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .textAlign(TextAlign.Center)
                .width('100%')
            }
            .layoutWeight(1)
            .constraintSize({ minWidth: 0 })
            .height(40)
            .borderRadius(22)
            .fontColor('#FF101828')
            .backgroundColor('#FFA8D8EA')
            .clip(true)
            .enabled(!this.isSharing)
            .onClick(() => {
              this.shareReportImage();
            })

            Button() {
              Text(Str.get($r('app.string.stream_report_copy')))
                .fontSize(13)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .textAlign(TextAlign.Center)
                .width('100%')
            }
            .layoutWeight(1)
            .constraintSize({ minWidth: 0 })
            .height(40)
            .borderRadius(22)
            .fontColor('#E8FFFFFF')
            .backgroundColor('#22FFFFFF')
            .clip(true)
            .onClick(() => {
              this.copyDiagnostics();
            })

            Button() {
              Text(Str.get($r('app.string.stream_report_close')))
                .fontSize(13)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .textAlign(TextAlign.Center)
                .width('100%')
            }
              .layoutWeight(1)
              .constraintSize({ minWidth: 0 })
              .height(40)
              .borderRadius(22)
              .fontColor('#E8FFFFFF')
              .backgroundColor('#22FFFFFF')
              .clip(true)
              .onClick(() => {
                if (this.onClose) this.onClose();
              })
          }
          .width('100%')
          .clip(true)
        }

      }
      .width(snapshotMode ? 360 : '88%')
      .constraintSize({ maxWidth: REPORT_MAX_WIDTH })
      .padding({ left: 18, right: 18, top: 16, bottom: 14 })
      .borderRadius(28)
      .linearGradient({
        angle: 135,
        colors: [['#FF111827', 0], ['#FF18213A', 0.42], ['#FF271A36', 0.78], ['#FF15111E', 1]]
      })
      .border({ width: 1, color: '#22FFFFFF' })
      .shadow({ radius: snapshotMode ? 0 : 26, color: '#80000000', offsetY: 10 })
      .clip(true)
    }
    .width(snapshotMode ? SHARE_CARD_WIDTH : '100%')
    .constraintSize({ minHeight: snapshotMode ? SHARE_CARD_HEIGHT : 0 })
    .alignContent(Alignment.Center)
  }

  @Builder
  ShareCardBuilder(data: StreamReportData) {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .linearGradient({
          angle: 135,
          colors: [['#FF07111F', 0], ['#FF10233E', 0.36], ['#FF24153A', 0.7], ['#FF0F111E', 1]]
        })

      this.ReportCard(true)

      Column() {
        this.ReportFooter(data, true, 11, '#B8FFFFFF')
      }
      .width(SHARE_CARD_WIDTH - 44)
      .position({ left: 22, bottom: 18 })
    }
    .width(SHARE_CARD_WIDTH)
    .height(SHARE_CARD_HEIGHT)
  }
}
