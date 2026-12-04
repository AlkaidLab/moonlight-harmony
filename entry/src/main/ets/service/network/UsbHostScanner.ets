/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { socket } from '@kit.NetworkKit';
import { DEFAULT_HTTPS_PORT } from '../../common/NetworkConstants';
import { Logger } from '../../common/Logger';
import { listUsbScanTargets } from './ComputerNetworkPolicy';

const TAG = 'UsbHostScanner';

/**
 * 发现探针端口：Sunshine 的 HTTPS 端口与 HTTP 端口一同监听。
 * 自定义了端口偏移的主机扫不到，需手动添加其 USB 地址。
 */
const DISCOVERY_PORT = DEFAULT_HTTPS_PORT;
/** 单个连接的超时：链路内不存在的主机要等满这个时间才判定失败 */
const CONNECT_TIMEOUT_MS = 400;
/** 并发连接数：/24 的 253 个地址约 8 轮，最坏约 3.2s */
const SCAN_CONCURRENCY = 32;
/** 整轮扫描的总超时，兜住个别连接不遵守超时的情况 */
const SCAN_TIMEOUT_MS = 4000;

/**
 * USB 共享网络网段内的主机发现
 *
 * mDNS 在 tether 链路上收不到响应，改用 TCP 连接 Sunshine 端口逐个探测。
 * 只在链路上线与用户手动刷新时触发，不做后台周期扫描。
 */
export class UsbHostScanner {
  /** 在 USB 子网内发现监听发现端口的主机，按地址升序返回 */
  static async scan(subnet: string): Promise<string[]> {
    const startedAt = Date.now();
    const targets = listUsbScanTargets(subnet);
    const hits = await UsbHostScanner.scanTargets(targets, UsbHostScanner.probeTcpPort);
    Logger.info(TAG, `扫描 ${subnet} 完成：${targets.length} 个地址，命中 ${hits.length} 个，耗时 ${Date.now() - startedAt}ms`);
    return hits;
  }

  /**
   * 以固定并发依次探测目标地址，结果保持目标顺序（与完成先后无关）。
   * 超过 totalTimeoutMs 后不再发起新的探测，返回届时已命中的地址。
   */
  static async scanTargets(
    targets: string[],
    probe: (address: string) => Promise<boolean>,
    concurrency: number = SCAN_CONCURRENCY,
    totalTimeoutMs: number = SCAN_TIMEOUT_MS
  ): Promise<string[]> {
    const hitFlags: boolean[] = [];
    for (let i = 0; i < targets.length; i++) {
      hitFlags.push(false);
    }
    if (targets.length === 0) {
      return [];
    }

    let next = 0;
    let expired = false;
    const worker = async (): Promise<void> => {
      while (next < targets.length && !expired) {
        const index = next;
        next++;
        try {
          hitFlags[index] = await probe(targets[index]);
        } catch (_e) {
          hitFlags[index] = false;
        }
      }
    };

    const workers: Promise<void>[] = [];
    const workerCount = Math.max(1, Math.min(concurrency, targets.length));
    for (let i = 0; i < workerCount; i++) {
      workers.push(worker());
    }

    let timeoutTimerId: number = -1;
    const timeout: Promise<void> = new Promise<void>((resolve) => {
      timeoutTimerId = setTimeout(() => {
        expired = true;
        resolve();
      }, totalTimeoutMs);
    });
    const allWorkers: Promise<void> = Promise.all(workers).then(() => {
    });
    try {
      await Promise.race([allWorkers, timeout]);
    } finally {
      if (timeoutTimerId !== -1) {
        clearTimeout(timeoutTimerId);
        timeoutTimerId = -1;
      }
    }

    const hits: string[] = [];
    for (let i = 0; i < targets.length; i++) {
      if (hitFlags[i]) {
        hits.push(targets[i]);
      }
    }
    return hits;
  }

  /** TCP 连接发现端口；连不上、超时或被拒绝都视为未命中 */
  private static async probeTcpPort(address: string): Promise<boolean> {
    const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
    try {
      await tcp.connect({
        address: { address: address, port: DISCOVERY_PORT, family: 1 },
        timeout: CONNECT_TIMEOUT_MS
      });
      return true;
    } catch (_e) {
      return false;
    } finally {
      try {
        tcp.close();
      } catch (_e) {
        // 关闭失败忽略：socket 可能未连接成功
      }
    }
  }
}
