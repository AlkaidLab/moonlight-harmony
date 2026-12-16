/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { display } from '@kit.ArkUI';
import { Logger } from '../common/Logger';

// 底部弹窗最大宽度，与 Android 版 AppSettingsPanel 的面板宽度规则对齐：
//   横屏：min(屏宽 × 0.72, 720)
//   竖屏且屏宽 ≥ 600（平板）：min(屏宽 × 0.68, 600)
//   手机竖屏：不限制，保持通栏
// 返回 0 表示不限制。
export function getBottomSheetMaxWidth(): number {
  try {
    const info = display.getDefaultDisplaySync();
    const widthVp = info.width / info.densityPixels;
    const heightVp = info.height / info.densityPixels;
    if (!(widthVp > 0) || !(heightVp > 0)) {
      return 0;
    }
    if (widthVp > heightVp) {
      return Math.min(widthVp * 0.72, 720);
    }
    if (widthVp >= 600) {
      return Math.min(widthVp * 0.68, 600);
    }
    return 0;
  } catch (err) {
    Logger.warn('BottomSheetLayout', `[BottomSheetLayout] 读取屏幕尺寸失败: ${err}`);
    return 0;
  }
}
