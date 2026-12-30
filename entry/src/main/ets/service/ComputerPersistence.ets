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
 * 电脑数据持久化模块
 *
 * 负责电脑列表的序列化/反序列化、深拷贝、以及旧数据格式兼容处理。
 * 从 ComputerManager 中提取，遵循单一职责原则。
 */
import { ComputerInfo, ComputerState, PairState, ComputerInfoBuilder } from '../model/ComputerInfo';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { NvHttp } from './streaming/NvHttp';
import { isLoopbackIPv4, parseAddressAndPort } from '../utils/NetHelper';
import { SettingsBackupService } from './SettingsBackupService';
import { Logger } from '../common/Logger';

// =============================================================================
// 类型定义
// =============================================================================

/**
 * 持久化存储的电脑数据格式
 */
interface SavedComputerData {
  uuid: string;
  name: string;
  address: string;
  localAddress: string;
  remoteAddress: string;
  manualAddress?: string;
  ipv6Address?: string;
  preferredAddress?: string;
  usbAddress?: string;
  macAddress: string;
  serverCert: string;
  pairState: string;
  runningGameId: number;
  boxArtUrl?: string;
  httpPort?: number;
  httpsPort?: number;
}

/** 持久化存储键名 */
const STORAGE_KEY = 'saved_computers';

// =============================================================================
// ComputerPersistence
// =============================================================================

/**
 * 电脑数据持久化工具类
 *
 * 提供纯静态方法，无内部状态：
 * - 深拷贝 ComputerInfo
 * - 保存 / 加载电脑列表（Preferences）
 * - 兼容旧版数据格式（配对状态字符串、地址中嵌入端口等）
 */
export class ComputerPersistence {

  // ---------------------------------------------------------------------------
  // 深拷贝
  // ---------------------------------------------------------------------------

  /**
   * 深拷贝电脑对象，确保 ArkUI @State 能检测到变化
   */
  static cloneComputer(computer: ComputerInfo): ComputerInfo {
    return {
      uuid: computer.uuid,
      name: computer.name,
      address: computer.address,
      localAddress: computer.localAddress,
      remoteAddress: computer.remoteAddress,
      manualAddress: computer.manualAddress,
      ipv6Address: computer.ipv6Address,
      preferredAddress: computer.preferredAddress,
      usbAddress: computer.usbAddress,
      macAddress: computer.macAddress,
      state: computer.state,
      pairState: computer.pairState,
      runningGameId: computer.runningGameId,
      serverCert: computer.serverCert,
      pairName: computer.pairName,
      gpuType: computer.gpuType,
      maxSupportedResolution: {
        width: computer.maxSupportedResolution.width,
        height: computer.maxSupportedResolution.height
      },
      isNvidiaSoftware: computer.isNvidiaSoftware,
      boxArtUrl: computer.boxArtUrl,
      httpPort: computer.httpPort,
      httpsPort: computer.httpsPort,
      // 异地直连端点是进程内瞬态状态，只在 clone 中传递，不写入持久化。
      directAddress: computer.directAddress,
      directHttpsPort: computer.directHttpsPort
    };
  }

  // ---------------------------------------------------------------------------
  // 保存
  // ---------------------------------------------------------------------------

  /**
   * 保存电脑列表到持久化存储
   */
  static async saveComputers(computers: Map<string, ComputerInfo>, requireWrite: boolean = false): Promise<void> {
    try {
      const computerList: SavedComputerData[] = [];
      computers.forEach((computer) => {
        let pairStateStr: string = 'NOT_PAIRED';
        if (computer.pairState === PairState.PAIRED) {
          pairStateStr = 'PAIRED';
        } else if (computer.pairState === PairState.PIN_WRONG) {
          pairStateStr = 'PIN_WRONG';
        } else if (computer.pairState === PairState.FAILED) {
          pairStateStr = 'FAILED';
        }

        const savedData: SavedComputerData = {
          uuid: computer.uuid,
          name: computer.name,
          address: computer.address,
          localAddress: computer.localAddress,
          remoteAddress: computer.remoteAddress,
          manualAddress: computer.manualAddress,
          ipv6Address: computer.ipv6Address,
          preferredAddress: computer.preferredAddress,
          usbAddress: computer.usbAddress,
          macAddress: computer.macAddress,
          serverCert: computer.serverCert,
          pairState: pairStateStr,
          runningGameId: computer.runningGameId,
          boxArtUrl: computer.boxArtUrl || '',
          httpPort: computer.httpPort,
          httpsPort: computer.httpsPort
        };
        computerList.push(savedData);
      });

      await PreferencesUtil.put(STORAGE_KEY, JSON.stringify(computerList));
    } catch (err) {
      Logger.error('ComputerPersistence', 'ComputerPersistence: 保存电脑列表失败', err);
      if (requireWrite) throw new Error('配对记录保存失败，请检查存储空间后重试');
      return;
    }
    // 主机表已 flush，备份调度失败不应把成功的配对误报为失败。
    try {
      SettingsBackupService.scheduleAutoSave();
    } catch (err) {
      Logger.warn('ComputerPersistence', 'ComputerPersistence: 调度自动备份失败', err);
    }
    Logger.info('ComputerPersistence', `ComputerPersistence: 保存 ${computers.size} 台电脑`);
  }

  // ---------------------------------------------------------------------------
  // 加载
  // ---------------------------------------------------------------------------

  /**
   * 从持久化存储加载电脑列表
   */
  static async loadComputers(): Promise<Map<string, ComputerInfo>> {
    const computers = new Map<string, ComputerInfo>();

    try {
      const savedJson = await PreferencesUtil.get<string>(STORAGE_KEY, '');
      if (!savedJson) {
        Logger.info('ComputerPersistence', 'ComputerPersistence: 没有保存的电脑');
        return computers;
      }

      const computerList = JSON.parse(savedJson) as SavedComputerData[];
      Logger.info('ComputerPersistence', `ComputerPersistence: 解析到 ${computerList.length} 台电脑`);

      for (const saved of computerList) {
        // 解析配对状态（兼容旧格式数字字符串 "1" 和新格式 "PAIRED"）
        const pairState = ComputerPersistence.parsePairState(saved.pairState);

        // 兼容旧数据：从地址中提取端口
        let httpPort = saved.httpPort;
        let addressHost = saved.address;
        if (!httpPort && saved.address) {
          const parsed = parseAddressAndPort(saved.address);
          if (parsed.port && parsed.port !== NvHttp.DEFAULT_HTTP_PORT) {
            httpPort = parsed.port;
            addressHost = parsed.host;
          }
        }

        Logger.info('ComputerPersistence', `ComputerPersistence: 加载 ${saved.name} (pairState=${pairState}, httpPort=${httpPort}, cert=${saved.serverCert ? '有' : '无'})`);

        // 过滤持久化中遗留的 127.x 回环地址（对齐 Android GS IPv6 Forwarder 保护）
        const cleanLocalAddr = (saved.localAddress && !isLoopbackIPv4(saved.localAddress))
          ? saved.localAddress : '';
        const computer = new ComputerInfoBuilder()
          .setUuid(saved.uuid)
          .setName(saved.name)
          .setAddress(addressHost)
          .setLocalAddress(cleanLocalAddr || addressHost)
          .setRemoteAddress(saved.remoteAddress || '')
          .setManualAddress(saved.manualAddress)
          .setIpv6Address(saved.ipv6Address)
          .setPreferredAddress(saved.preferredAddress)
          .setUsbAddress(saved.usbAddress)
          .setMacAddress(saved.macAddress || '')
          .setServerCert(saved.serverCert || '')
          .setState(ComputerState.UNKNOWN)
          .setPairState(pairState)
          .setRunningGameId(saved.runningGameId || 0)
          .setBoxArtUrl(saved.boxArtUrl || '')
          .setHttpPort(httpPort)
          .setHttpsPort(saved.httpsPort)
          .build();

        computers.set(computer.uuid, computer);
      }

      Logger.info('ComputerPersistence', `ComputerPersistence: 加载完成，共 ${computers.size} 台电脑`);
    } catch (err) {
      Logger.error('ComputerPersistence', 'ComputerPersistence: 加载电脑列表失败', err);
    }

    return computers;
  }

  // ---------------------------------------------------------------------------
  // 兼容性工具
  // ---------------------------------------------------------------------------

  /**
   * 解析配对状态字符串（兼容旧版数字格式和新版字符串格式）
   */
  static parsePairState(stateStr: string): PairState {
    if (stateStr === 'PAIRED' || stateStr === '1') return PairState.PAIRED;
    if (stateStr === 'FAILED' || stateStr === '3') return PairState.FAILED;
    if (stateStr === 'PIN_WRONG' || stateStr === '2') return PairState.PIN_WRONG;
    return PairState.NOT_PAIRED;
  }
}
