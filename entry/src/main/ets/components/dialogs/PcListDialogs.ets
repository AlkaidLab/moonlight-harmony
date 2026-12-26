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
import { BILIBILI, DOUYIN, HEYBOX, XIAOHONGSHU, openSocialLink } from '../../utils/SocialLink';
import { DIALOG_CLOSE_BUTTON_SIZE, DialogCloseButton } from './DialogCloseButton';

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

const ABOUT_DIALOG_WIDTH = '90%';
const ABOUT_DIALOG_MAX_WIDTH = 420;
const ABOUT_DIALOG_MAX_HEIGHT = '70%';
const ABOUT_HEADER_TOP = 20;
const ABOUT_HEADER_BOTTOM = AppSpacing.Medium;
const ABOUT_HEADER_HEIGHT = ABOUT_HEADER_TOP + DIALOG_CLOSE_BUTTON_SIZE + ABOUT_HEADER_BOTTOM;
const ABOUT_CONTENT_MAX_HEIGHT = `calc(${ABOUT_DIALOG_MAX_HEIGHT} - ${ABOUT_HEADER_HEIGHT}vp)`;

const TILE_SIZE = AppSizes.ButtonMedium;
const TILE_RADIUS = 13;
const TILE_GLYPH_SIZE = 26;
const BILIBILI_COLOR = '#FB7299';

@CustomDialog
export struct AboutDialogView {
  controller: CustomDialogController;

  build() {
    Column() {
      // 标题栏（左侧标题 + 右上角关闭按钮）
      Row() {
        Text(Str.get($r('app.string.main_about_title')))
          .fontSize(AppSizes.FontHeadline)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)

        Blank()

        DialogCloseButton({
          onTap: () => { this.controller.close(); }
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .padding({ left: AppSpacing.XLarge, right: AppSpacing.XLarge, top: ABOUT_HEADER_TOP, bottom: ABOUT_HEADER_BOTTOM })

      // 内容（可滚动，矮窗口 / 分屏下也能访问全部入口）
      Scroll() {
        Column() {
          Image($r('app.media.app_icon'))
            .width(AppSizes.AvatarXLarge)
            .height(AppSizes.AvatarXLarge)
            .borderRadius(AppSizes.RadiusXLarge)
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
            .margin({ bottom: AppSpacing.Large })

          // 官方社媒入口
          this.SectionHeader(Str.get($r('app.string.main_about_follow_us')))

          Row() {
            this.IconTile($r('app.media.ic_social_bilibili'), Str.get($r('app.string.main_social_bilibili')),
              () => { openSocialLink(BILIBILI); }, BILIBILI_COLOR)
            this.IconTile($r('app.media.ic_social_xiaohongshu'), Str.get($r('app.string.main_social_xiaohongshu')),
              () => { openSocialLink(XIAOHONGSHU); })
            this.IconTile($r('app.media.ic_social_douyin'), Str.get($r('app.string.main_social_douyin')),
              () => { openSocialLink(DOUYIN); })
            this.IconTile($r('app.media.ic_social_heybox'), Str.get($r('app.string.main_social_heybox')),
              () => { openSocialLink(HEYBOX); })
          }
          .width('100%')
          .justifyContent(FlexAlign.SpaceBetween)
          .alignItems(VerticalAlign.Top)
          .padding({ left: AppSpacing.Small, right: AppSpacing.Small })
          .margin({ bottom: AppSpacing.Large })

          // 社区入口
          this.SectionHeader(Str.get($r('app.string.main_about_contact_us')))

          Row({ space: AppSpacing.XXXLarge }) {
            this.IconTile($r('app.media.ic_social_github'), 'GitHub',
              () => { AboutDialogView.openUrl(GITHUB_URL); })
            this.IconTile($r('app.media.ic_social_qq'), Str.get($r('app.string.main_social_qq_group')),
              () => { AboutDialogView.copyQQGroupNumber(); })
          }
        }
        .width('100%')
        .padding({ left: AppSpacing.XLarge, right: AppSpacing.XLarge, bottom: AppSpacing.XLarge })
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .constraintSize({ maxHeight: ABOUT_CONTENT_MAX_HEIGHT })
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width(ABOUT_DIALOG_WIDTH)
    .constraintSize({ maxWidth: ABOUT_DIALOG_MAX_WIDTH })
    .backgroundColor(AppColors.Background)
    .borderRadius(32)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })))
  }

  @Builder
  SectionHeader(title: string) {
    Row({ space: AppSpacing.Medium }) {
      Divider()
        .strokeWidth(1)
        .color(AppColors.Divider)
        .layoutWeight(1)

      Text(title)
        .fontSize(AppSizes.FontCaption)
        .fontColor(AppColors.TextTertiary)

      Divider()
        .strokeWidth(1)
        .color(AppColors.Divider)
        .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .margin({ bottom: AppSpacing.Medium })
  }

  @Builder
  IconTile(icon: Resource, label: string, action: () => void, glyphBackground?: string) {
    Column() {
      if (glyphBackground) {
        Stack() {
          Image(icon)
            .width(TILE_GLYPH_SIZE)
            .height(TILE_GLYPH_SIZE)
        }
        .width(TILE_SIZE)
        .height(TILE_SIZE)
        .borderRadius(TILE_RADIUS)
        .backgroundColor(glyphBackground)
      } else {
        Image(icon)
          .width(TILE_SIZE)
          .height(TILE_SIZE)
          .borderRadius(TILE_RADIUS)
          .objectFit(ImageFit.Cover)
          .border({ width: 1, color: AppColors.CardBorder })
      }

      Text(label)
        .fontSize(AppSizes.FontCaption)
        .fontColor(AppColors.TextSecondary)
        .margin({ top: 6 })
    }
    .onClick(() => action())
  }

  static getVersionInfo(): string {
    try {
      const bundleInfo = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      return Str.get($r('app.string.main_version'), bundleInfo.versionName, bundleInfo.versionCode);
    } catch (_e) {
      return Str.get($r('app.string.main_version_unknown'));
    }
  }

  static async openUrl(url: string): Promise<void> {
    try {
      // getContext 已废弃；静态方法内无法用 this.getUIContext()，改用全局 UIContext 载体
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      const want: Want = { action: 'ohos.want.action.viewData', uri: url };
      await context.startAbility(want);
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
