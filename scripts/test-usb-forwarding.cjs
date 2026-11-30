const assert = require('node:assert/strict');
const test = require('node:test');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

function device(address, productName, ifaceClass) {
  return {
    busNum: 1, devAddress: address, vendorId: 7, productId: 8, productName,
    name: `usb-${address}`, configs: [{ interfaces: [{ clazz: ifaceClass }] }]
  };
}

function fixture(autoEnabled) {
  const disk = device(2, 'U 盘', 8);
  const pad = device(3, '手柄', 3);
  const devices = [disk, pad];
  const busy = new Set();
  const added = [];
  const messages = [];
  const usbManager = {
    getDevices: () => devices, hasRight: () => true,
    connectDevice: () => ({}), closePipe() {}
  };
  const driver = {
    getActiveDeviceKeys: () => busy, setForwardedDeviceKeys() {}, refreshDevices() {}
  };
  const usbIp = {
    startServer: () => ({ code: 0 }), stopServer() {}, stopTunnel() {}, removeDevice() {},
    addDevice(bus, address) { added.push([bus, address]); return { code: 0, busId: '1-2' }; }
  };
  const { UsbForwardingService } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbForwardingService.ets', {
      usbManager, nativeLib: { UsbIp: usbIp },
      SettingsService: { getInstance: () => ({
        getInputSettings: async () => ({ usbForwardingEnabled: autoEnabled })
      }) },
      UsbDriverService: {
        getInstance: () => driver, identifyKnownGamepad: d => d === pad ? '手柄' : null
      },
      ToastQueue: { show: toast => messages.push(toast.message) },
      Logger: { info() {}, warn() {}, error() {} }
    }, ['UsbForwardingService']);
  const service = UsbForwardingService.getInstance();
  const begin = () => service.beginStreamForwarding({}, 'host', {
    getUsbForwardingCapability: async () => ({ available: false })
  }, {});
  return { service, devices, disk, busy, added, begin, messages, usbManager };
}

test('automatic forwarding skips storage and keeps the first available gamepad', async () => {
  const f = fixture(true);
  await f.begin();
  assert.deepEqual(f.added, [[1, 3]]);
  f.busy.add('7:8:1:3');
  await f.begin();
  assert.equal(f.service.getStatus().phase, 'no-device');
  assert.equal(f.added.length, 1);
});

test('manual selection uses the exact USB address even with automatic forwarding off', async () => {
  const f = fixture(false);
  const otherDisk = device(4, 'U 盘', 8);
  f.devices.push(otherDisk);
  await f.begin();
  assert.equal(f.added.length, 0);
  const choices = f.service.listAvailableDevices();
  assert.equal(choices[2].kind, 'USB 存储');
  await f.service.startForwardingFromMenu(choices[2].key);
  assert.deepEqual(f.added, [[1, 4]]);
  f.devices.pop();
  await f.service.startForwardingFromMenu(choices[2].key);
  assert.equal(f.service.getStatus().phase, 'no-device');
  f.busy.add(choices[0].key);
  await f.service.startForwardingFromMenu(choices[0].key);
  assert.equal(f.added.length, 1);
  await f.begin();
  assert.equal(f.service.getStatus().phase, 'disabled');
});

test('ending the stream invalidates pending USB permission and menu actions', async () => {
  const f = fixture(false);
  await f.begin();
  let grant;
  f.usbManager.hasRight = () => false;
  f.usbManager.requestRight = () => new Promise(resolve => { grant = resolve; });
  const selected = f.service.listAvailableDevices()[0].key;
  const pending = f.service.startForwardingFromMenu(selected);
  assert.equal(f.service.getStatus().phase, 'starting');
  f.service.endStreamForwarding();
  grant(true);
  await pending;
  await f.service.startForwardingFromMenu(selected);
  assert.equal(f.service.getStatus().phase, 'idle');
  assert.equal(f.added.length, 0);
  assert.match(f.messages.at(-1), /串流会话/);
});

test('delayed HID rebind waits until USB forwarding releases the device', () => {
  const pad = device(3, '手柄', 3);
  pad.configs[0].interfaces[0].id = 2;
  const calls = [];
  let timer;
  const { UsbDriverService } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbDriverService.ets', {
      usbManager: {
        getDevices: () => [pad], hasRight: () => true,
        connectDevice: () => { calls.push('open'); return {}; },
        getFileDescriptor: () => 12, closePipe: () => calls.push('close')
      },
      nativeLib: { UsbHelper: { reattachKernelDriver: (fd, iface) => calls.push([fd, iface]) } },
      Logger: { info() {}, warn() {} },
      setTimeout: callback => { timer = callback; return 1; },
      clearTimeout: () => { timer = undefined; }
    }, ['UsbDriverService']);
  const driver = UsbDriverService.getInstance();
  const key = '7:8:1:3';
  driver.pendingResetDeviceKeys.add(key);
  driver.stop();
  driver.setForwardedDeviceKeys(new Set([key]));
  timer();
  assert.deepEqual(calls, []);
  assert.ok(driver.pendingResetDeviceKeys.has(key));
  timer = undefined;
  driver.setForwardedDeviceKeys(new Set());
  timer();
  assert.deepEqual(calls, ['open', [12, 2], 'close']);
  assert.equal(driver.pendingResetDeviceKeys.size, 0);
});
