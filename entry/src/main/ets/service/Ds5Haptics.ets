import { Ds5HapticsIrLaneV2, Ds5HapticsIrV2Frame } from './streaming/MoonBridge';

// Sunshine 发双声道 S16LE，DualSense USB 输出另有两路扬声器声道。
export class Ds5Pcm {
  static readonly RATE = 48000;
  static readonly FRAME_BYTES = 4;
  static readonly PACKETS = 10;
  static readonly PACKET_BYTES = Ds5Pcm.RATE / 1000 * 8;
  static readonly BATCH_BYTES = Ds5Pcm.PACKET_BYTES * Ds5Pcm.PACKETS;
  static readonly DITHER_LSB = 1;
  static readonly START = 1;
  static readonly END = 2;
  static readonly DISCONTINUITY = 4;

  static validSize(bytes: number): boolean {
    return bytes <= Ds5Pcm.RATE / 1000 * Ds5Pcm.PACKETS * Ds5Pcm.FRAME_BYTES &&
      bytes % Ds5Pcm.FRAME_BYTES === 0;
  }
}

export class Ds5IrFlag {
  static readonly DISCONTINUITY = 0x01;
  static readonly STREAM_END = 0x04;
  static readonly SILENT = 0x08;
}

/** ISO 输出中断时，按声道估算能量并转换为现有混音器接收的 IR 帧。 */
export function pcmToIr(slot: number, sequence: number, flags: number, data: ArrayBuffer,
  timestampUs: number): Ds5HapticsIrV2Frame | null {
  if (!Ds5Pcm.validSize(data.byteLength)) return null;
  const samples = new Int16Array(data);
  const count = samples.length / 2;
  const lanes: Ds5HapticsIrLaneV2[] = [];
  let silent = true;
  for (let channel = 0; channel < 2; channel++) {
    let sum = 0;
    let peak = 0;
    let lowEnergy = 0;
    let highEnergy = 0;
    let low = 0;
    let crossings = 0;
    for (let i = channel; i < samples.length; i += 2) {
      const sample = samples[i] / 32768;
      if (i >= 2 && (samples[i - 2] < 0) !== (sample < 0)) crossings++;
      peak = Math.max(peak, Math.abs(sample));
      sum += sample * sample;
      // One-pole 150 Hz crossover at 48 kHz.
      low += 0.01944 * (sample - low);
      lowEnergy += low * low;
      highEnergy += (sample - low) * (sample - low);
    }
    if (peak * 32768 > Ds5Pcm.DITHER_LSB) silent = false;
    const rms = count ? Math.sqrt(sum / count) : 0;
    lanes.push({
      rmsAmplitude: rms, peakAmplitude: peak, transientStrength: Math.max(0, peak - 1.5 * rms),
      lowBandRatio: sum ? lowEnergy / (lowEnergy + highEnergy) : 0,
      zeroCrossingRateHz: count ? crossings * Ds5Pcm.RATE / count : 0
    });
  }
  let irFlags = (flags & (Ds5Pcm.START | Ds5Pcm.DISCONTINUITY)) ? Ds5IrFlag.DISCONTINUITY : 0;
  if (flags & Ds5Pcm.END) irFlags |= Ds5IrFlag.STREAM_END;
  if (silent) irFlags |= Ds5IrFlag.SILENT;
  return {
    controllerNumber: slot, sourceSequenceNumber: sequence, flags: irFlags,
    timestampUs, sourceFrameCount: count, lanes, laneCorrelation: 0
  };
}
