import { audio } from '@kit.AudioKit';
import { ToastQueue } from '../../utils/ToastQueue';
import { usbManager } from '@kit.BasicServicesKit';
import { Ds5Pcm } from '../Ds5Haptics';
import { Logger } from '../../common/Logger';
import { UsbIsoTransferService } from './UsbIsoTransferService';

enum PlaybackState {
  Unchecked,
  Checking,
  Playing,
  Draining
}

export class DualSensePcm {
  private pipe: usbManager.USBDevicePipe | null = null;
  private iso: UsbIsoTransferService | null = null;
  private ready = false;
  private closed = false;
  private seq = 0;
  private state: PlaybackState = PlaybackState.Unchecked;
  private routeWarned = false;
  private checkTimer = -1;
  private pendingAt = 0;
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
          this.warnUsbRoute();
          return true;
        }
      }
    } catch (err) {
      Logger.warn('Ds5Pcm', `音频接口初始化失败: ${err}`);
    }
    this.close();
    return false;
  }

  private warnUsbRoute(): void {
    if (this.routeWarned) return;
    try {
      const routes = audio.getAudioManager().getRoutingManager().getPreferredOutputDeviceForRendererInfoSync({
        usage: audio.StreamUsage.STREAM_USAGE_GAME, rendererFlags: 0
      });
      if (!routes.some((device: audio.AudioDeviceDescriptor) =>
        device.deviceType === audio.DeviceType.USB_HEADSET || device.deviceType === audio.DeviceType.USB_DEVICE)) return;
      this.routeWarned = true;
      ToastQueue.show({ message: 'USB 音频可能影响 DualSense 触觉。可在控制中心将音频输出切换到“本机”。', duration: 4500 });
    } catch (err) {
      Logger.info('UsbIso', `无法检查音频输出: ${err}`);
    }
  }

  private async checkEndpoint(afterFailure: boolean): Promise<void> {
    const iso = this.iso;
    if (!iso || this.closed) return;
    this.state = PlaybackState.Checking;
    this.checkTimer = setTimeout(() => this.fail(this.seq, `GET_INTERFACE 超时`), 320);
    const state = await iso.checkPlayback(afterFailure);
    clearTimeout(this.checkTimer);
    if (this.closed || this.iso !== iso) return;
    if (state < 0) {
      this.fail(this.seq, '接口状态异常');
    } else if (state > 0) {
      // Confirm all packets with silence before allowing any real output.
      this.submit(new Uint8Array(Ds5Pcm.BATCH_BYTES), true);
    } else {
      this.state = PlaybackState.Playing;
      this.drainLatest();
    }
  }

  private drainLatest(): void {
    const next = this.pending;
    this.pending = null;
    if (!next) return;
    const age = Date.now() - this.pendingAt;
    if (age >= 0 && age <= 25) this.submit(next);
  }

  private submit(bytes: Uint8Array, verifying: boolean = false): void {
    if (!this.iso || this.closed) return;
    // Cap USB work at four 10 ms writes. Keep only the newest unsent batch.
    if (this.ready && !verifying && (this.state !== PlaybackState.Playing || this.timers.size >= 4)) {
      this.pendingAt = Date.now();
      this.pending = bytes;
      return;
    }
    const id = ++this.seq;
    this.timers.set(id, setTimeout(() => this.fail(id, '超时 320ms'), 320));
    this.iso.submitPlayback(id, bytes, (ok: boolean, rejected?: boolean) => {
      const timer = this.timers.get(id);
      if (timer === undefined || this.closed) return;
      clearTimeout(timer);
      this.timers.delete(id);
      if (!ok && (!rejected || !this.ready || verifying)) {
        this.fail(id, '分包写入失败');
        return;
      }
      if (rejected && this.state !== PlaybackState.Draining) {
        this.state = PlaybackState.Draining;
        this.pending = null;
        this.used = 0;
        this.buffer.fill(0);
        clearTimeout(this.tail);
        this.warnUsbRoute();
      }
      // No new hardware work until every old callback has returned. Timers
      // still fail closed if a removal suppresses a callback.
      if (this.state === PlaybackState.Draining) {
        if (this.timers.size === 0) {
          this.checkEndpoint(true);
        }
        return;
      }
      if (this.probe) {
        this.probe(true);
        this.probe = null;
      }
      if (verifying) this.state = PlaybackState.Playing;
      this.drainLatest();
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
    if (this.state === PlaybackState.Unchecked && data.byteLength > 0) {
      // Start the query while the two 5 ms halves are being assembled.
      this.checkEndpoint(false);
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
    // Silent PCM may still be flowing. Release only the HID mode in that case:
    // clearing the queue here would discard a half batch or a pending write.
    const lastActive = sequence;
    this.idle = setTimeout(() => {
      if (lastActive === this.last) this.silence();
      else this.onMode(false);
    }, (flags & Ds5Pcm.END) ? 35 : 80);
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
    clearTimeout(this.checkTimer);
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
