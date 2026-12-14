/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { curves } from '@kit.ArkUI';
import { AppNav } from '../common/AppNav';
import { AppColors } from '../common/Theme';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { common } from '@kit.AbilityKit';
import { Logger } from '../common/Logger';
import { Str } from '../common/Str';

/** 隐私政策同意状态持久化 key */
const PRIVACY_ACCEPTED_KEY = 'privacy_policy_accepted';

/**
 * 隐私政策章节
 */
interface PrivacySection {
  title: string;
  content: string;
}

@Entry
@Component
struct Index {
  @State isLoading: boolean = true;
  @State logoScale: number = 0.6;
  @State logoOpacity: number = 0;
  @State contentOpacity: number = 0;
  @State bottomOpacity: number = 0;
  // 标题逐字渐显
  @State moonlightOpacity: number = 0;
  @State moonlightTranslateY: number = 12;
  @State vplusOpacity: number = 0;
  @State vplusScale: number = 0.5;
  @State harmonyOpacity: number = 0;
  @State harmonyTranslateY: number = 8;
  /** 是否显示隐私政策同意弹窗 */
  @State showPrivacyConsent: boolean = false;
  /** 隐私政策弹窗透明度（用于淡入动画） */
  @State privacyDialogOpacity: number = 0;
  /** 防止定时器重复触发导致 PcListPageV2 重复入栈 */
  private hasNavigatedToMain: boolean = false;

  /** 隐私政策章节内容 */
  private privacySections: PrivacySection[] = [
    {
      title: Str.get($r('app.string.main_privacy_1_title')),
      content: Str.get($r('app.string.main_privacy_1'))
    } as PrivacySection,
    {
      title: Str.get($r('app.string.main_privacy_2_title')),
      content: Str.get($r('app.string.main_privacy_2'))
    } as PrivacySection,
    {
      title: Str.get($r('app.string.main_privacy_3_title')),
      content: Str.get($r('app.string.main_privacy_3'))
    } as PrivacySection,
    {
      title: Str.get($r('app.string.main_privacy_4_title')),
      content: Str.get($r('app.string.main_privacy_4'))
    } as PrivacySection,
    {
      title: Str.get($r('app.string.main_privacy_5_title')),
      content: Str.get($r('app.string.main_privacy_5'))
    } as PrivacySection,
    {
      title: Str.get($r('app.string.main_privacy_6_title')),
      content: Str.get($r('app.string.main_privacy_6'))
    } as PrivacySection
  ];

  aboutToAppear(): void {
    this.checkPrivacyConsent();
  }

  /**
   * 检查隐私政策同意状态
   * 已同意 → 正常启动动画 + 自动跳转
   * 未同意 → 显示隐私政策同意弹窗（阻止跳转，阻止任何数据收集）
   */
  private async checkPrivacyConsent(): Promise<void> {
    try {
      const accepted = await PreferencesUtil.get<boolean>(PRIVACY_ACCEPTED_KEY, false);
      if (accepted) {
        // 已同意隐私政策，正常启动
        this.startAnimation();
      } else {
        // 未同意，先显示 Logo 再弹出隐私政策
        this.getUIContext().animateTo({ duration: 500, curve: Curve.EaseOut }, () => {
          this.logoOpacity = 1;
          this.logoScale = 1;
        });
        setTimeout(() => {
          this.showPrivacyConsent = true;
          this.getUIContext().animateTo({ duration: 300, curve: Curve.EaseOut }, () => {
            this.privacyDialogOpacity = 1;
          });
        }, 600);
      }
    } catch (err) {
      Logger.error('Index', 'Index: 检查隐私政策状态失败', err);
      // 出错时也显示弹窗（安全起见）
      this.showPrivacyConsent = true;
      this.privacyDialogOpacity = 1;
    }
  }

  /**
   * 用户同意隐私政策
   */
  private async onPrivacyAccepted(): Promise<void> {
    try {
      await PreferencesUtil.put(PRIVACY_ACCEPTED_KEY, true);
    } catch (err) {
      Logger.error('Index', 'Index: 保存隐私政策同意状态失败', err);
    }
    // 关闭弹窗，进入主页面
    this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
      this.privacyDialogOpacity = 0;
    });
    setTimeout(() => {
      this.showPrivacyConsent = false;
      this.proceedToMain();
    }, 250);
  }

  /**
   * 用户拒绝隐私政策 → 退出应用
   */
  private onPrivacyDeclined(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      context.terminateSelf().catch((err: Error) => {
        // 异步退出失败仅记录日志，避免未处理的 Promise 拒绝
        Logger.error('Index', 'Index: 退出应用失败', err);
      });
    } catch (err) {
      // 同步抛出（如上下文状态异常）同样只记录日志，避免崩溃
      Logger.error('Index', 'Index: 退出应用失败', err);
    }
  }

  /**
   * 同意后快速过渡并跳转到主页面
   */
  private proceedToMain(): void {
    this.getUIContext().animateTo({ duration: 400, curve: Curve.EaseOut }, () => {
      this.moonlightOpacity = 1;
      this.moonlightTranslateY = 0;
      this.vplusOpacity = 1;
      this.vplusScale = 1;
      this.harmonyOpacity = 1;
      this.harmonyTranslateY = 0;
      this.bottomOpacity = 1;
    });
    setTimeout(() => {
      this.isLoading = false;
      try {
        if (!this.hasNavigatedToMain) {
          this.hasNavigatedToMain = true;
          AppNav.push('PcListPageV2');
        }
      } catch (e) {
        Logger.error('Index', 'Index: navigation failed - ' + e);
      }
    }, 800);
  }

  startAnimation(): void {
    // Logo 弹入
    this.getUIContext().animateTo({
      duration: 600,
      curve: Curve.EaseOut,
    }, () => {
      this.logoOpacity = 1;
      this.logoScale = 1;
    });

    // "Moonlight" 滑入
    setTimeout(() => {
      this.getUIContext().animateTo({
        duration: 450,
        curve: Curve.EaseOut,
      }, () => {
        this.moonlightOpacity = 1;
        this.moonlightTranslateY = 0;
      });
    }, 350);

    // "V+" 弹出
    setTimeout(() => {
      this.getUIContext().animateTo({
        duration: 350,
        curve: curves.springMotion(0.6, 0.8),
      }, () => {
        this.vplusOpacity = 1;
        this.vplusScale = 1;
      });
    }, 600);

    // "for HarmonyOS" 滑入
    setTimeout(() => {
      this.getUIContext().animateTo({
        duration: 400,
        curve: Curve.EaseOut,
      }, () => {
        this.harmonyOpacity = 1;
        this.harmonyTranslateY = 0;
      });
    }, 750);

    // 底部淡入
    setTimeout(() => {
      this.getUIContext().animateTo({
        duration: 400,
        curve: Curve.EaseOut,
      }, () => {
        this.bottomOpacity = 1;
      });
    }, 900);

    // 跳转
    setTimeout(() => {
      this.isLoading = false;
      try {
        if (!this.hasNavigatedToMain) {
          this.hasNavigatedToMain = true;
          AppNav.push('PcListPageV2');
        }
      } catch (e) {
        Logger.error('Index', 'Index: navigation failed - ' + e);
      }
    }, 2000);
  }

  build() {
    Navigation(AppNav.stack) {
    Stack() {
      // ── 原有的启动页内容 ──
      Column() {
        Blank()
          .layoutWeight(1)

        // Logo
        Image($r('app.media.app_icon'))
          .width(100)
          .height(100)
          .borderRadius(20)
          .scale({ x: this.logoScale, y: this.logoScale })
          .opacity(this.logoOpacity)
          .margin({ bottom: 24 })

        // 标题
        Column() {
          Text('Moonlight')
            .fontSize(36)
            .fontWeight(FontWeight.Bold)
            .fontColor(AppColors.TextPrimary)
            .opacity(this.moonlightOpacity)
            .translate({ y: this.moonlightTranslateY })

          Row() {
            Text('V+')
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColors.Primary)
              .backgroundColor(AppColors.PrimaryGlow)
              .borderRadius(4)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .margin({ right: 6 })
              .opacity(this.vplusOpacity)
              .scale({ x: this.vplusScale, y: this.vplusScale })

            Text('for HarmonyOS')
              .fontSize(14)
              .fontColor(AppColors.TextSecondary)
              .opacity(this.harmonyOpacity)
              .translate({ y: this.harmonyTranslateY })
          }
          .margin({ top: 8 })
        }
        .margin({ bottom: 48 })

        // 加载
        if (this.isLoading) {
          LoadingProgress()
            .width(36)
            .height(36)
            .color(AppColors.Primary)
            .opacity(this.moonlightOpacity)
        }

        Blank()
          .layoutWeight(1)

        // 底部
        Column() {
          Text('Powered by AlkaidLab')
            .fontSize(12)
            .fontColor(AppColors.TextTertiary)
        }
        .opacity(this.bottomOpacity)
        .margin({ bottom: 32 })
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)

      // ── 隐私政策同意弹窗（首次启动时覆盖在启动页上方） ──
      if (this.showPrivacyConsent) {
        Column() {
          // 半透明遮罩
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#80000000')
        .opacity(this.privacyDialogOpacity)

        Column() {
          // 标题
          Column({ space: 4 }) {
            Text(Str.get($r('app.string.main_privacy_title')))
              .fontSize(20)
              .fontWeight(FontWeight.Bold)
              .fontColor(AppColors.TextPrimary)

            Text(Str.get($r('app.string.main_privacy_subtitle')))
              .fontSize(13)
              .fontColor(AppColors.TextTertiary)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
          .padding({ top: 24, bottom: 12, left: 20, right: 20 })

          // 概述
          Text(Str.get($r('app.string.main_privacy_welcome')))
            .fontSize(14)
            .fontColor(AppColors.TextSecondary)
            .padding({ left: 20, right: 20, bottom: 8 })
            .width('100%')

          // 可滚动的隐私政策内容
          Scroll() {
            Column({ space: 12 }) {
              ForEach(this.privacySections, (section: PrivacySection) => {
                Column({ space: 6 }) {
                  Text(section.title)
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(AppColors.TextPrimary)
                    .width('100%')

                  Text(section.content)
                    .fontSize(13)
                    .fontColor(AppColors.TextSecondary)
                    .width('100%')
                    .lineHeight(20)
                }
                .width('100%')
                .padding(12)
                .backgroundColor(AppColors.CardBackground)
                .borderRadius(8)
              })

              // 底部补充说明
              Text(Str.get($r('app.string.main_privacy_full')))
                .fontSize(12)
                .fontColor(AppColors.TextTertiary)
                .width('100%')
                .textAlign(TextAlign.Center)
                .padding({ top: 4, bottom: 8 })
            }
            .padding({ left: 20, right: 20 })
          }
          .layoutWeight(1)
          .scrollBar(BarState.Auto)

          // 按钮区域
          Column({ space: 10 }) {
            Button(Str.get($r('app.string.main_privacy_agree')))
              .width('100%')
              .height(44)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor(AppColors.Primary)
              .borderRadius(22)
              .onClick(() => {
                this.onPrivacyAccepted();
              })

            Button(Str.get($r('app.string.main_privacy_disagree')))
              .width('100%')
              .height(44)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(AppColors.TextSecondary)
              .backgroundColor(Color.Transparent)
              .border({ width: 1, color: AppColors.Divider, style: BorderStyle.Solid })
              .borderRadius(22)
              .onClick(() => {
                this.onPrivacyDeclined();
              })
          }
          .width('100%')
          .padding({ left: 20, right: 20, top: 12, bottom: 24 })
        }
        .width('88%')
        .height('75%')
        .backgroundColor(AppColors.Background)
        .borderRadius(20)
        .shadow({
          radius: 24,
          color: '#40000000',
          offsetX: 0,
          offsetY: 8
        })
        .opacity(this.privacyDialogOpacity)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppColors.Background)
    }
    .mode(NavigationMode.Stack)
    .hideTitleBar(true)
  }
}
