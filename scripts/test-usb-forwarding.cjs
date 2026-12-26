const assert = require('node:assert/strict');
const test = require('node:test');
const { loadArkTsModule, stripTypes, Str } = require('./test-helpers/load-arkts.cjs');

function device(address, productName, ifaceClass) {
  return {
    busNum: 1, devAddress: address, vendorId: 7, productId: 8, productName,
    name: `usb-${address}`, configs: [{ interfaces: [{ clazz: ifaceClass }] }]
  };
}

function fixture(autoEnabled, extraBindings = {}) {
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
  const deviceInfo = { sdkApiVersion: 26 };
  const { UsbIsoTransferService } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbIsoTransferService.ets', {
      usbManager, deviceInfo, Logger: { info() {}, warn() {} }
    }, ['UsbIsoTransferService']);
  const { UsbForwardingService } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbForwardingService.ets', {
      usbManager, UsbIsoTransferService, nativeLib: { UsbIp: usbIp },
      SettingsService: { getInstance: () => ({
        getInputSettings: async () => ({ usbForwardingEnabled: autoEnabled })
      }) },
      UsbDriverService: {
        getInstance: () => driver, identifyKnownGamepad: d => d === pad ? '手柄' : null
      },
      ToastQueue: { show: toast => messages.push(toast.message) },
      Logger: { info() {}, warn() {}, error() {} },
      ...extraBindings
    }, ['UsbForwardingService']);
  const service = UsbForwardingService.getInstance();
  const begin = () => service.beginStreamForwarding({}, 'host', {
    getUsbForwardingCapability: async () => ({ available: false })
  }, {});
  return { service, devices, disk, pad, busy, added, begin, messages, usbManager, driver, usbIp, deviceInfo, UsbIsoTransferService };
}

// Full-path fixture: capability/certificates succeed, startTunnel captured.
// emit(state, message) drives the tunnel/import state machine.
function tunnelFixture(autoEnabled) {
  const f = fixture(autoEnabled, {
    fileIo: {
      OpenMode: { READ_ONLY: 1 },
      accessSync: () => true, open: async () => ({ fd: 7 }),
      stat: async () => ({ size: 8 }), read: async () => {}, close: async () => {}
    },
    StringUtil: { uint8ArrayToString: () => 'CERT-PEM' },
    CryptoUtil: { base64ToPem: () => '-----BEGIN CERTIFICATE-----' }
  });
  let onState = null;
  let lastConfig;
  f.usbIp.startTunnel = (config, cb) => { lastConfig = config; onState = cb; return { code: 0 }; };
  const beginTunnel = () => f.service.beginStreamForwarding(
    { serverCert: 'ZVJU' }, 'host',
    { getUsbForwardingCapability: async () => ({ available: true, port: 3240, token: 't' }) },
    { filesDir: '/data' });
  return { ...f, beginTunnel, config: () => lastConfig, emit: (state, message) => onState(state, message) };
}

function audioFixture() {
  const f = tunnelFixture(true);
  const events = [];
  const pending = [];
  const replies = [];
  const base = { id: 1, clazz: 1, subClass: 2, alternateSetting: 0, endpoints: [] };
  Object.assign(f.pad, { vendorId: 0x054c, productId: 0x0ce6 });
  f.pad.configs[0].interfaces.push(base, { ...base, alternateSetting: 1 });
  let handler;
  Object.assign(f.usbManager, {
    UsbTransferFlags: { USB_TRANSFER_SHORT_NOT_OK: 0 },
    UsbEndpointTransferType: { TRANSFER_TYPE_ISOCHRONOUS: 1 },
    claimInterface(pipe, iface) { events.push('claim ' + iface.id); return 0; },
    setInterface(pipe, iface) { events.push('alt ' + iface.alternateSetting); return 0; },
    usbSubmitTransfer(t) { events.push('submit'); pending.push(t); },
    usbCancelTransfer(t) { events.push('cancel ' + t.endpoint); },
    releaseInterface(pipe, iface) { events.push('release ' + iface.id); return 0; },
    closePipe() { events.push('close'); }
  });
  f.usbIp.addDevice = () => ({ code: 0, busId: '1-3', hasIsochronous: 1, isoOutInterface: 1 });
  f.usbIp.bindIso = (id, iface, cb) => {
    events.push('bind ' + id + ' ' + iface);
    handler = cb;
    return true;
  };
  const dispatch = (op, seq = 1, setting = 1, canSelect = () => true) => handler({
    canSelect,
    op, seq, setting, endpoint: 1, packets: 2, data: new Uint8Array(384).fill(seq)
  }, (status, packets) => replies.push([seq, status, ...new Int32Array(packets)]));
  return { ...f, pending, events, replies, dispatch };
}

test('expired select cannot change the device alternate', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  f.dispatch('select', 7, 1, () => false);
  assert.deepEqual(f.replies, [[7, -5]]);
  assert.ok(!f.events.includes('alt 1'));
  f.service.endStreamForwarding();
});

test('DualSense claims one audio interface and returns per-packet results', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  f.dispatch('select');
  f.dispatch('submit', 2);
  const t = f.pending[0];
  assert.deepEqual([t.endpoint, t.type, t.length, t.isoPacketCount, t.buffer[383]], [1, 1, 384, 2, 2]);
  t.callback(null, { status: 0, actualLength: 0, isoPacketDescs: [
    { status: 0, actualLength: 192 }, { status: 1, actualLength: 0 }
  ] });
  assert.deepEqual(f.replies, [[1, 0], [2, 0, 192, -5]]);
  f.service.endStreamForwarding();
  assert.deepEqual(f.events, ['claim 1', 'bind 1-3 1', 'alt 1', 'submit', 'alt 0', 'release 1', 'close']);
});

test('microphone page and forwarding read typed preferences and legacy strings consistently', async () => {
  const source = require('node:fs').readFileSync(require('node:path').resolve(
    __dirname, '../entry/src/main/ets/service/SettingsService.ets'), 'utf8');
  const method = source.match(/^  static async readDualSenseMic[\s\S]*?^  }/m)[0];
  const js = stripTypes('class Service {\n' + method + '\n}');
  let cached;
  const service = require('node:vm').runInNewContext(js + '\nService', {
    SettingsKeys: { USB_DUALSENSE_MIC: 'mic' }, Logger: { error() {} },
    PreferencesUtil: { async getStrict(key, fallback) {
      if (cached === null) throw Error('read failed');
      return typeof cached === typeof fallback ? cached : fallback;
    } }
  });
  for (const value of [true, false, 'true', 'false', undefined, null]) {
    cached = value;
    assert.equal(await service.readDualSenseMic(), value === null ? undefined : value === true || value === 'true');
  }
});

test('microphone toggle retains its saved state on write failure and allows retry', async () => {
  const source = require('node:fs').readFileSync(require('node:path').resolve(
    __dirname, '../entry/src/main/ets/pages/SettingsPageV2.ets'), 'utf8');
  const methods = source.match(/^  private async (?:toggleDualSenseMic|saveSetting)\([\s\S]*?^  }/gm);
  const js = stripTypes('class Page {\n' + methods.join('\n') + '\n}');
  const writes = [];
  let backups = 0;
  let cached = true;
  const page = require('node:vm').runInNewContext(js + '\nnew Page()', {
    Str, $r: name => name.replace('app.string.', ''),
    SettingsKeys: { USB_DUALSENSE_MIC: 'mic' },
    SettingsService: { async readDualSenseMic() { return cached; } },
    PreferencesUtil: { async put(key, value) {
      writes.push([key, value]);
      if (writes.length === 1) throw Error('write failed');
      cached = value;
      if (writes.length === 3) throw Error('flush failed');
    } },
    SettingsBackupService: { scheduleAutoSave() { backups++; } },
    Logger: { error() {} }
  });
  page.showToast = () => {};
  page.isLoading = true;
  page.usbDualSenseMic = true;
  await page.toggleDualSenseMic();
  page.isLoading = false;
  page.usbDualSenseMic = undefined;
  await page.toggleDualSenseMic();
  assert.equal(writes.length, 0);
  page.usbDualSenseMic = true;
  const first = page.toggleDualSenseMic();
  assert.equal(page.usbDualSenseMicSaving, true);
  await Promise.all([first, page.toggleDualSenseMic()]);
  assert.equal(page.usbDualSenseMicSaving, false);
  assert.equal(writes.length, 1);
  assert.equal(page.usbDualSenseMic, true);
  assert.equal(backups, 0);
  await page.toggleDualSenseMic();
  assert.equal(page.usbDualSenseMic, false);
  assert.deepEqual(writes, [['mic', false], ['mic', false]]);
  assert.equal(backups, 1);
  page.usbDualSenseMic = cached = true;
  await page.toggleDualSenseMic();
  assert.equal(page.usbDualSenseMic, false);
  assert.equal(backups, 1);
});

test('cancel, sequence reuse and teardown ignore late ISO callbacks', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  f.dispatch('select');
  f.dispatch('submit', 5);
  f.dispatch('cancel', 4);
  assert.equal(f.events.at(-1), 'submit');
  f.dispatch('cancel', 5);
  f.dispatch('submit', 5);
  assert.equal(f.pending.length, 2);
  f.pending[0].callback(new Error('late'));
  f.service.endStreamForwarding();
  f.pending[1].callback(new Error('disconnected'));
  assert.deepEqual(f.replies, [[1, 0]]);
  assert.deepEqual(f.events.slice(-5), ['alt 1', 'submit', 'submit', 'cancel 1', 'close']);
});

test('SET_INTERFACE waits for every retired transfer, even in reverse order', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  for (const seq of [2, 3]) {
    f.dispatch('submit', seq);
    f.dispatch('cancel', seq);
  }
  f.dispatch('select', 4);
  f.pending[1].callback(new Error('late'));
  assert.equal(f.events.at(-1), 'submit');
  assert.deepEqual(f.replies, []);
  f.pending[0].callback(new Error('late'));
  assert.equal(f.events.at(-1), 'alt 1');
  assert.deepEqual(f.replies, [[4, 0]]);
  f.service.endStreamForwarding();
});

test('UNLINK does not cancel unrelated requests on the same endpoint', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  for (const seq of [1, 2, 3, 4]) f.dispatch('submit', seq);
  f.dispatch('cancel', 2);
  for (const i of [3, 2, 1, 0]) {
    f.pending[i].callback(null, { status: 0, isoPacketDescs: Array(2).fill({ status: 0, actualLength: 192 - i }) });
  }
  assert.deepEqual(f.replies, [[4, 0, 189, 189], [3, 0, 190, 190], [1, 0, 192, 192]]);
  assert.ok(!f.events.includes('cancel 1'));
  f.service.endStreamForwarding();
});

test('real DualSense packet dimensions use exact ArrayBuffers and reject adjacent bytes', () => {
  for (const input of [false, true]) {
    const f = audioFixture();
    let handler;
    const bridge = { bindIso(id, iface, cb) { handler = cb; return true; } };
    const service = f.UsbIsoTransferService.open(f.pad, {}, '1-3', 1, bridge, input ? () => true : undefined);
    const size = input ? 1960 : 3840;
    const actualLength = input ? 192 : 384;
    for (const offset of input ? [0, 1] : [0]) {
      const data = new Uint8Array(size + offset).subarray(offset);
      handler({ op: 'submit', endpoint: input ? 130 : 1, packets: 10, seq: 7, data },
        (...args) => f.replies.push(args));
      f.pending.at(-1).callback(null, { status: 0, actualLength: size,
        isoPacketDescs: Array(10).fill({ status: 0, actualLength }) });
      const [code, lengths, bytes] = f.replies.at(-1);
      if (offset) assert.deepEqual(f.replies.at(-1), [-5]);
      else {
        assert.equal(code, 0);
        assert.deepEqual([...new Int32Array(lengths)], Array(10).fill(actualLength));
        assert.equal(bytes, input ? data.buffer : undefined);
      }
    }
    service.close();
  }
});

test('missing cancel callback fails deferred work and late completion cannot restart it', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  f.dispatch('submit', 2);
  f.dispatch('cancel', 2);
  f.dispatch('select', 3);
  await new Promise(resolve => setTimeout(resolve, 380));
  f.pending[0].callback(new Error('late'));
  f.dispatch('submit', 4);
  assert.equal(f.events.at(-1), 'submit');
  assert.deepEqual(f.replies, [[3, -5], [4, -5]]);
  f.service.endStreamForwarding();
});

test('microphone capture cannot opt into playback acknowledgement', () => {
  const f = audioFixture();
  let handler;
  const bridge = { bindIso(id, iface, cb) { handler = cb; return true; } };
  const mic = f.UsbIsoTransferService.open(f.pad, {}, '1-3', 1, bridge, () => true);
  handler({ op: 'select', seq: 0, setting: 1, canSelect: () => true }, () => {});
  handler({ op: 'submit', endpoint: 130, packets: 10, seq: 1, data: new Uint8Array(3840) },
    (rc) => f.replies.push(rc));
  assert.equal(f.replies.length, 0);
  f.pending[0].callback(null, { status: 0, actualLength: 3840,
    isoPacketDescs: Array(10).fill({ status: 0, actualLength: 384 }) });
  assert.deepEqual(f.replies, [0]);
  mic.close();
});

test('microphone returns only validated IN buffers and rechecks permission on completion', () => {
  const f = audioFixture();
  let handler;
  let granted = true;
  const bridge = { bindIso(id, iface, cb) { handler = cb; return true; } };
  const mic = f.UsbIsoTransferService.open(f.pad, {}, '1-3', 1, bridge, () => granted);
  const calls = [];
  const read = () => handler({ op: 'submit', endpoint: 0x82, packets: 2, seq: 3, data: new Uint8Array(8) },
    (code, lengths, bytes) => calls.push([code, ...new Int32Array(lengths), ...new Uint8Array(bytes)]));
  const result = { status: 0, actualLength: 8, isoPacketDescs: [
    { status: 0, actualLength: 4 }, { status: 0, actualLength: 4 }
  ] };
  read();
  f.pending[0].buffer.fill(7);
  f.pending[0].callback(null, result);
  read();
  granted = false;
  f.pending[1].callback(null, result);
  assert.deepEqual(calls, [[0,4,4,7,7,7,7,7,7,7,7], [-5]]);
  mic.close();
});

test('IN packet lengths cannot authorize bytes outside the confirmed buffer', () => {
  const f = audioFixture();
  let handler;
  const bridge = { bindIso(id, iface, cb) { handler = cb; return true; } };
  const mic = f.UsbIsoTransferService.open(f.pad, {}, '1-3', 1, bridge, () => true);
  const calls = [];
  handler({ op: 'submit', endpoint: 0x82, packets: 2, seq: 1, data: new Uint8Array(8) },
    (...reply) => calls.push(reply));
  f.pending[0].callback(null, { status: 0, actualLength: 4, isoPacketDescs: [
    { status: 0, actualLength: 2 }, { status: 0, actualLength: 2 }
  ] });
  assert.deepEqual(calls, [[-5]]);
  mic.close();
});

test('playback alone cannot open a microphone endpoint', async () => {
  const f = audioFixture();
  f.usbIp.addDevice = () => ({ code: 0, busId: '1-3', hasIsochronous: 1, isoOutInterface: 1, isoInInterface: 2 });
  f.pad.configs[0].interfaces.push({ id: 2, clazz: 1, subClass: 2, alternateSetting: 0, endpoints: [] });
  await f.beginTunnel();
  assert.deepEqual(f.events, ['claim 1', 'bind 1-3 1']);
  f.service.endStreamForwarding();
});

test('only a bound DualSense playback bridge requests the host pipeline', async () => {
  for (const variant of ['dualSense', 'other', 'legacy', 'bindFailure']) {
    const f = audioFixture();
    if (variant === 'other') f.pad.productId = 1;
    if (variant === 'legacy') f.deviceInfo.sdkApiVersion = 17;
    if (variant === 'bindFailure') f.usbIp.bindIso = () => false;
    await f.beginTunnel();
    assert.equal(f.config().dualSense, variant === 'dualSense');
    f.service.endStreamForwarding();
  }
});

test('older devices and non-DualSense audio skip the ISO bridge', async () => {
  for (const api of [17, 26]) {
    const f = audioFixture();
    f.deviceInfo.sdkApiVersion = api;
    if (api === 26) f.pad.productId = 1;
    await f.beginTunnel();
    assert.deepEqual(f.events, []);
    f.service.endStreamForwarding();
    assert.deepEqual(f.events, ['close']);
  }
});

test('unsupported submit falls back without tearing down the tunnel', async () => {
  const f = audioFixture();
  f.usbManager.usbSubmitTransfer = () => { throw new Error('801'); };
  await f.beginTunnel();
  f.emit('ready', '');
  f.dispatch('select');
  f.dispatch('submit', 2);
  assert.deepEqual(f.replies, [[1, 0], [2, -5]]);
  assert.equal(f.service.getStatus().phase, 'ready');
  f.service.endStreamForwarding();
});

test('missing ISO results disable audio only', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  f.emit('ready', '');
  f.dispatch('select');
  f.dispatch('submit', 2);
  f.pending[0].callback(null, { status: 0, isoPacketDescs: [] });
  f.dispatch('submit', 3);
  assert.deepEqual(f.replies, [[1, 0], [2, -5], [3, -5]]);
  assert.equal(f.pending.length, 1);
  assert.equal(f.service.getStatus().phase, 'ready');
  assert.ok(!f.events.includes('close'));
  f.service.endStreamForwarding();
});

test('failed mixed claim releases audio once before the DDK retry', async () => {
  const f = audioFixture();
  await f.beginTunnel();
  f.dispatch('release');
  assert.deepEqual(f.replies, [[1, 0]]);
  f.service.endStreamForwarding();
  assert.deepEqual(f.events, ['claim 1', 'bind 1-3 1', 'release 1', 'close']);
});

test('failed bridge binding releases the claim before ordinary DDK import', async () => {
  const f = audioFixture();
  f.usbIp.bindIso = () => false;
  await f.beginTunnel();
  assert.deepEqual(f.events, ['claim 1', 'release 1']);
  f.service.endStreamForwarding();
  assert.deepEqual(f.events, ['claim 1', 'release 1', 'close']);
});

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

test('tunnel handshake is not success; the server import result decides', async () => {
  const f = tunnelFixture(true);
  await f.beginTunnel();
  assert.equal(f.service.getStatus().phase, 'starting');
  // 握手完成只代表主机可以开始 OP_REQ_IMPORT，不代表设备已挂载
  f.emit('connecting', '');
  assert.equal(f.service.getStatus().phase, 'starting');
  assert.deepEqual(f.messages, []);
  // 服务端 ST_OK：接口已全部声明，主机开始访问设备
  f.emit('ready', '');
  assert.equal(f.service.getStatus().phase, 'ready');
  assert.deepEqual(f.messages, ['手柄 已直通主机']);
  f.emit('closed', '');
  assert.equal(f.service.getStatus().phase, 'idle');
});

test('tunnel closing before attach reports failure instead of silent reclaim', async () => {
  const f = tunnelFixture(true);
  await f.beginTunnel();
  const refreshed = [];
  f.driver.refreshDevices = () => refreshed.push(1);
  f.emit('connecting', '');
  f.emit('closed', '');
  assert.equal(f.service.getStatus().phase, 'error');
  assert.match(f.messages.at(-1), /主机未完成 USB 挂载/);
  assert.equal(refreshed.length, 1);
});

test('import failure surfaces the reason and releases to the local driver', async () => {
  const f = tunnelFixture(true);
  await f.beginTunnel();
  const closedPipes = [];
  f.usbManager.closePipe = pipe => closedPipes.push(pipe);
  const refreshed = [];
  f.driver.refreshDevices = () => refreshed.push(1);
  f.emit('connecting', '');
  f.emit('error', 'ClaimInterface(0) 失败: 27400002');
  assert.equal(f.service.getStatus().phase, 'error');
  assert.match(f.messages.at(-1), /ClaimInterface\(0\).*27400002/);
  assert.equal(refreshed.length, 1);
  assert.equal(closedPipes.length, 1);
  // 随后的 closed 因 generation 失配被忽略：不重复回收、不再提示
  f.emit('closed', '');
  assert.equal(f.service.getStatus().phase, 'error');
  assert.equal(f.messages.length, 1);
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
