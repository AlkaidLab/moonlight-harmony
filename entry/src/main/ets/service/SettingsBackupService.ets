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
 * 设置备份与恢复服务
 *
 * 将全部用户设置（Preferences + 自定义按键 + 电脑列表）导出为 JSON 文件，
 * 支持通过系统 FilePicker 保存/读取，实现跨版本（侧载/测试/正式）数据迁移。
 *
 * 自动备份模式：
 *   1. 用户首次通过 FilePicker 选择保存位置
 *   2. 调用 persistPermission 持久化文件访问权限
 *   3. 之后每次设置变更自动静默写入，无需用户交互
 *   4. 卸载重装后文件保留，但权限丢失，需用户选一次文件恢复
 */

import { picker, fileIo, fileShare } from '@kit.CoreFileKit';
import { preferences } from '@kit.ArkData';
import { PreferencesUtil } from '../utils/PreferencesUtil';
import { AppearanceSettingsWriter, OverlayAppearanceValues, OVERLAY_PADDING_KEY, OVERLAY_FONT_SIZE_KEY } from './OverlayAppearanceSettings';
import { promptAction } from '@kit.ArkUI';
import { CryptoService } from './CryptoService';
import { NvHttp } from './streaming/NvHttp';
import { ComputerManager } from './ComputerManager';
import { SettingsKeys } from './SettingsService';
import { ToastQueue } from '../utils/ToastQueue';
import { SettingsMigration } from './SettingsMigration';
import { StringUtil } from '../utils/StringUtil';
import { Logger } from '../common/Logger';
import { Str } from '../common/Str';

const TAG = '[SettingsBackup]';

/** 存储自动备份 URI 的 Preferences key */
const AUTO_BACKUP_URI_KEY = 'settings_auto_backup_uri';

/** 不参与导出的内部 key */
const INTERNAL_KEYS: string[] = [
  AUTO_BACKUP_URI_KEY,
  'backup_restore_prompted',
  // 异地直连凭据由 HUKS 设备绑定密钥加密，跨设备恢复后无法解密，不参与备份。
  'easytier_enrollments_v1'
];

/** URI 权限持久化系统能力（部分设备如 PC 不支持 FolderAuthorization） */
const FOLDER_AUTHORIZATION_SYSCAP = 'SystemCapability.FileManagement.AppFileService.FolderAuthorization';

/** 备份文件格式 */
interface BackupData {
  version: number;
  timestamp: string;
  settings: Record<string, string | number | boolean>;
  /** 客户端 SSL 证书 PEM（v2 新增） */
  clientCert?: string;
  /** 客户端 SSL 私钥 PEM（v2 新增） */
  clientKey?: string;
  /** 客户端唯一标识（v2 新增） */
  uniqueId?: string;
  /** 快捷键配置（独立 Preferences 存储，v2 新增） */
  shortcutConfig?: Record<string, string | number | boolean>;
}

/** 自动备份防抖定时器 */
let autoSaveTimer: number | undefined;

export class SettingsBackupService {

  /**
   * 导出所有设置为 JSON 字符串
   */
  static async exportAll(): Promise<string> {
    const prefs = await PreferencesUtil.getPreferences();
    let allObj: Object;
    try {
      allObj = await prefs.getAll();
    } catch (e) {
      Logger.error('SettingsBackupService', `${TAG} 读取设置数据失败: ${JSON.stringify(e)}`);
      throw new Error('exportAll: failed to read preferences');
    }
    // 转为可索引的 Record（getAll 返回 Object，ArkTS 不支持直接索引访问）
    let all: Record<string, string | number | boolean> = {};
    try {
      all = JSON.parse(JSON.stringify(allObj)) as Record<string, string | number | boolean>;
    } catch (e) {
      // 序列化失败则整个导出失败，调用方（exportToFile/enableAutoBackup/doAutoSave）均有 catch 兜底
      Logger.error('SettingsBackupService', `${TAG} 序列化设置数据失败: ${JSON.stringify(e)}`);
      throw new Error('exportAll: failed to serialize settings');
    }

    const settings: Record<string, string | number | boolean> = {};
    const keys = Object.keys(all);
    for (let i = 0; i < keys.length; i++) {
      const key = keys[i];
      const value = all[key];
      // 跳过内部 key（不需要导出到备份文件中）
      if (INTERNAL_KEYS.includes(key) || key === SettingsKeys.USB_DUALSENSE_MIC) continue;
      if (typeof value === 'string' || typeof value === 'number' || typeof value === 'boolean') {
        settings[key] = value;
      }
    }

    const backup: BackupData = {
      version: 2,
      timestamp: new Date().toISOString(),
      settings: settings,
    };

    // 读取客户端 SSL 证书/私钥/唯一标识（用于恢复配对关系）
    const filesDir = PreferencesUtil.getFilesDir();
    if (filesDir) {
      backup.clientCert = SettingsBackupService.readFileText(`${filesDir}/client_cert.pem`);
      backup.clientKey = SettingsBackupService.readFileText(`${filesDir}/client_key.pem`);
     

    // 读取快捷键配置（独立 Preferences 存储）
    const ctx = PreferencesUtil.getContext();
    if (ctx) {
      try {
        const shortcutPrefs = await preferences.getPreferences(ctx, 'shortcut_config');
        const shortcutAll = await shortcutPrefs.getAll();
        backup.shortcutConfig = JSON.parse(JSON.stringify(shortcutAll)) as Record<string, string | number | boolean>;
      } catch {
        // 快捷键配置可能不存在，忽略
      }
    } backup.uniqueId = SettingsBackupService.readFileText(`${filesDir}/unique_id.txt`);
    }

    return JSON.stringify(backup, null, 2);
  }

  /**
   * 读取文本文件内容，失败返回 undefined
   */
  private static readFileText(path: string): string | undefined {
    try {
      if (!fileIo.accessSync(path)) return undefined;
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const stat = fileIo.statSync(path);
      const buf = new ArrayBuffer(stat.size);
      fileIo.readSync(file.fd, buf);
      fileIo.closeSync(file);
      return StringUtil.uint8ArrayToString(new Uint8Array(buf));
    } catch {
      return undefined;
    }
  }

  /**
   * 写入文本文件内容
   */
  private static writeFileText(path: string, content: string): void {
    try {
      const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      const encoded = StringUtil.stringToUint8Array(content);
      fileIo.writeSync(file.fd, encoded.buffer);
      fileIo.closeSync(file);
    } catch (e) {
      Logger.error('SettingsBackupService', `${TAG} 写入文件失败 ${path}: ${JSON.stringify(e)}`);
    }
  }

  /**
   * 从 JSON 字符串导入所有设置
   * @returns 导入的设置项数量，失败返回 -1
   */
  static async importAll(json: string): Promise<number> {
    try {
      const backup = JSON.parse(json) as BackupData;
      if (!backup.version || !backup.settings) {
        Logger.error('SettingsBackupService', `${TAG} 无效的备份文件格式`);
        return -1;
      }

      const prefs = await PreferencesUtil.getPreferences();

      // A numeric default makes Preferences.get return the default for values
      // of another type; use the imported values directly after a successful flush.
      const importedPadding = backup.settings[OVERLAY_PADDING_KEY];
      const importedFont = backup.settings[OVERLAY_FONT_SIZE_KEY];
      const appearance: OverlayAppearanceValues = {
        padding: typeof importedPadding === 'number' ? importedPadding : 12,
        fontSize: typeof importedFont === 'number' ? importedFont : 12
      };
      
      let count = 0;
      await AppearanceSettingsWriter.getInstance().replacePreferences(async (): Promise<void> => {
        // 备份里的 USB 网段：清空之后由 withSubnetsReplaced 写回，值要在排进队列之前定下来
        const importedSubnets = backup.settings[SettingsKeys.USB_TETHER_SUBNETS];

        // 清空与写回整体排进 USB 网段的写入队列：在途的网段保存先落盘再被清空，不会把导入前的网段写回来；
        // 导入期间到来的保存排在它之后落盘，不会落在清空之后、恢复之前。备份里没有网段时传空串——
        // 不写入（偏好已经清空，键不在就是默认网段），只作废探测器内存里的列表
        await ComputerManager.getInstance().getUsbTetherMonitor().withSubnetsReplaced(async (): Promise<void> => {
          // 保留内部 key 的值
          const preserved: Record<string, string | number | boolean> = {};
          for (const key of INTERNAL_KEYS) {
            try {
              const val = await prefs.get(key, undefined);
              if (val !== undefined) {
                preserved[key] = val as string | number | boolean;
              }
            } catch {
              // ignore
            }
          }

          // 清除所有旧数据再导入，避免残留 key 产生混合数据
          await prefs.clear();

          // 恢复内部 key
          const preservedKeys = Object.keys(preserved);
          for (let i = 0; i < preservedKeys.length; i++) {
            await prefs.put(preservedKeys[i], preserved[preservedKeys[i]]);
          }

          const settingKeys = Object.keys(backup.settings);
          for (let i = 0; i < settingKeys.length; i++) {
            const key = settingKeys[i];
            // A backup can restore pairing with a different host. Require a
            // fresh local opt-in even when system microphone access remains.
            if (key === SettingsKeys.USB_DUALSENSE_MIC) continue;
            const value = backup.settings[key];
            if (typeof value === 'string' || typeof value === 'number' || typeof value === 'boolean') {
              if (key === SettingsKeys.USB_TETHER_SUBNETS) {
                // 网段不在这里写：由 withSubnetsReplaced 在这一步的最后写回
                count++;
                continue;
              }
              await prefs.put(key, value);
              count++;
            }
          }
        }, typeof importedSubnets === 'string' ? importedSubnets : '');

        await prefs.flush();
      }, appearance);

      // 恢复客户端 SSL 证书/私钥/唯一标识（保持配对关系）
      const filesDir = PreferencesUtil.getFilesDir();
      if (filesDir) {
        if (backup.clientCert) {
          SettingsBackupService.writeFileText(`${filesDir}/client_cert.pem`, backup.clientCert);
          Logger.info('SettingsBackupService', `${TAG} 已恢复客户端证书`);
        }
        if (backup.clientKey) {
          SettingsBackupService.writeFileText(`${filesDir}/client_key.pem`, backup.clientKey);
          Logger.info('SettingsBackupService', `${TAG} 已恢复客户端私钥`);
        }
        if (backup.uniqueId) {
          SettingsBackupService.writeFileText(`${filesDir}/unique_id.txt`, backup.uniqueId);
          Logger.info('SettingsBackupService', `${TAG} 已恢复客户端唯一标识`);
        }
      }

      // 恢复快捷键配置（独立 Preferences 存储）
      if (backup.shortcutConfig) {
        const ctx = PreferencesUtil.getContext();
        if (ctx) {
          try {
            const shortcutPrefs = await preferences.getPreferences(ctx, 'shortcut_config');
            await shortcutPrefs.clear();
            const scKeys = Object.keys(backup.shortcutConfig);
            for (let i = 0; i < scKeys.length; i++) {
              const scKey = scKeys[i];
              const scVal = backup.shortcutConfig[scKey];
              if (typeof scVal === 'string' || typeof scVal === 'number' || typeof scVal === 'boolean') {
                await shortcutPrefs.put(scKey, scVal);
              }
            }
            await shortcutPrefs.flush();
            Logger.info('SettingsBackupService', `${TAG} 已恢复快捷键配置 (${scKeys.length} 项)`);
          } catch (e) {
            Logger.warn('SettingsBackupService', `${TAG} 恢复快捷键配置失败: ${JSON.stringify(e)}`);
          }
        }
      }

      // 老版本导出的备份里枚举类设置仍是中文值，且上面的 clear() 会让
      // schema 版本号退回备份记录的值，这里重跑一次迁移把它们改写为 ID。
      await SettingsMigration.runAfterImport();

      Logger.info('SettingsBackupService', `${TAG} 已导入 ${count} 项设置`);
      return count;
    } catch (e) {
      Logger.error('SettingsBackupService', `${TAG} 导入失败: ${JSON.stringify(e)}`);
      return -1;
    }
  }

  // ── 手动导出/导入（通过 FilePicker）──

  /**
   * 通过系统文件选择器导出设置到文件
   */
  static async exportToFile(): Promise<boolean> {
    try {
      const json = await SettingsBackupService.exportAll();

      // 加密备份数据
      const encrypted = await CryptoService.encrypt(json);

      const documentPicker = new picker.DocumentViewPicker();
      const saveOptions = new picker.DocumentSaveOptions();
      const dateStr = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
      saveOptions.newFileNames = [`vv-backup-${dateStr}.mlbk`];
      saveOptions.fileSuffixChoices = ['.mlbk'];
      const uris = await documentPicker.save(saveOptions);

      if (uris && uris.length > 0) {
        const file = fileIo.openSync(uris[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        fileIo.writeSync(file.fd, encrypted.buffer as ArrayBuffer);
        fileIo.closeSync(file);

        const parsed = JSON.parse(json) as BackupData;
        const settingsCount = Object.keys(parsed.settings).length;
        ToastQueue.show({ message: Str.get($r('app.string.misc_export_done'), settingsCount), duration: 2000 });
        return true;
      }
    } catch (e) {
      Logger.error('SettingsBackupService', `${TAG} 导出到文件失败: ${JSON.stringify(e)}`);
      ToastQueue.show({ message: Str.get($r('app.string.misc_export_failed')), duration: 2000 });
    }
    return false;
  }

  /**
   * 通过系统文件选择器从文件导入设置
   */
  static async importFromFile(): Promise<boolean> {
    try {
      const documentPicker = new picker.DocumentViewPicker();
      const selectOptions = new picker.DocumentSelectOptions();
      selectOptions.maxSelectNumber = 1;
      selectOptions.fileSuffixFilters = ['.mlbk', '.json'];
      const uris = await documentPicker.select(selectOptions);

      if (uris && uris.length > 0) {
        const file = fileIo.openSync(uris[0], fileIo.OpenMode.READ_ONLY);
        const stat = fileIo.statSync(file.fd);
        const buf = new ArrayBuffer(stat.size);
        fileIo.readSync(file.fd, buf);
        fileIo.closeSync(file);

        const rawData = new Uint8Array(buf);
        let json: string;
        if (CryptoService.isEncrypted(rawData)) {
          const version = CryptoService.getVersion(rawData);
          try {
            json = await CryptoService.decrypt(rawData);
          } catch (e) {
            Logger.error('SettingsBackupService', `${TAG} 解密失败 (v${version}): ${JSON.stringify(e)}`);
            const hint = version === 1
              ? Str.get($r('app.string.misc_decrypt_old'))
              : Str.get($r('app.string.misc_decrypt_failed'));
            ToastQueue.show({ message: hint, duration: 4000 });
            return false;
          }
        } else {
          json = StringUtil.uint8ArrayToString(rawData);
        }
        // 导入会整表替换主机表：从写入存储到内存换表完成之间不保存主机表，
        // 否则轮询结果、USB 发现等会把内存里的旧表写回去，盖掉刚导入的那份
        const count = await ComputerManager.getInstance().withHostTableReplaced(
          (): Promise<number> => SettingsBackupService.importThenReloadInMemory(json));

        if (count >= 0) {
          ToastQueue.show({ message: Str.get($r('app.string.misc_import_done'), count), duration: 2000 });
          return true;
        } else {
          ToastQueue.show({ message: Str.get($r('app.string.misc_import_invalid')), duration: 2000 });
        }
      }
    } catch (e) {
      Logger.error('SettingsBackupService', `${TAG} 从文件导入失败: ${JSON.stringify(e)}`);
      ToastQueue.show({ message: Str.get($r('app.string.misc_import_failed')), duration: 2000 });
    }
    return false;
  }

  // ── 自动备份 ──

  /**
   * 启用自动备份：通过 FilePicker 选择保存位置，持久化 URI 权限
   */
  static async enableAutoBackup(): Promise<boolean> {
    try {
      const json = await SettingsBackupService.exportAll();

      const documentPicker = new picker.DocumentViewPicker();
      const saveOptions = new picker.DocumentSaveOptions();
      saveOptions.newFileNames = ['vv-settings.mlbk'];
      saveOptions.fileSuffixChoices = ['.mlbk'];
      const uris = await documentPicker.save(saveOptions);

      if (uris && uris.length > 0) {
        const uri = uris[0];

        // 加密并写入当前设置
        const encrypted = await CryptoService.encrypt(json);
        const file = fileIo.openSync(uri, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
        fileIo.writeSync(file.fd, encrypted.buffer as ArrayBuffer);
        fileIo.closeSync(file);

        // 持久化文件 URI 访问权限
        if (canIUse(FOLDER_AUTHORIZATION_SYSCAP)) {
          try {
            const policies: fileShare.PolicyInfo[] = [{
              uri: uri,
              operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE,
            }];
            await fileShare.persistPermission(policies);
            Logger.info('SettingsBackupService', `${TAG} URI 权限已持久化: ${uri}`);
          } catch (e) {
            Logger.warn('SettingsBackupService', `${TAG} persistPermission 失败（可能不支持），仍保存 URI: ${JSON.stringify(e)}`);
          }
        } else {
          Logger.warn('SettingsBackupService', `${TAG} 设备不支持 FolderAuthorization，跳过权限持久化，仍保存 URI`);
        }

        // 保存 URI 到 Preferences
        await PreferencesUtil.put(AUTO_BACKUP_URI_KEY, uri);
        ToastQueue.show({ message: Str.get($r('app.string.misc_autobackup_on')), duration: 2000 });
        return true;
      }
    } catch (e) {
      Logger.error('SettingsBackupService', `${TAG} 启用自动备份失败: ${JSON.stringify(e)}`);
      ToastQueue.show({ message: Str.get($r('app.string.misc_autobackup_failed')), duration: 2000 });
    }
    return false;
  }

  /**
   * 关闭自动备份
   */
  static async disableAutoBackup(): Promise<void> {
    const uri = await PreferencesUtil.get<string>(AUTO_BACKUP_URI_KEY, '');
    if (uri) {
      // 不支持 FolderAuthorization 的设备本来就无法持久化权限，无权限可撤销
      if (canIUse(FOLDER_AUTHORIZATION_SYSCAP)) {
        try {
          await fileShare.revokePermission([{
            uri: uri,
            operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE,
          }]);
        } catch {
          // 忽略撤销失败
        }
      }
    }
    await PreferencesUtil.put(AUTO_BACKUP_URI_KEY, '');
    ToastQueue.show({ message: Str.get($r('app.string.misc_autobackup_off')), duration: 2000 });
  }

  /**
   * 是否已启用自动备份
   */
  static async isAutoBackupEnabled(): Promise<boolean> {
    const uri = await PreferencesUtil.get<string>(AUTO_BACKUP_URI_KEY, '');
    return uri.length > 0;
  }

  /**
   * 触发自动备份（防抖 3 秒）
   * 调用此方法后 3 秒内如果再次调用，会重置计时器。
   */
  static scheduleAutoSave(): void {
    if (autoSaveTimer !== undefined) {
      clearTimeout(autoSaveTimer);
    }
    autoSaveTimer = setTimeout(async () => {
      autoSaveTimer = undefined;
      await SettingsBackupService.doAutoSave();
    }, 3000);
  }

  /**
   * 执行自动备份（静默写入已授权的文件）
   */
  private static async doAutoSave(): Promise<void> {
    const uri = await PreferencesUtil.get<string>(AUTO_BACKUP_URI_KEY, '');
    if (!uri) return;

    try {
      // 尝试激活持久化权限（不支持 FolderAuthorization 的设备直接尝试写入）
      if (canIUse(FOLDER_AUTHORIZATION_SYSCAP)) {
        try {
          await fileShare.activatePermission([{
            uri: uri,
            operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE,
          }]);
        } catch {
          // activatePermission 失败不阻断，直接尝试写入
        }
      }

      const json = await SettingsBackupService.exportAll();
      const encrypted = await CryptoService.encrypt(json);
      const file = fileIo.openSync(uri, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, encrypted.buffer as ArrayBuffer);
      fileIo.closeSync(file);
      Logger.info('SettingsBackupService', `${TAG} 自动备份完成（已加密）`);
    } catch (e) {
      Logger.warn('SettingsBackupService', `${TAG} 自动备份失败（权限可能已过期）: ${JSON.stringify(e)}`);
      // 不弹 toast，静默失败
    }
  }

  /**
   * 检查当前是否有已保存的设置
   */
  static async hasSettings(): Promise<boolean> {
    try {
      const prefs = await PreferencesUtil.getPreferences();
      const all = await prefs.getAll();
      return Object.keys(all).length > 0;
    } catch {
      return false;
    }
  }

  /**
   * 导入设置；成功后重新加载内存状态，避免后台轮询用旧的内存状态覆盖已恢复的持久化数据。
   * 由 ComputerManager.withHostTableReplaced 包着调用。
   */
  private static async importThenReloadInMemory(json: string): Promise<number> {
    const count = await SettingsBackupService.importAll(json);
    if (count >= 0) {
      await SettingsBackupService.reloadInMemoryState();
    }
    return count;
  }

  /**
   * 导入后重新加载内存状态
   * 清除 NvHttp 缓存、重新加载 ComputerManager 的电脑列表。
   */
  private static async reloadInMemoryState(): Promise<void> {
    try {
      // 1. 清除 NvHttp 的 uniqueId 静态缓存，下次请求从文件重读
      NvHttp.clearCachedUniqueId();

      // 2. 重新加载 ComputerManager 的电脑列表
      const mgr = ComputerManager.getInstance();
      await mgr.reloadFromPersistence();

      // USB 共享网络的自定义网段不用在这里重读：importAll 经 UsbTetherMonitor.withSubnetsReplaced 写入，
      // 写入后它已经按存储里的新值重读并重新探测链路

      Logger.info('SettingsBackupService', `${TAG} 内存状态已重新加载`);
    } catch (e) {
      Logger.warn('SettingsBackupService', `${TAG} 重新加载内存状态失败: ${JSON.stringify(e)}`);
    }
  }
}
