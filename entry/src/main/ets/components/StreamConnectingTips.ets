import { Str } from '../common/Str';

/**
 * 串流连接中显示的小课堂提示。
 * 内容偏向真实存在但少有人知的隐藏技巧/小彩蛋，从历次 CHANGELOG 挖掘而来。
 * 目标：让用户每次连接都能学到一个新东西，而不是看到常见能力的复读。
 *
 * 在 StreamPage 的 ConnectingOverlay 中随机展示一条，让等待 launchApp / 首帧
 * 的几秒钟（HTTPS + TLS + RTSP + 解码器初始化）不至于纯黑等待。
 */
export const STREAM_CONNECTING_TIPS: readonly Resource[] = [
  // —— 隐藏手势 / 双击 / 长按彩蛋 ——
  $r('app.string.stream_tip_esc'),
  $r('app.string.stream_tip_start'),
  $r('app.string.stream_tip_overlay'),
  $r('app.string.stream_tip_double_bind'),
  $r('app.string.stream_tip_zoom'),
  $r('app.string.stream_tip_trackpad'),

  // —— 振动黑魔法（差异化卖点） ——
  $r('app.string.stream_tip_vibration'),
  $r('app.string.stream_tip_music'),
  $r('app.string.stream_tip_stereo'),
  $r('app.string.stream_tip_haptic'),

  // —— 画质冷知识 ——
  $r('app.string.stream_tip_hdr_vivid'),
  $r('app.string.stream_tip_xengine'),
  $r('app.string.stream_tip_upscale_auto'),
  $r('app.string.stream_tip_sdr_hdr'),
  $r('app.string.stream_tip_oled'),
  $r('app.string.stream_tip_position'),

  // —— 输入小技巧 ——
  $r('app.string.stream_tip_stick_mouse'),
  $r('app.string.stream_tip_gyro'),
  $r('app.string.stream_tip_ds_touchpad'),
  $r('app.string.stream_tip_usb_polling'),
  $r('app.string.stream_tip_switch'),
  $r('app.string.stream_tip_home'),

  // —— 界面彩蛋 / 高级技巧 ——
  $r('app.string.stream_tip_background'),
  $r('app.string.stream_tip_small_icons'),
  $r('app.string.stream_tip_theme'),
  $r('app.string.stream_tip_ime_lock'),
  $r('app.string.stream_tip_profiles'),
  $r('app.string.stream_tip_colors'),
  $r('app.string.stream_tip_honeycomb'),
  $r('app.string.stream_tip_snap'),
  $r('app.string.stream_tip_qr'),
  $r('app.string.stream_tip_super_cmd'),

  // —— 网络 / 连接小技巧 ——
  $r('app.string.stream_tip_pin_address'),
  $r('app.string.stream_tip_abr'),
  $r('app.string.stream_tip_live_bitrate'),
  $r('app.string.stream_tip_foundation'),

  // —— 安全 / 备份 / 战报 ——
  $r('app.string.stream_tip_backup'),
  $r('app.string.stream_tip_report')
];

/** 随机选一条提示语 */
export function pickRandomConnectingTip(): string {
  const idx = Math.floor(Math.random() * STREAM_CONNECTING_TIPS.length);
  return Str.get(STREAM_CONNECTING_TIPS[idx]);
}
