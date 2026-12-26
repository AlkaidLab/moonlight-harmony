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
 * 设备传感器测试视图
 * 用于测试设备内置陀螺仪和加速度计的数据采集和方向校正
 * 验证设备传感器回退机制是否正常工作
 */

import { DeviceSensorService, LI_MOTION_TYPE_ACCEL, LI_MOTION_TYPE_GYRO } from '../../service/input/DeviceSensorService';
import { AppColors } from '../../common/Theme';
import { Str } from '../../common/Str';

// @Builder 按引用传参接口
interface AxisBarParams {
  axis: string;
  value: number;
  maxRange: number;
  color: string;
}

// 传感器数据记录
class SensorDataRecord {
  timestamp: string;
  motionType: number;
  x: number;
  y: number;
  z: number;

  constructor(motionType: number, x: number, y: number, z: number) {
    this.timestamp = new Date().toLocaleTimeString();
    this.motionType = motionType;
    this.x = x;
    this.y = y;
    this.z = z;
  }
}

@Component
export struct SensorTestView {
  // 传感器服务
  private sensorService: DeviceSensorService = DeviceSensorService.getInstance();

  // 传感器可用性
  @State gyroAvailable: boolean = false;
  @State accelAvailable: boolean = false;

  // 传感器活跃状态
  @State gyroActive: boolean = false;
  @State accelActive: boolean = false;

  // 测试频率
  @State testReportRateHz: number = 100;

  // 实时传感器数据
  @State gyroX: number = 0;
  @State gyroY: number = 0;
  @State gyroZ: number = 0;
  @State accelX: number = 0;
  @State accelY: number = 0;
  @State accelZ: number = 0;

  // 设备方向
  @State deviceRotation: number = 0;

  // 数据采集统计
  @State gyroDataCount: number = 0;
  @State accelDataCount: number = 0;
  @State lastGyroUpdateTime: number = 0;
  @State lastAccelUpdateTime: number = 0;
  @State gyroEffectiveRate: number = 0;
  @State accelEffectiveRate: number = 0;

  // 历史最大值追踪（用于验证数据范围）
  @State gyroMaxAbs: number = 0;
  @State accelMaxAbs: number = 0;

  // 日志
  @State logMessages: string[] = [];

  // 内部缓冲区（传感器回调线程写入，定时器读取后同步到 @State）
  private refreshTimer: number = -1;
  private gyroCountInternal: number = 0;
  private accelCountInternal: number = 0;
  private lastRateCalcTime: number = 0;
  private gyroCountAtLastCalc: number = 0;
  private accelCountAtLastCalc: number = 0;
  private internalGyroX: number = 0;
  private internalGyroY: number = 0;
  private internalGyroZ: number = 0;
  private internalAccelX: number = 0;
  private internalAccelY: number = 0;
  private internalAccelZ: number = 0;
  private internalGyroMaxAbs: number = 0;
  private internalAccelMaxAbs: number = 0;

  aboutToAppear(): void {
    this.addLog(Str.get($r('app.string.misc_sensor_init')));
    this.checkAvailability();
    this.startRefreshTimer();
  }

  aboutToDisappear(): void {
    this.stopAllTests();
    this.clearRefreshTimer();
  }

  private checkAvailability(): void {
    this.gyroAvailable = this.sensorService.hasGyroscope();
    this.accelAvailable = this.sensorService.hasAccelerometer();
    this.addLog(Str.get($r('app.string.misc_gyroscope')) + ': ' + (this.gyroAvailable ? Str.get($r('app.string.misc_available')) : Str.get($r('app.string.misc_unavailable'))));
    this.addLog(Str.get($r('app.string.misc_accelerometer')) + ': ' + (this.accelAvailable ? Str.get($r('app.string.misc_available')) : Str.get($r('app.string.misc_unavailable'))));
    this.deviceRotation = this.sensorService.getCurrentRotation();
    this.addLog(Str.get($r('app.string.misc_orientation')) + `: ${this.deviceRotation}°`);
  }

  private startRefreshTimer(): void {
    this.lastRateCalcTime = Date.now();
    this.refreshTimer = setInterval(() => {
      // 将内部缓冲区同步到 @State 变量，驱动 UI 刷新
      // 传感器回调写入 internal* 变量（非 @State），此处拷贝到 @State 触发重绘
      this.gyroX = this.internalGyroX;
      this.gyroY = this.internalGyroY;
      this.gyroZ = this.internalGyroZ;
      this.accelX = this.internalAccelX;
      this.accelY = this.internalAccelY;
      this.accelZ = this.internalAccelZ;
      this.gyroMaxAbs = this.internalGyroMaxAbs;
      this.accelMaxAbs = this.internalAccelMaxAbs;
      this.gyroDataCount = this.gyroCountInternal;
      this.accelDataCount = this.accelCountInternal;

      // 计算有效采样率
      const now = Date.now();
      const elapsed = (now - this.lastRateCalcTime) / 1000;
      if (elapsed >= 1.0) {
        this.gyroEffectiveRate = Math.round(
          (this.gyroCountInternal - this.gyroCountAtLastCalc) / elapsed
        );
        this.accelEffectiveRate = Math.round(
          (this.accelCountInternal - this.accelCountAtLastCalc) / elapsed
        );
        this.gyroCountAtLastCalc = this.gyroCountInternal;
        this.accelCountAtLastCalc = this.accelCountInternal;
        this.lastRateCalcTime = now;
      }

      this.gyroActive = this.sensorService.isGyroActive();
      this.accelActive = this.sensorService.isAccelActive();
      this.deviceRotation = this.sensorService.getCurrentRotation();
    }, 100) as number; // 10Hz UI 刷新
  }

  private clearRefreshTimer(): void {
    if (this.refreshTimer !== -1) {
      clearInterval(this.refreshTimer);
      this.refreshTimer = -1;
    }
  }

  /**
   * 启动陀螺仪测试
   */
  private startGyroTest(): void {
    if (!this.gyroAvailable) {
      this.addLog(Str.get($r('app.string.misc_sensor_no_gyro')));
      return;
    }

    // 设置数据回调 — 写入内部缓冲区，由定时器同步到 @State
    this.sensorService.setDataCallback(
      (controllerNumber: number, motionType: number, x: number, y: number, z: number) => {
        if (motionType === LI_MOTION_TYPE_GYRO) {
          this.internalGyroX = x;
          this.internalGyroY = y;
          this.internalGyroZ = z;
          this.gyroCountInternal++;
          const maxVal = Math.max(Math.abs(x), Math.abs(y), Math.abs(z));
          if (maxVal > this.internalGyroMaxAbs) {
            this.internalGyroMaxAbs = maxVal;
          }
        } else if (motionType === LI_MOTION_TYPE_ACCEL) {
          this.internalAccelX = x;
          this.internalAccelY = y;
          this.internalAccelZ = z;
          this.accelCountInternal++;
          const maxVal = Math.max(Math.abs(x), Math.abs(y), Math.abs(z));
          if (maxVal > this.internalAccelMaxAbs) {
            this.internalAccelMaxAbs = maxVal;
          }
        }
      }
    );

    this.sensorService.setControllerNumber(0);
    this.sensorService.setMotionEventState(LI_MOTION_TYPE_GYRO, this.testReportRateHz);
    this.gyroActive = true;
    this.addLog(Str.get($r('app.string.misc_sensor_gyro_started'), this.testReportRateHz));
  }

  /**
   * 停止陀螺仪测试
   */
  private stopGyroTest(): void {
    this.sensorService.setMotionEventState(LI_MOTION_TYPE_GYRO, 0);
    this.gyroActive = false;
    this.addLog(Str.get($r('app.string.misc_sensor_gyro_stopped')));
  }

  /**
   * 启动加速度计测试
   */
  private startAccelTest(): void {
    if (!this.accelAvailable) {
      this.addLog(Str.get($r('app.string.misc_sensor_no_accel')));
      return;
    }

    // 确保数据回调已设置 — 写入内部缓冲区，由定时器同步到 @State
    this.sensorService.setDataCallback(
      (controllerNumber: number, motionType: number, x: number, y: number, z: number) => {
        if (motionType === LI_MOTION_TYPE_GYRO) {
          this.internalGyroX = x;
          this.internalGyroY = y;
          this.internalGyroZ = z;
          this.gyroCountInternal++;
          const maxVal = Math.max(Math.abs(x), Math.abs(y), Math.abs(z));
          if (maxVal > this.internalGyroMaxAbs) {
            this.internalGyroMaxAbs = maxVal;
          }
        } else if (motionType === LI_MOTION_TYPE_ACCEL) {
          this.internalAccelX = x;
          this.internalAccelY = y;
          this.internalAccelZ = z;
          this.accelCountInternal++;
          const maxVal = Math.max(Math.abs(x), Math.abs(y), Math.abs(z));
          if (maxVal > this.internalAccelMaxAbs) {
            this.internalAccelMaxAbs = maxVal;
          }
        }
      }
    );

    this.sensorService.setControllerNumber(0);
    this.sensorService.setMotionEventState(LI_MOTION_TYPE_ACCEL, this.testReportRateHz);
    this.accelActive = true;
    this.addLog(Str.get($r('app.string.misc_sensor_accel_started'), this.testReportRateHz));
  }

  /**
   * 停止加速度计测试
   */
  private stopAccelTest(): void {
    this.sensorService.setMotionEventState(LI_MOTION_TYPE_ACCEL, 0);
    this.accelActive = false;
    this.addLog(Str.get($r('app.string.misc_sensor_accel_stopped')));
  }

  /**
   * 停止所有测试
   */
  private stopAllTests(): void {
    this.sensorService.disableAll();
    this.sensorService.setDataCallback(null);
    this.gyroActive = false;
    this.accelActive = false;
    this.addLog(Str.get($r('app.string.misc_sensor_all_stopped')));
  }

  /**
   * 重置统计数据
   */
  private resetStats(): void {
    this.gyroCountInternal = 0;
    this.accelCountInternal = 0;
    this.gyroDataCount = 0;
    this.accelDataCount = 0;
    this.gyroMaxAbs = 0;
    this.accelMaxAbs = 0;
    this.internalGyroMaxAbs = 0;
    this.internalAccelMaxAbs = 0;
    this.gyroEffectiveRate = 0;
    this.accelEffectiveRate = 0;
    this.gyroCountAtLastCalc = 0;
    this.accelCountAtLastCalc = 0;
    this.lastRateCalcTime = Date.now();
    this.addLog(Str.get($r('app.string.misc_sensor_stats_reset')));
  }

  addLog(message: string): void {
    const timestamp = new Date().toLocaleTimeString();
    this.logMessages = [`[${timestamp}] ${message}`, ...this.logMessages.slice(0, 49)];
  }

  private formatValue(value: number): string {
    return value.toFixed(3);
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        // 传感器可用性状态
        this.buildAvailabilitySection()

        // 测试控制
        this.buildControlSection()

        // 陀螺仪数据展示
        this.buildGyroDataSection()

        // 加速度计数据展示
        this.buildAccelDataSection()

        // 设备方向信息
        this.buildOrientationSection()

        // 统计信息
        this.buildStatsSection()

        // 日志
        this.buildLogSection()
      }
      .width('100%')
      .padding(16)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppColors.Background)
  }

  @Builder
  buildAvailabilitySection() {
    Column({ space: 8 }) {
      Text(Str.get($r('app.string.misc_sensor_availability')))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppColors.TextPrimary)
        .width('100%')

      Row({ space: 16 }) {
        Row({ space: 8 }) {
          Ellipse()
            .width(12)
            .height(12)
            .fill(this.gyroAvailable
              ? (this.gyroActive ? '#4CAF50' : '#FFC107')
              : '#F44336')
          Column({ space: 2 }) {
            Text(Str.get($r('app.string.misc_gyroscope')))
              .fontSize(14)
              .fontColor(AppColors.TextPrimary)
            Text(this.gyroAvailable
              ? (this.gyroActive ? Str.get($r('app.string.misc_sampling')) : Str.get($r('app.string.misc_available')))
              : Str.get($r('app.string.misc_unavailable')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
          }
        }

        Row({ space: 8 }) {
          Ellipse()
            .width(12)
            .height(12)
            .fill(this.accelAvailable
              ? (this.accelActive ? '#4CAF50' : '#FFC107')
              : '#F44336')
          Column({ space: 2 }) {
            Text(Str.get($r('app.string.misc_accelerometer')))
              .fontSize(14)
              .fontColor(AppColors.TextPrimary)
            Text(this.accelAvailable
              ? (this.accelActive ? Str.get($r('app.string.misc_sampling')) : Str.get($r('app.string.misc_available')))
              : Str.get($r('app.string.misc_unavailable')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
          }
        }

        Row({ space: 8 }) {
          Ellipse()
            .width(12)
            .height(12)
            .fill('#2196F3')
          Column({ space: 2 }) {
            Text(Str.get($r('app.string.misc_orientation')))
              .fontSize(14)
              .fontColor(AppColors.TextPrimary)
            Text(`${this.deviceRotation}°`)
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
          }
        }
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceEvenly)
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppColors.Surface)
    .borderRadius(12)
  }

  @Builder
  buildControlSection() {
    Column({ space: 12 }) {
      Text(Str.get($r('app.string.misc_test_controls')))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppColors.TextPrimary)
        .width('100%')

      // 频率选择
      Row({ space: 8 }) {
        Text(Str.get($r('app.string.misc_sample_rate')))
          .fontSize(13)
          .fontColor(AppColors.TextSecondary)

        this.buildRateButton(50)
        this.buildRateButton(100)
        this.buildRateButton(200)
      }
      .width('100%')

      // 操作按钮
      Row({ space: 8 }) {
        Button(this.gyroActive ? Str.get($r('app.string.misc_stop_gyro')) : Str.get($r('app.string.misc_start_gyro')))
          .onClick(() => {
            if (this.gyroActive) {
              this.stopGyroTest();
            } else {
              this.startGyroTest();
            }
          })
          .backgroundColor(this.gyroActive ? AppColors.Error : AppColors.Success)
          .fontColor(AppColors.TextOnPrimary)
          .fontSize(13)
          .height(36)
          .padding({ left: 14, right: 14 })
          .borderRadius(18)
          .enabled(this.gyroAvailable)

        Button(this.accelActive ? Str.get($r('app.string.misc_stop_accel')) : Str.get($r('app.string.misc_start_accel')))
          .onClick(() => {
            if (this.accelActive) {
              this.stopAccelTest();
            } else {
              this.startAccelTest();
            }
          })
          .backgroundColor(this.accelActive ? AppColors.Error : AppColors.Success)
          .fontColor(AppColors.TextOnPrimary)
          .fontSize(13)
          .height(36)
          .padding({ left: 14, right: 14 })
          .borderRadius(18)
          .enabled(this.accelAvailable)

        Button(Str.get($r('app.string.misc_stop_all')))
          .onClick(() => {
            this.stopAllTests();
          })
          .backgroundColor(AppColors.SurfaceDark)
          .fontColor(AppColors.TextPrimary)
          .fontSize(13)
          .height(36)
          .padding({ left: 14, right: 14 })
          .borderRadius(18)
          .enabled(this.gyroActive || this.accelActive)
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)

      // 重置统计
      Row() {
        Button(Str.get($r('app.string.misc_reset_stats')))
          .onClick(() => {
            this.resetStats();
          })
          .backgroundColor(AppColors.Primary)
          .fontColor(AppColors.TextOnPrimary)
          .fontSize(13)
          .height(36)
          .padding({ left: 14, right: 14 })
          .borderRadius(18)

        Button(Str.get($r('app.string.misc_refresh_availability')))
          .onClick(() => {
            this.checkAvailability();
          })
          .backgroundColor(AppColors.Primary)
          .fontColor(AppColors.TextOnPrimary)
          .fontSize(13)
          .height(36)
          .padding({ left: 14, right: 14 })
          .borderRadius(18)
          .margin({ left: 8 })
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppColors.Surface)
    .borderRadius(12)
  }

  @Builder
  buildRateButton(rate: number) {
    Text(`${rate}Hz`)
      .fontSize(12)
      .fontColor(this.testReportRateHz === rate ? AppColors.TextOnPrimary : AppColors.TextSecondary)
      .backgroundColor(this.testReportRateHz === rate ? AppColors.Primary : AppColors.SurfaceDark)
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .borderRadius(14)
      .onClick(() => {
        this.testReportRateHz = rate;
        this.addLog(Str.get($r('app.string.misc_sensor_rate_set'), rate));
        // 如果当前正在采集，重新以新频率启动
        if (this.gyroActive) {
          this.sensorService.setMotionEventState(LI_MOTION_TYPE_GYRO, rate);
          this.addLog(Str.get($r('app.string.misc_sensor_gyro_restarted'), rate));
        }
        if (this.accelActive) {
          this.sensorService.setMotionEventState(LI_MOTION_TYPE_ACCEL, rate);
          this.addLog(Str.get($r('app.string.misc_sensor_accel_restarted'), rate));
        }
      })
  }

  @Builder
  buildGyroDataSection() {
    Column({ space: 8 }) {
      Row() {
        Text(Str.get($r('app.string.misc_gyro_data')))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
        Blank()
        if (this.gyroActive) {
          Text(`${this.gyroEffectiveRate} Hz`)
            .fontSize(12)
            .fontColor('#4CAF50')
            .fontFamily('monospace')
        }
      }
      .width('100%')

      if (!this.gyroActive && this.gyroDataCount === 0) {
        Text(Str.get($r('app.string.misc_gyro_hint')))
          .fontSize(12)
          .fontColor(AppColors.TextSecondary)
          .textAlign(TextAlign.Center)
          .padding(12)
      } else {
        // 三轴数据条
        this.buildAxisBar({ axis: 'X', value: this.gyroX, maxRange: 500, color: '#F44336' })
        this.buildAxisBar({ axis: 'Y', value: this.gyroY, maxRange: 500, color: '#4CAF50' })
        this.buildAxisBar({ axis: 'Z', value: this.gyroZ, maxRange: 500, color: '#2196F3' })

        // 数值显示
        Row({ space: 16 }) {
          Column({ space: 2 }) {
            Text('X (deg/s)')
              .fontSize(10)
              .fontColor(AppColors.TextTertiary)
            Text(this.formatValue(this.gyroX))
              .fontSize(14)
              .fontColor('#F44336')
              .fontFamily('monospace')
          }
          Column({ space: 2 }) {
            Text('Y (deg/s)')
              .fontSize(10)
              .fontColor(AppColors.TextTertiary)
            Text(this.formatValue(this.gyroY))
              .fontSize(14)
              .fontColor('#4CAF50')
              .fontFamily('monospace')
          }
          Column({ space: 2 }) {
            Text('Z (deg/s)')
              .fontSize(10)
              .fontColor(AppColors.TextTertiary)
            Text(this.formatValue(this.gyroZ))
              .fontSize(14)
              .fontColor('#2196F3')
              .fontFamily('monospace')
          }
        }
        .width('100%')
        .justifyContent(FlexAlign.SpaceEvenly)
        .margin({ top: 4 })
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppColors.Surface)
    .borderRadius(12)
  }

  @Builder
  buildAccelDataSection() {
    Column({ space: 8 }) {
      Row() {
        Text(Str.get($r('app.string.misc_accel_data')))
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
        Blank()
        if (this.accelActive) {
          Text(`${this.accelEffectiveRate} Hz`)
            .fontSize(12)
            .fontColor('#4CAF50')
            .fontFamily('monospace')
        }
      }
      .width('100%')

      if (!this.accelActive && this.accelDataCount === 0) {
        Text(Str.get($r('app.string.misc_accel_hint')))
          .fontSize(12)
          .fontColor(AppColors.TextSecondary)
          .textAlign(TextAlign.Center)
          .padding(12)
      } else {
        // 三轴数据条
        this.buildAxisBar({ axis: 'X', value: this.accelX, maxRange: 20, color: '#FF9800' })
        this.buildAxisBar({ axis: 'Y', value: this.accelY, maxRange: 20, color: '#9C27B0' })
        this.buildAxisBar({ axis: 'Z', value: this.accelZ, maxRange: 20, color: '#00BCD4' })

        // 数值显示
        Row({ space: 16 }) {
          Column({ space: 2 }) {
            Text('X (m/s²)')
              .fontSize(10)
              .fontColor(AppColors.TextTertiary)
            Text(this.formatValue(this.accelX))
              .fontSize(14)
              .fontColor('#FF9800')
              .fontFamily('monospace')
          }
          Column({ space: 2 }) {
            Text('Y (m/s²)')
              .fontSize(10)
              .fontColor(AppColors.TextTertiary)
            Text(this.formatValue(this.accelY))
              .fontSize(14)
              .fontColor('#9C27B0')
              .fontFamily('monospace')
          }
          Column({ space: 2 }) {
            Text('Z (m/s²)')
              .fontSize(10)
              .fontColor(AppColors.TextTertiary)
            Text(this.formatValue(this.accelZ))
              .fontSize(14)
              .fontColor('#00BCD4')
              .fontFamily('monospace')
          }
        }
        .width('100%')
        .justifyContent(FlexAlign.SpaceEvenly)
        .margin({ top: 4 })

        // 重力提示
        Row({ space: 4 }) {
          Image($r('app.media.ic_lightbulb'))
            .width(11).height(11).fillColor(AppColors.TextTertiary)
          Text(Str.get($r('app.string.misc_accel_total'), this.formatValue(Math.sqrt(this.accelX * this.accelX + this.accelY * this.accelY + this.accelZ * this.accelZ))))
            .fontSize(11)
            .fontColor(AppColors.TextTertiary)
        }
        .width('100%')
        .margin({ top: 4 })
      }
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppColors.Surface)
    .borderRadius(12)
  }

  @Builder
  buildAxisBar($$: AxisBarParams) {
    Row({ space: 8 }) {
      Text($$.axis)
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor($$.color)
        .width(16)

      Stack() {
        // 背景
        Row()
          .width('100%')
          .height(12)
          .backgroundColor(AppColors.SurfaceDark)
          .borderRadius(6)

        // 中心线
        Row()
          .width(1)
          .height(12)
          .backgroundColor(AppColors.TextTertiary)
          .position({ x: '50%', y: 0 })

        // 数据条（从中心向外延伸）
        Row()
          .width(`${Math.min(50, Math.abs($$.value / $$.maxRange) * 50)}%`)
          .height(12)
          .backgroundColor($$.color)
          .borderRadius(6)
          .position({
            x: $$.value >= 0 ? '50%' : `${50 - Math.min(50, Math.abs($$.value / $$.maxRange) * 50)}%`,
            y: 0
          })
      }
      .layoutWeight(1)
      .height(12)
    }
    .width('100%')
  }

  @Builder
  buildOrientationSection() {
    Column({ space: 8 }) {
      Text(Str.get($r('app.string.misc_orientation_fix')))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppColors.TextPrimary)
        .width('100%')

      Row({ space: 16 }) {
        this.buildOrientationIndicator(0, Str.get($r('app.string.misc_portrait')))
        this.buildOrientationIndicator(90, Str.get($r('app.string.misc_landscape_left')))
        this.buildOrientationIndicator(180, Str.get($r('app.string.misc_portrait_inverted')))
        this.buildOrientationIndicator(270, Str.get($r('app.string.misc_landscape_right')))
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceEvenly)

      Text(Str.get($r('app.string.misc_orientation_hint')))
        .fontSize(11)
        .fontColor(AppColors.TextTertiary)
        .textAlign(TextAlign.Center)
        .margin({ top: 4 })
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppColors.Surface)
    .borderRadius(12)
  }

  @Builder
  buildOrientationIndicator(rotation: number, label: string) {
    Column({ space: 4 }) {
      Image($r('app.media.ic_device_mobile'))
        .width(24).height(24)
        .fillColor(this.deviceRotation === rotation ? AppColors.Primary : AppColors.TextTertiary)
        .rotate({ angle: rotation })
      Text(label)
        .fontSize(11)
        .fontColor(this.deviceRotation === rotation ? AppColors.Primary : AppColors.TextTertiary)
        .fontWeight(this.deviceRotation === rotation ? FontWeight.Bold : FontWeight.Normal)
      if (this.deviceRotation === rotation) {
        Text(Str.get($r('app.string.misc_current')))
          .fontSize(10)
          .fontColor(AppColors.Primary)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .backgroundColor(AppColors.SurfaceTransparent)
          .borderRadius(4)
      }
    }
  }

  @Builder
  buildStatsSection() {
    Column({ space: 8 }) {
      Text(Str.get($r('app.string.misc_statistics')))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppColors.TextPrimary)
        .width('100%')

      Row({ space: 0 }) {
        // 陀螺仪统计
        Column({ space: 4 }) {
          Text(Str.get($r('app.string.misc_gyroscope')))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColors.TextPrimary)
          Row({ space: 4 }) {
            Text(Str.get($r('app.string.misc_stat_samples')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
            Text(`${this.gyroDataCount}`)
              .fontSize(11)
              .fontColor(AppColors.TextPrimary)
              .fontFamily('monospace')
          }
          Row({ space: 4 }) {
            Text(Str.get($r('app.string.misc_stat_rate')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
            Text(`${this.gyroEffectiveRate} Hz`)
              .fontSize(11)
              .fontColor(AppColors.TextPrimary)
              .fontFamily('monospace')
          }
          Row({ space: 4 }) {
            Text(Str.get($r('app.string.misc_stat_peak')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
            Text(`${this.gyroMaxAbs.toFixed(1)} °/s`)
              .fontSize(11)
              .fontColor(AppColors.TextPrimary)
              .fontFamily('monospace')
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .padding(8)

        // 分隔线
        Row()
          .width(1)
          .height(60)
          .backgroundColor(AppColors.Divider)

        // 加速度计统计
        Column({ space: 4 }) {
          Text(Str.get($r('app.string.misc_accelerometer')))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(AppColors.TextPrimary)
          Row({ space: 4 }) {
            Text(Str.get($r('app.string.misc_stat_samples')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
            Text(`${this.accelDataCount}`)
              .fontSize(11)
              .fontColor(AppColors.TextPrimary)
              .fontFamily('monospace')
          }
          Row({ space: 4 }) {
            Text(Str.get($r('app.string.misc_stat_rate')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
            Text(`${this.accelEffectiveRate} Hz`)
              .fontSize(11)
              .fontColor(AppColors.TextPrimary)
              .fontFamily('monospace')
          }
          Row({ space: 4 }) {
            Text(Str.get($r('app.string.misc_stat_peak')))
              .fontSize(11)
              .fontColor(AppColors.TextSecondary)
            Text(`${this.accelMaxAbs.toFixed(1)} m/s²`)
              .fontSize(11)
              .fontColor(AppColors.TextPrimary)
              .fontFamily('monospace')
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .padding(8)
      }
      .width('100%')
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppColors.Surface)
    .borderRadius(12)
  }

  @Builder
  buildLogSection() {
    Column({ space: 8 }) {
      Text(Str.get($r('app.string.misc_log')))
        .fontSize(16)
        .fontWeight(FontWeight.Bold)
        .fontColor(AppColors.TextPrimary)
        .width('100%')

      ForEach(this.logMessages.slice(0, 20), (log: string) => {
        Text(log)
          .fontSize(11)
          .fontColor(AppColors.TextSecondary)
          .width('100%')
          .padding({ top: 2, bottom: 2 })
      })
    }
    .width('100%')
    .padding(12)
    .backgroundColor(AppColors.Surface)
    .borderRadius(12)
  }
}
