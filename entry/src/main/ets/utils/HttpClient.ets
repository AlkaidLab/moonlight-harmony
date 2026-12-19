/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { rcp } from '@kit.RemoteCommunicationKit';
import { StringUtil } from './StringUtil';
import { RcpSessionPool, SessionAcquireOptions } from './RcpSessionPool';
import { Logger } from '../common/Logger';
import { Str } from '../common/Str';

/**
 * HTTP 客户端配置
 */
export interface HttpClientConfig {
  /** 连接超时（毫秒） */
  connectTimeout?: number;
  /** 传输超时（毫秒） */
  transferTimeout?: number;
  /** 自定义请求头 */
  headers?: Record<string, string>;
  /** 是否跳过服务器证书验证 */
  skipServerValidation?: boolean;
  /** 客户端证书文件路径（PEM 格式） */
  clientCertPath?: string;
  /** 客户端私钥文件路径（PEM 格式） */
  clientKeyPath?: string;
}

export type HttpMethod = 'GET' | 'POST' | 'PUT' | 'DELETE' | 'PATCH' | 'HEAD';

/**
 * HTTP 响应
 */
export interface HttpResponse {
  statusCode: number;
  body: string;
}

/**
 * 独占的二进制 HTTP 会话，适用于需要精确取消边界的短生命周期任务。
 */
export class BinaryHttpSession {
  private session: rcp.Session | null;

  constructor(options: SessionAcquireOptions) {
    this.session = RcpSessionPool.createIsolated(options);
  }

  async get(url: string, config?: HttpClientConfig): Promise<ArrayBuffer> {
    const session = this.session;
    if (!session) {
      throw new Error(Str.get($r('app.string.stream_http_closed')));
    }

    const connectTimeout = config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT;
    const transferTimeout = config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT;
    const request = new rcp.Request(
      url,
      'GET',
      HttpClient.normalizeHeaders(config?.headers),
      undefined,
      undefined,
      undefined,
      HttpClient.createRequestConfig(connectTimeout, transferTimeout)
    );
    let response: rcp.Response;
    try {
      response = await session.fetch(request);
    } catch (err) {
      const error = err as Error;
      Logger.error('HttpClient', `HttpClient: 二进制会话 GET 失败 - ${error.message}`);
      throw new Error(Str.get($r('app.string.stream_http_failed'), error.message));
    }
    if (response.statusCode !== 200) {
      throw new Error('HTTP ' + response.statusCode.toString());
    }
    if (!response.body) {
      throw new Error(Str.get($r('app.string.stream_http_empty')));
    }
    return response.body;
  }

  close(): void {
    const session = this.session;
    this.session = null;
    if (!session) {
      return;
    }
    try {
      session.close();
    } catch (_err) {
      // 关闭用于取消请求；无需覆盖原始探测结果。
    }
  }
}

/**
 * HTTP 客户端工具类
 *
 * 统一处理 HTTP/HTTPS 请求，基于 RCK (RemoteCommunicationKit)。
 * 通过 {@link RcpSessionPool} 复用 rcp.Session，让 RCK 内置的
 * 连接池真正能跨请求复用（避免每次 TCP+TLS handshake）。
 */
export class HttpClient {
  /** 默认连接超时 */
  static readonly DEFAULT_CONNECT_TIMEOUT = 5000;
  /** 默认传输超时 */
  static readonly DEFAULT_TRANSFER_TIMEOUT = 7000;
  /** 长连接超时（用于等待用户操作的请求） */
  static readonly LONG_TRANSFER_TIMEOUT = 300000;

  /**
   * 关闭所有 session 池中的连接（应用退出时调用）
   */
  static disposeAllSessions(): void {
    RcpSessionPool.disposeAll();
  }

  /**
   * 构造请求级 Configuration（覆盖 session 默认 timeout）
   * 这样同一个 session 可服务多个不同超时的请求
   */
  static createRequestConfig(connectMs: number, transferMs: number): rcp.Configuration {
    return {
      transfer: {
        timeout: {
          connectMs: connectMs,
          transferMs: transferMs
        }
      }
    };
  }

  static normalizeHeaders(headers?: Record<string, string>): Record<string, string> | undefined {
    if (!headers) {
      return undefined
    }

    const entries = Object.entries(headers)
    if (entries.length === 0) {
      return undefined
    }

    const normalized: Record<string, string> = {}
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i]
      const key = entry[0]
      const value = entry[1]
      if (!key || value === undefined || value === null) {
        continue
      }
      normalized[key] = String(value)
    }

    return Object.keys(normalized).length > 0 ? normalized : undefined
  }

  /**
   * 将请求体转换为精确的 ArrayBuffer，避免 TypedArray 的 byteOffset/byteLength 干扰。
   */
  private static toExactArrayBuffer(data: ArrayBuffer | Uint8Array): ArrayBuffer {
    if (data instanceof Uint8Array) {
      return data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength)
    }
    return data
  }

  /**
   * 通用 GET 执行器（文本响应）
   */
  private static async executeGet(url: string, config?: HttpClientConfig): Promise<HttpResponse> {
    const connectTimeout = config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT;
    const transferTimeout = config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT;
    const skipValidation = config?.skipServerValidation !== false;
    const key = RcpSessionPool.keyFor(url, config?.clientCertPath);
    const session = RcpSessionPool.acquire(key, { skipServerValidation: skipValidation, clientCertPath: config?.clientCertPath, clientKeyPath: config?.clientKeyPath });

    Logger.debug('HttpClient', `HttpClient: GET ${url} (connect=${connectTimeout}ms, transfer=${transferTimeout}ms, sessionKey=${key})`);

    try {
      // 构造也在 try 内：同步抛出（如非法 URL）时 finally 的 release 仍会执行
      const request = new rcp.Request(
        url,
        'GET',
        HttpClient.normalizeHeaders(config?.headers),
        undefined,
        undefined,
        undefined,
        HttpClient.createRequestConfig(connectTimeout, transferTimeout)
      );
      const response = await session.fetch(request);
      Logger.debug('HttpClient', `HttpClient: 响应状态码 = ${response.statusCode}`);

      if (response.statusCode !== 200) {
        throw new Error(`HTTP ${response.statusCode}`);
      }
      if (!response.body) {
        throw new Error(Str.get($r('app.string.stream_http_empty')));
      }

      const body = StringUtil.arrayBufferToString(response.body);
      return { statusCode: response.statusCode, body: body };
    } catch (err) {
      const error = err as Error;
      if (HttpClient.isConnectionError(error.message) || HttpClient.isTimeoutError(error.message)) {
        RcpSessionPool.invalidate(session);
      }
      if (HttpClient.isTimeoutError(error.message)) {
        Logger.warn('HttpClient', `HttpClient: 请求超时 - ${url}`);
      } else {
        Logger.error('HttpClient', `HttpClient: 请求失败 - ${error.message}`);
      }
      throw new Error(Str.get($r('app.string.stream_http_failed'), error.message));
    } finally {
      RcpSessionPool.release(session);
    }
  }

  /**
   * 判断是否连接级错误（应 invalidate session）
   * 协议级错误（401/4xx/5xx）不应丢 session，因为连接本身是好的
   *
   * timeout 也 invalidate：最可能的根因（待真机换 IP 验证）是 session 内
   * 缓存过期 DNS / 死连接，同一 host 反复 connect timeout，只有换新
   * session 才能拿到新解析。真机案例：AAAA-only DDNS 域名换 IP 后手动
   * 添加反复失败，直到重装应用（杀进程）才恢复——旧实现恰恰不淘汰
   * timeout；安卓端每次重新解析所以无此现象。
   *
   * invalidate 按实例确认（传发生错误的 session）：并发下同 key 可能
   * 已重建出新 session，旧 session 的迟到错误不会误伤新 session。
   *
   * invalidate 是安全的：RcpSessionPool 只把 session 摘出池子并等在途
   * 请求自然结束才 close，不会级联取消同 session 上其他 in-flight 请求
   * （立即 close 的 RST_STREAM 雪崩会触发 Sunshine Simple-Web-Server 的
   * SSL state machine 异常，让 HTTPS listener 进入 wedged 状态）。
   *
   * 同理：裸 connection reset / econnreset 仍不 invalidate，但理由变了——
   * 淘汰已无级联风险，剩下的理由是性能：单条空闲 TCP 被 firewall idle
   * timeout 杀掉时 rcp 池能自动重建，没必要丢弃整个 session；
   * 真正 session 级 TLS 损坏的 reset 会带 handshake/1007900035 关键词，
   * HTTP/2 协议层崩溃由 1007900016 单独覆盖。
   *
   * rcp 抛出的 message 是 curl_easy_strerror 的原话，不带数字码（数字码只在
   * err.code，这里只拿得到 message），所以数字码规则命不中，要按原话再认一遍。
   * 单条连接被掐断的原话（Server returned nothing、Failed sending data、
   * Failure when receiving data）按上面的理由仍不 invalidate；证书校验失败
   * （SSL peer certificate…）也不 invalidate：session 配置没变，换了也一样。
   */
  private static isConnectionError(msg: string): boolean {
    if (!msg) return false;
    const lower = msg.toLowerCase();
    return lower.includes('refused') ||
      lower.includes('unreachable') ||
      lower.includes('handshake') ||
      lower.includes('1007900007') || // Couldn't connect
      lower.includes('1007900035') || // SSL connection
      lower.includes('1007900016') || // HTTP2 framing
      lower.includes("couldn't connect to server") ||
      lower.includes('ssl connect error') ||
      lower.includes('error in the http2 framing layer');
  }

  /**
   * 判断是否超时错误（connect / transfer 超时统一识别）
   */
  private static isTimeoutError(msg: string): boolean {
    if (!msg) return false;
    return msg.toLowerCase().includes('timeout');
  }

  /**
   * 执行 GET 请求
   * @param url 请求 URL
   * @param config 配置选项
   * @returns 响应字符串
   */
  static async get(url: string, config?: HttpClientConfig): Promise<string> {
    const response = await HttpClient.executeGet(url, config);
    return response.body;
  }

  /**
   * 执行 HTTP 请求（GET，返回完整响应）
   */
  static async request(url: string, config?: HttpClientConfig): Promise<HttpResponse> {
    return HttpClient.executeGet(url, config);
  }

  /**
   * 执行原始 HTTP 请求，保留状态码并允许空响应体。
   * 适用于 GitHub Star 检查这类用 204/404 表达业务结果的 API。
   */
  static async requestRaw(
    url: string,
    method: HttpMethod,
    body?: string,
    config?: HttpClientConfig
  ): Promise<HttpResponse> {
    const connectTimeout = config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT;
    const transferTimeout = config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT;
    const skipValidation = config?.skipServerValidation !== false;
    const key = RcpSessionPool.keyFor(url, config?.clientCertPath);
    const session = RcpSessionPool.acquire(key, {
      skipServerValidation: skipValidation,
      clientCertPath: config?.clientCertPath,
      clientKeyPath: config?.clientKeyPath
    });

    Logger.debug('HttpClient', `HttpClient: RAW ${method} ${url} (connect=${connectTimeout}ms, transfer=${transferTimeout}ms, sessionKey=${key})`);

    try {
      const request = new rcp.Request(
        url,
        method,
        HttpClient.normalizeHeaders(config?.headers),
        body,
        undefined,
        undefined,
        HttpClient.createRequestConfig(connectTimeout, transferTimeout)
      );
      const response = await session.fetch(request);
      const responseBody = response.body ? StringUtil.arrayBufferToString(response.body) : '';
      return { statusCode: response.statusCode ?? 0, body: responseBody };
    } catch (err) {
      const error = err as Error;
      if (HttpClient.isConnectionError(error.message) || HttpClient.isTimeoutError(error.message)) {
        RcpSessionPool.invalidate(session);
      }
      Logger.error('HttpClient', `HttpClient: RAW 请求失败 - ${error.message}`);
      throw new Error(Str.get($r('app.string.stream_http_failed'), error.message));
    } finally {
      RcpSessionPool.release(session);
    }
  }

  /**
   * 执行带客户端证书的 HTTPS 请求
   * @param url 请求 URL
   * @param certPath 证书文件路径
   * @param keyPath 私钥文件路径
   * @param config 配置选项
   * @returns 响应字符串
   */
  static async getWithClientCert(
    url: string,
    certPath: string,
    keyPath: string,
    config?: HttpClientConfig
  ): Promise<string> {
    return HttpClient.get(url, {
      skipServerValidation: true,
      clientCertPath: certPath,
      clientKeyPath: keyPath,
      connectTimeout: config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT,
      transferTimeout: config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT
    });
  }

  /**
   * 执行 GET 请求并返回二进制数据
   */
  static async getBinary(url: string, config?: HttpClientConfig): Promise<ArrayBuffer> {
    const connectTimeout = config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT;
    const transferTimeout = config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT;
    const skipValidation = config?.skipServerValidation !== false;
    const key = RcpSessionPool.keyFor(url, config?.clientCertPath);
    const session = RcpSessionPool.acquire(key, { skipServerValidation: skipValidation, clientCertPath: config?.clientCertPath, clientKeyPath: config?.clientKeyPath });

    Logger.info('HttpClient', `HttpClient: 二进制 GET ${url} (sessionKey=${key})`);

    try {
      const request = new rcp.Request(
        url,
        'GET',
        HttpClient.normalizeHeaders(config?.headers),
        undefined,
        undefined,
        undefined,
        HttpClient.createRequestConfig(connectTimeout, transferTimeout)
      );
      const response = await session.fetch(request);
      if (response.statusCode !== 200) {
        throw new Error(`HTTP ${response.statusCode}`);
      }
      if (!response.body) {
        throw new Error(Str.get($r('app.string.stream_http_empty')));
      }
      Logger.info('HttpClient', `HttpClient: 二进制响应大小 = ${response.body.byteLength} 字节`);
      return response.body;
    } catch (err) {
      const error = err as Error;
      if (HttpClient.isConnectionError(error.message) || HttpClient.isTimeoutError(error.message)) {
        RcpSessionPool.invalidate(session);
      }
      Logger.error('HttpClient', `HttpClient: 二进制请求失败 - ${error.message}`);
      throw new Error(Str.get($r('app.string.stream_http_failed'), error.message));
    } finally {
      RcpSessionPool.release(session);
    }
  }

  /**
   * 执行带客户端证书的 HTTPS 请求并返回二进制数据
   * @param url 请求 URL
   * @param certPath 证书文件路径
   * @param keyPath 私钥文件路径
   * @param config 配置选项
   * @returns ArrayBuffer
   */
  static async getBinaryWithClientCert(
    url: string,
    certPath: string,
    keyPath: string,
    config?: HttpClientConfig
  ): Promise<ArrayBuffer> {
    return HttpClient.getBinary(url, {
      skipServerValidation: true,
      clientCertPath: certPath,
      clientKeyPath: keyPath,
      headers: config?.headers,
      connectTimeout: config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT,
      transferTimeout: config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT
    });
  }

  /**
   * 执行 POST 请求（JSON body）
   */
  static async post(url: string, body: string, config?: HttpClientConfig): Promise<HttpResponse> {
    const connectTimeout = config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT;
    const transferTimeout = config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT;
    const skipValidation = config?.skipServerValidation !== false;
    const key = RcpSessionPool.keyFor(url, config?.clientCertPath);
    const session = RcpSessionPool.acquire(key, { skipServerValidation: skipValidation, clientCertPath: config?.clientCertPath, clientKeyPath: config?.clientKeyPath });

    Logger.debug('HttpClient', `HttpClient: POST ${url} (connect=${connectTimeout}ms, transfer=${transferTimeout}ms, sessionKey=${key})`);

    try {
      const request = new rcp.Request(
        url,
        'POST',
        HttpClient.normalizeHeaders(config?.headers),
        body,
        undefined,
        undefined,
        HttpClient.createRequestConfig(connectTimeout, transferTimeout)
      );
      const response = await session.fetch(request);
      Logger.debug('HttpClient', `HttpClient: POST 响应状态码 = ${response.statusCode}`);
      if (!response.body) {
        throw new Error(Str.get($r('app.string.stream_http_empty')));
      }
      const responseBody = StringUtil.arrayBufferToString(response.body);
      return { statusCode: response.statusCode ?? 0, body: responseBody };
    } catch (err) {
      const error = err as Error;
      if (HttpClient.isConnectionError(error.message) || HttpClient.isTimeoutError(error.message)) {
        RcpSessionPool.invalidate(session);
      }
      Logger.error('HttpClient', `HttpClient: POST 请求失败 - ${error.message}`);
      throw new Error(Str.get($r('app.string.stream_http_post_failed'), error.message));
    } finally {
      RcpSessionPool.release(session);
    }
  }

  /**
   * 执行 POST 请求（二进制 body）。
   */
  static async postBinary(url: string, body: ArrayBuffer | Uint8Array, config?: HttpClientConfig): Promise<HttpResponse> {
    const connectTimeout = config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT;
    const transferTimeout = config?.transferTimeout ?? HttpClient.DEFAULT_TRANSFER_TIMEOUT;
    const skipValidation = config?.skipServerValidation !== false;
    const key = RcpSessionPool.keyFor(url, config?.clientCertPath);
    const session = RcpSessionPool.acquire(key, { skipServerValidation: skipValidation, clientCertPath: config?.clientCertPath, clientKeyPath: config?.clientKeyPath });

    Logger.debug('HttpClient', `HttpClient: POST(binary) ${url} (connect=${connectTimeout}ms, transfer=${transferTimeout}ms, sessionKey=${key})`);

    const requestBody = HttpClient.toExactArrayBuffer(body);
    try {
      const request = new rcp.Request(
        url,
        'POST',
        HttpClient.normalizeHeaders(config?.headers),
        requestBody,
        undefined,
        undefined,
        HttpClient.createRequestConfig(connectTimeout, transferTimeout)
      );
      const response = await session.fetch(request);
      Logger.debug('HttpClient', `HttpClient: POST(binary) 响应状态码 = ${response.statusCode}`);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw new Error(`HTTP ${response.statusCode}`);
      }
      const responseBody = response.body ? StringUtil.arrayBufferToString(response.body) : '';
      return { statusCode: response.statusCode ?? 0, body: responseBody };
    } catch (err) {
      const error = err as Error;
      if (HttpClient.isConnectionError(error.message) || HttpClient.isTimeoutError(error.message)) {
        RcpSessionPool.invalidate(session);
      }
      Logger.error('HttpClient', `HttpClient: POST(binary) 请求失败 - ${error.message}`);
      throw new Error(Str.get($r('app.string.stream_http_post_failed'), error.message));
    } finally {
      RcpSessionPool.release(session);
    }
  }

  /**
   * 执行带客户端证书的 POST 请求
   */
  static async postWithClientCert(
    url: string,
    body: string,
    certPath: string,
    keyPath: string,
    config?: HttpClientConfig
  ): Promise<HttpResponse> {
    return HttpClient.post(url, body, {
      skipServerValidation: true,
      clientCertPath: certPath,
      clientKeyPath: keyPath,
      headers: config?.headers,
      connectTimeout: config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT,
      transferTimeout: config?.transferTimeout ?? 120000
    });
  }

  /**
   * 执行带客户端证书的二进制 POST 请求。
   */
  static async postBinaryWithClientCert(
    url: string,
    body: ArrayBuffer | Uint8Array,
    certPath: string,
    keyPath: string,
    config?: HttpClientConfig
  ): Promise<HttpResponse> {
    return HttpClient.postBinary(url, body, {
      skipServerValidation: true,
      clientCertPath: certPath,
      clientKeyPath: keyPath,
      headers: config?.headers,
      connectTimeout: config?.connectTimeout ?? HttpClient.DEFAULT_CONNECT_TIMEOUT,
      transferTimeout: config?.transferTimeout ?? 120000
    });
  }
}
