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
 * 快捷键编辑对话框
 *
 * 用于添加或编辑自定义快捷键
 */
import { ShortcutManager, Shortcut, KeyOption } from '../ShortcutManager';
import { AppAnimation } from '../../common/Theme';
import { Str } from '../../common/Str';

/**
 * 快捷键编辑数据（不包含 id 和 isBuiltin）
 */
export interface ShortcutEditData {
  name: string;
  keys: number[];
  keySequence?: number[][];
  icon?: string;
  color?: string;
}

export interface ShortcutEditorCallbacks {
  onSave: (data: ShortcutEditData) => void;
  onCancel: () => void;
}

@CustomDialog
export struct ShortcutEditorDialog {
  controller: CustomDialogController;
  editingShortcut?: Shortcut;  // 如果传入则为编辑模式
  /** 嵌入快捷菜单时仅编辑名称和按键，外观由菜单入口统一管理。 */
  showAppearanceOptions: boolean = true;
  callbacks: ShortcutEditorCallbacks = {
    onSave: () => {},
    onCancel: () => {}
  };
  
  // 编辑状态
  @State private name: string = '';
  @State private selectedKeys: number[] = [];
  @State private selectedIcon: string = '';
  @State private selectedColor: string = '#9DABB2';  // 莫兰迪蓝灰
  
  // 序列模式状态
  @State private isSequenceMode: boolean = false;
  @State private sequenceSteps: number[][] = [];
  
  // UI 状态
  @State private showKeyPicker: boolean = false;
  
  private shortcutManager = ShortcutManager.getInstance();
  private availableKeys: KeyOption[] = [];
  
  // 可选图标（空字符串表示不使用图标）
  private iconOptions: string[] = ['', '⌨️', '🎮', '🖥️', '📁', '🔧', '⚡', '🎯', '💡', '🔒', '🔓'];
  
  // 可选颜色 - 莫兰迪色系（低饱和度、温和柔和）
  private colorOptions: string[] = [
    '#9DABB2', '#A7B5AA', '#C5B4A0', '#B8A9C0', 
    '#C9A9A6', '#D4C5A9', '#8FA3AD', '#A8B4A5'
  ];
  
  // 保存编辑数据的临时对象
  private editData: ShortcutEditData = {
    name: '',
    keys: [],
    icon: undefined,
    color: undefined
  };
  
  /**
   * 保存快捷键
   */
  private saveShortcut(): void {
    this.editData.name = this.name;
    if (this.isSequenceMode) {
      this.editData.keys = [];
      this.editData.keySequence = this.sequenceSteps.map(step => [...step]);
    } else {
      this.editData.keys = this.selectedKeys;
      this.editData.keySequence = undefined;
    }
    this.editData.icon = this.selectedIcon || undefined;
    this.editData.color = this.selectedColor;
    this.callbacks.onSave(this.editData);
    this.controller.close();
  }
  
  aboutToAppear(): void {
    this.availableKeys = this.shortcutManager.getAvailableKeys();
    
    // 如果是编辑模式，加载现有数据
    if (this.editingShortcut) {
      this.name = this.editingShortcut.name;
      this.selectedKeys = [...this.editingShortcut.keys];
      this.selectedIcon = this.editingShortcut.icon || '';
      this.selectedColor = this.editingShortcut.color || '#9DABB2';  // 莫兰迪蓝灰
      // 加载序列模式数据
      if (this.editingShortcut.keySequence && this.editingShortcut.keySequence.length > 0) {
        this.isSequenceMode = true;
        this.sequenceSteps = this.editingShortcut.keySequence.map(step => [...step]);
      }
    }
  }
  
  build() {
    Column() {
      // 标题栏
      Row() {
        Text(this.editingShortcut ? Str.get($r('app.string.stream_shortcut_edit')) : Str.get($r('app.string.stream_shortcut_add')))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
        Blank()
        // 与其他弹层统一使用 xmark 符号（保留串流内的深色配色）
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(16)
          .fontColor(['#888888'])
          .padding(8)
          .onClick(() => {
            this.controller.close();
            this.callbacks.onCancel();
          })
      }
      .width('100%')
      .margin({ bottom: 12 })
      
      // 可滚动内容区
      Scroll() {
        Column() {
      // 名称和图标颜色在一行
      Row() {
        // 名称输入
        Column() {
          Text(Str.get($r('app.string.stream_shortcut_name')))
            .fontSize(11)
            .fontColor('#666')
            .margin({ bottom: 4 })
          TextInput({ placeholder: Str.get($r('app.string.stream_shortcut_name_hint')), text: this.name })
            .fontSize(13)
            .fontColor('#FFF')
            .placeholderColor('#555')
            .backgroundColor('#333')
            .borderRadius(6)
            .height(32)
            .onChange((value) => { this.name = value; })
        }
        .layoutWeight(1)
        
        // 图标选择
        if (this.showAppearanceOptions) {
          Column() {
            Text(Str.get($r('app.string.stream_shortcut_icon')))
              .fontSize(11)
              .fontColor('#666')
              .margin({ bottom: 4 })
            Row() {
              ForEach(this.iconOptions.slice(0, 6), (icon: string) => {
                Text(icon || '∅')
                  .fontSize(icon ? 16 : 12)
                  .fontColor(icon ? undefined : '#888')
                  .width(28)
                  .height(28)
                  .textAlign(TextAlign.Center)
                  .backgroundColor(this.selectedIcon === icon ? `#50${this.selectedColor.replace('#', '')}` : 'transparent')
                  .borderRadius(6)
                  .onClick(() => { this.selectedIcon = icon; })
              })
            }
          }
          .margin({ left: 12 })
        }
      }
      .width('100%')
      .margin({ bottom: 10 })
      
      // 颜色选择
      if (this.showAppearanceOptions) {
        Row() {
          Text(Str.get($r('app.string.stream_shortcut_color')))
            .fontSize(11)
            .fontColor('#666')
          Blank()
          ForEach(this.colorOptions, (color: string, index: number) => {
            Column()
              .width(22)
              .height(22)
              .backgroundColor(color)
              .borderRadius(11)
              .border({
                width: this.selectedColor.toUpperCase() === color.toUpperCase() ? 2 : 0,
                color: '#FFF'
              })
              .margin({ left: 6 })
              .onClick(() => { this.selectedColor = color; })
          }, (color: string) => color)  // 使用颜色值作为唯一 key
        }
        .width('100%')
        .margin({ bottom: 10 })
      }
      
      // 模式切换
      Row() {
        Text(Str.get($r('app.string.stream_shortcut_mode')))
          .fontSize(11)
          .fontColor('#666')
        Blank()
        Row() {
          Text(Str.get($r('app.string.stream_shortcut_combo')))
            .fontSize(10)
            .fontColor(this.isSequenceMode ? '#888' : '#FFF')
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .backgroundColor(this.isSequenceMode ? 'transparent' : '#444')
            .borderRadius(4)
            .onClick(() => { this.isSequenceMode = false; })
          Text(Str.get($r('app.string.stream_shortcut_sequence')))
            .fontSize(10)
            .fontColor(this.isSequenceMode ? '#FFF' : '#888')
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .backgroundColor(this.isSequenceMode ? '#444' : 'transparent')
            .borderRadius(4)
            .margin({ left: 2 })
            .onClick(() => { this.isSequenceMode = true; })
        }
        .backgroundColor('#2A2A2A')
        .borderRadius(6)
        .padding(2)
      }
      .width('100%')
      .margin({ bottom: 10 })

      // 按键序列步骤列表（序列模式）
      if (this.isSequenceMode) {
        Column() {
          Row() {
            Text(Str.get($r('app.string.stream_shortcut_steps')))
              .fontSize(11)
              .fontColor('#666')
            Text('  ' + Str.get($r('app.string.stream_shortcut_step_count'), this.sequenceSteps.length))
              .fontSize(10)
              .fontColor('#888')
            Blank()
            if (this.sequenceSteps.length > 0) {
              Text(Str.get($r('app.string.stream_shortcut_clear')))
                .fontSize(10)
                .fontColor('#FF6B6B')
                .onClick(() => { this.sequenceSteps = []; })
            }
          }
          .width('100%')
          .margin({ bottom: 4 })

          // 已有步骤
          if (this.sequenceSteps.length > 0) {
            Scroll() {
              Row() {
                ForEach(this.sequenceSteps, (step: number[], index) => {
                  Row() {
                    if (index > 0) {
                      Text('→')
                        .fontSize(11)
                        .fontColor('#555')
                        .margin({ left: 4, right: 4 })
                    }
                    Row() {
                      Text(this.shortcutManager.keysToDisplayText(step))
                        .fontSize(10)
                        .fontColor('#FFF')
                      Text('×')
                        .fontSize(9)
                        .fontColor('#888')
                        .margin({ left: 4 })
                        .onClick(() => {
                          this.sequenceSteps = this.sequenceSteps.filter((_, i) => i !== index);
                        })
                    }
                    .padding({ left: 6, right: 4, top: 3, bottom: 3 })
                    .backgroundColor('#444')
                    .borderRadius(4)
                  }
                })
              }
            }
            .width('100%')
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .height(28)
            .margin({ bottom: 6 })
          }
        }
        .width('100%')
        .margin({ bottom: 4 })
      }

      // 按键选择区
      Column() {
        Row() {
          Text(this.isSequenceMode ? Str.get($r('app.string.stream_shortcut_step_keys')) : Str.get($r('app.string.stream_shortcut_keys')))
            .fontSize(11)
            .fontColor('#666')
          Blank()
          if (this.selectedKeys.length > 0) {
            if (this.isSequenceMode) {
              Text(Str.get($r('app.string.stream_shortcut_add_step')))
                .fontSize(10)
                .fontColor('#4ECDC4')
                .onClick(() => {
                  if (this.selectedKeys.length > 0) {
                    this.sequenceSteps = [...this.sequenceSteps, [...this.selectedKeys]];
                    this.selectedKeys = [];
                  }
                })
            }
            Text(Str.get($r('app.string.stream_shortcut_clear')))
              .fontSize(10)
              .fontColor('#FF6B6B')
              .margin({ left: 8 })
              .onClick(() => { this.selectedKeys = []; })
          }
        }
        .width('100%')
        .margin({ bottom: 4 })
        
        // 已选按键显示
        Row() {
          if (this.selectedKeys.length === 0) {
            Text(this.isSequenceMode ? Str.get($r('app.string.stream_shortcut_step_hint')) : Str.get($r('app.string.stream_shortcut_keys_hint')))
              .fontSize(12)
              .fontColor('#555')
          } else {
            ForEach(this.selectedKeys, (keyCode: number, index) => {
              Row() {
                Text(this.getKeyName(keyCode))
                  .fontSize(11)
                  .fontColor('#FFF')
                Text('×')
                  .fontSize(9)
                  .fontColor('#888')
                  .margin({ left: 3 })
                  .onClick(() => {
                    this.selectedKeys = this.selectedKeys.filter((_, i) => i !== index);
                  })
              }
              .padding({ left: 6, right: 4, top: 3, bottom: 3 })
              .backgroundColor('#444')
              .borderRadius(4)
              .margin({ right: 4 })
            })
          }
        }
        .width('100%')
        .height(32)
        .padding({ left: 8, right: 8 })
        .backgroundColor('#333')
        .borderRadius(6)
        .alignItems(VerticalAlign.Center)
        
        // 按键选择器（由外层 Scroll 统一滚动，不再嵌套）
        this.KeyPicker()
      }
      .width('100%')
      .margin({ bottom: 10 })
      
      // 预览
      Row() {
        if (this.selectedIcon) {
          Text(this.selectedIcon)
            .fontSize(16)
            .margin({ right: 8 })
        }
        Column() {
          Text(this.name || Str.get($r('app.string.stream_shortcut_name')))
            .fontSize(13)
            .fontColor('#FFF')
          Text(this.getPreviewText())
            .fontSize(10)
            .fontColor('#888')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        Blank()
        Text(this.isSequenceMode ? Str.get($r('app.string.stream_shortcut_sequence_short')) : Str.get($r('app.string.stream_shortcut_preview')))
          .fontSize(10)
          .fontColor('#666')
      }
      .width('100%')
      .height(44)
      .padding({ left: 10, right: 10 })
      .backgroundColor(`#50${this.selectedColor.replace('#', '')}`)
      .borderRadius(8)
      .border({ width: 1, color: `#80${this.selectedColor.replace('#', '')}` })
      .margin({ bottom: 12 })
      
        } // Column inside Scroll
        .width('100%')
      } // Scroll end
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      
      // 操作按钮
      Row() {
        Button(Str.get($r('app.string.stream_cancel')))
          .fontSize(13)
          .fontColor('#AAA')
          .backgroundColor('#333')
          .borderRadius(8)
          .height(36)
          .layoutWeight(1)
          .onClick(() => {
            this.controller.close();
            this.callbacks.onCancel();
          })
        
        Button(Str.get($r('app.string.stream_save')))
          .fontSize(13)
          .fontColor('#FFF')
          .backgroundColor(this.canSave() ? this.selectedColor : '#444')
          .borderRadius(8)
          .height(36)
          .layoutWeight(1)
          .margin({ left: 10 })
          .enabled(this.canSave())
          .onClick(() => { this.saveShortcut(); })
      }
      .width('100%')
    }
    .width(320)
    .constraintSize({ maxHeight: '85%' })
    .padding(16)
    .backgroundColor('#1A1A1A')
    .borderRadius(14)
    .transition(TransitionEffect.OPACITY.animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })
      .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 }).animation({ duration: AppAnimation.Normal, curve: Curve.EaseOut })))
  }

  @Builder
  KeyPicker() {
    Column() {
      // 修饰键
      this.KeySection(Str.get($r('app.string.stream_keys_modifier')), 'modifier')
      // 功能键
      this.KeySection(Str.get($r('app.string.stream_keys_function')), 'function')
      // 方向键
      this.KeySection(Str.get($r('app.string.stream_keys_arrow')), 'arrow')
      // F键
      this.KeySection('F1-F12', 'fkey')
      // 字母
      this.KeySection(Str.get($r('app.string.stream_keys_letter')), 'letter')
      // 数字
      this.KeySection(Str.get($r('app.string.stream_keys_number')), 'number')
      // 符号
      this.KeySection(Str.get($r('app.string.stream_keys_symbol')), 'symbol')
      // 小键盘
      this.KeySection(Str.get($r('app.string.stream_keys_numpad')), 'numpad')
      // 媒体键
      this.KeySection(Str.get($r('app.string.stream_keys_media')), 'media')
    }
    .width('100%')
    .padding(8)
    .backgroundColor('#222')
    .borderRadius(8)
  }
  
  @Builder
  KeySection(title: string, category: string) {
    Column() {
      Text(title)
        .fontSize(10)
        .fontColor('#555')
        .width('100%')
        .margin({ bottom: 3, top: 4 })
      
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(this.getKeysByCategory(category), (key: KeyOption) => {
          this.KeyButton(key)
        })
      }
    }
  }
  
  @Builder
  KeyButton(key: KeyOption) {
    Text(key.shortName)
      .fontSize(10)
      .fontColor(this.selectedKeys.includes(key.code) ? '#B8CCD0' : '#AAA')  // 莫兰迪淡蓝
      .padding({ left: 6, right: 6, top: 4, bottom: 4 })
      .backgroundColor(this.selectedKeys.includes(key.code) ? '#334ECDC4' : '#333')
      .borderRadius(4)
      .margin({ right: 4, bottom: 4 })
      .onClick(() => {
        if (this.selectedKeys.includes(key.code)) {
          this.selectedKeys = this.selectedKeys.filter(k => k !== key.code);
        } else if (this.selectedKeys.length < 4) {
          this.selectedKeys = [...this.selectedKeys, key.code];
        }
      })
  }
  
  private getKeyName(code: number): string {
    const key = this.availableKeys.find(k => k.code === code);
    return key ? key.shortName : `0x${code.toString(16)}`;
  }
  
  private getKeysByCategory(category: string): KeyOption[] {
    switch (category) {
      case 'modifier':
        return this.availableKeys.filter(k => 
          [0x11, 0x12, 0x10, 0x5B].includes(k.code));
      case 'function':
        return this.availableKeys.filter(k => 
          [0x1B, 0x09, 0x2E, 0x0D, 0x08, 0x20, 0x2D, 0x24, 0x23, 0x21, 0x22, 0x2C, 0x91, 0x13, 0x14, 0x90].includes(k.code));
      case 'arrow':
        return this.availableKeys.filter(k => 
          [0x25, 0x26, 0x27, 0x28].includes(k.code));
      case 'fkey':
        return this.availableKeys.filter(k => 
          k.code >= 0x70 && k.code <= 0x7B);
      case 'letter':
        return this.availableKeys.filter(k => 
          k.code >= 0x41 && k.code <= 0x5A);
      case 'number':
        return this.availableKeys.filter(k => 
          k.code >= 0x30 && k.code <= 0x39);
      case 'numpad':
        return this.availableKeys.filter(k => 
          k.code >= 0x60 && k.code <= 0x6F);
      case 'symbol':
        return this.availableKeys.filter(k => 
          [0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xDB, 0xDC, 0xDD, 0xDE].includes(k.code));
      case 'media':
        return this.availableKeys.filter(k => 
          [0xAD, 0xAE, 0xAF, 0xB0, 0xB1, 0xB2, 0xB3].includes(k.code));
      default:
        return [];
    }
  }
  
  private canSave(): boolean {
    if (this.name.trim().length === 0) return false;
    if (this.isSequenceMode) {
      return this.sequenceSteps.length > 0;
    }
    return this.selectedKeys.length > 0;
  }

  /**
   * 获取预览显示文本
   */
  private getPreviewText(): string {
    if (this.isSequenceMode) {
      if (this.sequenceSteps.length === 0) return '--';
      return this.sequenceSteps
        .map(step => this.shortcutManager.keysToDisplayText(step))
        .join(' → ');
    }
    return this.selectedKeys.length > 0
      ? this.shortcutManager.keysToDisplayText(this.selectedKeys)
      : '--';
  }
}
