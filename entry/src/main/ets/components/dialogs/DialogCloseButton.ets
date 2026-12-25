/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { AppColors } from '../../common/Theme';

export const DIALOG_CLOSE_BUTTON_SIZE = 40;

/**
 * 弹层统一关闭按钮
 *
 * 按 HarmonyOS 设计规范（半模态面板 / 弹出框）：40vp 浅色圆底 + xmark，
 * 圆底边缘与标题文字同处页边距。所有弹层的关闭按钮都复用这一份实现。
 */
@Component
export struct DialogCloseButton {
  onTap: () => void = () => {};

  build() {
    Stack() {
      SymbolGlyph($r('sys.symbol.xmark'))
        .fontSize(20)
        .fontColor([AppColors.TextSecondary])
    }
    .width(DIALOG_CLOSE_BUTTON_SIZE)
    .height(DIALOG_CLOSE_BUTTON_SIZE)
    .borderRadius(DIALOG_CLOSE_BUTTON_SIZE / 2)
    .backgroundColor($r('sys.color.ohos_id_color_button_normal'))
    .onClick(() => this.onTap())
  }
}
