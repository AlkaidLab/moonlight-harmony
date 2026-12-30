import { usbManager } from '@kit.BasicServicesKit';
import { Ds5Pcm } from '../Ds5Haptics';
import { Logger } from '../../common/Logger';
import { UsbIsoTransferService } from './UsbIsoTransferService';

export class DualSensePcm {
  private pipe: usbManager.USBDevicePipe | null = null;
  private iso: UsbIsoTransferService | null = null;
  private ready = false;
  private closed = false;
  private seq = 0;
  private last = -1;
  private idle = -1;
  private tail = -1;
  private buffer = new Int16Array(Ds5Pcm.BATCH_BYTES / 2);
  private used = 0;
  private pending: Uint8Array | null = null;
  private timers: Map<number, number> = new Map();
  private probe: ((ok: boolean) => void) | null = null;
  private onMode: (active: boolean) => void;
  private onClose: () => void;

  constructor(onMode: (active: boolean) => void, onClose: () => void) {
    this.onMode = onMode;
    this.onClose = onClose;
  }

  async open(device: usbManager.USBDevice): Promise<boolean> {
    try {
      this.pipe = usbManager.connectDevice(device);
      this.iso = UsbIsoTransferService.openPlayback(device, this.pipe);
      if (this.iso) {
        // Verify all ten silent packets before committing the session to raw PCM.
        Logger.info('Ds5Pcm', `开始静音试写 ${Ds5Pcm.PACKETS} x ${Ds5Pcm.PACKET_BYTES} bytes`);
        const ok = await new Promise<boolean>((resolve) => {
          this.probe = resolve;
          this.submit(new Uint8Array(Ds5Pcm.BATCH_BYTES));
        });
        if (ok && !this.closed) {
          this.ready = true;
          return true;
        }
      }
    } catch (err) {
      Logger.warn('Ds5Pcm', `音频接口初始化失败: ${err}`);
    }
    this.close();
    return false;
  }

  private submit(bytes: Uint8Array): void {
    if (!this.iso || this.closed) return;
    // Never let an IPC stall create a long tail of delayed vibration.
    if (this.timers.size >= 2) {
      this.pending = bytes;
      return;
    }
    const id = ++this.seq;
    this.timers.set(id, setTimeout(() => this.fail(id, '超时 320ms'), 320));
    this.iso.submitPlayback(id, bytes, (ok: boolean) => {
      const timer = this.timers.get(id);
      if (timer === undefined || this.closed) return;
      clearTimeout(timer);
      this.timers.delete(id);
      if (!ok) {
        this.fail(id, '分包写入失败');
        return;
      }
      if (this.probe) {
        this.probe(true);
        this.probe = null;
      }
      const next = this.pending;
      this.pending = null;
      if (next) this.submit(next);
    });
  }

  private flush(): void {
    if (!this.used) return;
    const bytes = new Uint8Array(this.buffer.buffer);
    this.buffer = new Int16Array(Ds5Pcm.BATCH_BYTES / 2);
    this.used = 0;
    this.submit(bytes);
  }

  push(sequence: number, flags: number, data: ArrayBuffer, gain: number): void {
    if (!this.ready || this.closed || !Ds5Pcm.validSize(data.byteLength)) return;
    if (gain <= 0) {
      this.silence();
      return;
    }
    const delta = (sequence - this.last) >>> 0;
    if (this.last >= 0 && !(flags & Ds5Pcm.START) && (delta === 0 || delta >= 0x80000000)) return;
    clearTimeout(this.tail);
    if (delta !== 1 || (flags & (Ds5Pcm.START | Ds5Pcm.DISCONTINUITY))) {
      this.used = 0;
      this.buffer.fill(0);
      this.pending = null;
    }
    this.last = sequence;
    const src = new Int16Array(data);
    // Some games keep the audio endpoint open and send silence while using
    // compatible rumble. Only non-silent haptics take over the motors.
    // Windows shared-mode rendering can dither digital silence to ±1 LSB.
    // Ignore that floor for mode selection only, preserving the PCM waveform.
    const active = src.some((sample: number) => Math.abs(sample) > Ds5Pcm.DITHER_LSB);
    if (active) this.onMode(true);
    for (let i = 0; i < src.length && !this.closed; i += 2) {
      this.buffer[this.used + 2] = Math.max(-32768, Math.min(32767, Math.round(src[i] * gain)));
      this.buffer[this.used + 3] = Math.max(-32768, Math.min(32767, Math.round(src[i + 1] * gain)));
      this.used += 4;
      if (this.used === this.buffer.length) this.flush();
    }
    if (flags & Ds5Pcm.END) this.flush();
    if (this.closed) return;
    // Sunshine may send a single short effect without a final Ds5Pcm.END. Pad the
    // last packet with silence when the next 5 ms chunk does not arrive.
    if (this.used) this.tail = setTimeout(() => this.flush(), 12);
    if (!active && !(flags & Ds5Pcm.END)) return;
    clearTimeout(this.idle);
    // A lost END must not permanently suppress ordinary motor reports.
    this.idle = setTimeout(() => this.silence(), (flags & Ds5Pcm.END) ? 35 : 80);
  }

  silence(): void {
    clearTimeout(this.tail);
    clearTimeout(this.idle);
    this.pending = null;
    this.used = 0;
    this.buffer.fill(0);
    this.last = -1;
    this.onMode(false);
  }

  private fail(id: number, reason: string): void {
    Logger.warn('Ds5Pcm', this.ready ? `ISO OUT ${reason} seq=${id}，后续 PCM 转为本地模拟振动` :
      `ISO OUT 静音试写${reason}，保留 IR 触觉`);
    this.close();
  }

  close(): void {
    if (this.closed) return;
    this.closed = true;
    this.silence();
    this.timers.forEach((timer: number) => clearTimeout(timer));
    this.timers.clear();
    this.probe?.(false);
    this.probe = null;
    this.iso?.close();
    this.iso = null;
    if (this.pipe) {
      try {
        usbManager.closePipe(this.pipe);
      } catch (err) {
        Logger.warn('Ds5Pcm', `关闭音频管道失败: ${err}`);
      }
      this.pipe = null;
    }
    this.onClose();
  }
}
