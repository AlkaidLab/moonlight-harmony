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
 * 背景图组件
 * 可复用的页面背景图组件，支持网络图片和渐变叠加
 * 使用 SaveButton 安全控件保存图片，无需申请 WRITE_IMAGEVIDEO 权限
 */
import { AppColors } from '../common/Theme';
import { BackgroundImageUtil } from '../utils/BackgroundImageUtil';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ToastQueue } from '../utils/ToastQueue';
import { Logger } from '../common/Logger';
import { SuppressWarnings, SuppressWarningsType } from '@ohos.annotation';

interface PixelTile {
  col: number;
  row: number;
  ch: string;
  color: string;
}

interface TileStyle {
  ch: string;
  rgb: string;
  alpha: number;
}

// 色板按 60% 饱和度预混，alpha 已包含原装饰层的 0.55 透明度。
const TILE_PALETTE: TileStyle[] = [
  { ch: '+', rgb: '159,195,138', alpha: 119 },
  { ch: '+', rgb: '217,199,144', alpha: 119 },
  { ch: 'V', rgb: '150,119,94', alpha: 126 },
  { ch: 'V', rgb: '117,163,192', alpha: 119 },
  { ch: '+', rgb: '187,121,145', alpha: 112 },
  { ch: 'V', rgb: '143,114,168', alpha: 119 }
];
const SHADE_LEVELS: number[] = [0.35, 0.55, 0.8, 1.1, 1.4];
const SHADE_STEP = 4;
const GRAIN_SIZE = 48;

function tileNoise(col: number, row: number): number {
  let value = col * 374761393 + row * 668265263 + 0x51F15E;
  value = Math.imul(value ^ (value >>> 13), 1274126177);
  return (value ^ (value >>> 16)) & 0x7FFFFFFF;
}

function shadeAt(x: number, y: number): number {
  return SHADE_LEVELS[tileNoise(x, y) % SHADE_LEVELS.length];
}

// 在相邻的明暗采样点之间平滑过渡，避免出现方块边界。
function smoothStep(t: number): number {
  return t * t * (3 - 2 * t);
}

function tileColor(style: TileStyle, col: number, row: number, variation: number): string {
  const x = Math.floor(col / SHADE_STEP);
  const y = Math.floor(row / SHADE_STEP);
  const u = smoothStep(col / SHADE_STEP - x);
  const v = smoothStep(row / SHADE_STEP - y);
  const top = shadeAt(x, y) * (1 - u) + shadeAt(x + 1, y) * u;
  const bottom = shadeAt(x, y + 1) * (1 - u) + shadeAt(x + 1, y + 1) * u;
  const patch = top * (1 - v) + bottom * v;
  const grain = 0.8 + (tileNoise(col, row) % 41) / 100;
  const rgb = variation === 1 ? '37,31,28' : variation === 7 ? '241,235,220' : style.rgb;
  const alpha = variation === 1 ? 126 : variation === 7 ? 70 : style.alpha;
  return `rgba(${rgb},${Math.round(alpha * patch * grain) / 255})`;
}

// 竖屏网格，横屏时交换行列。
const PIXEL_MAP_COLS = 20;
const PIXEL_MAP_ROWS = 30;
function createPixelTiles(): PixelTile[] {
  const tiles: PixelTile[] = [];
  for (let r = 0; r < PIXEL_MAP_ROWS; r++) {
    for (let c = 0; c < PIXEL_MAP_COLS; c++) {
      const variation = (r * 31 + c * 17 + (r ^ c) * 5 + r * c * c) % 25;
      if (variation === 13) continue; // 保留原地图的空位。
      const paletteIndex = (r * 7 + c * 13 + r * c * 3 + (r * r + c * c) % 11) % TILE_PALETTE.length;
      const style = TILE_PALETTE[paletteIndex];
      tiles.push({ col: c, row: r, ch: style.ch, color: tileColor(style, c, r, variation) });
    }
  }
  return tiles;
}

const PIXEL_TILES = createPixelTiles();

// 各页面共用一张小纹理，避免全屏逐像素计算。
let paperGrain: ImageBitmap | undefined = undefined;

function grainTexture(): ImageBitmap {
  if (paperGrain) return paperGrain;
  const offscreen = new OffscreenCanvasRenderingContext2D(GRAIN_SIZE, GRAIN_SIZE);
  const pixels = offscreen.createImageData(GRAIN_SIZE, GRAIN_SIZE);
  const data = pixels.data;
  for (let i = 0; i < data.length; i += 4) {
    const noise = tileNoise(i / 4, 17);
    const tone = (noise & 1) === 0 ? 0 : 255;
    data[i] = tone;
    data[i + 1] = tone;
    data[i + 2] = tone;
    data[i + 3] = (noise >> 1) % 6;
  }
  offscreen.putImageData(pixels, 0, 0);
  paperGrain = offscreen.transferToImageBitmap();
  return paperGrain;
}

@Component
export struct BackgroundImage {
  @StorageProp('colorMode') @Watch('drawPixelMap') colorMode: ConfigurationConstant.ColorMode =
    ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
  @Prop @Watch('onImageUrlChanged') imageUrl: string = '';
  @Prop imageOpacity: number = 0.15;
  @Prop enableLongPressSave: boolean = true;
  @State showSaveDialog: boolean = false;
  // 淡入过渡效果：图片加载完成前透明度为 0
  @State currentOpacity: number = 0;
  // 标记网络壁纸是否已加载完成，用于控制默认装饰层淡出
  @State imageLoaded: boolean = false;
  // 记录上一次的 URL，检测变化时重置淡入
  private lastImageUrl: string = '';
  
  private backgroundUtil = BackgroundImageUtil.getInstance();
  private mapSettings: RenderingContextSettings = new RenderingContextSettings(true);
  private mapContext: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.mapSettings);
  private mapCanvasReady: boolean = false;
  private mapWidth: number = 0;
  private mapHeight: number = 0;

  private onImageUrlChanged(): void {
    this.currentOpacity = 0;
    this.imageLoaded = false;
    this.showSaveDialog = false;
    this.lastImageUrl = this.imageUrl;
  }
  
  /**
   * SaveButton 点击回调处理
   * 使用安全控件授权后保存图片到相册
   */
  @SuppressWarnings({ rules: [SuppressWarningsType.PERMISSION] })
  handleSaveButtonClick: SaveButtonCallback = async (
    event: ClickEvent, 
    result: SaveButtonOnClickResult, 
    error?: BusinessError
  ) => {
    if (result === SaveButtonOnClickResult.SUCCESS) {
      try {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        await this.backgroundUtil.saveImageToGallery(this.imageUrl, context);
      } catch (err) {
        Logger.error('BackgroundImage', 'BackgroundImage: 保存图片失败', err);
        const e = err as BusinessError;
        ToastQueue.show({ message: `保存失败: ${e.message || '未知错误'}` });
      }
    } else if (result === SaveButtonOnClickResult.TEMPORARY_AUTHORIZATION_FAILED) {
      Logger.error('BackgroundImage', 'BackgroundImage: 授权失败', error);
      ToastQueue.show({ message: '保存授权失败' });
    }
    this.showSaveDialog = false;
  };

  private drawGlow(x: number, y: number, rgb: string, alpha: number): void {
    const ctx = this.mapContext;
    const radius = Math.hypot(this.mapWidth, this.mapHeight) * 0.58;
    const glow = ctx.createRadialGradient(x, y, 0, x, y, radius);
    glow.addColorStop(0, `rgba(${rgb},${alpha})`);
    glow.addColorStop(1, `rgba(${rgb},0)`);
    ctx.fillStyle = glow;
    ctx.fillRect(0, 0, this.mapWidth, this.mapHeight);
  }

  private drawPaper(): void {
    const ctx = this.mapContext;
    const dark = this.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    if (dark) {
      ctx.fillStyle = '#101724';
      ctx.fillRect(0, 0, this.mapWidth, this.mapHeight);
    }
    this.drawGlow(this.mapWidth * 0.12, this.mapHeight * 0.1, '94,79,255', dark ? 0.12 : 0.05);
    this.drawGlow(this.mapWidth * 0.9, this.mapHeight * 0.9, '255,143,49', dark ? 0.07 : 0.05);
    const grain = ctx.createPattern(grainTexture(), 'repeat');
    if (grain) {
      ctx.fillStyle = grain;
      ctx.fillRect(0, 0, this.mapWidth, this.mapHeight);
    }
  }

  private drawPixelMap(): void {
    if (!this.mapCanvasReady || this.mapWidth <= 0 || this.mapHeight <= 0) return;
    const ctx = this.mapContext;
    // 横屏转置整张地图，让格子接近正方形，同时保留明暗分区。
    const landscape = this.mapWidth > this.mapHeight;
    const cellWidth = this.mapWidth / (landscape ? PIXEL_MAP_ROWS : PIXEL_MAP_COLS);
    const cellHeight = this.mapHeight / (landscape ? PIXEL_MAP_COLS : PIXEL_MAP_ROWS);
    ctx.clearRect(0, 0, this.mapWidth, this.mapHeight);
    this.drawPaper();
    // 字号取格子短边的 62.5%，为字符之间留出空隙。
    const fontVp = Math.min(cellWidth, cellHeight) * 0.625;
    ctx.font = `bold ${fontVp}vp HarmonyOS Mono`;
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    for (let index = 0; index < PIXEL_TILES.length; index++) {
      const tile = PIXEL_TILES[index];
      ctx.fillStyle = tile.color;
      const x = (landscape ? tile.row : tile.col) + 0.5;
      const y = (landscape ? tile.col : tile.row) + 0.5;
      ctx.fillText(tile.ch, x * cellWidth, y * cellHeight);
    }
  }

  build() {
    Stack() {
      // 纯色基础背景
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(AppColors.Background)

      // 用单个 Canvas 绘制像素地图，避免为每个字符创建组件。
      Canvas(this.mapContext)
        .width('100%')
        .height('100%')
        .opacity(this.imageLoaded ? 0 : 1)
        .animation({ duration: 600, curve: Curve.EaseOut })
        .onReady(() => {
          this.mapCanvasReady = true;
          this.drawPixelMap();
        })
        .onAreaChange((_oldValue: Area, newValue: Area) => {
          this.mapWidth = newValue.width as number;
          this.mapHeight = newValue.height as number;
          this.drawPixelMap();
        })

      // 网络图片背景 - 带淡入过渡效果（加载完成后会淡入覆盖装饰层）
      if (this.imageUrl && this.imageUrl.length > 0) {
        Image(this.imageUrl)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .opacity(this.currentOpacity)
          .animation({
            duration: 600,
            curve: Curve.EaseOut
          })
          .onAppear(() => {
            // URL 变化时重置透明度与加载标志
            if (this.lastImageUrl !== this.imageUrl) {
              this.currentOpacity = 0;
              this.imageLoaded = false;
              this.lastImageUrl = this.imageUrl;
            }
          })
          .onComplete(() => {
            // 图片加载完成，淡入到目标透明度，并通知装饰层淡出
            this.currentOpacity = this.imageOpacity;
            this.imageLoaded = true;
            // 仅在支持长按保存时预缓存图片数据
            if (this.enableLongPressSave) {
              this.backgroundUtil.preloadAndCacheImage(this.imageUrl);
            }
          })
          .onError(() => {
            // 加载失败保持装饰层显示
            this.imageLoaded = false;
            Logger.warn('BackgroundImage', 'BackgroundImage: 背景图加载失败', this.imageUrl);
          })
          .gesture(
            LongPressGesture({ repeat: false, duration: 800 })
              .onAction(() => {
                if (this.enableLongPressSave) {
                  this.showSaveDialog = true;
                }
              })
          )
        
        // 简化渐变叠加层 - 使用更少的颜色stops
        Column()
          .width('100%')
          .height('100%')
          .linearGradient({
            angle: 180,
            colors: [
              [AppColors.Background, 0.0],
              ['rgba(0,0,0,0)', 0.4],
              [AppColors.Background, 1.0]
            ]
          })
      }
    }
    .width('100%')
    .height('100%')
    .bindSheet($$this.showSaveDialog, this.SaveImageSheet(), {
      height: SheetSize.FIT_CONTENT,
      backgroundColor: AppColors.CardBackground,
      blurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
      preferType: SheetType.BOTTOM,
      title: { title: '保存背景图' }
    })
  }
  
  /**
   * 保存图片的底部弹窗
   * 使用 SaveButton 安全控件替代传统权限申请
   */
  @Builder
  SaveImageSheet() {
    Column() {
      Text('是否将当前背景图保存到相册？')
        .fontSize(14)
        .fontColor(AppColors.TextSecondary)
        .margin({ bottom: 24, top: 8 })
      
      Row({ space: 16 }) {
        Button('取消')
          .backgroundColor(AppColors.CardBackgroundHover)
          .fontColor(AppColors.TextPrimary)
          .height(44)
          .width('45%')
          .onClick(() => {
            this.showSaveDialog = false;
          })
        
        // 使用 SaveButton 安全控件
        SaveButton({ 
          icon: SaveIconStyle.FULL_FILLED, 
          text: SaveDescription.SAVE_IMAGE, 
          buttonType: ButtonType.Capsule 
        })
          .onClick(this.handleSaveButtonClick)
          .height(44)
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)
      .padding({ left: 16, right: 16, bottom: 24 })
    }
    .width('100%')
  }
}

/**
 * 简单背景图组件（无渐变）
 */
@Component
export struct SimpleBackgroundImage {
  @Prop imageUrl: string = '';
  @Prop imageOpacity: number = 0.2;

  build() {
    Stack() {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(AppColors.Background)

      if (this.imageUrl && this.imageUrl.length > 0) {
        Image(this.imageUrl)
          .width('100%')
          .height('100%')
          .objectFit(ImageFit.Cover)
          .opacity(this.imageOpacity)
      }
    }
    .width('100%')
    .height('100%')
  }
}
