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
 * DualShock 4 控制器驱动
 * 
 * 参考 Android moonlight-android Dualshock4Controller
 */

import { usbManager } from '@kit.BasicServicesKit';
import { AbstractDualSenseController } from './AbstractDualSenseController';
import { UsbDriverListener } from './UsbDriverListener';
import { ButtonFlags, DualShock4, DPadDirection, UsbClass } from './ControllerConstants';
import { readShortLE, TRIGGER_MAX } from '../input/GamepadTypes';
import { Logger } from '../../common/Logger';

const TAG = '[USB-DS4]';

export class Dualshock4Controller extends AbstractDualSenseController {
  private rumbleLowByte: number = 0;
  private rumbleHighByte: number = 0;
  
  constructor(
    device: usbManager.USBDevice,
    pipe: usbManager.USBDevicePipe,
    deviceId: number,
    listener: UsbDriverListener
  ) {
    super(device, pipe, deviceId, listener);
    this.deviceName = 'DualShock 4 Controller';
  }
  
  /**
   * 检查是否可以驱动该设备
   */
  static canClaimDevice(device: usbManager.USBDevice): boolean {
    if (device.vendorId !== DualShock4.VID) {
      return false;
    }
    
    if (!DualShock4.PIDS.includes(device.productId)) {
      return false;
    }
    
    if (!device.configs || device.configs.length === 0) {
      return false;
    }
    
    const config = device.configs[0];
    if (!config.interfaces || config.interfaces.length === 0) {
      return false;
    }
    
    Logger.info('Dualshock4Controller', `${TAG} 检测到 DualShock 4 控制器: VID=0x${device.vendorId.toString(16)}, PID=0x${device.productId.toString(16)}`);
    return true;
  }
  
  /**
   * 标准化摇杆轴值
   */
  private normalizeThumbStickAxis(value: number): number {
    return (2.0 * value / TRIGGER_MAX) - 1.0;
  }
  
  /**
   * 标准化扳机轴值
   */
  private normalizeTriggerAxis(value: number): number {
    return value / TRIGGER_MAX;
  }
  
  /**
   * 处理输入报告
   * https://www.psdevwiki.com/ps4/DS4-USB 参考
   */
  protected handleRead(buffer: Uint8Array): boolean {
    if (buffer.length < 64) {
      Logger.warn('Dualshock4Controller', `${TAG} 数据太短: ${buffer.length}`);
      return false;
    }
    
    // 检查报告 ID (0x01=USB, 0x11=Bluetooth)
    const reportId = buffer[0];
    if (reportId !== 0x01 && reportId !== 0x11) {
      return false;
    }
    
    // D-Pad
    const dpad = buffer[5] & 0x0F;
    this.setButtonFlag(ButtonFlags.UP_FLAG, 
      (dpad === DPadDirection.UP || dpad === DPadDirection.UP_RIGHT || dpad === DPadDirection.UP_LEFT) ? 1 : 0);
    this.setButtonFlag(ButtonFlags.DOWN_FLAG, 
      (dpad === DPadDirection.DOWN || dpad === DPadDirection.DOWN_RIGHT || dpad === DPadDirection.DOWN_LEFT) ? 1 : 0);
    this.setButtonFlag(ButtonFlags.LEFT_FLAG, 
      (dpad === DPadDirection.LEFT || dpad === DPadDirection.UP_LEFT || dpad === DPadDirection.DOWN_LEFT) ? 1 : 0);
    this.setButtonFlag(ButtonFlags.RIGHT_FLAG, 
      (dpad === DPadDirection.RIGHT || dpad === DPadDirection.UP_RIGHT || dpad === DPadDirection.DOWN_RIGHT) ? 1 : 0);
    
    // 面板按钮 (byte 5)
    const b5 = buffer[5];
    this.setButtonFlag(ButtonFlags.X_FLAG, b5 & 0x10);  // Square
    this.setButtonFlag(ButtonFlags.A_FLAG, b5 & 0x20);  // Cross
    this.setButtonFlag(ButtonFlags.B_FLAG, b5 & 0x40);  // Circle
    this.setButtonFlag(ButtonFlags.Y_FLAG, b5 & 0x80);  // Triangle
    
    // 肩键和功能键 (byte 6)
    const b6 = buffer[6];
    this.setButtonFlag(ButtonFlags.LB_FLAG, b6 & 0x01);  // L1
    this.setButtonFlag(ButtonFlags.RB_FLAG, b6 & 0x02);  // R1
    this.setButtonFlag(ButtonFlags.BACK_FLAG, b6 & 0x10);   // Share
    this.setButtonFlag(ButtonFlags.PLAY_FLAG, b6 & 0x20);   // Options
    this.setButtonFlag(ButtonFlags.LS_CLK_FLAG, b6 & 0x40); // L3
    this.setButtonFlag(ButtonFlags.RS_CLK_FLAG, b6 & 0x80); // R3
    
    // PS 按钮和触摸板 (byte 7)
    const b7 = buffer[7];
    this.setButtonFlag(ButtonFlags.SPECIAL_BUTTON_FLAG, b7 & 0x01);  // PS
    this.setButtonFlag(ButtonFlags.TOUCHPAD_FLAG, b7 & 0x02);  // Touchpad click
    
    // 触摸板数据 (bytes 35-38: touch point 0)
    // DualShock 4 touchpad resolution: 1920 x 942
    if (buffer.length >= 39) {
      const contactByte = buffer[35];
      const isActive = (contactByte & 0x80) === 0; // bit 7 = 0 表示有手指
      this.touchpadActive = isActive;
      if (isActive) {
        this.touchpadX = buffer[36] | ((buffer[37] & 0x0F) << 8);
        this.touchpadY = ((buffer[37] & 0xF0) >> 4) | (buffer[38] << 4);
      }
    }
    
    // 摇杆 (bytes 1-4) - 不在此反转 Y 轴，由 GamepadManager 统一处理
    this.leftStickX = this.normalizeThumbStickAxis(buffer[1]);
    this.leftStickY = this.normalizeThumbStickAxis(buffer[2]);
    this.rightStickX = this.normalizeThumbStickAxis(buffer[3]);
    this.rightStickY = this.normalizeThumbStickAxis(buffer[4]);
    
    // 扳机
    this.leftTrigger = this.normalizeTriggerAxis(buffer[8]);
    this.rightTrigger = this.normalizeTriggerAxis(buffer[9]);
    
    // IMU 数据
    if (buffer.length >= 24) {
      this.hasMotionSample = true;
      const GYRO_SCALE = 2000.0 / 32768.0;
      const ACCEL_SCALE = 4.0 / 32768.0;
      const G_TO_MS2 = 9.81;
      
const gyrox = readShortLE(buffer, 13);
      const gyroy = readShortLE(buffer, 15);
      const gyroz = readShortLE(buffer, 17);

      const accelx = readShortLE(buffer, 19);
      const accely = readShortLE(buffer, 21);
      const accelz = readShortLE(buffer, 23);
      
      this.gyroX = gyrox * GYRO_SCALE;
      this.gyroY = gyroy * GYRO_SCALE;
      this.gyroZ = gyroz * GYRO_SCALE;
      
      this.accelX = accelx * ACCEL_SCALE * G_TO_MS2;
      this.accelY = accely * ACCEL_SCALE * G_TO_MS2;
      this.accelZ = accelz * ACCEL_SCALE * G_TO_MS2;
    }
    
    return true;
  }
  
  /**
   * 获取初始化数据
   */
  protected getInitData(): Uint8Array {
    // DualShock 4 不需要特殊初始化
    return new Uint8Array(0);
  }
  
  /**
   * 初始化
   */
  protected doInit(): boolean {
    Logger.info('Dualshock4Controller', `${TAG} 初始化 DualShock 4 控制器`);
    const initData = this.getInitData();
    if (initData.length > 0) {
      this.sendCommand(initData);
    }
    return true;
  }
  
  /**
   * 震动反馈
   */
  rumble(lowFreqMotor: number, highFreqMotor: number): void {
    const lowByte = (lowFreqMotor >> 8) & 0xFF;
    const highByte = (highFreqMotor >> 8) & 0xFF;
    // 零值(停止振动)始终发送; 非零且报告字节不变时跳过, 避免高频重复 USB 写入
    if ((lowByte !== 0 || highByte !== 0) &&
        lowByte === this.rumbleLowByte && highByte === this.rumbleHighByte) {
      return;
    }
    this.rumbleLowByte = lowByte;
    this.rumbleHighByte = highByte;

    // DualShock 4 震动命令
    const data = new Uint8Array(32);
    data[0] = 0x05;  // 报告 ID
    data[1] = 0xFF;  // 标志
    data[4] = highByte;  // 小马达
    data[5] = lowByte;   // 大马达
    // 灯光颜色 (可选)
    data[6] = 0x00;  // R
    data[7] = 0x00;  // G
    data[8] = 0xFF;  // B (蓝色)
    
    this.bulkWrite(data).then((ret: number): void => {
      // 写入失败且缓存未被更新的报告覆盖时作废缓存, 让后续相同的 rumble 能重试
      if (ret < 0 && this.rumbleLowByte === lowByte && this.rumbleHighByte === highByte) {
        this.rumbleLowByte = -1;
        this.rumbleHighByte = -1;
      }
    });
  }
  
  /**
   * 扳机震动（DualShock 4 不支持）
   */
  rumbleTriggers(_leftTrigger: number, _rightTrigger: number): void {
    // DualShock 4 不支持扳机震动
  }
}
