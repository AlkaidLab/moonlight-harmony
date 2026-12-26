/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2026 Moonlight/AlkaidLab
 *
 * EasyTier 原生运行库桥接。
 *
 * libeasytier_ffi.so 由 AlkaidLab/EasyTier 严格直连分支构建，通过
 * nativelib 的 easytier_napi.cpp 以 dlopen 方式加载。所有函数在库缺失时
 * 都返回失败/空值，上层据此把「异地直连」显示为不可用，而不是崩溃。
 */

import nativeLib from 'libmoonlight_nativelib.so'
import { Logger } from '../../common/Logger'
import { Str } from '../../common/Str'

/** X25519 设备密钥对（原始 32 字节的十六进制表示） */
export interface EasyTierDeviceKey {
  privateKeyHex: string
  publicKeyHex: string
}

interface EasyTierNativeModule {
  easytierAvailable(): boolean
  easytierParseConfig(config: string): number
  easytierRunInstance(config: string): number
  easytierCollectNetworkInfo(maxLength: number): string
  easytierDeleteInstance(name: string): number
  easytierGetLastError(): string
  easytierGenerateDeviceKey(): string
  easytierCreateProof(challengeHex: string, hostPublicHex: string,
    privateKeyHex: string, publicKeyHex: string): string
}

/**
 * EasyTier 原生桥接。
 *
 * 注意：Rust 侧 run_network_instance/delete_network_instance 是同步调用，
 * 可能耗时数百毫秒；ArkTS 调用方应避免在 UI 线程频繁轮询。状态轮询统一
 * 交给 EasyTierDirectService 的异步定时器。
 */
export class EasyTierBridge {
  private static module: EasyTierNativeModule | null = null

  private static getModule(): EasyTierNativeModule | null {
    if (EasyTierBridge.module !== null) {
      return EasyTierBridge.module
    }
    try {
      EasyTierBridge.module = nativeLib as EasyTierNativeModule
      return EasyTierBridge.module
    } catch (err) {
      Logger.warn('EasyTierBridge', 'EasyTierBridge: 原生模块不可用', err)
      return null
    }
  }

  /** 原生库是否已打包且可加载。 */
  static available(): boolean {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return false
    }
    try {
      return module.easytierAvailable() === true
    } catch (err) {
      Logger.warn('EasyTierBridge', 'EasyTierBridge: available() 调用失败', err)
      return false
    }
  }

  /** 仅校验 TOML 配置，不启动实例。返回 0 表示合法。 */
  static parseConfig(config: string): number {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return -1
    }
    try {
      return module.easytierParseConfig(config)
    } catch (err) {
      Logger.error('EasyTierBridge', 'EasyTierBridge: parseConfig 异常', err)
      return -1
    }
  }

  /** 启动一个 EasyTier 网络实例，返回 0 表示成功。 */
  static runInstance(config: string): number {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return -1
    }
    try {
      return module.easytierRunInstance(config)
    } catch (err) {
      Logger.error('EasyTierBridge', 'EasyTierBridge: runInstance 异常', err)
      return -1
    }
  }

  /** 收集运行中的实例信息，返回 {"map": {实例名: 网络信息 JSON}}。 */
  static collectNetworkInfo(maxLength: number = 16): string {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return ''
    }
    try {
      return module.easytierCollectNetworkInfo(maxLength)
    } catch (err) {
      Logger.error('EasyTierBridge', 'EasyTierBridge: collectNetworkInfo 异常', err)
      return ''
    }
  }

  /** 删除指定实例，返回 0 表示成功。 */
  static deleteInstance(name: string): number {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return -1
    }
    try {
      return module.easytierDeleteInstance(name)
    } catch (err) {
      Logger.error('EasyTierBridge', 'EasyTierBridge: deleteInstance 异常', err)
      return -1
    }
  }

  /** 最近一次原生调用的错误文本。 */
  static lastError(): string {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return Str.get($r('app.string.main_et_native_unavailable'))
    }
    try {
      return module.easytierGetLastError()
    } catch (err) {
      Logger.error('EasyTierBridge', 'EasyTierBridge: lastError 异常', err)
      return ''
    }
  }

  /** 生成 X25519 设备密钥对。 */
  static generateDeviceKey(): EasyTierDeviceKey | null {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return null
    }
    try {
      const raw = module.easytierGenerateDeviceKey()
      const parsed = JSON.parse(raw) as EasyTierDeviceKey
      if (!parsed.privateKeyHex || !parsed.publicKeyHex) {
        return null
      }
      return parsed
    } catch (err) {
      Logger.error('EasyTierBridge', 'EasyTierBridge: generateDeviceKey 异常', err)
      return null
    }
  }

  /**
   * 计算异地直连开通证明。
   *
   * proof = HMAC-SHA256(X25519(设备私钥, 主机临时公钥),
   *                     "SUNSHINE-VPLUS-LAN-ENROLL-V1\0" ||
   *                     challenge || hostPub || clientPub)
   */
  static createProof(challengeHex: string, hostPublicHex: string,
    privateKeyHex: string, publicKeyHex: string): string {
    const module = EasyTierBridge.getModule()
    if (!module) {
      return ''
    }
    try {
      return module.easytierCreateProof(challengeHex, hostPublicHex, privateKeyHex, publicKeyHex)
    } catch (err) {
      Logger.error('EasyTierBridge', 'EasyTierBridge: createProof 异常', err)
      return ''
    }
  }
}
