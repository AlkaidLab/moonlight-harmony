/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

/**
 * USB/IP 反向隧道转发服务
 *
 * 把通过 OTG 连接的 USB 外设经 USB/IP 协议反向隧道直通到 Sunshine 主机：
 *   1. 本地 native usbip::Server 在 127.0.0.1 导出设备（USB DDK 实现）
 *   2. GET /api/v1/usb-forwarding（配对客户端证书）拿到隧道端口与一次性令牌
 *   3. usbip::Tunnel 连接 Sunshine TLS 端点（47996），
 *      发送 {"op":"forward","token":...,"busid":...}，之后透传 USB/IP 字节流
 *   4. 主机侧 Sunshine 通过 usbip-win2/vhci 把外设挂载为原生 USB 设备
 *
 * 与 moonlight-qt UsbForwarding / moonlight-android usbip-backend 同源契约。
 *
 * 被转发的设备由 UsbDriverService 排除（setForwardedDeviceKeys），
 * 避免本地驱动抢占 DDK 接口与主机侧双重输入。
 */

import { usbManager } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { common, abilityAccessCtrl } from '@kit.AbilityKit';
import { ComputerInfo } from '../../model/ComputerInfo';
import { SettingsService } from '../SettingsService';
import { UsbDriverService } from './UsbDriverService';
import { IsoBridge, UsbIsoTransferService } from './UsbIsoTransferService';
import { NvHttp } from '../streaming/NvHttp';
import { ToastQueue } from '../../utils/ToastQueue';
import { CryptoUtil } from '../../utils/CryptoUtil';
import { StringUtil } from '../../utils/StringUtil';
import nativeLib from 'libmoonlight_nativelib.so';
import { Logger } from '../../common/Logger';
import { Str } from '../../common/Str';

/**
 * USB 转发对外状态（串流菜单展示用，同步可查）
 * phase:
 *   disabled  设置开关未启用
 *   no-device 开关已启用但没有可转发的 OTG 手柄
 *   starting  设备已选定，隧道建立中
 *   ready     隧道已建立，主机端设备已挂载
 *   error     失败（message 携带原因）
 *   idle      停止/未转发状态
 */
export interface UsbForwardingStatus {
  phase: string;
  deviceName: string;
  message: string;
}

export interface UsbForwardingDevice {
  key: string;
  device: usbManager.USBDevice;
  name: string;
  kind: string;
  isGamepad: boolean;
}

// ==================== native UsbIp 接口 ====================

interface NativeUsbIpStartServerResult {
  code: number;
  port?: number;
  error?: string;
}

interface NativeUsbIpAddDeviceResult {
  code: number;
  busId?: string;
  vendorId?: number;
  productId?: number;
  interfaces?: number;
  hasIsochronous?: number;
  isoOutInterface?: number;
  isoInInterface?: number;
  error?: string;
}

interface NativeUsbIpTunnelConfig {
  dualSense: boolean;
  host: string;
  port: number;
  token: string;
  busId: string;
  clientCertPem: string;
  clientKeyPem: string;
  serverCertPem: string;
}

interface NativeUsbIpResult {
  code: number;
  error?: string;
}

interface NativeTunnelStateResult {
  state: string;
  message: string;
}

interface NativeUsbIp extends IsoBridge {
  startServer(): NativeUsbIpStartServerResult;
  stopServer(): NativeUsbIpResult;
  addDevice(busNum: number, devAddress: number, name: string): NativeUsbIpAddDeviceResult;
  removeDevice(busId: string): NativeUsbIpResult;
  startTunnel(config: NativeUsbIpTunnelConfig, onState: (state: string, message: string) => void): NativeUsbIpResult;
  stopTunnel(): NativeUsbIpResult;
  tunnelState(): NativeTunnelStateResult;
}

interface NativeLibWithUsbIp {
  UsbIp?: NativeUsbIp;
}

const usbIp = (nativeLib as NativeLibWithUsbIp).UsbIp;

const TAG = '[USB-FORWARD]';

/**
 * USB/IP 反向隧道转发服务（单例）
 * 串流会话启动时调用 beginStreamForwarding()，结束时调用 endStreamForwarding()
 */
export class UsbForwardingService {
  private static instance: UsbForwardingService;

  /** 生命周期代数：begin/end 递增使旧的异步流程失效 */
  private generation: number = 0;
  private active: boolean = false;
  private activeBusId: string = '';
  private activeDeviceKey: string = '';
  private heldPipe: usbManager.USBDevicePipe | null = null;
  private iso: UsbIsoTransferService | null = null;
  private isoMic: UsbIsoTransferService | null = null;
  private lastMessage: string = '';
  /** 状态机与展示信息 */
  private phase: string = 'idle';
  private deviceName: string = '';
  /** 菜单重试所需上下文（仅当前串流会话内有效） */
  private lastComputer: ComputerInfo | null = null;
  private lastHost: string = '';
  private lastNvHttp: NvHttp | null = null;
  private lastContext: common.UIAbilityContext | null = null;

  private constructor() {
  }

  static getInstance(): UsbForwardingService {
    if (!UsbForwardingService.instance) {
      UsbForwardingService.instance = new UsbForwardingService();
    }
    return UsbForwardingService.instance;
  }

  isActive(): boolean {
    return this.active;
  }

  getLastMessage(): string {
    return this.lastMessage;
  }

  /** 隧道当前状态（idle/connecting/ready/closed/error） */
  getTunnelState(): string {
    if (!usbIp || !this.active) {
      return 'idle';
    }
    try {
      return usbIp.tunnelState().state;
    } catch (err) {
      return 'idle';
    }
  }

  listAvailableDevices(): UsbForwardingDevice[] {
    const result: UsbForwardingDevice[] = [];
    const busy = UsbDriverService.getInstance().getActiveDeviceKeys();
    try {
      for (const device of usbManager.getDevices() ?? []) {
        const key = `${device.vendorId}:${device.productId}:${device.busNum}:${device.devAddress}`;
        if (busy.has(key)) continue;
        const storage = device.clazz === 0x08 || device.configs?.some(config =>
          config.interfaces?.some(iface => iface.clazz === 0x08));
        const gamepad = storage ? null : UsbDriverService.identifyKnownGamepad(device);
        const kind = storage ? Str.get($r('app.string.stream_usb_kind_storage')) : gamepad ? Str.get($r('app.string.stream_gamepad')) : Str.get($r('app.string.stream_usb_kind_other'));
        result.push({
          key: key, device: device, name: device.productName || gamepad || device.name || kind,
          kind: kind, isGamepad: gamepad !== null
        });
      }
    } catch (err) {
      Logger.warn('UsbForwardingService', `${TAG} USB 设备枚举失败: ${err}`);
    }
    return result;
  }

  /**
   * 串流会话开始：挑选一个 OTG 手柄转发到主机（v1 单设备）
   * 不抛异常、不阻塞会话启动；失败时回退为本地驱动处理。
   */
  async beginStreamForwarding(
    computer: ComputerInfo,
    host: string,
    nvHttp: NvHttp,
    context?: common.UIAbilityContext,
    selectedKey?: string
  ): Promise<void> {
    const gen = ++this.generation;
    if (this.activeDeviceKey !== '') {
      this.teardown(false);
    }
    this.deviceName = '';
    this.lastMessage = '';
    this.phase = 'idle';
    // 缓存重试上下文（菜单「重试/开启」按最近一次会话参数重新发起）
    this.lastComputer = computer;
    this.lastHost = host;
    this.lastNvHttp = nvHttp;
    this.lastContext = context ?? null;

    try {
      if (selectedKey === undefined) {
        const settings = await SettingsService.getInstance().getInputSettings();
        if (gen !== this.generation) return;
        if (!settings.usbForwardingEnabled) {
          this.phase = 'disabled';
          return;
        }
      }
      if (!usbIp) {
        Logger.warn('UsbForwardingService', `${TAG} native UsbIp 模块不可用，跳过 USB 转发`);
        this.phase = 'error';
        this.lastMessage = Str.get($r('app.string.stream_usbfwd_no_native'));
        return;
      }
      if (!context) {
        Logger.warn('UsbForwardingService', `${TAG} 缺少 UIAbilityContext，跳过 USB 转发`);
        return;
      }
      if (!host) {
        Logger.warn('UsbForwardingService', `${TAG} 缺少主机地址，跳过 USB 转发`);
        return;
      }

      // 手动选择后只匹配指定设备，拔出时不可回退到其他外设。
      const devices = this.listAvailableDevices();
      const selected = selectedKey === undefined
        ? devices.find(item => item.isGamepad)
        : devices.find(item => item.key === selectedKey);
      if (!selected) {
        this.phase = 'no-device';
        if (selectedKey !== undefined) {
          ToastQueue.show({ message: Str.get($r('app.string.stream_usbfwd_device_gone')), duration: 2500 });
        }
        return;
      }
      const target = selected.device;
      const deviceKey = selected.key;
      const deviceName = selected.name;
      this.deviceName = deviceName;
      this.phase = 'starting';

      // 标记排除必须先于任何 await：本地驱动的枚举/重扫描不得抢占该设备
      UsbDriverService.getInstance().setForwardedDeviceKeys(new Set<string>([deviceKey]));
      this.activeDeviceKey = deviceKey;
      Logger.info('UsbForwardingService', `${TAG} 转发目标: ${deviceName} (${deviceKey})`);

      // 启动 native USB/IP 服务
      const started = usbIp.startServer();
      if (started.code !== 0) {
        const detail = started.error ?? Str.get($r('app.string.stream_unknown_error'));
        this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_service_failed'), detail), true);
        return;
      }

      // USB 权限（首次使用弹系统授权框）
      if (!usbManager.hasRight(target.name)) {
        Logger.info('UsbForwardingService', `${TAG} 请求 USB 设备权限: ${target.name}`);
        const granted = await usbManager.requestRight(target.name);
        if (gen !== this.generation) {
          return;
        }
        if (!granted) {
          this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_denied')), true);
          return;
        }
      }

      // 占住 usbManager 管道（同时使内核 HID 驱动让出接口），DDK 才能声明
      try {
        this.heldPipe = usbManager.connectDevice(target);
      } catch (err) {
        this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_connect_failed'), err), true);
        return;
      }

      // 注册到 native 服务（读描述符、生成 busid）
      const added = usbIp.addDevice(target.busNum, target.devAddress, deviceName);
      if (added.code !== 0) {
        const detail = added.error ?? Str.get($r('app.string.stream_unknown_error'));
        this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_register_failed'), detail), true);
        return;
      }
      this.activeBusId = added.busId ?? '';
      if ((added.hasIsochronous ?? 0) !== 0) {
        this.iso = UsbIsoTransferService.open(target, this.heldPipe, this.activeBusId,
          added.isoOutInterface ?? -1, usbIp);
        const input = added.isoInInterface ?? -1;
        if (input >= 0 && input !== added.isoOutInterface && target.vendorId === 0x054c && target.productId === 0x0ce6) {
          try {
            const settings = await SettingsService.getInstance().getInputSettings();
            if (gen !== this.generation) return;
            if (settings.usbDualSenseMic) {
              const manager = abilityAccessCtrl.createAtManager();
              const token = context.applicationInfo.accessTokenId;
              const granted = (): boolean => manager.checkAccessTokenSync(token, 'ohos.permission.MICROPHONE')
                === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
              if (granted()) {
                this.isoMic = UsbIsoTransferService.open(target, this.heldPipe, this.activeBusId, input, usbIp, granted);
                if (this.isoMic) ToastQueue.show({ message: Str.get($r('app.string.stream_usbfwd_mic_allowed')), duration: 3000 });
              }
            }
          } catch (err) {
            Logger.warn('UsbForwardingService', `${TAG} 麦克风直通未开启: ${err}`);
          }
          if (gen !== this.generation) return;
        }
        if (!this.iso && !this.isoMic) {
          Logger.warn('UsbForwardingService', `${TAG} 等时传输不可用，保留普通 USB 转发`);
        }
      }
      this.active = true;

      // 查询主机能力（需要已配对）
      const capability = await nvHttp.getUsbForwardingCapability();
      if (gen !== this.generation) {
        return;
      }
      if (!capability.available) {
        const reason = capability.reason || Str.get($r('app.string.stream_usbfwd_host_off'));
        this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_host_unavailable'), reason), true);
        return;
      }

      // 配对证书：客户端证书/私钥是 PEM 文件，服务器证书是 base64 DER
      const certDir = context.filesDir;
      const clientCertPem = await UsbForwardingService.readTextFile(`${certDir}/client_cert.pem`);
      const clientKeyPem = await UsbForwardingService.readTextFile(`${certDir}/client_key.pem`);
      if (gen !== this.generation) {
        return;
      }
      if (!clientCertPem || !clientKeyPem || !computer.serverCert) {
        this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_cert')), true);
        return;
      }
      const serverCertPem = UsbForwardingService.base64DerToPem(computer.serverCert);

      // 建立反向隧道
      const tunnelResult = usbIp.startTunnel({
        host: host,
        port: capability.port,
        token: capability.token,
        busId: this.activeBusId,
        dualSense: !!this.iso && target.vendorId === 0x054c && target.productId === 0x0ce6,
        clientCertPem: clientCertPem,
        clientKeyPem: clientKeyPem,
        serverCertPem: serverCertPem
      }, (state: string, message: string): void => {
        this.onTunnelState(gen, state, message);
      });
      if (tunnelResult.code !== 0) {
        const detail = tunnelResult.error ?? Str.get($r('app.string.stream_unknown_error'));
        this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_tunnel_failed'), detail), true);
        return;
      }
      Logger.info('UsbForwardingService', `${TAG} 隧道建立中: ${host}:${capability.port} busid=${this.activeBusId}`);
    } catch (err) {
      // 含 capability 查询抛出的网络/解析错误
      const message = err instanceof Error ? err.message : String(err);
      this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_failed'), message), this.activeDeviceKey !== '');
    }
  }

  /** 串流会话结束：释放隧道、设备与排除标记 */
  endStreamForwarding(): void {
    this.generation++;
    this.lastComputer = null;
    this.lastNvHttp = null;
    this.lastContext = null;
    this.lastHost = '';
    if (this.activeDeviceKey !== '') {
      this.teardown(false);
    }
    this.phase = 'idle';
  }

  // ==================== 串流菜单接口 ====================

  /** 当前转发状态（同步，菜单展示用） */
  getStatus(): UsbForwardingStatus {
    return {
      phase: this.phase,
      deviceName: this.deviceName,
      message: this.lastMessage
    };
  }

  /**
   * 菜单「停止」：断开隧道并把设备交还本地手柄驱动
   */
  stopForwardingFromMenu(): void {
    this.generation++;
    this.teardown(true);
    this.phase = 'idle';
  }

  /** 手动选择只在当前串流生效。自动转发手柄仍由设置开关控制。 */
  async startForwardingFromMenu(key: string): Promise<void> {
    if (!this.lastComputer || !this.lastNvHttp || !this.lastHost || !this.lastContext) {
      ToastQueue.show({ message: Str.get($r('app.string.stream_usbfwd_no_session')), duration: 2500 });
      return;
    }
    if (this.activeDeviceKey !== '') {
      ToastQueue.show({ message: Str.get($r('app.string.stream_usbfwd_stop_first')), duration: 2500 });
      return;
    }
    await this.beginStreamForwarding(this.lastComputer, this.lastHost, this.lastNvHttp, this.lastContext, key);
  }

  // ==================== 内部 ====================

  private onTunnelState(gen: number, state: string, message: string): void {
    if (gen !== this.generation) {
      return;
    }
    if (state === 'ready') {
      this.lastMessage = '';
      this.phase = 'ready';
      Logger.info('UsbForwardingService', `${TAG} USB 直通已建立，主机端设备已挂载`);
      ToastQueue.show({ message: Str.get($r('app.string.stream_usbfwd_ready'), this.deviceName), duration: 2500 });
    } else if (state === 'error') {
      this.failForwarding(gen, message || Str.get($r('app.string.stream_usbfwd_tunnel_lost')), true);
    } else if (state === 'closed') {
      // 隧道在导入结果出来之前就断开：主机没有完成挂载（导入失败或提前断开），
      // 给出可见失败而不是静默回收。正常结束只会发生在 ready 之后。
      if (this.phase === 'starting') {
        this.failForwarding(gen, Str.get($r('app.string.stream_usbfwd_mount_incomplete')), true);
        return;
      }
      this.generation++;
      // 主机主动结束（游戏退出/设备移除）：静默回收，允许本地驱动接管
      this.teardown(true);
      this.phase = 'idle';
    }
  }

  private failForwarding(gen: number, message: string, releaseToLocalDriver: boolean): void {
    if (gen !== this.generation) {
      return;
    }
    this.generation++;
    Logger.error('UsbForwardingService', `${TAG} ${message}`);
    this.lastMessage = message;
    this.phase = 'error';
    this.teardown(releaseToLocalDriver);
    ToastQueue.show({ message: message, duration: 3500 });
  }

  private teardown(releaseToLocalDriver: boolean): void {
    if (usbIp) {
      try {
        usbIp.stopTunnel();
      } catch (err) {
        Logger.warn('UsbForwardingService', `${TAG} stopTunnel 异常: ${err}`);
      }
      if (this.activeBusId) {
        try {
          usbIp.removeDevice(this.activeBusId);
        } catch (err) {
          Logger.warn('UsbForwardingService', `${TAG} removeDevice 异常: ${err}`);
        }
      }
      try {
        usbIp.stopServer();
      } catch (err) {
        Logger.warn('UsbForwardingService', `${TAG} stopServer 异常: ${err}`);
      }
    }
    this.activeBusId = '';
    this.active = false;

    this.isoMic?.close();
    this.isoMic = null;
    this.iso?.close();
    this.iso = null;
    if (this.heldPipe !== null) {
      try {
        usbManager.closePipe(this.heldPipe);
      } catch (err) {
        Logger.warn('UsbForwardingService', `${TAG} closePipe 异常: ${err}`);
      }
      this.heldPipe = null;
    }

    if (this.activeDeviceKey !== '') {
      UsbDriverService.getInstance().setForwardedDeviceKeys(new Set<string>());
      if (releaseToLocalDriver) {
        // 释放回本地驱动（失败回退场景）；串流结束时保持设备闲置
        UsbDriverService.getInstance().refreshDevices();
      }
      this.activeDeviceKey = '';
    }
  }

  private static async readTextFile(path: string): Promise<string> {
    try {
      if (!fileIo.accessSync(path)) {
        return '';
      }
      const file = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
      try {
        const stat = await fileIo.stat(path);
        const buffer = new ArrayBuffer(stat.size);
        await fileIo.read(file.fd, buffer);
        return StringUtil.uint8ArrayToString(new Uint8Array(buffer));
      } finally {
        await fileIo.close(file);
      }
    } catch (err) {
      Logger.warn('UsbForwardingService', `${TAG} 读取 ${path} 失败: ${err}`);
      return '';
    }
  }

  /** base64 DER 证书 → PEM 文本（native 隧道按 PEM 解析） */
  private static base64DerToPem(base64Der: string): string {
    return `${CryptoUtil.base64ToPem(base64Der, 'CERTIFICATE')}\n`;
  }
}
