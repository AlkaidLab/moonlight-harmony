/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { CryptoUtil } from '../../utils/CryptoUtil';
import { StringUtil } from '../../utils/StringUtil';
import { common } from '@kit.AbilityKit';
import { HttpClient } from '../../utils/HttpClient';
import { XmlUtil } from '../../utils/XmlUtil';
import { NvHttp } from '../streaming/NvHttp';
import { parseAddressAndPort, formatAddressForUrl } from '../../utils/NetHelper';
import { Logger } from '../../common/Logger';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';

/**
 * 配对状态
 */
export enum PairState {
  NOT_PAIRED = 'NOT_PAIRED',
  PAIRED = 'PAIRED',
  PIN_WRONG = 'PIN_WRONG',
  FAILED = 'FAILED',
  ALREADY_IN_PROGRESS = 'ALREADY_IN_PROGRESS'
}

/**
 * 配对结果
 */
export interface PairResult {
  state: PairState;
  serverCert?: Uint8Array;
  pairName?: string;
}

/**
 * 配对管理器
 *
 * 实现与 NVIDIA GameStream / Sunshine 服务器的配对流程
 * 参考 Android PairingManager.java
 */
// 配对加密依赖 CryptoFramework，部分设备形态无对应 syscap，编译器对双注解 API 误报；
// 运行时已由 canIUse 探测 + try-catch 兜底，故类级压制 syscap 警告
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
export class PairingManager {
  private baseUrl: string;
  private address: string;
  private uniqueId: string;
  private clientName: string;
  private formattedHost: string;

  // 客户端密钥对和证书
  private keyPair: cryptoFramework.KeyPair | null = null;
  private clientCertDer: Uint8Array | null = null;
  private clientCertPem: Uint8Array | null = null;

  // 服务器证书
  private serverCertDer: Uint8Array | null = null;

  // 证书文件路径
  private certFilePath: string = '';
  private keyFilePath: string = '';
  private context: common.Context | null = null;

  // 端口常量引用自 NvHttp（单一来源）
  static readonly DEFAULT_HTTP_PORT = NvHttp.DEFAULT_HTTP_PORT;
  static readonly DEFAULT_HTTPS_PORT = NvHttp.DEFAULT_HTTPS_PORT;

  // 全局客户端名称缓存（使用设备名称）
  private static cachedClientName: string | null = null;

  private inviteHttpsPort?: number;
  private checkInvite?: () => void;

  constructor(address: string, uniqueId: string, context?: common.Context, httpPort?: number,
    inviteHttpsPort?: number, checkInvite?: () => void) {
    this.inviteHttpsPort = inviteHttpsPort;
    this.checkInvite = checkInvite;
    // 解析地址中可能包含的端口号
    const parsed = parseAddressAndPort(address);
    this.address = parsed.host;
    // 端口优先级与 NvHttp 保持一致：address 中显式端口 > 调用方传入端口 > 默认端口。
    const port = parsed.port || httpPort || PairingManager.DEFAULT_HTTP_PORT;
    // IPv6 地址在 URL 中需要方括号包裹，否则冒号会与端口分隔符冲突
    const formattedHost = formatAddressForUrl(this.address);
    this.formattedHost = formattedHost;
    this.baseUrl = `http://${formattedHost}:${port}`;
    this.uniqueId = uniqueId;
    this.clientName = this.getClientName();
    if (context) {
      this.context = context;
      // 设置证书文件路径（使用应用沙箱目录）
      const filesDir = context.filesDir;
      this.certFilePath = `${filesDir}/client_cert.pem`;
      this.keyFilePath = `${filesDir}/client_key.pem`;
    }
  }

  /**
   * 获取客户端名称（使用设备名称）
   */
  private getClientName(): string {
    if (PairingManager.cachedClientName) {
      return PairingManager.cachedClientName;
    }

    try {
      const name = deviceInfo.marketName || deviceInfo.productModel || 'Moonlight-HarmonyOS';
      PairingManager.cachedClientName = name;
      return name;
    } catch (err) {
      Logger.warn('PairingManager', `PairingManager: 无法获取设备名称: ${err}`);
      PairingManager.cachedClientName = 'Moonlight-HarmonyOS';
      return 'Moonlight-HarmonyOS';
    }
  }
  
  /**
  /**
   * 初始化客户端密钥对
   * 如果证书文件已存在，则从文件加载；否则生成新的密钥对和证书
   * 重要：必须保持同一个客户端证书用于所有服务器，否则之前配对的服务器会失效
   */
  async initialize(): Promise<void> {
    if (this.keyPair) {
      // 已初始化
      return;
    }

    // 尝试从文件加载已存在的密钥对和证书
    if (this.certFilePath && this.keyFilePath) {
      try {
        const certExists = fileIo.accessSync(this.certFilePath);
        const keyExists = fileIo.accessSync(this.keyFilePath);
        
        if (certExists && keyExists) {
          Logger.info('PairingManager', 'PairingManager: 发现已存在的证书文件，尝试加载...');
          
          // 读取私钥文件
          const keyFile = await fileIo.open(this.keyFilePath, fileIo.OpenMode.READ_ONLY);
          const keyStats = await fileIo.stat(this.keyFilePath);
          const keyBuffer = new ArrayBuffer(keyStats.size);
          await fileIo.read(keyFile.fd, keyBuffer);
          await fileIo.close(keyFile);
          
          const keyContent = new Uint8Array(keyBuffer);
          const keyPem = StringUtil.uint8ArrayToString(keyContent);
          
          // 从 PEM 格式加载私钥
          if (canIUse('SystemCapability.Security.CryptoFramework.Key.AsymKey')) {
            const generator = cryptoFramework.createAsyKeyGenerator('RSA2048');
            const keyPairResult = await generator.convertPemKey(null, keyPem);
            this.keyPair = keyPairResult;

            // 读取证书文件
            const certFile = await fileIo.open(this.certFilePath, fileIo.OpenMode.READ_ONLY);
            const certStats = await fileIo.stat(this.certFilePath);
            const certBuffer = new ArrayBuffer(certStats.size);
            await fileIo.read(certFile.fd, certBuffer);
            await fileIo.close(certFile);

            this.clientCertPem = new Uint8Array(certBuffer);

            // 从 PEM 转换为 DER（去掉 header 和 footer，base64 解码）
            const certPemStr = StringUtil.uint8ArrayToString(this.clientCertPem);
            const certBase64 = certPemStr
              .replace('-----BEGIN CERTIFICATE-----', '')
              .replace('-----END CERTIFICATE-----', '')
              .replace(/\s/g, '');
            const base64Helper = new util.Base64Helper();
            const certDer = base64Helper.decodeSync(certBase64);
            this.clientCertDer = certDer;

            try {
              if (CryptoUtil.hasNonMinimalSerialNumber(certDer)) {
                await this.reissueClientCertificate();
              }
            } catch (repairErr) {
              // 修复失败时保留原证书继续使用，不能落入外层 catch 重新生成密钥对
              Logger.error('PairingManager', `PairingManager: 修复缓存证书失败，保留原证书: ${repairErr}`);
            }

            const loadedDerLength = this.clientCertDer ? this.clientCertDer.length : 0;
            Logger.info('PairingManager', `PairingManager: 成功加载已存在的证书，PEM长度=${this.clientCertPem.length}, DER长度=${loadedDerLength}`);
            return;
          }
          Logger.warn('PairingManager', 'PairingManager: 当前设备不支持非对称密钥系统能力，无法加载已存在证书');
        }
      } catch (err) {
        Logger.warn('PairingManager', `PairingManager: 加载已存在证书失败: ${err}, 将生成新的密钥对`);
        // 继续生成新的密钥对
      }
    }

    // 生成新的密钥对和证书
    Logger.info('PairingManager', 'PairingManager: 生成新的 RSA 密钥对...');
    const keyPair = await CryptoUtil.generateRsaKeyPair();
    if (!keyPair) {
      // 密钥对生成失败（系统能力缺失或加密异常），保持既有失败语义：向上抛出
      throw new Error('生成 RSA 密钥对失败');
    }
    this.keyPair = keyPair;
    Logger.info('PairingManager', 'PairingManager: RSA 密钥对生成完成');

    const clientCertDer = await CryptoUtil.generateSelfSignedCert(keyPair);
    if (!clientCertDer) {
      // 证书生成失败，避免保存半成品证书，保持既有失败语义：向上抛出
      throw new Error('生成自签名证书失败');
    }
    this.clientCertDer = clientCertDer;
    Logger.info('PairingManager', `PairingManager: 证书 DER 生成完成，长度 = ${this.clientCertDer.length}`);
    
    this.clientCertPem = CryptoUtil.getPemCertBytes(this.clientCertDer);
    Logger.info('PairingManager', `PairingManager: 证书 PEM 生成完成，长度 = ${this.clientCertPem.length}`);
    
    // 保存证书和私钥到文件（供 HTTPS 请求使用）
    if (!await this.saveCertificatesToFile()) {
      // 证书写盘失败时不能只写私钥，否则会留下证书与私钥不匹配的缓存；
      // 清空未完成的初始化状态，让下次配对重新开始
      this.keyPair = null;
      this.clientCertDer = null;
      this.clientCertPem = null;
      throw new Error('保存客户端证书失败');
    }

    Logger.info('PairingManager', 'PairingManager: 密钥对和证书生成完成');
  }

  /**
   * 已保存的证书带非最短 DER INTEGER 时，用现有密钥对重新签发证书。
   * 只覆盖证书文件：私钥保持不变，避免无谓地更换客户端身份。
   * 旧证书无法被 OpenSSL 解析，重新签发后需要重新配对才能被服务器信任。
   */
  private async reissueClientCertificate(): Promise<void> {
    if (!this.keyPair) {
      return;
    }
    Logger.warn('PairingManager', 'PairingManager: 已保存证书含非最短 DER INTEGER，重新签发客户端证书');
    const clientCertDer = await CryptoUtil.generateSelfSignedCert(this.keyPair);
    if (!clientCertDer) {
      Logger.error('PairingManager', 'PairingManager: 重新签发客户端证书失败，保留原证书');
      return;
    }
    const previousDer = this.clientCertDer;
    const previousPem = this.clientCertPem;
    this.clientCertDer = clientCertDer;
    this.clientCertPem = CryptoUtil.getPemCertBytes(clientCertDer);
    if (!await this.saveCertificateToFile()) {
      // 写盘失败时回退内存证书，避免同一次配对分别使用内存和磁盘上的两份证书
      this.clientCertDer = previousDer;
      this.clientCertPem = previousPem;
      Logger.error('PairingManager', 'PairingManager: 保存重新签发的证书失败，已回退到原证书');
      return;
    }
    Logger.info('PairingManager', 'PairingManager: 客户端证书已重新签发，私钥未改变');
  }

  /**
   * 保存证书到文件，返回是否写入成功
   */
  private async saveCertificateToFile(): Promise<boolean> {
    if (!this.certFilePath || !this.clientCertPem) {
      Logger.warn('PairingManager', 'PairingManager: 无法保存证书（路径或数据不完整）');
      return false;
    }

    const tempPath = `${this.certFilePath}.tmp`;

    try {
      // 先写临时文件再 rename，避免写盘失败时截断已有证书
      const certContent = StringUtil.uint8ArrayToString(this.clientCertPem);
      const certFile = await fileIo.open(tempPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        await fileIo.write(certFile.fd, certContent);
      } finally {
        // 写入失败也要关闭句柄，避免重复配对时累积未释放的文件描述符
        await fileIo.close(certFile);
      }
      await fileIo.rename(tempPath, this.certFilePath);
      Logger.info('PairingManager', `PairingManager: 证书已保存到 ${this.certFilePath}`);
      return true;
    } catch (err) {
      Logger.error('PairingManager', `PairingManager: 保存证书失败: ${err}`);
      return false;
    }
  }

  /**
   * 保存证书和私钥到文件，返回是否成功
   * 未配置沙箱路径时没有可持久化的身份，按无需保存处理
   */
  private async saveCertificatesToFile(): Promise<boolean> {
    if (!this.certFilePath || !this.keyFilePath) {
      return true;
    }
    if (!this.keyPair || !this.clientCertPem) {
      Logger.warn('PairingManager', 'PairingManager: 无法保存证书（路径或数据不完整）');
      return false;
    }

    if (!await this.saveCertificateToFile()) {
      // 证书没写成功时不能再覆盖私钥，否则会留下证书与私钥不匹配的缓存
      Logger.error('PairingManager', 'PairingManager: 证书保存失败，跳过私钥写入');
      return false;
    }

    try {
      // 保存私钥
      if (canIUse('SystemCapability.Security.CryptoFramework.Key.AsymKey')) {
        const priKeyBlob = this.keyPair.priKey.getEncodedPem('PKCS8');
        const keyFile = await fileIo.open(this.keyFilePath, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        await fileIo.write(keyFile.fd, priKeyBlob);
        await fileIo.close(keyFile);
        Logger.info('PairingManager', `PairingManager: 私钥已保存到 ${this.keyFilePath}`);
      } else {
        // 缺少系统能力时跳过保存私钥（与保存失败一致，非致命）
        Logger.warn('PairingManager', 'PairingManager: 当前设备不支持导出私钥的系统能力，跳过保存私钥');
      }
    } catch (err) {
      Logger.error('PairingManager', `PairingManager: 保存私钥失败: ${err}`);
    }
    return true;
  }

  /**
   * 获取客户端证书的十六进制表示（PEM 格式）
   * Android 使用 PEM 格式的证书
   */
  getClientCertHex(): string {
    if (!this.clientCertPem) {
      return '';
    }
    return CryptoUtil.bytesToHex(this.clientCertPem);
  }

  /**
   * 获取客户端证书签名
   */
  getClientCertSignature(): Uint8Array {
    if (!this.clientCertDer) {
      return new Uint8Array(0);
    }
    return CryptoUtil.extractCertSignature(this.clientCertDer);
  }

  /**
   * 获取服务器证书
   */
  getServerCert(): Uint8Array | null {
    return this.serverCertDer;
  }

  /**
   * 使用 HttpClient 执行 HTTP 请求
   * @param url 请求 URL
   * @param timeout 超时时间（毫秒）
   * @param useClientCert 是否使用客户端证书（HTTPS 请求需要）
   */
  private async doRequest(url: string, timeout: number = 7000, useClientCert: boolean = false): Promise<string> {
    this.checkInvite?.();
    Logger.info('PairingManager', `PairingManager: 超时设置 = ${timeout > 0 ? timeout : '无限制'}, 使用客户端证书 = ${useClientCert}`);

    if (useClientCert && this.certFilePath && this.keyFilePath) {
      return HttpClient.getWithClientCert(url, this.certFilePath, this.keyFilePath, {
        connectTimeout: 30000,
        transferTimeout: timeout > 0 ? timeout : 300000
      });
    } else {
      return HttpClient.get(url, {
        connectTimeout: 30000,
        transferTimeout: timeout > 0 ? timeout : 300000
      });
    }
  }

  /**
   * 构建配对请求 URL
   */
  private buildPairUrl(params: string): string {
    return `${this.baseUrl}/pair?uniqueid=${this.uniqueId}&clientname=${encodeURIComponent(this.clientName)}&${params}`;
  }

  /**
   * 提取服务器证书
   * 注意：服务器返回的是 PEM 格式证书的十六进制编码
   */
  private extractServerCert(xml: string): Uint8Array | null {
    const certHex = XmlUtil.getValue(xml, 'plaincert');
    if (!certHex) {
      return null;
    }
    
    // 十六进制解码得到 PEM 字符串的字节
    const pemBytes = CryptoUtil.hexToBytes(certHex);
    
    // 将字节转换为字符串
    let pemString = '';
    for (let i = 0; i < pemBytes.length; i++) {
      pemString += String.fromCharCode(pemBytes[i]);
    }
    
    Logger.info('PairingManager', `PairingManager: 服务器证书 PEM 前80字符 = ${pemString.substring(0, 80)}`);
    
    // 从 PEM 提取 DER
    const derBytes = CryptoUtil.pemToDer(pemString);
    Logger.info('PairingManager', `PairingManager: 服务器证书 DER 长度 = ${derBytes.length}`);
    
    return derBytes;
  }

  /**
   * 确定使用的哈希算法
   * Gen 7+ 使用 SHA-256，之前使用 SHA-1
   */
  private async hashData(data: Uint8Array, useSha256: boolean): Promise<Uint8Array> {
    if (useSha256) {
      return await CryptoUtil.sha256(data);
    } else {
      return await CryptoUtil.sha1(data);
    }
  }

  /**
   * 获取哈希长度
   */
  private getHashLength(useSha256: boolean): number {
    return useSha256 ? 32 : 20;
  }

  /**
   * 获取服务器主版本号
   * 通过 /serverinfo 接口获取 appversion 字段
   * 同时缓存 HTTPS 端口用于后续 pairchallenge 步骤
   */
  private serverInfoCache: string | null = null;

  private async fetchServerInfo(): Promise<string> {
    if (this.serverInfoCache) {
      return this.serverInfoCache;
    }
    const url = `${this.baseUrl}/serverinfo?uniqueid=${this.uniqueId}`;
    this.serverInfoCache = await this.doRequest(url, 10000);
    return this.serverInfoCache;
  }

  private async fetchServerMajorVersion(): Promise<number> {
    try {
      const response = await this.fetchServerInfo();
      const appVersion = XmlUtil.getValue(response, 'appversion');
      if (appVersion) {
        const parts = appVersion.split('.');
        if (parts.length > 0) {
          const major = parseInt(parts[0]);
          if (!isNaN(major)) {
            Logger.info('PairingManager', `PairingManager: 检测到服务器主版本号 = ${major}`);
            return major;
          }
        }
      }
    } catch (err) {
      Logger.warn('PairingManager', `PairingManager: 获取服务器版本失败: ${err}, 使用默认值 7`);
    }
    return 7;
  }

  /**
   * 获取 HTTPS URL（匹配 Android getHttpsUrl 行为）
   * 优先使用 serverinfo 返回的 HttpsPort，兜底用 httpPort - 5
   */
  private async getHttpsUrl(): Promise<string> {
    if (this.inviteHttpsPort) return `https://${this.formattedHost}:${this.inviteHttpsPort}`;
    try {
      const response = await this.fetchServerInfo();
      const httpsPortStr = XmlUtil.getValue(response, 'HttpsPort');
      if (httpsPortStr) {
        const httpsPort = parseInt(httpsPortStr);
        if (httpsPort > 0) {
          Logger.info('PairingManager', `PairingManager: 从 serverinfo 获取 HTTPS 端口: ${httpsPort}`);
          return `https://${this.formattedHost}:${httpsPort}`;
        }
      }
    } catch (err) {
      Logger.warn('PairingManager', `PairingManager: 获取 HTTPS 端口失败: ${err}`);
    }
    // 兜底：httpPort - 5
    const fallbackPort = PairingManager.DEFAULT_HTTPS_PORT;
    Logger.info('PairingManager', `PairingManager: 使用默认 HTTPS 端口: ${fallbackPort}`);
    return `https://${this.formattedHost}:${fallbackPort}`;
  }

  /**
   * 执行配对流程
   *
   * @param pin 用户输入的 4 位 PIN 码
   * @returns 配对结果
   */
  async pair(pin: string): Promise<PairResult> {
    // 初始化/版本探测失败按配对失败终止，异常不再外溢到调用方
    let useSha256 = false;
    try {
      await this.initialize();
      // 自动检测服务器版本号（Gen 7+ 使用 SHA-256，之前使用 SHA-1）
      const serverMajorVersion = await this.fetchServerMajorVersion();
      useSha256 = serverMajorVersion >= 7;
      Logger.info('PairingManager', `PairingManager: 服务器版本 ${serverMajorVersion}, 使用 ${useSha256 ? 'SHA-256' : 'SHA-1'} 哈希算法`);
    } catch (e) {
      Logger.error('PairingManager', `PairingManager: 初始化或版本探测失败: ${e}`);
      return { state: PairState.FAILED };
    }

    try {
      // ============ 步骤 1: 发送 salt 和客户端证书，获取服务器证书 ============
      Logger.info('PairingManager', 'PairingManager: 步骤1 - 发送 salt 和客户端证书');
      Logger.info('PairingManager', `PairingManager: PIN = ${pin}`);

      const salt = CryptoUtil.generateRandomBytes(16);
      const saltedPin = CryptoUtil.saltPin(salt, pin);
      const saltedPinHash = await this.hashData(saltedPin, useSha256);
      const aesKey = CryptoUtil.generateAesKeyFromHash(saltedPinHash);

      Logger.info('PairingManager', `PairingManager: salt = ${CryptoUtil.bytesToHex(salt)}`);
      Logger.info('PairingManager', `PairingManager: clientCert长度 = ${this.getClientCertHex().length}`);

      const step1Url = this.buildPairUrl(
        `devicename=roth&updateState=1&phrase=getservercert` +
        `&salt=${CryptoUtil.bytesToHex(salt)}&clientcert=${this.getClientCertHex()}`
      );

      Logger.info('PairingManager', 'PairingManager: 等待服务器响应（用户需要在服务器上输入 PIN）...');

      // 使用 rcp 发送请求，设置 5 分钟超时（等待用户在主机上输入 PIN）
      const step1Response = await this.doRequest(step1Url, 300000);

      Logger.info('PairingManager', `PairingManager: 步骤1响应 = ${step1Response.substring(0, 200)}...`);

      if (XmlUtil.getValue(step1Response, 'paired') !== '1') {
        Logger.error('PairingManager', 'PairingManager: 步骤1失败 - paired != 1');
        return { state: PairState.FAILED };
      }

      const pairName = XmlUtil.getValue(step1Response, 'pairname');
      this.serverCertDer = this.extractServerCert(step1Response);

      if (!this.serverCertDer) {
        // 可能有其他设备正在配对
        await this.unpair();
        return { state: PairState.ALREADY_IN_PROGRESS, pairName };
      }

      // ============ 步骤 2: 发送加密的客户端挑战 ============
      Logger.info('PairingManager', 'PairingManager: 步骤2 - 发送客户端挑战');

      const randomChallenge = CryptoUtil.generateRandomBytes(16);
      const encryptedChallenge = await CryptoUtil.aesEncrypt(randomChallenge, aesKey);

      const step2Url = this.buildPairUrl(
        `devicename=roth&updateState=1` +
        `&clientchallenge=${CryptoUtil.bytesToHex(encryptedChallenge)}`
      );

      const step2Response = await this.doRequest(step2Url);

      if (XmlUtil.getValue(step2Response, 'paired') !== '1') {
        await this.unpair();
        return { state: PairState.FAILED, pairName };
      }

      // 解密服务器响应
      const encServerChallengeResponse = CryptoUtil.hexToBytes(
        XmlUtil.getValue(step2Response, 'challengeresponse')
      );
      const decServerChallengeResponse = await CryptoUtil.aesDecrypt(encServerChallengeResponse, aesKey);

      const hashLength = this.getHashLength(useSha256);
      const serverResponse = decServerChallengeResponse.slice(0, hashLength);
      const serverChallenge = decServerChallengeResponse.slice(hashLength, hashLength + 16);

      // ============ 步骤 3: 发送服务器挑战响应 ============
      Logger.info('PairingManager', 'PairingManager: 步骤3 - 发送服务器挑战响应');

      const clientSecret = CryptoUtil.generateRandomBytes(16);

      // 计算挑战响应哈希: hash(serverChallenge + clientCertSignature + clientSecret)
      // 使用客户端证书的签名（参考 Android 实现：cert.getSignature()）
      const clientCertSignature = this.getClientCertSignature();
      const challengeRespData = CryptoUtil.concatBytes(
        CryptoUtil.concatBytes(serverChallenge, clientCertSignature),
        clientSecret
      );
      const challengeRespHash = await this.hashData(challengeRespData, useSha256);
      const challengeRespEncrypted = await CryptoUtil.aesEncrypt(challengeRespHash, aesKey);

      const step3Url = this.buildPairUrl(
        `devicename=roth&updateState=1` +
        `&serverchallengeresp=${CryptoUtil.bytesToHex(challengeRespEncrypted)}`
      );

      const step3Response = await this.doRequest(step3Url);

      if (XmlUtil.getValue(step3Response, 'paired') !== '1') {
        await this.unpair();
        return { state: PairState.FAILED, pairName };
      }

      // 获取服务器签名的 secret
      const serverSecretResp = CryptoUtil.hexToBytes(
        XmlUtil.getValue(step3Response, 'pairingsecret')
      );
      const serverSecret = serverSecretResp.slice(0, 16);
      const serverSignature = serverSecretResp.slice(16);

      // 验证服务器签名（防止 MITM 攻击）
      const serverSignatureValid = await CryptoUtil.verifyWithCert(serverSecret, serverSignature, this.serverCertDer!);
      if (!serverSignatureValid) {
        Logger.error('PairingManager', 'PairingManager: 服务器签名验证失败，可能存在中间人攻击');
        await this.unpair();
        return { state: PairState.FAILED, pairName };
      }
      Logger.info('PairingManager', 'PairingManager: 服务器签名验证通过');

      // 验证 PIN 是否正确
      // 使用服务器证书签名（参考 Android 实现：serverCert.getSignature()）
      const serverCertSignature = CryptoUtil.extractCertSignature(this.serverCertDer!);
      const expectedServerResponse = await this.hashData(
        CryptoUtil.concatBytes(
          CryptoUtil.concatBytes(randomChallenge, serverCertSignature),
          serverSecret
        ),
        useSha256
      );

      // 长度守卫：哈希/解密失败会降级为空数组，空对空比较恒等会让配对误判成功
      if (expectedServerResponse.length === 0 || serverResponse.length === 0) {
        Logger.error('PairingManager',
          `PairingManager: 响应数据为空（expected=${expectedServerResponse.length}, actual=${serverResponse.length}），按配对失败处理`);
        await this.unpair();
        return { state: PairState.FAILED, pairName };
      }

      if (!this.arraysEqual(expectedServerResponse, serverResponse)) {
        await this.unpair();
        return { state: PairState.PIN_WRONG, pairName };
      }

      // ============ 步骤 4: 发送客户端签名的 secret ============
      Logger.info('PairingManager', 'PairingManager: 步骤4 - 发送客户端 secret');

      // 签名 clientSecret
      Logger.info('PairingManager', `PairingManager: clientSecret 长度 = ${clientSecret.length}`);
      let clientSignature: Uint8Array | null = null;
      if (canIUse('SystemCapability.Security.CryptoFramework.Key.AsymKey')) {
        clientSignature = await CryptoUtil.rsaSign(clientSecret, this.keyPair!.priKey);
      } else {
        Logger.error('PairingManager', 'PairingManager: 当前设备不支持非对称密钥系统能力');
      }
      if (!clientSignature) {
        Logger.error('PairingManager', 'PairingManager: 客户端签名生成失败');
        await this.unpair();
        return { state: PairState.FAILED, pairName };
      }
      Logger.info('PairingManager', `PairingManager: clientSignature 长度 = ${clientSignature.length}`);
      const clientPairingSecret = CryptoUtil.concatBytes(clientSecret, clientSignature);
      Logger.info('PairingManager', `PairingManager: clientPairingSecret 长度 = ${clientPairingSecret.length}`);

      const step4Url = this.buildPairUrl(
        `devicename=roth&updateState=1` +
        `&clientpairingsecret=${CryptoUtil.bytesToHex(clientPairingSecret)}`
      );

      const step4Response = await this.doRequest(step4Url);

      if (XmlUtil.getValue(step4Response, 'paired') !== '1') {
        await this.unpair();
        return { state: PairState.FAILED, pairName };
      }

      // ============ 步骤 5: 执行配对挑战（完成配对） ============
      Logger.info('PairingManager', 'PairingManager: 步骤5 - 完成配对');

      // 动态获取 HTTPS URL（匹配 Android executePairingChallenge → getHttpsUrl 行为）
      const httpsUrl = await this.getHttpsUrl();
      const step5Url = `${httpsUrl}/pair?` +
        `uniqueid=${this.uniqueId}&devicename=roth&updateState=1&phrase=pairchallenge`;

      // 步骤5 需要使用客户端证书进行 HTTPS 请求
      const step5Response = await this.doRequest(step5Url, 7000, true);

      if (XmlUtil.getValue(step5Response, 'paired') !== '1') {
        await this.unpair();
        return { state: PairState.FAILED, pairName };
      }

      Logger.info('PairingManager', 'PairingManager: 配对成功!');
      return {
        state: PairState.PAIRED,
        serverCert: this.serverCertDer,
        pairName
      };

    } catch (err) {
      Logger.error('PairingManager', 'PairingManager: 配对失败', err);
      return { state: PairState.FAILED };
    }
  }

  /**
   * 取消配对
   */
  async unpair(): Promise<void> {
    try {
      const url = `${this.baseUrl}/unpair?uniqueid=${this.uniqueId}`;
      await this.doRequest(url);
    } catch (err) {
      Logger.warn('PairingManager', 'PairingManager: 取消配对失败', err);
    }
  }

  /**
   * 比较两个字节数组是否相等
   */
  private arraysEqual(a: Uint8Array, b: Uint8Array): boolean {
    if (a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) {
      if (a[i] !== b[i]) return false;
    }
    return true;
  }

  /**
   * 生成4位数字PIN码
   */
  static generatePin(): string {
    return CryptoUtil.generatePin();
  }
}
