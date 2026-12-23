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
import { display } from '@kit.ArkUI';
import { AppColors, AppSizes, AppSpacing, AppAnimation } from '../../common/Theme';
import { UI } from '../../common/UI';
import { ToastQueue } from '../../utils/ToastQueue';
import { DialogCloseButton } from './DialogCloseButton';

const GITHUB_URL = 'https://github.com/AlkaidLab/moonlight-harmony';
const QQ_GROUP_NUMBER = '103206957';
const BILIBILI_URL = 'https://space.bilibili.com/3747591091129910';
const DOUYIN_URL = 'https://v.douyin.com/75GB72sBSDk/';
const XIAOHONGSHU_URL = 'https://xhslink.com/o/8m101g7DEBE';
const HEYBOX_URL = 'https://www.xiaoheihe.cn/app/user/profile/108712344';
// 社媒 App 的 deep link scheme,仅用于格式有公开实锤的入口(哔哩哔哩)。
// 抖音/小红书的 scheme 格式存在争议(CodeRabbit review:App 启动成功但落错页时
// 无法触发网页回退),改走各自平台短链由平台路由,见 openSocial。
const BILIBILI_APP_URI = 'bilibili://space/3747591091129910';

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
        Text('配对 PIN 码')
          .fontSize(AppSizes.FontHeadline)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
          .margin({ bottom: AppSpacing.Medium })

        Text(`请在 ${this.computerName} 上输入以下 PIN 码：`)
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

        Text('正在等待配对完成...')
          .fontSize(AppSizes.FontCaption)
          .fontColor(AppColors.TextSecondary)

        Button('取消')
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
/** 关于弹窗最大宽度（vp）：与关于卡片视觉规则一致，宽屏不无限拉伸 */
const ABOUT_DIALOG_MAX_WIDTH = 420;

@CustomDialog
export struct AboutDialogView {
  controller: CustomDialogController;
  /** 弹窗宽度：小屏取屏宽 90%，宽屏封顶 420vp。用 display 外部参照计算，
   * 不用 constraintSize——它会改变节点约束解析路径，导致 height('70%') 百分比失效 */
  @State dialogWidth: Length = '90%';

  aboutToAppear(): void {
    try {
      const info = display.getDefaultDisplaySync();
      const widthVp = info.width / info.densityPixels;
      if (widthVp > 0) {
        this.dialogWidth = Math.min(widthVp * 0.9, ABOUT_DIALOG_MAX_WIDTH);
      }
    } catch (err) {
      // 取不到屏幕信息时保持 '90%'
    }
  }

  build() {
    Column() {
      // 标题栏（左侧标题 + 右上角关闭按钮）
      Row() {
        Text('关于我们')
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
      .padding({ left: AppSpacing.XLarge, right: AppSpacing.XLarge, top: 20, bottom: 12 })

      // 内容（可滚动，矮窗口 / 分屏下也能访问全部入口）
      Scroll() {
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

          Text('基于 Moonlight 开源项目独立开发的第三方客户端')
            .fontSize(AppSizes.FontBody)
            .fontColor(AppColors.TextSecondary)
            .textAlign(TextAlign.Center)
            .margin({ bottom: AppSpacing.Small })

          Text('支持 NVIDIA GeForce Experience 和 Sunshine')
            .fontSize(AppSizes.FontCaption)
            .fontColor(AppColors.TextTertiary)
            .textAlign(TextAlign.Center)
            .margin({ bottom: AppSpacing.Large })

          // 官方社媒入口
          this.SectionHeader('关注我们')

          Row() {
            this.GlyphTile($r('app.media.ic_social_bilibili'), '#FB7299', '哔哩哔哩',
              () => { AboutDialogView.openSocial(BILIBILI_APP_URI, BILIBILI_URL); })
            this.IconTile($r('app.media.ic_social_xiaohongshu'), '小红书',
              () => { AboutDialogView.openSocial(null, XIAOHONGSHU_URL); })
            this.IconTile($r('app.media.ic_social_douyin'), '抖音',
              () => { AboutDialogView.openSocial(null, DOUYIN_URL); })
            this.IconTile($r('app.media.ic_social_heybox'), '小黑盒',
              () => { AboutDialogView.openUrl(HEYBOX_URL); })
          }
          .width('100%')
          .justifyContent(FlexAlign.SpaceBetween)
          .alignItems(VerticalAlign.Top)
          .padding({ left: AppSpacing.Small, right: AppSpacing.Small })
          .margin({ bottom: AppSpacing.Large })

          // 社区入口
          this.SectionHeader('联系我们')

          Row({ space: 48 }) {
            this.IconTile($r('app.media.ic_social_github'), 'GitHub',
              () => { AboutDialogView.openUrl(GITHUB_URL); })
            this.IconTile($r('app.media.ic_social_qq'), 'QQ群',
              () => { AboutDialogView.copyQQGroupNumber(); })
          }
        }
        .width('100%')
        .padding({ left: AppSpacing.XLarge, right: AppSpacing.XLarge, bottom: AppSpacing.XLarge })
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width(this.dialogWidth)
    .height('70%')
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
  IconTile(icon: Resource, label: string, action: () => void) {
    Column() {
      Image(icon)
        .width(44)
        .height(44)
        .borderRadius(13)
        .objectFit(ImageFit.Cover)
        .border({ width: 1, color: AppColors.CardBorder })

      Text(label)
        .fontSize(AppSizes.FontCaption)
        .fontColor(AppColors.TextSecondary)
        .margin({ top: 6 })
    }
    .onClick(() => action())
  }

  @Builder
  GlyphTile(icon: Resource, bgColor: string, label: string, action: () => void) {
    Column() {
      Stack() {
        Image(icon)
          .width(26)
          .height(26)
      }
      .width(44)
      .height(44)
      .borderRadius(13)
      .backgroundColor(bgColor)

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
      return `版本 ${bundleInfo.versionName} (Build ${bundleInfo.versionCode})`;
    } catch (_e) {
      return '版本未知';
    }
  }

  /**
   * 打开社媒入口。
   * - appUri 非空时先按 deep link scheme 拉起对方 App(仅 B 站,格式有公开实锤);
   * - 主路径 openLink(webUrl, { appLinkingOnly: false }):https 链接先按 App Linking
   *   匹配已验证域名的 App(对方声明了域名校验时直接落到 App 内目标页),未匹配则
   *   浏览器打开 H5。抖音/小红书走各自平台短链(v.douyin.com / xhslink.com),
   *   由平台自己路由,两种情况都到达目标主页,消除"App 启动成功但未到主页
   *   且不触发网页回退"的失效模式(scheme 格式无接收方契约)。
   */
  static async openSocial(appUri: string | null, webUrl: string): Promise<void> {
    const context = UI.get().getHostContext() as common.UIAbilityContext;
    if (appUri !== null) {
      try {
        await context.openLink(appUri, { appLinkingOnly: false });
        return;
      } catch (_e) {
        // 未安装对应 App 或其未声明该 scheme → 继续走平台链接
      }
    }
    try {
      await context.openLink(webUrl, { appLinkingOnly: false });
      return;
    } catch (_e) {
      // openLink 不可用(如设备无浏览器)→ startAbility 兜底
    }
    await AboutDialogView.openUrl(webUrl);
  }

  static async openUrl(url: string): Promise<void> {
    try {
      // getContext 已废弃；静态方法内无法用 this.getUIContext()，改用全局 UIContext 载体
      const context = UI.get().getHostContext() as common.UIAbilityContext;
      const want: Want = { action: 'ohos.want.action.viewData', uri: url };
      await context.startAbility(want);
    } catch (_e) {
      ToastQueue.show({ message: '无法打开链接' });
    }
  }

  static copyQQGroupNumber(): void {
    try {
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, QQ_GROUP_NUMBER);
      pasteboard.getSystemPasteboard().setDataSync(pasteData);
      ToastQueue.show({ message: `群号 ${QQ_GROUP_NUMBER} 已复制，请在 QQ 中搜索加入` });
    } catch (_e) {
      // 复制失败降级提示，便于用户手动记录群号
      ToastQueue.show({ message: `复制失败，请手动记录群号 ${QQ_GROUP_NUMBER}` });
    }
  }
}
