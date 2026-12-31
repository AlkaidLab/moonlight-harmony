import { BusinessError, deviceInfo, usbManager } from '@kit.BasicServicesKit';
import { claimUsbInterface } from './UsbInterfaceClaim';
import { Ds5Pcm } from '../Ds5Haptics';
import { Logger } from '../../common/Logger';

export interface IsoCommand {
  op: string;
  canSelect?: () => boolean;
  seq: number;
  setting: number;
  endpoint: number;
  packets: number;
  data: Uint8Array;
}

export type IsoCompletion = (status: number, results?: ArrayBuffer, data?: ArrayBuffer) => void;
export type IsoHandler = (command: IsoCommand, complete: IsoCompletion) => void;

export interface IsoBridge {
  bindIso(busId: string, iface: number, handler: IsoHandler): boolean;
}

// Each audio streaming interface has its own queue and cancellation state.
export class UsbIsoTransferService {
  private pipe: usbManager.USBDevicePipe;
  private base: usbManager.USBInterface;
  private settings: usbManager.USBInterface[];
  private selected: number = 0;
  private active: Map<number, usbManager.UsbDataTransferParams> = new Map();
  private retired: Set<usbManager.UsbDataTransferParams> = new Set();
  private fullOut: number = 0;
  private shortOut: number = 0;
  private firstOut: number = 0;
  private draining: boolean = false;
  private drainTimer: number = -1;
  private deferred: IsoCommand | null = null;
  private deferredDone: IsoCompletion | null = null;
  private closed: boolean = false;
  private disabled: boolean = false;
  private completed: number = 0;
  private micAllowed?: () => boolean;

  private constructor(pipe: usbManager.USBDevicePipe, base: usbManager.USBInterface,
    settings: usbManager.USBInterface[]) {
    this.pipe = pipe;
    this.base = base;
    this.settings = settings;
  }

  static open(device: usbManager.USBDevice, pipe: usbManager.USBDevicePipe, busId: string,
    iface: number, bridge: IsoBridge, micAllowed?: () => boolean): UsbIsoTransferService | null {
    if (!bridge.bindIso) return null;
    const service = UsbIsoTransferService.claim(device, pipe, iface, micAllowed);
    if (!service) return null;
    try {
      if (bridge.bindIso(busId, iface, (cmd: IsoCommand, done: IsoCompletion) => {
        service.handle(cmd, done);
      })) return service;
    } catch (err) {
      Logger.warn('UsbIso', `ISO 绑定失败: ${err}`);
    }
    service.close();
    return null;
  }

  private static claim(device: usbManager.USBDevice, pipe: usbManager.USBDevicePipe,
    iface: number, micAllowed?: () => boolean): UsbIsoTransferService | null {
    if (deviceInfo.sdkApiVersion < 18 || device.vendorId !== 0x054c || device.productId !== 0x0ce6 || iface < 0 ||
      device.configs.length !== 1) {
      Logger.warn('UsbIso', `不支持 ISO api=${deviceInfo.sdkApiVersion} device=${device.vendorId.toString(16)}:${device.productId.toString(16)} iface=${iface} configs=${device.configs.length}`);
      return null;
    }
    const settings = device.configs[0].interfaces.filter((item: usbManager.USBInterface) =>
      item.id === iface && item.clazz === 1 && item.subClass === 2);
    const base = settings.find((item: usbManager.USBInterface) => item.alternateSetting === 0);
    if (!base) {
      Logger.warn('UsbIso', `未找到 AudioStreaming iface=${iface} alt=0 settings=${settings.length}`);
      return null;
    }
    const service = new UsbIsoTransferService(pipe, base, settings);
    service.micAllowed = micAllowed;
    try {
      const rc = claimUsbInterface(pipe, base, () => {
        if (service.localPlayback) service.selected = 0;
        if (service.closed || service.disabled) return false;
        service.disable(`USB 音频接口冲突 iface=${iface}`);
        service.resumeSelection();
        return true;
      });
      if (rc === 0) {
        Logger.info('UsbIso', `DualSense ISO ${micAllowed ? 'IN' : 'OUT'} 已接管接口 ${iface}`);
        return service;
      }
      Logger.warn('UsbIso', `申请音频接口失败 iface=${iface} rc=${rc}`);
    } catch (err) {
      Logger.warn('UsbIso', `ISO 初始化失败: ${err}`);
    }
    return null;
  }

  // Local playback owns a separate pipe. Check the USB Audio format before selecting
  // an alternate, even when usbManager only exposes alternate zero in configs.
  static openPlayback(device: usbManager.USBDevice, pipe: usbManager.USBDevicePipe): UsbIsoTransferService | null {
    let raw: Uint8Array;
    try {
      raw = usbManager.getRawDescriptor(pipe);
    } catch (err) {
      Logger.warn('UsbIso', `读取音频描述符失败: ${err}`);
      return null;
    }
    let iface = -1;
    let alt = 0;
    let pcm = false;
    let fourChannels = false;
    for (let i = 0; i + 2 <= raw.length; i += raw[i]) {
      const len = raw[i];
      if (len < 2 || i + len > raw.length) {
        Logger.warn('UsbIso', `描述符无效 offset=${i} len=${len} total=${raw.length}`);
        return null;
      }
      const type = raw[i + 1];
      if (type === 4) {
        iface = len >= 9 && raw[i + 5] === 1 && raw[i + 6] === 2 ? raw[i + 2] : -1;
        alt = iface >= 0 ? raw[i + 3] : 0;
        pcm = false;
        fourChannels = false;
      } else if (type === 0x24 && len >= 7 && raw[i + 2] === 1) {
        pcm = raw[i + 5] === 1 && raw[i + 6] === 0;
      } else if (type === 0x24 && len >= 11 && raw[i + 2] === 2) {
        fourChannels = raw[i + 3] === 1 && raw[i + 4] === 4 && raw[i + 5] === 2 &&
          raw[i + 6] === 16 && raw[i + 7] === 1 && raw[i + 8] === 0x80 &&
          raw[i + 9] === 0xbb && raw[i + 10] === 0;
      } else if (type === 5 && len >= 7 && alt > 0 && (raw[i + 2] & 0x80) === 0) {
        const ep = raw[i + 2];
        const attr = raw[i + 3];
        const maxPacket = raw[i + 4] | (raw[i + 5] << 8);
        const interval = raw[i + 6];
        Logger.info('UsbIso', `PCM 候选 iface=${iface} alt=${alt} pcm=${pcm} 4ch16bit48k=${fourChannels} ep=${ep} attr=${attr} wMaxPacketSize=${maxPacket} bInterval=${interval}`);
        // 1 ms on DualSense: one full-speed frame or 2^(4-1) high-speed microframes.
        if (!pcm || !fourChannels || ep !== 1 || (attr & 3) !== 1 ||
          maxPacket < Ds5Pcm.PACKET_BYTES || (interval !== 1 && interval !== 4)) continue;
        const service = UsbIsoTransferService.claim(device, pipe, iface);
        if (!service) return null;
        service.localPlayback = true;
        service.handle({ op: 'select', seq: 0, setting: alt, endpoint: 1, packets: 0,
          data: new Uint8Array(0), canSelect: () => true }, () => {});
        if (service.selected === alt) return service;
        service.close();
        return null;
      }
    }
    Logger.warn('UsbIso', `未匹配 DualSense PCM ISO OUT 描述符 bytes=${raw.length}`);
    return null;
  }

  // Only used by the dedicated DDK playback pipe. USB/IP owns its alternates.
  private static readonly PLAYBACK_REJECTED = -11;
  private localPlayback = false;
  private reselected = false;

  // -1: stop, 0: submit normally, 1: verify the reselected endpoint with silence.
  async checkPlayback(afterFailure: boolean): Promise<number> {
    if (this.closed || this.disabled || this.outstanding() || !this.selected) return -1;
    // Close can race GET_INTERFACE. Do not reset an unverified alternate.
    const expected = this.selected;
    this.selected = 0;
    const data = new Uint8Array([255]);
    let alt = -1;
    try {
      const n = await usbManager.usbControlTransfer(this.pipe, {
        bmRequestType: 0x81, bRequest: 10, wValue: 0, wIndex: this.base.id, wLength: 1, data
      }, 60);
      if (n === 1 && data[0] !== 255) alt = data[0];
    } catch (err) {
      Logger.warn('UsbIso', `GET_INTERFACE failed: ${err}`);
    }
    Logger.info('UsbIso', `GET_INTERFACE iface=${this.base.id} alt=${alt} expected=${expected} failed=${afterFailure}`);
    if (this.closed || this.disabled || this.outstanding()) return -1;
    // Unknown is not evidence of a reset. Allow a normal submit, never force a claim.
    if (alt !== 0) {
      if (alt !== expected && (alt > 0 || afterFailure)) return -1;
      this.selected = expected;
      return afterFailure ? -1 : 0;
    }
    if (this.reselected) return -1;
    this.reselected = true;
    let result = -1;
    this.handle({ op: 'select', seq: 0, setting: expected, endpoint: 1, packets: 0,
      data: new Uint8Array(0), canSelect: () => true }, (status: number) => { result = status; });
    return result === 0 ? 1 : -1;
  }

  submitPlayback(seq: number, data: Uint8Array, complete: (ok: boolean, rejected?: boolean) => void): void {
    if (!this.selected || this.micAllowed || data.length !== Ds5Pcm.BATCH_BYTES) {
      complete(false);
      return;
    }
    const cmd: IsoCommand = { op: 'submit', seq, setting: this.selected, endpoint: 1, packets: Ds5Pcm.PACKETS, data };
    this.handle(cmd,
      (status: number, results?: ArrayBuffer) => {
        const sizes = results && results.byteLength === Ds5Pcm.PACKETS * Int32Array.BYTES_PER_ELEMENT ?
          new Int32Array(results) : null;
        const ok = status === 0 && !!sizes &&
          sizes.every((bytes: number) => bytes === Ds5Pcm.PACKET_BYTES);
        if (!ok) Logger.warn('UsbIso', `PCM 写入异常 seq=${seq} status=${status} sizes=${sizes?.join(',')}`);
        complete(ok, status === UsbIsoTransferService.PLAYBACK_REJECTED);
      }, seq > 1 && !this.reselected);
  }

  private outstanding(): number {
    return this.active.size + this.retired.size;
  }

  private canCapture(): boolean {
    try {
      return this.micAllowed?.() === true;
    } catch {
      return false;
    }
  }

  private handle(cmd: IsoCommand, done: IsoCompletion, recoverablePlayback: boolean = false): void {
    if (cmd.op === 'release') {
      done(this.close() ? 0 : -5);
      return;
    }
    if (this.closed || this.disabled) {
      done(-5);
      return;
    }
    try {
      if (cmd.op === 'cancel') {
        const old = this.active.get(cmd.seq);
        if (old) {
          // usbCancelTransfer targets the entire endpoint and may suppress
          // callbacks. Drain this URB naturally without publishing its data.
          this.active.delete(cmd.seq);
          this.retired.add(old);
        }
        return;
      }
      if (this.draining || this.active.has(cmd.seq)) {
        done(-5);
        return;
      }
      if (cmd.op === 'select' && (this.outstanding())) {
        this.draining = true;
        this.deferred = cmd;
        this.deferredDone = done;
        this.drainTimer = setTimeout(() => {
          this.disable('等待 ISO 回调超时');
          this.resumeSelection();
        }, 320);
        return;
      }
      if (cmd.op === 'select') {
        const alt = this.settings.find((item: usbManager.USBInterface) => item.alternateSetting === cmd.setting);
        // Some usbManager enumerations expose only alt 0. Native already
        // validated this alternate against the complete DDK descriptor.
        const setting: usbManager.USBInterface = alt ?? {
          id: this.base.id, clazz: this.base.clazz, subClass: this.base.subClass, protocol: this.base.protocol,
          name: this.base.name, alternateSetting: cmd.setting, endpoints: []
        };
        if (!cmd.canSelect || !cmd.canSelect()) {
          done(-5);
          return;
        }
        const rc = usbManager.setInterface(this.pipe, setting);
        const ok = rc === 0;
        if (ok) {
          this.selected = cmd.setting;
        }
        Logger.info('UsbIso', `SET_INTERFACE iface=${this.base.id} alt=${cmd.setting} rc=${rc}`);
        done(ok ? 0 : -5);
        return;
      }
      const input = this.micAllowed !== undefined;
      const ep = input ? cmd.endpoint - 128 : cmd.endpoint;
      if (cmd.op !== 'submit' || ep < 1 || ep > 15 || (input && !this.canCapture()) || cmd.packets < 1 ||
        cmd.data.length === 0 || cmd.data.length % cmd.packets !== 0) {
        done(-5);
        return;
      }
      const transfer: usbManager.UsbDataTransferParams = {
        devPipe: this.pipe,
        flags: usbManager.UsbTransferFlags.USB_TRANSFER_SHORT_NOT_OK,
        endpoint: cmd.endpoint,
        type: usbManager.UsbEndpointTransferType.TRANSFER_TYPE_ISOCHRONOUS,
        timeout: 250,
        length: cmd.data.length,
        isoPacketCount: cmd.packets,
        buffer: cmd.data,
        userData: new Uint8Array(1),
        callback: (err, result) => {
          if (this.retired.delete(transfer)) {
            if (this.draining && !this.outstanding()) this.resumeSelection();
            return;
          }
          if (this.active.get(cmd.seq) !== transfer) {
            return;
          }
          this.active.delete(cmd.seq);
          if (this.draining && !this.outstanding()) {
            this.resumeSelection();
            return;
          }
          if (this.closed) return;
          if (this.disabled) {
            done(-5);
            return;
          }
          // A USB audio route change can invalidate all outstanding DDK writes.
          // Keep the pipe alive only while the owner drains and checks the alt.
          if (recoverablePlayback && result?.status === usbManager.UsbTransferStatus.TRANSFER_NO_DEVICE) {
            Logger.warn('UsbIso', `DDK endpoint lost seq=${cmd.seq} pending=${this.outstanding()}`);
            done(UsbIsoTransferService.PLAYBACK_REJECTED);
            return;
          }
          if (err || !result || result.status !== 0 || result.isoPacketDescs?.length !== cmd.packets) {
            this.disable(`ISO 分包结果无效 err=${err?.code} status=${result?.status} packets=${result?.isoPacketDescs?.length}/${cmd.packets}`);
            done(-5);
            return;
          }
          const values = new Int32Array(cmd.packets);
          const stride = cmd.data.length / cmd.packets;
          let actual = 0;
          let lastByte = 0;
          for (let index = 0; index < cmd.packets; ++index) {
            const packet = result.isoPacketDescs[index];
            if (!packet || packet.status !== 0 || !Number.isInteger(packet.actualLength) ||
              packet.actualLength < 0 || packet.actualLength > stride) {
              values[index] = -5;
            } else {
              values[index] = packet.actualLength;
              actual += packet.actualLength;
              if (packet.actualLength > 0) lastByte = index * stride + packet.actualLength;
            }
          }
          // Some firmware returns packet lengths but fails to copy all ISO
          // slots to the JS buffer. Never forward an unverified capture.
          if (input && (!this.canCapture() || !Number.isInteger(result.actualLength) ||
            result.actualLength < lastByte || result.actualLength > cmd.data.length)) {
            this.disable('麦克风权限已失效或系统返回的音频缓冲区不完整');
            done(-5);
            return;
          }
          if (!input && cmd.endpoint === 1 && cmd.packets === Ds5Pcm.PACKETS && cmd.data.length === Ds5Pcm.BATCH_BYTES) {
            if (actual === Ds5Pcm.BATCH_BYTES) ++this.fullOut;
            else ++this.shortOut;
            const now = Date.now();
            if (!this.firstOut) this.firstOut = now;
            if (this.fullOut === 1 || this.fullOut % 100 === 0) {
              Logger.info('UsbIso', `ISO full=${this.fullOut} short=${this.shortOut} ms=${now-this.firstOut}`);
            }
          }
          if (++this.completed === 1 || this.completed % 500 === 0) {
            Logger.info('UsbIso', `ISO ${input ? 'IN' : 'OUT'} ep=${cmd.endpoint} packets=${cmd.packets} actual=${actual}/${cmd.data.length} seq=${cmd.seq} count=${this.completed}`);
          }
          if (input) {
            // The native side owns a full, zero-initialized request buffer.
            // Never expose adjacent memory if the SDK returns a subview.
            const bytes = transfer.buffer;
            if (bytes.byteOffset !== 0 || bytes.byteLength !== bytes.buffer.byteLength ||
              bytes.byteLength !== cmd.data.length) {
              done(-5);
              return;
            }
            done(0, values.buffer as ArrayBuffer, bytes.buffer as ArrayBuffer);
          } else {
            done(0, values.buffer as ArrayBuffer);
          }
        }
      };
      if (this.outstanding() >= 16) {
        done(-5);
        return;
      }
      this.active.set(cmd.seq, transfer);
      usbManager.usbSubmitTransfer(transfer);
    } catch (err) {
      this.active.delete(cmd.seq);
      // The same fixed-size write may return 401 while status 5 callbacks are still queued.
      const code = (err as BusinessError)?.code;
      if (recoverablePlayback && (code === 14400012 || (code === 401 && this.outstanding() > 0))) {
        Logger.warn('UsbIso', `PCM submit rejected: ${err}`);
        done(UsbIsoTransferService.PLAYBACK_REJECTED);
        return;
      }
      this.disable(`ISO ${cmd.op} 失败: ${err}`);
      done(-5);
    }
  }

  private disable(reason: string): void {
    this.disabled = true;
    Logger.warn('UsbIso', `${reason}，本次会话回退到拒绝等时传输`);
  }

  private resumeSelection(): void {
    clearTimeout(this.drainTimer);
    this.draining = false;
    const cmd = this.deferred;
    const done = this.deferredDone;
    this.deferred = null;
    this.deferredDone = null;
    if (cmd && done) {
      if (this.closed || this.disabled) {
        done(-5);
      } else {
        this.handle(cmd, done);
      }
    }
  }

  close(): boolean {
    if (this.closed) return this.outstanding() === 0;
    this.closed = true;
    if (this.firstOut) {
      Logger.info('UsbIso', `ISO close full=${this.fullOut} short=${this.shortOut}`);
    }
    this.resumeSelection();
    if (this.outstanding()) {
      if (this.localPlayback && !this.selected) return false;
      // Only teardown can safely cancel every transfer on this endpoint.
      let pending: usbManager.UsbDataTransferParams[] = Array.from(this.active.values());
      if (pending.length === 0) pending = Array.from(this.retired);
      try {
        usbManager.usbCancelTransfer(pending[0]);
      } catch (err) {
        Logger.warn('UsbIso', `关闭 ISO 端点失败: ${err}`);
      }
      return false;
    }
    if (this.selected !== 0) {
      try {
        usbManager.setInterface(this.pipe, this.base);
      } catch (err) {
        Logger.warn('UsbIso', `恢复默认配置失败: ${err}`);
      }
    }
    try {
      return usbManager.releaseInterface(this.pipe, this.base) === 0;
    } catch (err) {
      Logger.warn('UsbIso', `释放音频接口失败: ${err}`);
      return false;
    }
  }
}
