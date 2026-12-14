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

  build() {
    Row() {
      Column() {
        Row() {
          // 应用图标/Logo - 使用 V+ Logo
          Image($r('app.media.vplus'))
            .width(44)
            .height(44)
            .borderRadius(12)
            .objectFit(ImageFit.Cover)
            .margin({ right: AppSpacing.Medium })
            .flexShrink(0)

          Column() {
            Text('Moonlight V+')
              .fontSize(AppSizes.FontLargeTitle)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColors.Primary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .minFontSize(14)
              .maxFontSize(AppSizes.FontLargeTitle)
              .heightAdaptivePolicy(TextHeightAdaptivePolicy.MIN_FONT_SIZE_FIRST)

            if (this.config.totalCount > 0) {
              Row() {
                Ellipse()
                  .width(6)
                  .height(6)
                  .fill(AppColors.Online)
                  .margin({ right: 6 })
                Text(Str.get($r('app.string.main_online_count'), this.config.onlineCount))
                  .fontSize(AppSizes.FontCaption)
                  .fontColor(AppColors.Online)
                Text(' / ' + Str.get($r('app.string.main_device_count'), this.config.totalCount))
                  .fontSize(AppSizes.FontCaption)
                  .fontColor(AppColors.TextSecondary)
              }
              .margin({ top: 4 })
            }
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ right: AppSpacing.Small })

      // 关于按钮
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.ic_info'))
          .width(AppSizes.IconMedium)
          .height(AppSizes.IconMedium)
          .fillColor(AppColors.Primary)
      }
      .width(44)
      .height(44)
      .backgroundColor(AppColors.Surface)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)
      .flexShrink(0)
      .margin({ right: AppSpacing.Small })
      .onClick(() => {
        this.config.onAboutClick();
      })

      if (this.config.showScanImport !== false) {
        // 扫码导入按钮
        Button({ type: ButtonType.Circle }) {
          Image($r('app.media.ic_scan'))
            .width(AppSizes.IconMedium)
            .height(AppSizes.IconMedium)
            .fillColor(AppColors.Primary)
        }
        .width(44)
        .height(44)
        .backgroundColor(AppColors.Surface)
        .borderWidth(1)
        .borderColor(AppColors.CardBorder)
        .flexShrink(0)
        .margin({ right: AppSpacing.Small })
        .onClick(() => {
          this.config.onScanImport();
        })
      }

      // 设置按钮
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.ic_settings'))
          .width(AppSizes.IconMedium)
          .height(AppSizes.IconMedium)
          .fillColor(AppColors.Primary)
      }
      .width(44)
      .height(44)
      .backgroundColor(AppColors.Surface)
      .borderWidth(1)
      .borderColor(AppColors.CardBorder)
      .flexShrink(0)
      .onClick(() => {
        this.config.onSettingsClick();
      })
    }
    .width('100%')
    .padding({
      left: AppSpacing.Large,
      right: AppSpacing.Large,
      top: this.topSafeHeight,
      bottom: AppSpacing.Large
    })
  }
}
