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
 * PC 列表页面对话框组件
 *
 * 包含:
 * - PIN 码配对对话框
 * - 关于对话框
 */
import { APP_NAME } from '../../common/AppBrand';
import { common, bundleManager, Want } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { AppColors, AppSizes, AppSpacing, AppAnimation } from '../../common/Theme';
import { UI } from '../../common/UI';
import { ToastQueue } from '../../utils/ToastQueue';
import { Str } from '../../common/Str';

const GITHUB_URL = 'https://github.com/AlkaidLab/moonlight-harmony';
const QQ_GROUP_NUMBER = '103206957';

/**
 * PIN 码对话框
 */
@Component
export struct PinDialogView {
  @Prop pin: string = '';
  @Prop computerName: string = '';
  onClose: () => void = () => {};

  build() {
    Stack() {
      // 背景遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#66000000')
        .onClick(() => { this.onClose(); })

      // 对话框
      Column() {
        Text(Str.get($r('app.string.main_pin_title')))
          .fontSize(AppSizes.FontHeadline)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
          .margin({ bottom: AppSpacing.Medium })

        Text(Str.get($r('app.string.main_pin_msg'), this.computerName))
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .textAlign(TextAlign.Center)
          .margin({ bottom: AppSpacing.Large })

        // PIN 码显示
        Row() {
          ForEach(this.pin.split(''), (digit: string) => {
            Text(digit)
              .fontSize(36)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColors.Primary)
              .width(56)
              .height(72)
              .textAlign(TextAlign.Center)
              .backgroundColor(AppColors.PrimaryGlow)
              .borderRadius(AppSizes.RadiusMedium)
          })
        }
        .justifyContent(FlexAlign.SpaceEvenly)
        .width('100%')
        .margin({ bottom: AppSpacing.XLarge })

        Text(Str.get($r('app.string.main_pin_waiting')))
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.TextSecondary)

        Button(Str.get($r('app.string.main_cancel')))
          .width('100%')
          .height(44)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .backgroundColor(Color.Transparent)
          .margin({ top: AppSpacing.Large })
          .onClick(() => { this.onClose(); })
      }
      .width('85%')
      .padding(AppSpacing.XLarge)
      .backgroundColor(AppColors.Surface)
      .borderRadius(AppSizes.RadiusXLarge)
    }
    .width('100%')
    .height('100%')
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })))
  }
}

/**
 * 关于对话框
 */
@Component
export struct AboutDialogView {
  onClose: () => void = () => {};

  build() {
    Stack() {
      // 背景遮罩
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#66000000')
        .onClick(() => { this.onClose(); })

      // 对话框
      Column() {
        Image($r('app.media.app_icon'))
          .width(80)
          .height(80)
          .borderRadius(16)
          .objectFit(ImageFit.Cover)
          .margin({ bottom: AppSpacing.Medium })

        Text(APP_NAME)
          .fontSize(AppSizes.FontLargeTitle)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.Primary)
          .margin({ bottom: AppSpacing.Small })

        Text(AboutDialogView.getVersionInfo())
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .margin({ bottom: AppSpacing.Large })

        Text(Str.get($r('app.string.main_about_desc')))
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .textAlign(TextAlign.Center)
          .margin({ bottom: AppSpacing.Small })

        Text(Str.get($r('app.string.main_about_support')))
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.TextTertiary)
          .textAlign(TextAlign.Center)
          .margin({ bottom: AppSpacing.XLarge })

        // 按钮组
        Row() {
          Button('GitHub')
            .height(40)
            .fontSize(AppSizes.FontBody)
            .fontColor(Color.White)
            .backgroundColor('#24292e')
            .borderRadius(AppSizes.RadiusMedium)
            .layoutWeight(1)
            .onClick(() => { AboutDialogView.openUrl(GITHUB_URL); })

          Button(Str.get($r('app.string.main_copy_qq')))
            .height(40)
            .fontSize(AppSizes.FontBody)
            .fontColor(Color.White)
            .backgroundColor('#12B7F5')
            .borderRadius(AppSizes.RadiusMedium)
            .layoutWeight(1)
            .margin({ left: AppSpacing.Medium })
            .onClick(() => { AboutDialogView.copyQQGroupNumber(); })
        }
        .width('100%')
        .margin({ bottom: AppSpacing.Medium })

        Button(Str.get($r('app.string.main_close')))
          .width('100%')
          .height(44)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .backgroundColor(Color.Transparent)
          .onClick(() => { this.onClose(); })
      }
      .width('85%')
      .padding(AppSpacing.XLarge)
      .backgroundColor(AppColors.Surface)
      .borderRadius(AppSizes.RadiusXLarge)
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })))
  }

  static getVersionInfo(): string {
    try {
      const bundleInfo = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      return Str.get($r('app.string.main_version'), bundleInfo.versionName, bundleInfo.versionCode);
    } catch (_e) {
      return Str.get($r('app.string.main_version_unknown'));
    }
  }

  static openUrl(url: string): void {
    try {
      // getContext 已废弃；静态方法内无法用 this.getUIContext()，改用全局 UIContext 载体
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      const want: Want = { action: 'ohos.want.action.viewData', uri: url };
      context.startAbility(want);
    } catch (_e) {
      ToastQueue.show({ message: Str.get($r('app.string.main_open_link_failed')) });
    }
  }

  static copyQQGroupNumber(): void {
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, QQ_GROUP_NUMBER);
      pasteboard.getSystemPasteboard().setDataSync(pasteData);
      ToastQueue.show({ message: Str.get($r('app.string.main_qq_copied'), QQ_GROUP_NUMBER) });
    } catch (_e) {
      // 复制失败降级提示，便于用户手动记录群号
      ToastQueue.show({ message: Str.get($r('app.string.main_qq_copy_failed'), QQ_GROUP_NUMBER) });
    }
  }
}
