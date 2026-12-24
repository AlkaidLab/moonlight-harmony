/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { bundleManager, common, OpenLinkOptions } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { UI } from '../common/UI';
import { ToastQueue } from './ToastQueue';

/** 先尝试已验证的应用链接，再按需尝试主页 Scheme，最后允许浏览器打开 HTTPS。 */
export async function openSocialLink(webUrl: string, appUri?: string): Promise<void> {
  const context = UI.get().getHostContext() as common.UIAbilityContext;
  try {
    await context.openLink(webUrl, { appLinkingOnly: true });
    return;
  } catch (_e) {
    // 未匹配时继续。canOpenLink 只用于自定义 Scheme，不能判断 App Linking。
  }

  const options: OpenLinkOptions = { appLinkingOnly: false };
  if (deviceInfo.sdkApiVersion >= 21) {
    options.hideFailureTipDialog = true;
  }
  if (appUri) {
    try {
      if (bundleManager.canOpenLink(appUri)) {
        await context.openLink(appUri, options);
        return;
      }
    } catch (_e) {
      // 查询或启动失败时仍可浏览网页版。
    }
  }

  try {
    await context.openLink(webUrl, options);
  } catch (_e) {
    ToastQueue.show({ message: '无法打开链接' });
  }
}
