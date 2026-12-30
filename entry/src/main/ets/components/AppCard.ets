/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { BoxArtCache } from '../service/BoxArtCache';
import { ObservableApp } from '../viewmodel/AppViewModel';
import { AppColors, AppSizes, AppSpacing } from '../common/Theme';
import { LengthMetrics, ColorMetrics } from '@kit.ArkUI';

// 应用卡片尺寸常量
const CARD_WIDTH = 160;
const CARD_ICON_HEIGHT = 120;
const CARD_TITLE_HEIGHT = 40;

// Orientation follows the page, but the scroll area must fit both rows.
export function appGridRows(width: number, height: number, count: number, gridHeight: number): number {
  const twoRows = 2 * (CARD_ICON_HEIGHT + CARD_TITLE_HEIGHT) + AppSpacing.Medium +
    AppSpacing.Small + AppSpacing.XLarge;
  return width > 0 && height >= width && count > 5 && gridHeight >= twoRows ? 2 : 1;
}

// Allow up to 12% total cropping on one axis, including 5:4 and 3:2. Other artwork
// keeps its original framing over a blurred backdrop from the same file.
export function needsBoxArtBackdrop(width: number, height: number): boolean {
  if (width <= 0 || height <= 0) return false;
  const scaledWidth = width * CARD_ICON_HEIGHT;
  const scaledHeight = height * CARD_WIDTH;
  return Math.min(scaledWidth, scaledHeight) * 100 < Math.max(scaledWidth, scaledHeight) * 88;
}

/**
 * 应用卡片组件 - 简洁现代风格
 */
@Component
export struct AppCard {
  @ObjectLink @Watch('onAppChanged') app: ObservableApp;
  onTap: () => void = () => {};
  onLongPress: () => void = () => {};
  onSelect: () => void = () => {}; // 选中回调（用于更新背景图）

  @State private isPressed: boolean = false;
  @State private isFocused: boolean = false;
  @State private imageLoadFailed: boolean = false;
  @State private useBackdrop: boolean = false;
  @State private backdropPath: string = '';
  private visible: boolean = false;
  private lastIconPath: string = '';

  aboutToAppear(): void {
    this.lastIconPath = this.app.localIconPath;
  }

  /**
   * 卡片实例在刷新时会被复用（ForEach key 只含 id），
   * 图标路径换了就清掉上一次的加载失败标记，否则会一直显示占位图。
   */
  private onAppChanged(): void {
    if (this.app.localIconPath !== this.lastIconPath) {
      this.lastIconPath = this.app.localIconPath;
      this.imageLoadFailed = false;
      this.useBackdrop = false;
      this.backdropPath = '';
    }
  }

  private requestBackdrop(): void {
    const path = this.app.localIconPath;
    if (!this.visible || !this.useBackdrop || !path) return;
    // The cache coalesces in-flight work. Recheck even unchanged paths on re-entry.
    BoxArtCache.get(path).then((cached: string) => {
      if (this.visible && this.useBackdrop && path === this.app.localIconPath) this.backdropPath = cached;
    });
  }

  aboutToDisappear(): void {
    this.visible = false;
  }

  @Builder
  private BoxArt(path: string) {
    Stack() {
      if (this.backdropPath) {
        Image('file://' + this.backdropPath)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .interpolation(ImageInterpolation.Medium)
          .opacity(0.65)
          .draggable(false)
          .hitTestBehavior(HitTestMode.None)
      }
      Image('file://' + path)
        .width('100%')
        .height('100%')
        .objectFit(this.useBackdrop ? ImageFit.Contain : ImageFit.Cover)
        .draggable(false)
        .onComplete(event => {
          if (event && path === this.app.localIconPath && event.width > 0 && event.height > 0) {
            this.useBackdrop = needsBoxArtBackdrop(event.width, event.height);
            this.requestBackdrop();
          }
        })
        .onError(() => {
          if (path === this.app.localIconPath) this.imageLoadFailed = true;
        })
    }
    .width('100%')
    .height(CARD_ICON_HEIGHT)
    .backgroundColor(this.useBackdrop ? '#101620' : AppColors.SurfaceDark)
    .borderRadius({ topLeft: AppSizes.RadiusMedium, topRight: AppSizes.RadiusMedium })
    .clip(true)
  }

  build() {
    Column() {
      // 图标区域
      if (this.app.localIconPath && !this.imageLoadFailed) {
        this.BoxArt(this.app.localIconPath)
      } else if (!this.app.iconLoaded && this.app.iconUrl) {
        Column() {
          LoadingProgress()
            .width(32)
            .height(32)
            .color(AppColors.TextSecondary)
        }
        .width('100%')
        .height(CARD_ICON_HEIGHT)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(AppColors.SurfaceDark)
        .borderRadius({ topLeft: AppSizes.RadiusMedium, topRight: AppSizes.RadiusMedium })
      } else {
        Column() {
          SymbolGlyph($r('sys.symbol.gamecontroller_fill'))
            .fontSize(48)
            .fontColor([AppColors.TextSecondary])
        }
        .width('100%')
        .height(CARD_ICON_HEIGHT)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(AppColors.SurfaceDark)
        .borderRadius({ topLeft: AppSizes.RadiusMedium, topRight: AppSizes.RadiusMedium })
      }

      // 状态放在名称栏，避免遮挡海报标题。
      Row({ space: 4 }) {
        Text(this.app.name)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(AppColors.TextPrimary)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .lineHeight(16)
          .layoutWeight(1)
        if (this.app.isRunning) {
          Text('运行中')
            .fontSize(10)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColors.TextPrimary)
            .padding({ left: 6, right: 6, top: 3, bottom: 3 })
            .backgroundColor('#304CAF50')
            .borderRadius(10)
        }
      }
      .width('100%')
      .height(CARD_TITLE_HEIGHT)
      .padding({ left: 6, right: 6, top: 4, bottom: 4 })
    }
    .width(CARD_WIDTH)
    .onVisibleAreaChange([0], (visible: boolean) => {
      this.visible = visible;
      if (visible) this.requestBackdrop();
    })
    .backgroundColor(AppColors.CardBackground)
    .borderRadius(AppSizes.RadiusMedium)
    .borderWidth(this.app.isRunning ? 2 : 1)
    .borderColor(this.app.isRunning ? AppColors.Online : AppColors.CardBorder)
    .shadow({
      radius: this.isFocused ? 16 : 8,
      color: this.app.isRunning ? 'rgba(74, 222, 128, 0.25)' : 'rgba(0, 0, 0, 0.3)',
      offsetX: 0,
      offsetY: this.isFocused ? 8 : 4
    })
    .clip(true)
    // 缩放：按下时缩小，焦点时放大，其他正常
    .scale({
      x: this.isPressed ? 0.96 : (this.isFocused ? 1.05 : 1),
      y: this.isPressed ? 0.96 : (this.isFocused ? 1.05 : 1)
    })
    .animation({ duration: 150, curve: Curve.EaseOut })
    .focusable(true)
    .focusBox({
      margin: LengthMetrics.vp(2),
      strokeColor: ColorMetrics.rgba(74, 222, 128, 1),
      strokeWidth: LengthMetrics.vp(2)
    })
    .onFocus(() => {
      this.isFocused = true;
      this.onSelect();
    })
    .onBlur(() => {
      this.isFocused = false;
    })
    .onKeyEvent((event: KeyEvent) => {
      if (event.type === KeyType.Down) {
        // 确认键
        if (event.keyCode === 2054 || event.keyCode === 2050) {
          this.onTap();
          return true;
        }
        // 菜单键
        if (event.keyCode === 2051) {
          this.onLongPress();
          return true;
        }
      }
      return false;
    })
    .onClick(() => {
      this.onSelect();
      this.onTap();
    })
    .gesture(
      LongPressGesture({ duration: 500 })
        .onAction(() => {
          this.onSelect();
          this.onLongPress();
        })
    )
    .onTouch((event: TouchEvent) => {
      this.isPressed = (event.type === TouchType.Down);
    })
  }
}
