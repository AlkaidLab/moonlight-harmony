/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2026 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { APP_NAME } from '../common/AppBrand';
import { NvHttp, AiMessage } from './streaming/NvHttp';
import {
  StreamReportData,
  StreamReportStats,
  StreamReportMetric,
  StreamReportConfigSnapshot,
  StreamReportAiStatus,
  copyStreamReportWithAiMeta
} from '../components/StreamSessionReport';
import { Str } from '../common/Str';

interface StreamReportAiResponse {
  title?: string;
  subtitle?: string;
  conclusion?: string;
  durationTease?: string;
  suggestions?: string[];
}

/** 提示词随界面语言切换，让模型用同一种语言写战报 */
function buildSystemPrompt(): string {
  return Str.get($r('app.string.stream_ai_system_prompt'), APP_NAME);
}

function clampText(value: string | undefined, fallback: string, maxLength: number): string {
  if (!value) return fallback;
  const text = value.trim();
  if (!text) return fallback;
  // 按显示宽度计：中日韩等全角字符算 1，拉丁字符算 0.5
  let width = 0;
  let result = '';
  // 按码点遍历，避免从 emoji 中间截断
  for (const char of text) {
    width += char.charCodeAt(0) < 0x2E80 ? 0.5 : 1;
    if (width > maxLength) break;
    result += char;
  }
  return result;
}

function stripThinkTags(text: string): string {
  return text.replace(/<think>[\s\S]*?<\/think>/gi, '').trim();
}

function extractJsonObject(text: string): string {
  let jsonText = stripThinkTags(text);
  const codeBlockMatch = jsonText.match(/```(?:json)?\s*([\s\S]*?)```/);
  if (codeBlockMatch) {
    jsonText = codeBlockMatch[1].trim();
  }
  if (!jsonText.startsWith('{')) {
    const objectMatch = jsonText.match(/(\{[\s\S]*\})/);
    if (objectMatch) {
      jsonText = objectMatch[1].trim();
    }
  }
  return jsonText;
}

function compactMetrics(metrics: StreamReportMetric[]): string {
  const parts: string[] = [];
  for (const item of metrics) {
    parts.push(item.label + '=' + item.value + '(' + item.hint + ')');
  }
  return parts.join('; ');
}

function safeFixed(value: number | null | undefined, digits: number, fallback: string): string {
  if (value === null || value === undefined || isNaN(value)) {
    return fallback;
  }
  return value.toFixed(digits);
}

function buildReportPrompt(report: StreamReportData, stats: StreamReportStats,
  config: StreamReportConfigSnapshot | null | undefined, durationMs: number): string {
  const targetFps = config ? config.fps : 0;
  const resolution = config ? (config.width.toString() + 'x' + config.height.toString() + '@' + config.fps.toString()) : 'unknown';
  const codec = config ? config.codec : 'Auto';
  const hdr = config && config.hdr ? 'HDR' : 'SDR';
  const score = report.score.toString() + '/' + report.grade;
  const suggestions = report.suggestions.join(' | ');
  const video = resolution + ' ' + codec + ' ' + hdr;
  const rawStats = 'avgFps:' + safeFixed(stats.globalAvgFps, 1, '0.0') +
    ', renderedFps:' + safeFixed(stats.renderedFps, 1, '0.0') +
    ', bitrateBps:' + safeFixed(stats.bitrate, 0, '0') +
    ', networkMs:' + safeFixed(stats.networkLatency, 1, '0.0') +
    ', decodeMs:' + safeFixed(stats.globalAvgDecodeLatency, 1, '0.0') +
    ', hostMs:' + safeFixed(stats.globalAvgHostLatency, 1, '0.0') +
    ', packetLoss:' + safeFixed(stats.packetLoss, 2, '0.00') +
    ', droppedFrames:' + safeFixed(stats.droppedFrames, 0, '0') +
    ', decodedFrames:' + safeFixed(stats.decodedFrames, 0, '0');
  return Str.get($r('app.string.stream_ai_report_prompt'), report.appName, score, report.conclusion, suggestions, durationMs, video, targetFps, compactMetrics(report.metrics), rawStats);
}

function applyAiResponse(report: StreamReportData, parsed: StreamReportAiResponse): StreamReportData {
  const next = copyStreamReportWithAiMeta(report, StreamReportAiStatus.READY, Str.get($r('app.string.stream_report_ai_ready')));
  next.title = clampText(parsed.title, report.title, 10);
  next.subtitle = clampText(parsed.subtitle, report.subtitle, 18);
  next.conclusion = clampText(parsed.conclusion, report.conclusion, 54);
  next.durationTease = clampText(parsed.durationTease, report.durationTease, 54);

  const suggestions: string[] = [];
  if (parsed.suggestions && Array.isArray(parsed.suggestions)) {
    for (const item of parsed.suggestions) {
      if (!item) continue;
      const text = clampText(item, '', 54);
      if (text.length > 0) {
        suggestions.push(text);
      }
      if (suggestions.length >= 3) break;
    }
  }
  if (suggestions.length > 0) {
    next.suggestions = suggestions;
  }
  return next;
}

/**
 * 串流结束战报 AI 复盘服务。
 *
 * 调用 Sunshine 的 OpenAI 兼容 LLM 代理，只返回可直接替换 UI 的短文案。
 */
export class StreamReportAiService {
  private nvHttp: NvHttp;

  constructor(nvHttp: NvHttp) {
    this.nvHttp = nvHttp;
  }

  async summarize(report: StreamReportData, stats: StreamReportStats,
    config: StreamReportConfigSnapshot | null | undefined, durationMs: number): Promise<StreamReportData> {
    const messages: AiMessage[] = [
      { role: 'system', content: buildSystemPrompt() },
      { role: 'user', content: buildReportPrompt(report, stats, config, durationMs) }
    ];
    const responseText = await this.nvHttp.aiCompletion(messages, 900);
    const jsonText = extractJsonObject(responseText);
    const parsed: StreamReportAiResponse = JSON.parse(jsonText);
    return applyAiResponse(report, parsed);
  }
}
