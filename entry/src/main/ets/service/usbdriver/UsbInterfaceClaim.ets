import { BusinessError, deviceInfo, usbManager } from '@kit.BasicServicesKit';

// Keep only the most recent problem in memory. It can happen before the user
// opens the test view, including on an audio interface used for USB forwarding.
export class UsbClaimDiagnostics {
  static lastIssue: string = '';
  static unsupported: boolean = false;

  static record(pipe: usbManager.USBDevicePipe, iface: usbManager.USBInterface, code: number): void {
    let reason = `申请失败（${code}）`;
    if (code === 14400007) reason = '接口忙，请关闭占用它的应用后重试';
    if (code === 14400001) reason = '没有访问权限，请重新授权';
    if (code === 14400008) reason = '设备已断开，请检查连接';
    if (code === 0) reason = '其他进程申请了同一接口，已停止该接口的传输';
    const kind = iface.clazz === 1 ? '音频' : '手柄';
    UsbClaimDiagnostics.lastIssue = `${new Date().toLocaleTimeString()} · ${kind} ${pipe.busNum}:${pipe.devAddress} · 接口 ${iface.id} · ${reason}`;
  }
}

// Preserve the legacy result convention for both API generations.
export function claimUsbInterface(pipe: usbManager.USBDevicePipe, iface: usbManager.USBInterface,
  onConflict: () => boolean): number {
  if (deviceInfo.sdkApiVersion >= 26 && deviceInfo.apiAvailable('26.0.1')) {
    try {
      usbManager.claimInterfaceExclusive(pipe, iface, true, () => {
        if (onConflict()) UsbClaimDiagnostics.record(pipe, iface, 0);
      });
      UsbClaimDiagnostics.unsupported = false;
      return 0;
    } catch (err) {
      // Only unsupported capability can fall back. A busy interface (14400007)
      // belongs to another owner and must not be reclaimed through the old API.
      const failure = err as BusinessError;
      if (failure.code !== 801) {
        UsbClaimDiagnostics.record(pipe, iface, failure.code);
        throw new Error(`claimInterfaceExclusive (${failure.code}): ${failure.message}`);
      }
      UsbClaimDiagnostics.unsupported = true;
    }
  }
  try {
    const result = usbManager.claimInterface(pipe, iface, true);
    if (result !== 0) UsbClaimDiagnostics.record(pipe, iface, result);
    return result;
  } catch (err) {
    const failure = err as BusinessError;
    UsbClaimDiagnostics.record(pipe, iface, failure.code);
    throw new Error(`claimInterface (${failure.code}): ${failure.message}`);
  }
}
