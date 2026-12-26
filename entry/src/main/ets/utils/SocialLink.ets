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
import { Str } from '../common/Str';
import { ToastQueue } from './ToastQueue';

export interface SocialLink {
  webUrl: string;
  appUri?: string;
}

const BILIBILI_UID = '3747591091129910';

// 备选 Scheme 需要同时在 entry 的 querySchemes 中声明。
export const BILIBILI: SocialLink = {
  webUrl: `https://space.bilibili.com/${BILIBILI_UID}`,
  appUri: `bilibili://space/${BILIBILI_UID}`
};
export const XIAOHONGSHU: SocialLink = { webUrl: 'https://xhslink.com/o/8m101g7DEBE' };
export const DOUYIN: SocialLink = { webUrl: 'https://v.douyin.com/75GB72sBSDk/' };
export const HEYBOX: SocialLink = { webUrl: 'https://www.xiaoheihe.cn/app/user/profile/108712344' };

/** 先尝试已验证的应用链接，再按需尝试主页 Scheme，最后允许浏览器打开 HTTPS。 */
export async function openSocialLink(link: SocialLink): Promise<void> {
  const webUrl = link.webUrl;
  const appUri = link.appUri;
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
    ToastQueue.show({ message: Str.get($r('app.string.main_open_link_failed')) });
  }
}
