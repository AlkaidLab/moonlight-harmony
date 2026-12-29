/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { deviceInfo } from '@kit.BasicServicesKit';
import { Logger } from './Logger';
import { AppListPageParams, RouteName } from './PageParams';

/**
 * 全局导航栈（Navigation 迁移）。
 *
 * 旧版基于 @ohos.router（官方已停止演进），现统一为 Navigation + 系统路由表：
 * Index 作为 Navigation 宿主绑定 AppNav.stack，其余页面经 route_map.json 注册，
 * 任何组件/service（包括非组件的 PcListActions）都可通过 AppNav 路由。
 *
 * 参数读取：支持预加载的页面在 onWillShow 中用 AppNav.topParams<XxxPageParams>()
 * 取本次跳转参数，预加载时尚未入栈。
 *
 * NavPathStack 为 ArkUI 全局声明，无需 import。
 */
export class AppNav {
  static readonly stack: NavPathStack = new NavPathStack();

  // Keep at most one host and one settings destination. Only these two pages
  // defer their side effects until onWillShow.
  private static pending: Map<string, NavPathInfo> = new Map();

  static preload(name: 'AppListPageV2' | 'SettingsPageV2', computerId?: string): void {
    if (deviceInfo.sdkApiVersion < 26 || !deviceInfo.apiAvailable('26.0.1')) return;
    if (AppNav.pending.has(name) || (name === 'AppListPageV2' && !computerId)) return;
    const info = new NavPathInfo(name, computerId ? { computerId: computerId } as AppListPageParams : undefined);
    const forget = (): void => {
      if (AppNav.pending.get(name) === info) AppNav.pending.delete(name);
    };
    AppNav.pending.set(name, info);
    try {
      AppNav.stack.preloadPath(info, { onDestroy: forget }).then(() => {
        Logger.info('AppNav', `已预加载 ${name}`);
      }).catch((err: Error) => {
        forget();
        Logger.warn('AppNav', `预加载 ${name} 失败: ${err.message}`);
      });
    } catch (err) {
      forget();
      Logger.warn('AppNav', `预加载 ${name} 不可用: ${err}`);
    }
  }

  /** 等价于旧 router.pushUrl({ url: 'pages/<name>', params }) */
  static push(name: RouteName, param?: Object): void {
    const info = AppNav.pending.get(name);
    if (info && (name === 'SettingsPageV2' && !param || name === 'AppListPageV2' && param &&
      (info.param as AppListPageParams).computerId === (param as AppListPageParams).computerId)) {
      AppNav.pending.delete(name);
      AppNav.stack.pushPath(info);
      return;
    }
    AppNav.stack.pushPathByName(name, param);
  }

  /** 等价于旧 router.back() */
  static pop(): void {
    AppNav.stack.pop();
  }

  /** 读取栈顶（当前页）的路由参数 */
  static topParams<T>(): T {
    return AppNav.stack.getParamByIndex(AppNav.stack.size() - 1) as T;
  }
}
