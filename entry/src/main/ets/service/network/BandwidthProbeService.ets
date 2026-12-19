/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { NvHttp, NetworkProbeCapabilities, NetworkProbeSession } from '../streaming/NvHttp';
import { SettingsService, BandwidthProbeSettings } from '../SettingsService';
import { ConnectionPath, ConnectionPathInfo, ConnectionPathService } from './ConnectionPathService';
import { StringUtil } from '../../utils/StringUtil';
import { Logger } from '../../common/Logger';
import { Str } from '../../common/Str';

export const METERED_BANDWIDTH_PROBE_MAX_BYTES: number = 320 * 1024;

class CapabilitiesCacheEntry {
  capabilities: NetworkProbeCapabilities;
  cachedAt: number;

  constructor(capabilities: NetworkProbeCapabilities, cachedAt: number) {
    this.capabilities = capabilities;
    this.cachedAt = cachedAt;
  }
}

class BandwidthProbeCacheEntry {
  measuredKbps: number;
  safeBitrateKbps: number;
  measuredAt: number;
  highConfidence: boolean;

  constructor(measuredKbps: number, safeBitrateKbps: number, measuredAt: number, highConfidence: boolean) {
    this.measuredKbps = measuredKbps;
    this.safeBitrateKbps = safeBitrateKbps;
    this.measuredAt = measuredAt;
    this.highConfidence = highConfidence;
  }
}

export class InitialBitrateDecision {
  bitrateKbps: number;
  userLimitKbps: number;
  path: ConnectionPath;
  measuredKbps: number;
  probeApplied: boolean;

  constructor(bitrateKbps: number, userLimitKbps: number, path: ConnectionPath,
    measuredKbps: number, probeApplied: boolean) {
    this.bitrateKbps = bitrateKbps;
    this.userLimitKbps = userLimitKbps;
    this.path = path;
    this.measuredKbps = measuredKbps;
    this.probeApplied = probeApplied;
  }
}

export class BandwidthProbeService {
  private static instance: BandwidthProbeService | null = null;
  private static readonly CACHE_TTL_MS = 15 * 60 * 1000;
  private static readonly TOTAL_BUDGET_MS = 800;
  private static readonly REMOTE_TOTAL_BUDGET_MS = 1200;
  private static readonly LAUNCH_WAIT_MS = 800;
  private static readonly REMOTE_LAUNCH_WAIT_MS = 1200;
  private static readonly SAMPLE_STOP_MS = 250;
  private static readonly SAFE_FACTOR = 0.70;
  private static readonly SAMPLE_SIZES: number[] = [65536, 262144, 1048576, 4194304];

  private cache: Map<string, BandwidthProbeCacheEntry> = new Map();
  private capabilitiesCache: Map<string, CapabilitiesCacheEntry> = new Map();
  private activeProbeKey: string = '';
  private activeProbe: Promise<void> | null = null;
  private activeSession: NetworkProbeSession | null = null;
  private inFlightKey: string = '';
  private inFlightBest: BandwidthProbeCacheEntry | null = null;
  private operationId: number = 0;

  static getInstance(): BandwidthProbeService {
    if (!BandwidthProbeService.instance) {
      BandwidthProbeService.instance = new BandwidthProbeService();
    }
    return BandwidthProbeService.instance;
  }

  /** 应用列表加载完成后调用；失败不会影响 UI 或开流。 */
  async preheat(hostId: string, endpoint: string, nvHttp: NvHttp): Promise<void> {
    const settings = await SettingsService.getInstance().getBandwidthProbeSettings();
    if (!settings.probeEnabled) {
      return;
    }

    const pathInfo = await ConnectionPathService.inspect(endpoint);
    if (!this.canProbe(pathInfo, settings)) {
      return;
    }
    await this.ensureFreshEstimate(hostId, pathInfo, nvHttp);
  }

  private ensureFreshEstimate(hostId: string, pathInfo: ConnectionPathInfo, nvHttp: NvHttp): Promise<void> {
    const cacheKey = pathInfo.cacheKey(hostId);
    if (this.getFreshCache(cacheKey)) {
      return Promise.resolve();
    }
    if (this.activeProbe && this.activeProbeKey === cacheKey) {
      return this.activeProbe;
    }

    this.cancel();
    const operationId = this.operationId;
    const probe = this.executeProbe(hostId, cacheKey, pathInfo, nvHttp, operationId);
    this.activeProbeKey = cacheKey;
    this.activeProbe = probe;
    return probe;
  }

  private getCachedCapabilities(hostId: string): NetworkProbeCapabilities | null {
    const entry = this.capabilitiesCache.get(hostId);
    if (!entry) {
      return null;
    }
    if (Date.now() - entry.cachedAt > BandwidthProbeService.CACHE_TTL_MS) {
      this.capabilitiesCache.delete(hostId);
      return null;
    }
    return entry.capabilities;
  }

  private async executeProbe(hostId: string, cacheKey: string, pathInfo: ConnectionPathInfo,
    nvHttp: NvHttp, operationId: number): Promise<void> {
    let probeSession: NetworkProbeSession | null = null;
    try {
      let capabilities = this.getCachedCapabilities(hostId);
      if (!capabilities) {
        capabilities = await nvHttp.getNetworkProbeCapabilities();
        if (!capabilities || operationId !== this.operationId) {
          return;
        }
        this.capabilitiesCache.set(hostId, new CapabilitiesCacheEntry(capabilities, Date.now()));
      } else if (operationId !== this.operationId) {
        return;
      }
      probeSession = await nvHttp.createNetworkProbeSession(capabilities);
      if (operationId !== this.operationId) {
        probeSession.close();
        return;
      }
      this.activeSession = probeSession;
      const isTrafficConstrained = pathInfo.isMetered || pathInfo.isCellular;
      const totalBudgetMs = pathInfo.path === ConnectionPath.LAN
        ? BandwidthProbeService.TOTAL_BUDGET_MS
        : BandwidthProbeService.REMOTE_TOTAL_BUDGET_MS;
      const result = await this.runProgressiveProbe(
        probeSession, capabilities, isTrafficConstrained, totalBudgetMs, operationId,
        (partial: BandwidthProbeCacheEntry) => {
          if (operationId === this.operationId) {
            this.inFlightKey = cacheKey;
            this.inFlightBest = partial;
          }
        });
      if (result && operationId === this.operationId) {
        this.cache.set(cacheKey, result);
        Logger.info('BandwidthProbeService', 'BandwidthProbeService: path=' + pathInfo.path + ', measured=' +
          Math.round(result.measuredKbps).toString() + 'kbps, safe=' + result.safeBitrateKbps.toString() +
          'kbps, highConf=' + result.highConfidence.toString());
      }
    } catch (err) {
      if (operationId === this.operationId) {
        this.capabilitiesCache.delete(hostId);
        Logger.info('BandwidthProbeService', 'BandwidthProbeService: 启动前探测已回退: ' + String(err));
      }
    } finally {
      if (probeSession) {
        probeSession.close();
      }
      if (this.activeSession === probeSession) {
        this.activeSession = null;
      }
      if (operationId === this.operationId) {
        this.activeProbeKey = '';
        this.activeProbe = null;
        if (this.inFlightKey === cacheKey) {
          this.inFlightKey = '';
          this.inFlightBest = null;
        }
      }
    }
  }

  cancel(): void {
    this.operationId++;
    this.activeProbeKey = '';
    this.activeProbe = null;
    this.inFlightKey = '';
    this.inFlightBest = null;
    const activeSession = this.activeSession;
    this.activeSession = null;
    if (activeSession) {
      activeSession.close();
    }
  }

  async resolveInitialBitrate(hostId: string, endpoint: string, configuredBitrateKbps: number,
    nvHttp: NvHttp, inspectedPath?: ConnectionPathInfo): Promise<InitialBitrateDecision> {
    const settings = await SettingsService.getInstance().getBandwidthProbeSettings();
    const pathInfo = inspectedPath || await ConnectionPathService.inspect(endpoint);
    let effective = configuredBitrateKbps;
    let measured = 0;
    let probeApplied = false;

    if (settings.probeEnabled) {
      const cacheKey = pathInfo.cacheKey(hostId);
      if (!this.getFreshCache(cacheKey) && this.canProbe(pathInfo, settings)) {
        const probe = this.ensureFreshEstimate(hostId, pathInfo, nvHttp);
        const waitMs = pathInfo.path === ConnectionPath.LAN
          ? BandwidthProbeService.LAUNCH_WAIT_MS
          : BandwidthProbeService.REMOTE_LAUNCH_WAIT_MS;
        await this.waitForLaunchProbe(cacheKey, probe, waitMs);
      }
      const cached = this.getFreshCache(cacheKey);
      if (cached) {
        measured = cached.measuredKbps;
        if (cached.highConfidence && cached.safeBitrateKbps >= 2000 && cached.safeBitrateKbps < effective) {
          effective = cached.safeBitrateKbps;
          probeApplied = true;
        }
      }
    }
    return new InitialBitrateDecision(effective, configuredBitrateKbps, pathInfo.path, measured, probeApplied);
  }

  private waitForLaunchProbe(cacheKey: string, probe: Promise<void>, waitMs: number): Promise<void> {
    return new Promise<void>((resolve) => {
      let completed = false;
      const timerId = setTimeout(() => {
        if (completed) {
          return;
        }
        completed = true;
        if (this.inFlightKey === cacheKey && this.inFlightBest && this.inFlightBest.highConfidence &&
          !this.getFreshCache(cacheKey)) {
          this.cache.set(cacheKey, this.inFlightBest);
        }
        if (this.activeProbe === probe && this.activeProbeKey === cacheKey) {
          this.cancel();
        }
        resolve();
      }, waitMs);

      probe.then(() => {
        if (!completed) {
          completed = true;
          clearTimeout(timerId);
          resolve();
        }
      }).catch(() => {
        if (!completed) {
          completed = true;
          clearTimeout(timerId);
          resolve();
        }
      });
    });
  }

  private canProbe(pathInfo: ConnectionPathInfo, settings: BandwidthProbeSettings): boolean {
    if ((pathInfo.isMetered || pathInfo.isCellular) && !settings.meteredProbeEnabled) {
      Logger.info('BandwidthProbeService', 'BandwidthProbeService: 计费或蜂窝网络未授权主动探测');
      return false;
    }
    return true;
  }

  private getFreshCache(cacheKey: string): BandwidthProbeCacheEntry | null {
    const cached = this.cache.get(cacheKey);
    if (!cached) {
      return null;
    }
    if (Date.now() - cached.measuredAt > BandwidthProbeService.CACHE_TTL_MS) {
      this.cache.delete(cacheKey);
      return null;
    }
    return cached;
  }

  private async runProgressiveProbe(session: NetworkProbeSession, capabilities: NetworkProbeCapabilities,
    metered: boolean, totalBudgetMs: number, operationId: number,
    onPartialResult?: (entry: BandwidthProbeCacheEntry) => void): Promise<BandwidthProbeCacheEntry | null> {
    const nonce = StringUtil.generateUUID();
    const startedAt = Date.now();
    let bestDuration = 0;
    let bestBytes = 0;
    let bestKbps = 0;
    let requestedBytes = 0;
    let warmupCompleted = false;

    for (let i = 0; i < BandwidthProbeService.SAMPLE_SIZES.length; i++) {
      const bytes = BandwidthProbeService.SAMPLE_SIZES[i];
      if (bytes < capabilities.minBytes || bytes > capabilities.maxBytes) {
        continue;
      }
      if (metered && requestedBytes + bytes > METERED_BANDWIDTH_PROBE_MAX_BYTES) {
        break;
      }
      const remainingBudgetMs = totalBudgetMs - (Date.now() - startedAt);
      if (operationId !== this.operationId || remainingBudgetMs <= 0) {
        break;
      }

      const sampleStartedAt = Date.now();
      const timeoutMs = Math.max(1, Math.min(NvHttp.NETWORK_PROBE_TIMEOUT, remainingBudgetMs));
      requestedBytes += bytes;
      let data: ArrayBuffer;
      try {
        data = await session.download(bytes, nonce, timeoutMs);
      } catch (err) {
        if (operationId === this.operationId && bestBytes >= 131072 && bestDuration >= 50) {
          Logger.info('BandwidthProbeService',
            'BandwidthProbeService: 后续探测样本未完成，保留已有高置信结果: ' + String(err));
          break;
        }
        throw err instanceof Error ? err : new Error(String(err));
      }
      const durationMs = Math.max(1, Date.now() - sampleStartedAt);
      if (operationId !== this.operationId) {
        return null;
      }
      if (data.byteLength !== bytes) {
        throw new Error(Str.get($r('app.string.stream_probe_length')));
      }

      // 第一个服务端允许的样本含冷建连与 mTLS 握手开销，仅作预热；
      // 预热后的真实样本每完成一档即刷新临时高置信结果，确保后续更大样本超时时可保留有效测速。
      if (warmupCompleted) {
        const measuredKbps = bytes * 8 / durationMs;
        const sampleHighConf = bytes >= 131072 && durationMs >= 50;
        const bestHighConf = bestBytes >= 131072 && bestDuration >= 50;
        if ((!bestHighConf && sampleHighConf) ||
          (sampleHighConf === bestHighConf && (bytes > bestBytes || durationMs >= bestDuration))) {
          bestDuration = durationMs;
          bestBytes = bytes;
          bestKbps = measuredKbps;
          if (sampleHighConf) {
            const safeKbps = Math.max(1, Math.floor(bestKbps * BandwidthProbeService.SAFE_FACTOR));
            onPartialResult?.(new BandwidthProbeCacheEntry(bestKbps, safeKbps, Date.now(), true));
          }
        }
        if (durationMs >= BandwidthProbeService.SAMPLE_STOP_MS) {
          break;
        }
      } else {
        warmupCompleted = true;
      }
    }

    if (bestBytes === 0) {
      return null;
    }
    const highConfidence = bestBytes >= 131072 && bestDuration >= 50;
    const safeBitrate = Math.max(1, Math.floor(bestKbps * BandwidthProbeService.SAFE_FACTOR));
    return new BandwidthProbeCacheEntry(bestKbps, safeBitrate, Date.now(), highConfidence);
  }
}
