import { display, window } from '@kit.ArkUI';
import { pasteboard, deviceInfo } from '@kit.BasicServicesKit';
import { AppColors } from '../common/Theme';
import { Str } from '../common/Str';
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
      this.error = Str.get($r('app.string.stream_brightness_need_api22'));
      return;
    }
    try {
      const win = await window.getLastWindow(this.getUIContext().getHostContext()!);
      if (this.generation !== generation) return;
      this.sample(win);
      this.timer = setInterval(() => this.sample(win), 250);
    } catch (_) {
      if (this.generation === generation) this.error = Str.get($r('app.string.stream_brightness_no_window'));
    }
  }

  private sample(win: window.Window): void {
    try {
      const id = win.getWindowProperties().displayId ?? display.getDefaultDisplaySync().id;
      const info = display.getBrightnessInfo(id);
      const row = new BrightnessReading(info.sdrNits, info.currentHeadroom, info.maxHeadroom, info.brightnessPosition);
      if (!this.trace.add(id, row)) {
        this.error = Str.get($r('app.string.stream_brightness_invalid'));
        return;
      }
      if (this.compact) lastStream = this.trace;
      this.error = '';
      this.refresh();
    } catch (_) {
      this.error = Str.get($r('app.string.stream_brightness_unavailable'));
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
      ToastQueue.show({ message: Str.get($r('app.string.stream_brightness_copied')), duration: 1500 });
    } catch (_) {
      ToastQueue.show({ message: Str.get($r('app.string.stream_brightness_copy_failed')), duration: 1500 });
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
        Text(Str.get($r('app.string.stream_brightness_boost_on'))).fontSize(11).fontColor('#FFDA88')
      }
      if (this.error) {
        Text(this.error).fontSize(11).fontColor(Color.White)
      } else if (this.reading) {
        Text(Str.get($r('app.string.stream_brightness_overlay_slider'), this.positionText(), this.reading.sdr.toFixed(1)))
          .fontSize(11).fontColor(Color.White)
        Text(Str.get($r('app.string.stream_brightness_overlay_current'), this.reading.current.toFixed(3), this.reading.currentNits.toFixed(1)))
          .fontSize(11).fontColor(Color.White)
        Text(Str.get($r('app.string.stream_brightness_overlay_max'), this.reading.max.toFixed(3), this.reading.peak.toFixed(1)))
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
            Button(Str.get($r('app.string.stream_brightness_live'))).layoutWeight(1).fontSize(14)
              .backgroundColor(this.archived ? AppColors.CardBackground : AppColors.Primary)
              .fontColor(this.archived ? AppColors.TextPrimary : AppColors.TextOnPrimary)
              .onClick(() => { if (this.archived) this.switchTrace(false); })
            Button(Str.get($r('app.string.stream_brightness_last_stream'))).layoutWeight(1).fontSize(14)
              .backgroundColor(this.archived ? AppColors.Primary : AppColors.CardBackground)
              .fontColor(this.archived ? AppColors.TextOnPrimary : AppColors.TextPrimary)
              .onClick(() => { if (!this.archived) this.switchTrace(true); })
          }.width('100%')
        }
        if (this.error) {
          Text(this.error).fontSize(14).fontColor(AppColors.TextSecondary)
        } else if (this.reading) {
          Column({ space: 8 }) {
            Text(this.archived
              ? Str.get($r('app.string.stream_brightness_archived_peak'))
              : Str.get($r('app.string.stream_brightness_live_peak')))
              .fontSize(14).fontColor(AppColors.TextSecondary)
            Text(this.reading.peak.toFixed(1) + ' nit').fontSize(34).fontWeight(FontWeight.Bold).fontColor(AppColors.Primary)
            Text(Str.get($r('app.string.stream_brightness_range_label'))).fontSize(12).fontColor(AppColors.TextSecondary)
            Text(this.rangeText).fontSize(16).fontColor(AppColors.TextPrimary)
          }.width('100%').padding(16).backgroundColor(AppColors.CardBackground).borderRadius(16)
          Column({ space: 14 }) {
            this.Metric(Str.get($r('app.string.stream_brightness_slider_pos')), this.positionText())
            this.Metric(Str.get($r('app.string.stream_brightness_sdr')), this.reading.sdr.toFixed(2) + ' nit')
            this.Metric(Str.get($r('app.string.stream_brightness_cur_headroom')), '× ' + this.reading.current.toFixed(4))
            this.Metric(Str.get($r('app.string.stream_brightness_max_headroom')), '× ' + this.reading.max.toFixed(4))
            this.Metric(Str.get($r('app.string.stream_brightness_sdr_x_cur')), this.reading.currentNits.toFixed(1) + ' nit')
            this.Metric(Str.get($r('app.string.stream_brightness_screen'), this.screenId), Str.get($r('app.string.stream_brightness_samples'), this.count))
          }.width('100%').padding(16).backgroundColor(AppColors.CardBackground).borderRadius(16)
        }
        Row({ space: 12 }) {
          if (!this.archived) {
            Button(Str.get($r('app.string.stream_brightness_resample'))).layoutWeight(1).fontSize(14).onClick(() => this.switchTrace(false))
          }
          Button(Str.get($r('app.string.stream_brightness_copy_csv'))).layoutWeight(1).fontSize(14).enabled(this.count > 0).onClick(() => this.copy())
        }.width('100%')
        Text(Str.get($r('app.string.stream_brightness_tip1')))
          .fontSize(13).lineHeight(20).fontColor(AppColors.TextSecondary)
        Text(Str.get($r('app.string.stream_brightness_tip2')))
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
