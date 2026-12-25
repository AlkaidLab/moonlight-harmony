import { deviceInfo, usbManager } from '@kit.BasicServicesKit';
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
    if (deviceInfo.sdkApiVersion < 18) {
      return null;
    }
    if (device.vendorId !== 0x054c || device.productId !== 0x0ce6 || iface < 0 ||
      !bridge.bindIso || device.configs.length !== 1) {
      return null;
    }
    const settings = device.configs[0].interfaces.filter((item: usbManager.USBInterface) =>
      item.id === iface && item.clazz === 1 && item.subClass === 2);
    const base = settings.find((item: usbManager.USBInterface) => item.alternateSetting === 0);
    if (!base) {
      return null;
    }
    const service = new UsbIsoTransferService(pipe, base, settings);
    service.micAllowed = micAllowed;
    let claimed = false;
    try {
      claimed = usbManager.claimInterface(pipe, base, true) === 0;
      if (claimed && bridge.bindIso(busId, iface, (cmd: IsoCommand, done: IsoCompletion) => {
        service.handle(cmd, done);
      })) {
        Logger.info('UsbIso', `DualSense ISO ${micAllowed ? 'IN' : 'OUT'} 已接管接口 ${iface}`);
        return service;
      }
    } catch (err) {
      Logger.warn('UsbIso', `ISO 初始化失败: ${err}`);
    }
    if (claimed) {
      service.close();
    }
    return null;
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

  private handle(cmd: IsoCommand, done: IsoCompletion): void {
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
        const ok = usbManager.setInterface(this.pipe, setting) === 0;
        if (ok) {
          this.selected = cmd.setting;
        }
        Logger.info('UsbIso', `SET_INTERFACE iface=${this.base.id} alt=${cmd.setting} ok=${ok}`);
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
          if (err || !result || result.status !== 0 || result.isoPacketDescs?.length !== cmd.packets) {
            this.disable('系统未返回有效的 ISO 分包结果');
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
          if (!input && cmd.endpoint === 1 && cmd.packets === 10 && cmd.data.length === 3840) {
            if (actual === 3840) ++this.fullOut;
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
