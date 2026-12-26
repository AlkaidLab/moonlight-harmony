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
 * 确认弹窗和信息弹窗组件
 * 
 * 使用 CustomDialogController 实现的弹窗
 */
import { AppColors, AppSizes, AppSpacing, AppAnimation } from '../../common/Theme';
import { Str } from '../../common/Str';

/**
 * 确认弹窗按钮配置
 */
export interface DialogButton {
  /** 按钮文字 */
  text: string;
  /** 按钮颜色（可选）*/
  color?: ResourceColor;
  /** 点击回调 */
  onClick: () => void;
}

/**
 * 确认弹窗配置
 */
export interface ConfirmDialogConfig {
  /** 弹窗标题 */
  title: string;
  /** 弹窗消息 */
  message: string;
  /** 取消按钮（可选，默认显示"取消"）*/
  cancelButton?: DialogButton;
  /** 确认按钮 */
  confirmButton: DialogButton;
}

/**
 * 确认弹窗组件
 */
/**
 * HarmonyOS 弹出框规范：大圆角、标题居中、底部文字按钮左右布局
 */
const DIALOG_CORNER_RADIUS = 32;
/** 弹出框内容区左右内边距 */
const DIALOG_CONTENT_INSET = 24;
/** 底部文字按钮高度 */
const DIALOG_BUTTON_HEIGHT = 56;

/**
 * 确认弹窗组件
 */
@CustomDialog
export struct ConfirmDialog {
  controller: CustomDialogController;
  config: ConfirmDialogConfig = {
    title: '',
    message: '',
    confirmButton: { text: Str.get($r('app.string.main_ok')), onClick: () => {} }
  };
  
  build() {
    Column() {
      // 标题 + 内容
      Column() {
        Text(this.config.title)
          .fontSize(AppSizes.FontTitle)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
          .textAlign(TextAlign.Center)
          .width('100%')
        
        Text(this.config.message)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .textAlign(TextAlign.Center)
          .width('100%')
          .margin({ top: AppSpacing.Medium })
      }
      .width('100%')
      .padding({
        left: DIALOG_CONTENT_INSET,
        right: DIALOG_CONTENT_INSET,
        top: DIALOG_CONTENT_INSET,
        bottom: DIALOG_CONTENT_INSET
      })
      
      // 按钮区：文字按钮左右布局，中间竖分割线（规范默认样式）
      Divider()
        .strokeWidth(0.5)
        .color(AppColors.Divider)
      
      Row() {
        Button(this.config.cancelButton?.text ?? Str.get($r('app.string.main_cancel')))
          .type(ButtonType.Normal)
          .layoutWeight(1)
          .height(DIALOG_BUTTON_HEIGHT)
          .borderRadius(0)
          .backgroundColor(Color.Transparent)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextSecondary)
          .onClick(() => {
            if (this.config.cancelButton?.onClick) {
              this.config.cancelButton.onClick();
            }
            this.controller.close();
          })
        
        Divider()
          .vertical(true)
          .height(28)
          .strokeWidth(0.5)
          .color(AppColors.Divider)
        
        Button(this.config.confirmButton.text)
          .type(ButtonType.Normal)
          .layoutWeight(1)
          .height(DIALOG_BUTTON_HEIGHT)
          .borderRadius(0)
          .backgroundColor(Color.Transparent)
          .fontSize(AppSizes.FontBody)
          .fontWeight(FontWeight.Medium)
          // 确认项默认主色；破坏性操作由调用方传 Error 等强调色
          .fontColor(this.config.confirmButton.color ?? AppColors.Primary)
          .onClick(() => {
            this.config.confirmButton.onClick();
            this.controller.close();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .constraintSize({ maxWidth: 360 })
    .backgroundColor(AppColors.Background)
    .borderRadius(DIALOG_CORNER_RADIUS)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut })))
  }
}

/**
 * 信息弹窗配置
 */
export interface InfoDialogConfig {
  /** 弹窗标题 */
  title: string;
  /** 弹窗内容 */
  content: string;
  /** 关闭按钮文字（可选，默认"知道了"）*/
  closeButtonText?: string;
  /** 关闭回调（可选）*/
  onClose?: () => void;
}

/**
 * 信息弹窗组件
 */
@CustomDialog
export struct InfoDialog {
  controller: CustomDialogController;
  config: InfoDialogConfig = {
    title: '',
    content: ''
  };
  
  build() {
    Column() {
      Column() {
        Text(this.config.title)
          .fontSize(AppSizes.FontTitle)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
          .textAlign(TextAlign.Center)
          .width('100%')
        
        Scroll() {
          Text(this.config.content)
            .fontSize(AppSizes.FontBody)
            .fontColor(AppColors.TextSecondary)
            .textAlign(TextAlign.Start)
            .width('100%')
        }
        .scrollBar(BarState.Auto)
        .constraintSize({ maxHeight: 300 })
        .width('100%')
        .margin({ top: AppSpacing.Medium })
      }
      .width('100%')
      .padding({
        left: DIALOG_CONTENT_INSET,
        right: DIALOG_CONTENT_INSET,
        top: DIALOG_CONTENT_INSET,
        bottom: DIALOG_CONTENT_INSET
      })
      
      Divider()
        .strokeWidth(0.5)
        .color(AppColors.Divider)
      
      // 单个文字按钮居中
      Button(this.config.closeButtonText ?? Str.get($r('app.string.main_got_it')))
        .type(ButtonType.Normal)
        .width('100%')
        .height(DIALOG_BUTTON_HEIGHT)
        .borderRadius(0)
        .backgroundColor(Color.Transparent)
        .fontSize(AppSizes.FontBody)
        .fontWeight(FontWeight.Medium)
        .fontColor(AppColors.Primary)
        .onClick(() => {
          if (this.config.onClose) {
            this.config.onClose();
          }
          this.controller.close();
        })
    }
    .width('100%')
    .constraintSize({ maxWidth: 360 })
    .backgroundColor(AppColors.Background)
    .borderRadius(DIALOG_CORNER_RADIUS)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut })))
  }
}

/**
 * 选项按钮配置（带副标题）
 */
export interface ActionButton {
  /** 按钮主文字 */
  text: string;
  /** 副标题说明（可选） */
  subtitle?: string;
  /** 按钮文字颜色（可选，默认主文字色；破坏性操作传 Error）*/
  color?: ResourceColor;
  /** 点击回调 */
  onClick: () => void;
}

/**
 * 操作选择弹窗配置
 */
export interface ActionDialogConfig {
  /** 弹窗标题 */
  title: string;
  /** 弹窗消息（可选） */
  message?: string;
  /** 操作按钮列表 */
  actions: ActionButton[];
  /** 取消按钮文字（可选，默认"取消"）*/
  cancelText?: string;
  /** 取消回调（可选）*/
  onCancel?: () => void;
}

/**
 * 操作选择弹窗组件
 * 规范"选择类弹出框"：标题 + 行式操作列表 + 底部文字按钮
 */
@CustomDialog
export struct ActionDialog {
  controller: CustomDialogController;
  config: ActionDialogConfig = {
    title: '',
    actions: []
  };
  
  build() {
    Column() {
      Column() {
        Text(this.config.title)
          .fontSize(AppSizes.FontTitle)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
          .textAlign(TextAlign.Center)
          .width('100%')
        
        if (this.config.message) {
          Text(this.config.message)
            .fontSize(AppSizes.FontBody)
            .fontColor(AppColors.TextSecondary)
            .textAlign(TextAlign.Center)
            .width('100%')
            .margin({ top: AppSpacing.Small })
        }
      }
      .width('100%')
      .padding({
        left: DIALOG_CONTENT_INSET,
        right: DIALOG_CONTENT_INSET,
        top: DIALOG_CONTENT_INSET,
        bottom: AppSpacing.Medium
      })
      
      // 操作列表：行式文字 + 分割线
      ForEach(this.config.actions, (action: ActionButton, index: number) => {
        Column() {
          Row() {
            Column() {
              Text(action.text)
                .fontSize(AppSizes.FontBody)
                .fontWeight(FontWeight.Medium)
                .fontColor(action.color ?? AppColors.TextPrimary)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              
              if (action.subtitle) {
                Text(action.subtitle)
                  .fontSize(AppSizes.FontCaption)
                  .fontColor(AppColors.TextTertiary)
                  .margin({ top: 2 })
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')
          .constraintSize({ minHeight: DIALOG_BUTTON_HEIGHT })
          .padding({
            left: DIALOG_CONTENT_INSET,
            right: DIALOG_CONTENT_INSET,
            top: 10,
            bottom: 10
          })
          .onClick(() => {
            action.onClick();
            this.controller.close();
          })
          
          if (index < this.config.actions.length - 1) {
            Divider()
              .strokeWidth(0.5)
              .color(AppColors.Divider)
              .margin({ left: DIALOG_CONTENT_INSET })
          }
        }
      }, (action: ActionButton, index: number) => `action_${index}_${action.text}`)
      
      Divider()
        .strokeWidth(0.5)
        .color(AppColors.Divider)
      
      // 取消：底部文字按钮居中
      Button(this.config.cancelText ?? Str.get($r('app.string.main_cancel')))
        .type(ButtonType.Normal)
        .width('100%')
        .height(DIALOG_BUTTON_HEIGHT)
        .borderRadius(0)
        .backgroundColor(Color.Transparent)
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextSecondary)
        .onClick(() => {
          if (this.config.onCancel) {
            this.config.onCancel();
          }
          this.controller.close();
        })
    }
    .width('100%')
    .constraintSize({ maxWidth: 360 })
    .backgroundColor(AppColors.Background)
    .borderRadius(DIALOG_CORNER_RADIUS)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: AppAnimation.EaseOut })))
  }
}
