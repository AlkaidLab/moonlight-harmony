/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

/**
 * PC 列表页面标题栏组件
 */
import { APP_NAME } from '../common/AppBrand';
import { AppColors, AppSizes, AppSpacing } from '../common/Theme';
import { Str } from '../common/Str';

/**
 * 标题栏配置
 */
export interface TitleBarConfig {
  /** 在线设备数量 */
  onlineCount: number;
  /** 总设备数量 */
  totalCount: number;
  /** 是否显示扫码导入入口 */
  showScanImport?: boolean;
  /** 关于按钮点击回调 */
  onAboutClick: () => void;
  /** 扫码导入按钮点击回调 */
  onScanImport: () => void;
  /** 设置按钮点击回调 */
  onSettingsClick: () => void;
}

/**
 * PC 列表标题栏
 */
@Component
export struct PcListTitleBar {
  @StorageProp('topSafeHeight') topSafeHeight: number = 56;  // 动态状态栏安全区高度
  @Prop config: TitleBarConfig = {
    onlineCount: 0,
    totalCount: 0,
    showScanImport: true,
    onAboutClick: () => {},
    onScanImport: () => {},
    onSettingsClick: () => {}
  };

  private deviceSummary(): string {
    return this.config.totalCount > 0
      ? Str.get($r('app.string.main_online_count'), this.config.onlineCount, this.config.totalCount)
      : Str.get($r('app.string.main_app_subtitle'));
  }

  @Builder
  Action(icon: Resource, label: string, action: () => void) {
    Button({ type: ButtonType.Circle }) {
      Image(icon)
        .width(22)
        .height(22)
        .fillColor(AppColors.Primary)
    }
    .width(AppSizes.ButtonMedium)
    .height(AppSizes.ButtonMedium)
    .padding(0)
    .backgroundColor(Color.Transparent)
    .accessibilityText(label)
    .onClick(() => action())
  }

  build() {
    Row({ space: AppSpacing.Small }) {
      Button({ type: ButtonType.Normal }) {
        Row({ space: 10 }) {
          Image($r('app.media.app_icon'))
            .width(44)
            .height(44)
            .borderRadius(AppSizes.RadiusLarge)
            .flexShrink(0)

          Column({ space: 2 }) {
            Text(APP_NAME)
              .fontSize(AppSizes.FontHeadline)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColors.TextPrimary)
              .maxLines(1)
              .minFontSize(AppSizes.FontBody)
              .maxFontSize(AppSizes.FontHeadline)
              .textOverflow({ overflow: TextOverflow.Ellipsis })

            Row({ space: 5 }) {
              if (this.config.totalCount > 0) {
                Circle()
                  .width(6)
                  .height(6)
                  .fill(this.config.onlineCount > 0 ? AppColors.Online : AppColors.Offline)
                  .flexShrink(0)
              }
              // 行内符号与副标题共用基线，半个 em 的间距随字号缩放。
              Text() {
                Span(this.deviceSummary() + '\u2002')
                SymbolSpan($r('sys.symbol.chevron_right'))
                  .fontSize(AppSizes.FontCaption)
                  .fontColor([AppColors.Primary])
              }
              .fontSize(AppSizes.FontCaption)
              .fontColor(AppColors.TextSecondary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              // 窄窗口优先保留开头的在线数和末尾的入口箭头。
              .ellipsisMode(EllipsisMode.CENTER)
              .flexShrink(1)
            }
          }
          .alignItems(HorizontalAlign.Start)
          .flexShrink(1)
        }
      }
      .padding(0)
      .constraintSize({ minHeight: AppSizes.ButtonMedium })
      .backgroundColor(Color.Transparent)
      .borderRadius(AppSizes.RadiusLarge)
      .accessibilityText(Str.get($r('app.string.main_about_accessibility'), APP_NAME, this.deviceSummary()))
      .onClick(() => this.config.onAboutClick())
      .flexShrink(1)

      Blank()
      Row() {
        if (this.config.showScanImport !== false) {
          this.Action($r('app.media.ic_scan'), Str.get($r('app.string.main_scan_import')), () => this.config.onScanImport())
          Divider()
            .vertical(true)
            .height(18)
            .color(AppColors.CardBorder)
        }
        this.Action($r('app.media.ic_settings'), Str.get($r('app.string.settings_title')), () => this.config.onSettingsClick())
      }
      .backgroundColor(AppColors.Surface)
      .borderRadius(24)
      .border({ width: 1, color: AppColors.CardBorder })
      .flexShrink(0)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({
      left: AppSpacing.Large,
      right: AppSpacing.Large,
      top: this.topSafeHeight + AppSpacing.Small,
      bottom: AppSpacing.Large
    })
  }
}
