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
 * 设置存储格式迁移：启动时把旧版存储的中文显示文字改写为 SettingValueIds 的 ID。
 * 迁移是幂等的，重复执行或导入旧备份后再次执行都安全。
 */
import { Logger } from '../common/Logger';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { MigratedValueKeys, normalizeSettingValue } from '../model/SettingValueIds';

const TAG = 'SettingsMigration';

/** 设置存储格式版本号 */
const SCHEMA_VERSION_KEY: string = 'settings_schema_version';

/**
 * 当前 schema 版本
 *
 * v0: 历史格式，枚举类设置存中文显示文字
 * v1: 枚举类设置改存 ASCII ID（见 SettingValueIds）
 */
const CURRENT_SCHEMA_VERSION: number = 1;

export class SettingsMigration {
  /**
   * 执行尚未应用的迁移
   *
   * 必须在任何读取设置的代码之前调用（EntryAbility.onCreate 里紧跟
   * PreferencesUtil.init）。即便因为并发而慢了一步也不会读到脏数据：
   * 读取路径同样会调用 normalizeSettingValue()。
   */
  static async run(): Promise<void> {
    try {
      const version = await PreferencesUtil.get<number>(SCHEMA_VERSION_KEY, 0);
      if (version >= CURRENT_SCHEMA_VERSION) {
        return;
      }

      const changed = await SettingsMigration.migrateEnumValuesToIds();
      await PreferencesUtil.put(SCHEMA_VERSION_KEY, CURRENT_SCHEMA_VERSION);
      Logger.info(
        TAG,
        `schema v${version} -> v${CURRENT_SCHEMA_VERSION}，已迁移 ${changed} 项设置`
      );
    } catch (e) {
      // 迁移失败不应阻断启动：读取路径的 normalizeSettingValue() 仍能兜底，
      // 只是每次启动都会重试迁移。
      Logger.error(TAG, `迁移失败: ${String(e)}`);
    }
  }

  /**
   * 导入备份后重新执行迁移
   *
   * 老版本导出的备份里仍然是中文值，且 importAll() 会先 clear() 再写入，
   * 因此 schema 版本号会回退到备份文件记录的值（老备份为缺失即 0）。
   */
  static async runAfterImport(): Promise<void> {
    await SettingsMigration.run();
  }

  /**
   * v0 -> v1：把枚举类设置的中文值改写为 ASCII ID
   *
   * 有任何一项失败时，处理完其余项后抛错，使版本号不被提交、下次启动重试。
   *
   * @returns 实际被改写的设置项数量
   */
  private static async migrateEnumValuesToIds(): Promise<number> {
    const keys = MigratedValueKeys.all();
    let changed = 0;
    let failed = 0;

    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      try {
        // 缺省值用空串，这样「未设置过」与「设置为空」都会被跳过
        const stored = await PreferencesUtil.getStrict<string>(key, '');
        if (typeof stored !== 'string' || stored.length === 0) {
          continue;
        }
        const normalized = normalizeSettingValue(key, stored);
        if (normalized !== stored) {
          await PreferencesUtil.put(key, normalized);
          changed++;
          Logger.info(TAG, `${key}: "${stored}" -> "${normalized}"`);
        }
      } catch (e) {
        // 单项失败不影响其余项
        failed++;
        Logger.warn(TAG, `迁移 ${key} 失败: ${String(e)}`);
      }
    }

    if (failed > 0) {
      throw new Error(`${failed} 项设置未能迁移`);
    }
    return changed;
  }
}
