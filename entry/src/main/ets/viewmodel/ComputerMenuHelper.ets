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
 * 电脑菜单辅助类
 * 
 * 负责生成电脑操作菜单的配置
 */
import { OptionItem } from '../components/dialogs/OptionPickerDialog';
import { ObservableComputer } from './ComputerViewModel';
import { Str } from '../common/Str';

/**
 * 菜单动作回调接口
 */
export interface ComputerMenuCallbacks {
  /** 发送唤醒包 */
  onWake: (computer: ObservableComputer) => void;
  /** 配对 */
  onPair: (computer: ObservableComputer) => void;
  /** 恢复游戏 */
  onResumeGame: (computer: ObservableComputer) => void | Promise<void>;
  /** 退出游戏 */
  onQuitGame: (computer: ObservableComputer) => void;
  /** 应用列表 */
  onAppList: (computer: ObservableComputer) => void;
  /** 访问主机 WebUI */
  onHostWebUi: (computer: ObservableComputer) => void;
  /** 取消配对 */
  onUnpair: (computer: ObservableComputer) => void;
  /** 休眠电脑 */
  onSleep: (computer: ObservableComputer) => void;
  /** 网络测试 */
  onTestNetwork: (computer: ObservableComputer) => void;
  /** 查看详情 */
  onShowDetails: (computer: ObservableComputer) => void;
  /** 删除电脑 */
  onDelete: (computer: ObservableComputer) => void;
}

/**
 * 菜单生成结果
 */
export interface ComputerMenuResult {
  /** 菜单选项 */
  options: OptionItem[];
  /** 动作映射 */
  actionMap: Map<string, () => void>;
}

/**
 * 电脑菜单辅助类
 */
export class ComputerMenuHelper {
  /**
   * 生成电脑操作菜单
   */
  static generateMenu(computer: ObservableComputer, callbacks: ComputerMenuCallbacks): ComputerMenuResult {
    const options: OptionItem[] = [];
    const actionMap = new Map<string, () => void>();
    let actionIndex = 0;
    
    // 离线状态 - 显示唤醒选项
    if (!computer.isOnline) {
      const key = `action_${actionIndex++}`;
      actionMap.set(key, () => callbacks.onWake(computer));
      options.push({
        title: Str.get($r('app.string.main_wol')),
        subtitle: Str.get($r('app.string.main_wol_desc')),
        value: key
      });
    } 
    // 在线未配对 - 显示配对选项
    else if (!computer.isPaired) {
      const key = `action_${actionIndex++}`;
      actionMap.set(key, () => callbacks.onPair(computer));
      options.push({
        title: Str.get($r('app.string.main_pair')),
        subtitle: Str.get($r('app.string.main_pair_desc')),
        value: key
      });
    } 
    // 已配对
    else {
      // 正在游戏 - 显示游戏相关选项
      if (computer.isGaming) {
        const resumeKey = `action_${actionIndex++}`;
        actionMap.set(resumeKey, () => callbacks.onResumeGame(computer));
        options.push({
          title: Str.get($r('app.string.main_resume_game')),
          subtitle: Str.get($r('app.string.main_resume_game_desc')),
          value: resumeKey
        });
        
        const quitKey = `action_${actionIndex++}`;
        actionMap.set(quitKey, () => callbacks.onQuitGame(computer));
        options.push({
          title: Str.get($r('app.string.main_quit_game')),
          subtitle: Str.get($r('app.string.main_quit_game_desc')),
          value: quitKey
        });
      }
      
      // 应用列表
      const appListKey = `action_${actionIndex++}`;
      actionMap.set(appListKey, () => callbacks.onAppList(computer));
      options.push({
        title: Str.get($r('app.string.main_apps')),
        subtitle: Str.get($r('app.string.main_apps_desc')),
        value: appListKey
      });

      const hostWebUiKey = `action_${actionIndex++}`;
      actionMap.set(hostWebUiKey, () => callbacks.onHostWebUi(computer));
      options.push({
        title: 'host Settings',
        subtitle: Str.get($r('app.string.main_webui_desc')),
        value: hostWebUiKey
      });
      
      // 取消配对
      const unpairKey = `action_${actionIndex++}`;
      actionMap.set(unpairKey, () => callbacks.onUnpair(computer));
      options.push({
        title: Str.get($r('app.string.main_unpair')),
        subtitle: Str.get($r('app.string.main_unpair_desc')),
        value: unpairKey
      });
      
      // 休眠电脑
      const sleepKey = `action_${actionIndex++}`;
      actionMap.set(sleepKey, () => callbacks.onSleep(computer));
      options.push({
        title: Str.get($r('app.string.main_sleep_pc')),
        subtitle: Str.get($r('app.string.main_sleep_pc_desc')),
        value: sleepKey
      });
    }
    
    // 通用选项
    const networkKey = `action_${actionIndex++}`;
    actionMap.set(networkKey, () => callbacks.onTestNetwork(computer));
    options.push({
      title: Str.get($r('app.string.main_net_test')),
      subtitle: Str.get($r('app.string.main_net_test_desc')),
      value: networkKey
    });
    
    const detailsKey = `action_${actionIndex++}`;
    actionMap.set(detailsKey, () => callbacks.onShowDetails(computer));
    options.push({
      title: Str.get($r('app.string.main_details')),
      subtitle: Str.get($r('app.string.main_details_pc_desc')),
      value: detailsKey
    });
    
    const deleteKey = `action_${actionIndex++}`;
    actionMap.set(deleteKey, () => callbacks.onDelete(computer));
    options.push({
      title: Str.get($r('app.string.main_delete_pc')),
      subtitle: Str.get($r('app.string.main_delete_pc_desc')),
      value: deleteKey
    });
    
    return { options, actionMap };
  }
}
