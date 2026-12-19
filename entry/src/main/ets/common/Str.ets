/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { common } from '@kit.AbilityKit';
import { resourceManager } from '@kit.LocalizationKit';
import { Logger } from './Logger';

/**
 * 界面文字的统一取值入口（多语言），文案见 resources/{base,zh_CN}/element/string_*.json。
 *
 * - 带参数的文案使用 %1$s、%2$s 占位符，字面百分号写成 %%；
 * - 在 EntryAbility.onCreate 中初始化，不能用于模块顶层常量或 static 字段的初始化。
 */
export class Str {
  private static manager: resourceManager.ResourceManager | undefined = undefined;

  /** EntryAbility.onCreate 中最先调用 */
  static init(context: common.Context): void {
    Str.manager = context.resourceManager;
  }

  static get(resource: Resource, ...args: (string | number | undefined)[]): string {
    if (Str.manager === undefined) {
      Logger.error('Str', `在 Str.init() 之前取文案: id=${resource.id}`);
      return '';
    }
    try {
      if (args.length === 0) {
        return Str.manager.getStringSync(resource.id);
      }
      // 占位符统一为 %n$s，数字也先转成字符串，避免类型不匹配时抛错
      const texts: string[] = args.map(
        (arg: string | number | undefined): string => arg === undefined ? '' : String(arg));
      return Str.manager.getStringSync(resource.id, ...texts);
    } catch (e) {
      Logger.error('Str', `读取文案失败: id=${resource.id}`, e as Error);
      return '';
    }
  }
}
