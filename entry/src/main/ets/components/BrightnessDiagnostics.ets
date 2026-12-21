import { display, window } from '@kit.ArkUI';
import { pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { AppColors } from '../common/Theme';
import { BrightnessReading, BrightnessTrace } from '../service/streaming/BrightnessTrace';
import { ToastQueue } from '../utils/ToastQueue';

let lastStream: BrightnessTrace | null = null;

@Component
export struct BrightnessDiagnostics {
  compact: boolean = false;
  boostEnabled: boolean = false;
  private trace: BrightnessTrace = new BrightnessTrace();
  private timer: number = -1;
  private generation: number = 0;
  @State private reading: BrightnessReading | null = null;
  @State private rangeText: string = '—';
  @State private count: number = 0;
  @State private screenId: number = -1;
  @State private error: string = '';
  @State private archived: boolean = false;

  aboutToAppear(): void {
    this.start();
  }

  aboutToDisappear(): void {
    this.stop();
  }

  private stop(): void {
    this.generation++;
    if (this.timer >= 0) clearInterval(this.timer);
    this.timer = -1;
  }

  private async start(): Promise<void> {
    this.stop();
    const generation = this.generation;
    if (deviceInfo.sdkApiVersion < 22) {
      this.error = '需要支持亮度查询的系统（API 22+）';
      return;
    }
    try {
      const win = await window.getLastWindow(this.getUIContext().getHostContext()!);
      if (this.generation !== generation) return;
      this.sample(win);
      this.timer = setInterval(() => this.sample(win), 250);
    } catch (_) {
      if (this.generation === generation) this.error = '无法获取当前窗口';
    }
  }

  private sample(win: window.Window): void {
    try {
      const id = win.getWindowProperties().displayId ?? display.getDefaultDisplaySync().id;
      const info = display.getBrightnessInfo(id);
      const row = new BrightnessReading(info.sdrNits, info.currentHeadroom, info.maxHeadroom, info.brightnessPosition);
      if (!this.trace.add(id, row)) {
        this.error = '屏幕亮度读数无效';
        return;
      }
      if (this.compact) lastStream = this.trace;
      this.error = '';
      this.refresh();
    } catch (_) {
      this.error = '当前屏幕暂时无法提供亮度信息';
    }
  }

  private switchTrace(archived: boolean): void {
    this.stop();
    this.archived = archived;
    this.error = '';
    this.trace = archived && lastStream ? lastStream : new BrightnessTrace();
    this.refresh();
    if (!archived) this.start();
  }

  private refresh(): void {
    this.reading = this.trace.last;
    this.rangeText = this.trace.range();
    this.count = this.trace.count;
    this.screenId = this.trace.displayId;
  }

  private copy(): void {
    try {
      pasteboard.getSystemPasteboard().setDataSync(
        pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.trace.csv()));
      ToastQueue.show({ message: '已复制亮度记录（CSV）', duration: 1500 });
    } catch (_) {
      ToastQueue.show({ message: '复制失败', duration: 1500 });
    }
  }

  private positionText(): string {
    return this.reading && this.reading.position >= 0 ? (this.reading.position * 100).toFixed(0) + '%' : '—';
  }

  @Builder
  Metric(label: string, value: string) {
    Row() {
      Text(label).fontSize(13).fontColor(AppColors.TextSecondary).layoutWeight(1)
      Text(value).fontSize(15).fontWeight(FontWeight.Medium)
        .fontColor(AppColors.TextPrimary)
    }.width('100%')
  }

  @Builder
  Overlay() {
    Column({ space: 3 }) {
      if (this.boostEnabled) {
        Text('已开启本机 HDR 屏幕增亮').fontSize(11).fontColor('#FFDA88')
      }
      if (this.error) {
        Text(this.error).fontSize(11).fontColor(Color.White)
      } else if (this.reading) {
        Text(`亮度条 ${this.positionText()}   SDR ${this.reading.sdr.toFixed(1)} nit`)
          .fontSize(11).fontColor(Color.White)
        Text(`当前 ×${this.reading.current.toFixed(3)}   ${this.reading.currentNits.toFixed(1)} nit`)
          .fontSize(11).fontColor(Color.White)
        Text(`最大 ×${this.reading.max.toFixed(3)}   ${this.reading.peak.toFixed(1)} nit`)
          .fontSize(12).fontWeight(FontWeight.Bold).fontColor('#71F1DA')
        Text(this.rangeText).fontSize(10).fontColor('#DEFFFFFF')
      }
    }
    .alignItems(HorizontalAlign.Start)
    .backgroundColor('#CC10171D').borderRadius(9).padding(9)
  }

  @Builder
  Detail() {
    Scroll() {
      Column({ space: 16 }) {
        if (lastStream) {
          Row({ space: 10 }) {
            Button('实时采样').layoutWeight(1).fontSize(14)
              .backgroundColor(this.archived ? AppColors.CardBackground : AppColors.Primary)
              .fontColor(this.archived ? AppColors.TextPrimary : AppColors.TextOnPrimary)
              .onClick(() => { if (this.archived) this.switchTrace(false); })
            Button('最近串流').layoutWeight(1).fontSize(14)
              .backgroundColor(this.archived ? AppColors.Primary : AppColors.CardBackground)
              .fontColor(this.archived ? AppColors.TextOnPrimary : AppColors.TextPrimary)
              .onClick(() => { if (!this.archived) this.switchTrace(true); })
          }.width('100%')
        }
        if (this.error) {
          Text(this.error).fontSize(14).fontColor(AppColors.TextSecondary)
        } else if (this.reading) {
          Column({ space: 8 }) {
            Text(this.archived ? '串流最后一次采样 · SDR × 最大余量' : 'SDR × 最大余量')
              .fontSize(14).fontColor(AppColors.TextSecondary)
            Text(this.reading.peak.toFixed(1) + ' nit').fontSize(34).fontWeight(FontWeight.Bold).fontColor(AppColors.Primary)
            Text('最低–最高 · 波动幅度').fontSize(12).fontColor(AppColors.TextSecondary)
            Text(this.rangeText).fontSize(16).fontColor(AppColors.TextPrimary)
          }.width('100%').padding(16).backgroundColor(AppColors.CardBackground).borderRadius(16)
          Column({ space: 14 }) {
            this.Metric('亮度条位置', this.positionText())
            this.Metric('SDR 亮度', this.reading.sdr.toFixed(2) + ' nit')
            this.Metric('当前余量', '× ' + this.reading.current.toFixed(4))
            this.Metric('最大余量', '× ' + this.reading.max.toFixed(4))
            this.Metric('SDR × 当前余量', this.reading.currentNits.toFixed(1) + ' nit')
            this.Metric('屏幕 ' + this.screenId.toString(), this.count.toString() + ' 次采样')
          }.width('100%').padding(16).backgroundColor(AppColors.CardBackground).borderRadius(16)
        }
        Row({ space: 12 }) {
          if (!this.archived) {
            Button('重新采样').layoutWeight(1).fontSize(14).onClick(() => this.switchTrace(false))
          }
          Button('复制 CSV').layoutWeight(1).fontSize(14).enabled(this.count > 0).onClick(() => this.copy())
        }.width('100%')
        Text('建议先关闭自动亮度和「本机 HDR 屏幕增亮」，再拖动系统亮度条，每档停留几秒。波动幅度为最高值相对最低值的增幅。亮度条位置需 API 26 支持，未提供时显示 —。')
          .fontSize(13).lineHeight(20).fontColor(AppColors.TextSecondary)
        Text('串流时可在游戏菜单打开「亮度诊断」。每秒约采样 4 次，CSV 保留最近 2400 条。记录仅在内存中保存，乘积用于对比，不能直接认定为面板峰值。')
          .fontSize(13).lineHeight(20).fontColor(AppColors.TextSecondary)
      }.width('100%').padding({ left: 20, right: 20, top: 12, bottom: 32 })
    }.width('100%').height('100%').align(Alignment.Top)
  }

  build() {
    if (this.compact) {
      this.Overlay()
    } else {
      this.Detail()
    }
  }
}
