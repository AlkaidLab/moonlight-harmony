/** 每行只使用同一次系统读数，不套用串流上报的校验阈值、档位或手动覆盖。 */
export class BrightnessReading {
  time: number = Date.now();
  position: number = -1;
  sdr: number = 0;
  current: number = 0;
  max: number = 0;
  currentNits: number = 0;
  peak: number = 0;

  constructor(sdr: number, current: number, max: number, position?: number) {
    this.sdr = sdr;
    this.current = current;
    this.max = max;
    this.currentNits = sdr * current;
    this.peak = sdr * max;
    if (position !== undefined && position >= 0 && position <= 1) this.position = position;
  }
}

export class BrightnessTrace {
  displayId: number = -1;
  count: number = 0;
  low: number = 0;
  high: number = 0;
  last: BrightnessReading | null = null;
  // 4 Hz × 10 分钟。长时间串流仍保留全程极值，导出最近的样本。
  private rows: BrightnessReading[] = [];
  private readonly capacity: number = 2400;

  add(id: number, row: BrightnessReading): boolean {
    if (!(row.sdr > 0 && row.currentNits > 0 && row.peak > 0) ||
      !Number.isFinite(row.sdr) || !Number.isFinite(row.currentNits) || !Number.isFinite(row.peak)) return false;
    if (this.displayId !== id) {
      this.displayId = id;
      this.count = 0;
      this.rows = [];
    }
    this.low = this.count === 0 ? row.peak : Math.min(this.low, row.peak);
    this.high = this.count === 0 ? row.peak : Math.max(this.high, row.peak);
    this.rows[this.count % this.capacity] = row;
    this.last = row;
    this.count++;
    return true;
  }

  range(): string {
    if (this.count === 0) return '—';
    return `${this.low.toFixed(1)}–${this.high.toFixed(1)} nit · ${((this.high / this.low - 1) * 100).toFixed(1)}%`;
  }

  csv(): string {
    const lines: string[] = ['time_ms,displayId,brightnessPosition,sdrNits,currentHeadroom,maxHeadroom,sdrXCurrent,sdrXMax'];
    for (let i = Math.max(0, this.count - this.capacity); i < this.count; i++) {
      const r = this.rows[i % this.capacity];
      const position = r.position < 0 ? '' : r.position.toString();
      lines.push(`${r.time},${this.displayId},${position},${r.sdr},${r.current},${r.max},${r.currentNits},${r.peak}`);
    }
    return lines.join('\n');
  }
}
