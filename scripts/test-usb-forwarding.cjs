const assert = require('node:assert/strict');
const test = require('node:test');
const { loadArkTsModule, stripTypes } = require('./test-helpers/load-arkts.cjs');

const { Ds5Pcm, Ds5IrFlag, pcmToIr } = loadArkTsModule('entry/src/main/ets/service/Ds5Haptics.ets', {},
  ['Ds5Pcm', 'Ds5IrFlag', 'pcmToIr']);

test('PCM to IR preserves channel energy, sequence and independent wire flags', () => {
  const data = new Int16Array([16384, 0, -16384, 0]).buffer;
  const frame = pcmToIr(1, 8, 1, data, 1234);
  assert.equal(frame.controllerNumber, 1);
  assert.equal(frame.sourceSequenceNumber, 8);
  assert.equal(frame.timestampUs, 1234);
  assert.equal(frame.sourceFrameCount, 2);
  assert.equal(frame.lanes[0].rmsAmplitude, 0.5);
  assert.equal(frame.lanes[1].peakAmplitude, 0);
  assert.equal(frame.flags, 1);
  assert.equal(pcmToIr(0, 9, 4, data, 0).flags, 1);
  assert.equal(pcmToIr(0, 10, 2, new ArrayBuffer(0), 0).flags, 4 | 8);
  assert.equal(pcmToIr(0, 11, 0, new Int16Array([-1, 1]).buffer, 0).flags, Ds5IrFlag.SILENT);
  for (const size of [2, 1924]) assert.equal(pcmToIr(0, 0, 0, new ArrayBuffer(size), 0), null);
});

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
  const logs = [];
  const log = (tag, message) => logs.push(message);
  const logger = { info: log, warn: log };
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
  const deviceInfo = { sdkApiVersion: 26, apiAvailable: () => false };
  const { claimUsbInterface } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbInterfaceClaim.ets', { deviceInfo, usbManager }, ['claimUsbInterface']);
  const { UsbIsoTransferService } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbIsoTransferService.ets', {
      Ds5Pcm, claimUsbInterface, usbManager, deviceInfo, Logger: logger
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
  return { service, devices, disk, pad, busy, added, begin, messages, usbManager, driver, usbIp, deviceInfo, UsbIsoTransferService, logger, logs };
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
    UsbTransferStatus: { TRANSFER_NO_DEVICE: 5 },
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

test('USB claim respects legacy API levels and never retries a busy exclusive claim', () => {
  const calls = [];
  const deviceInfo = { sdkApiVersion: 12 };
  const usbManager = {
    claimInterface(...args) { calls.push(args); return 22; },
    claimInterfaceExclusive() { throw Object.assign(new Error('busy'), { code: 14400007 }); }
  };
  const { claimUsbInterface } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbInterfaceClaim.ets', { deviceInfo, usbManager }, ['claimUsbInterface']);
  const pipe = { busNum: 1, devAddress: 2 };
  const iface = { id: 0, clazz: 3 };
  const claim = () => claimUsbInterface(pipe, iface, () => true);
  assert.equal(claim(), 22);
  deviceInfo.sdkApiVersion = 26;
  deviceInfo.apiAvailable = version => { assert.equal(version, '26.0.1'); return false; };
  assert.equal(claim(), 22);
  deviceInfo.apiAvailable = () => true;
  assert.throws(claim, /busy/);
  assert.equal(calls.length, 2);
  usbManager.claimInterfaceExclusive = () => { throw { code: 801 }; };
  assert.equal(claim(), 22);
  assert.deepEqual(calls, Array(3).fill([pipe, iface, true]));
});

test('USB diagnostics distinguish claim failures, late callbacks and live audio conflicts', () => {
  const usbManager = {};
  const deviceInfo = { sdkApiVersion: 26, apiAvailable: () => true };
  const { claimUsbInterface, UsbClaimDiagnostics } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbInterfaceClaim.ets', { deviceInfo, usbManager },
    ['claimUsbInterface', 'UsbClaimDiagnostics']);
  let active = false;
  const claim = () => claimUsbInterface({ busNum: 2, devAddress: 7 }, { id: 3, clazz: 1 }, () => active);
  for (const [code, reason] of [[14400001, /权限/], [14400008, /断开/], [14400007, /接口忙/]]) {
    usbManager.claimInterfaceExclusive = () => { throw { code }; };
    assert.throws(claim);
    assert.match(UsbClaimDiagnostics.lastIssue, reason);
  }
  let conflict;
  usbManager.claimInterfaceExclusive = (p, i, force, cb) => { conflict = cb; };
  claim();
  conflict();
  assert.match(UsbClaimDiagnostics.lastIssue, /接口忙/);
  active = true;
  conflict();
  assert.match(UsbClaimDiagnostics.lastIssue, /音频 2:7 · 接口 3 · 其他进程/);
});

test('HID conflict stops only the active controller and ignores late callbacks', () => {
  const root = 'entry/src/main/ets/service/usbdriver/';
  const deviceInfo = { sdkApiVersion: 26, apiAvailable: () => true };
  let conflict;
  const events = [];
  const usbManager = {
    claimInterfaceExclusive(pipe, iface, force, cb) {
      assert.equal(force, true);
      conflict = cb;
    },
    releaseInterface() { events.push('release'); },
    closePipe() { events.push('close'); }
  };
  const { claimUsbInterface } = loadArkTsModule(root + 'UsbInterfaceClaim.ets',
    { deviceInfo, usbManager }, ['claimUsbInterface']);
  const bindings = { claimUsbInterface, usbManager, ControllerType: {}, ControllerCapabilities: {},
    ButtonFlags: {}, UsbClass: { USB_CLASS_HID: 3 }, NativeGamepadType: {},
    NativeHidParserService: { getInstance: () => ({ init() {}, getGamepadType() {}, getGamepadName() {} }) },
    Logger: { info() {}, warn() {}, error() {} } };
  const { AbstractController } = loadArkTsModule(root + 'AbstractController.ets', bindings, ['AbstractController']);
  const { NativeHidController } = loadArkTsModule(root + 'NativeHidController.ets',
    { ...bindings, AbstractController }, ['NativeHidController']);
  const pad = device(1, 'pad', 3);
  Object.assign(pad.configs[0].interfaces[0], { id: 3, endpoints: [{ address: 129, direction: 128 }] });
  const create = () => {
    const padController = new NativeHidController(pad, {}, 1, {
      deviceAdded() { events.push('added'); }, deviceRemoved() { events.push('removed'); }
    });
    padController.inputLoop = () => events.push('poll');
    return padController;
  };
  const controller = create();
  assert.equal(controller.start(), true);
  conflict({});
  conflict({});
  assert.equal(controller.isReady(), false);
  usbManager.claimInterfaceExclusive = () => { throw new Error('busy'); };
  assert.equal(create().start(), false);
  assert.deepEqual(events, ['added', 'poll', 'removed', 'release', 'close']);
});

test('ISO conflict rejects queued and new transfers without closing a shared pipe', async () => {
  const f = audioFixture();
  f.deviceInfo.apiAvailable = () => true;
  let conflict;
  f.usbManager.claimInterfaceExclusive = (pipe, iface, force, cb) => { conflict = cb; };
  await f.beginTunnel();
  f.dispatch('submit', 1);
  f.dispatch('select', 2);
  conflict({});
  f.dispatch('submit', 3);
  f.pending[0].callback(null, { status: 0 });
  assert.deepEqual(f.replies, [[2, -5], [3, -5], [1, -5]]);
  assert.equal(f.pending.length, 1);
  assert.ok(!f.events.includes('close'));
  f.service.endStreamForwarding();
  conflict({});
});

function pcmFixture() {
  const f = audioFixture();
  const raw = Uint8Array.from([
    9, 4, 1, 1, 1, 1, 2, 0, 0, // AudioStreaming interface, alt 1
    7, 36, 1, 1, 1, 1, 0, // UAC1 PCM
    11, 36, 2, 1, 4, 2, 16, 1, 128, 187, 0, // 4 channels at 48 kHz
    9, 5, 1, 9, 128, 1, 1, 0, 0
  ]);
  f.usbManager.getRawDescriptor = () => raw;
  f.usbManager.usbControlTransfer = async (_, req) => { req.data[0] = 1; return 1; };
  const notices = [];
  const routing = { getPreferredOutputDeviceForRendererInfoSync: () => [] };
  const audio = {
    getAudioManager: () => ({ getRoutingManager: () => routing }),
    StreamUsage: { STREAM_USAGE_GAME: 11 }, DeviceType: { USB_HEADSET: 22, USB_DEVICE: 25 }
  };
  const { DualSensePcm } = loadArkTsModule('entry/src/main/ets/service/usbdriver/DualSensePcm.ets', {
    audio, ToastQueue: { show: arg => notices.push(arg.message) },
    Ds5Pcm, usbManager: f.usbManager, UsbIsoTransferService: f.UsbIsoTransferService, Logger: f.logger
  }, ['DualSensePcm']);
  const modes = [];
  const pcm = new DualSensePcm(on => modes.push(on), () => modes.push('closed'));
  const complete = (index, length = 384) => f.pending[index].callback(null, {
    status: 0, isoPacketDescs: Array(10).fill({ status: 0, actualLength: length })
  });
  return { ...f, raw, modes, pcm, complete, DualSensePcm, notices, routing };
}

test('DDK PCM probes the high-speed 054c:0ce6 playback endpoint with 384-byte packets', async () => {
  const f = pcmFixture();
  // Interface 1 alt 1 from https://github.com/nondebug/dualsense/blob/main/lsusb-descriptor-info.txt
  f.raw.set([9, 5, 1, 9, 0x88, 1, 4, 0, 0], 27);
  const ready = f.pcm.open(f.pad);
  assert.deepEqual(f.events, ['claim 1', 'alt 1', 'submit']);
  assert.equal(f.pending[0].isoPacketCount, 10);
  assert.equal(f.pending[0].length, 3840);
  assert.match(f.logs.join('\n'), /wMaxPacketSize=392 bInterval=4/);
  f.complete(0);
  assert.ok(await ready);
  f.pcm.close();
});

test('DDK PCM requires a successful silent USB probe and places L/R on channels 3/4', async () => {
  const f = pcmFixture();
  const ready = f.pcm.open(f.pad);
  assert.deepEqual(f.events, ['claim 1', 'alt 1', 'submit']);
  assert.equal(f.pending[0].buffer.length, 3840);
  assert.ok(f.pending[0].buffer.every(x => !x));
  f.complete(0);
  assert.ok(await ready);
  const half = new Int16Array(480);
  half.set([1234, -20000]);
  f.pcm.push(0xffffffff, 1, half.buffer, 2);
  f.pcm.push(0xffffffff, 0, half.buffer, 2);
  assert.equal(f.pending.length, 1);
  f.pcm.push(0, 0, half.buffer, 1);
  await new Promise(setImmediate);
  const out = new Int16Array(f.pending[1].buffer.buffer);
  assert.deepEqual([...out.subarray(0, 4)], [0, 0, 2468, -32768]);
  assert.deepEqual([...out.subarray(960, 964)], [0, 0, 1234, -20000]);
  f.complete(1);
  f.pcm.push(1, 0, half.buffer, 1);
  f.pcm.push(3, 6, half.buffer, 0.5);
  const tail = new Int16Array(f.pending[2].buffer.buffer);
  assert.deepEqual([...tail.subarray(0, 4)], [0, 0, 617, -10000]);
  assert.ok(tail.subarray(4).every(x => !x));
  f.complete(2);
  f.pcm.close();
  assert.deepEqual(f.events.slice(-3), ['alt 0', 'release 1', 'close']);
});

test('DDK PCM ignores ±1 LSB of Windows silence when switching back to rumble', async () => {
  const f = pcmFixture();
  const ready = f.pcm.open(f.pad);
  f.complete(0);
  assert.ok(await ready);
  const dither = new Int16Array(960);
  dither.set([1, -1]);
  f.pcm.push(1, 1, dither.buffer, 1);
  await new Promise(setImmediate);
  f.complete(1);
  assert.deepEqual(f.modes, []);
  const effect = dither.slice();
  effect[2] = -2;
  f.pcm.push(2, 0, effect.buffer, 1);
  assert.deepEqual([...new Int16Array(f.pending[2].buffer.buffer).slice(0, 8)], [0, 0, 1, -1, 0, 0, -2, 0]);
  f.complete(2);
  f.pcm.push(3, 0, dither.buffer, 1);
  f.complete(3);
  await new Promise(resolve => setTimeout(resolve, 105));
  f.pcm.push(4, 0, dither.buffer, 1);
  f.complete(4);
  assert.deepEqual(f.modes, [true, false]);
  f.pcm.close();
});

test('DDK PCM flushes a single short effect and cancels delayed output on close', async () => {
  const f = pcmFixture();
  const ready = f.pcm.open(f.pad);
  f.complete(0);
  assert.ok(await ready);
  const sample = new Int16Array([42, -42]).buffer;
  f.pcm.push(1, 1, sample, 1);
  await new Promise(resolve => setTimeout(resolve, 25));
  assert.deepEqual([...new Int16Array(f.pending[1].buffer.buffer).slice(0, 8)], [0, 0, 42, -42, 0, 0, 0, 0]);
  f.complete(1);
  f.pcm.push(2, 0, sample, 1);
  f.pcm.close();
  await new Promise(resolve => setTimeout(resolve, 25));
  assert.equal(f.pending.length, 2);
});

test('DDK PCM reports the failed probe stage before falling back', async () => {
  for (const [setup, reason] of [
    [f => f.raw[33] = 3, /bInterval=3/],
    [f => f.raw[0] = 0, /offset=0 len=0/],
    [f => f.usbManager.claimInterface = () => 22, /iface=1 rc=22/],
    [f => f.usbManager.setInterface = () => -1, /SET_INTERFACE iface=1 alt=1 rc=-1/]
  ]) {
    const f = pcmFixture();
    setup(f);
    assert.equal(await f.pcm.open(f.pad), false);
    assert.match(f.logs.join('\n'), reason);
    assert.equal(f.pending.length, 0);
    assert.equal(f.events.at(-1), 'close');
  }
});

test('DDK PCM logs a silent probe timeout and ignores late completion', async () => {
  const f = pcmFixture();
  assert.equal(await f.pcm.open(f.pad), false);
  assert.match(f.logs.join('\n'), /静音试写超时 320ms/);
  assert.deepEqual(f.events.slice(-2), ['cancel 1', 'close']);
  f.complete(0);
  assert.equal(f.modes.at(-1), 'closed');
});

test('DDK PCM rejects wrong layouts, unsupported products and short probe packets', async () => {
  for (const mutate of [f => f.raw[20] = 2, f => f.raw[29] = 0x81,
    f => f.raw[31] = 127, f => f.raw[30] = 2,
    f => f.raw[0] = 0, f => f.pad.productId = 0xdf2, f => f.deviceInfo.sdkApiVersion = 17]) {
    const f = pcmFixture();
    mutate(f);
    assert.equal(await f.pcm.open(f.pad), false);
    assert.deepEqual(f.events, ['close']);
  }
  const f = pcmFixture();
  const ready = f.pcm.open(f.pad);
  f.complete(0, 380);
  assert.equal(await ready, false);
  assert.match(f.logs.join('\n'), /sizes=380,380/);
  assert.equal(f.events.at(-1), 'close');
});

test('DDK PCM bounds outstanding transfers, stops on failure and ignores late completions', async () => {
  const f = pcmFixture();
  const ready = f.pcm.open(f.pad);
  f.complete(0);
  assert.ok(await ready);
  f.pcm.push(0, 0, new ArrayBuffer(1920), 1);
  await new Promise(setImmediate);
  for (let i = 1; i < 10; i++) f.pcm.push(i, 0, new Int16Array(960).fill(i).buffer, 1);
  assert.equal(f.pending.length, 5);
  f.complete(1);
  assert.equal(new Int16Array(f.pending[5].buffer.buffer)[2], 9);
  f.complete(2, 0);
  f.complete(3);
  f.complete(4);
  f.complete(5);
  f.pcm.push(11, 0, new ArrayBuffer(1920), 1);
  assert.equal(f.pending.length, 6);
  assert.deepEqual(f.modes.slice(-2), [false, 'closed']);
  assert.deepEqual(f.events.slice(-2), ['cancel 1', 'close']);
});

test('DualSense toggles PCM capability after probing, preserving trigger bytes during playback', async () => {
  const f = pcmFixture();
  const root = 'entry/src/main/ets/service/usbdriver/';
  const { DualSenseController } = loadArkTsModule(root + 'DualSenseController.ets', {
    ...loadArkTsModule(root + 'ControllerConstants.ets', {}, ['ControllerCapabilities']),
    DualSensePcm: f.DualSensePcm, AbstractDualSenseController: class {
      device = f.pad;
      capabilities = 0x3b;
      isDdkPolling() { return true; }
    }
  }, ['DualSenseController']);
  const pad = new DualSenseController();
  const reports = [];
  pad.queueOutputReport = () => reports.push(pad.buildOutputReport());
  const ready = pad.openPcm();
  assert.equal(pad.capabilities, 0x47f);
  f.complete(0);
  assert.ok(await ready);
  assert.equal(pad.capabilities, 0x67f);
  pad.rumble(0x4400, 0x5500);
  const effect = new Uint8Array(10).fill(12);
  pad.setAdaptiveTriggers(12, 1, 2, effect, effect);
  const before = reports.at(-1);
  assert.deepEqual([...before.slice(1, 5)], [15, 0, 85, 68]);
  pad.playPcm(1, 1, new Int16Array(960).fill(2000).buffer, 1);
  await new Promise(setImmediate);
  assert.deepEqual([...reports.at(-1).slice(1, 5)], [12, 0, 0, 0]);
  assert.deepEqual(reports.at(-1).slice(11), before.slice(11));
  f.complete(1);
  pad.closePcm();
  assert.equal(pad.capabilities, 0x47f);
  assert.deepEqual(reports.at(-1), before);
  assert.equal(f.events.at(-1), 'close');
});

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

test('USB test restores the previous listener without restarting or replacing a new owner', () => {
  const { UsbDriverService } = loadArkTsModule(
    'entry/src/main/ets/service/usbdriver/UsbDriverService.ets',
    { nativeLib: {}, Logger: { info() {}, warn() {} } }, ['UsbDriverService']);
  const driver = UsbDriverService.getInstance();
  driver.start = () => assert.fail('restoring a listener must not start the driver');
  const owner = {};
  const replacement = {};
  const restoreEmpty = driver.useTestListener({});
  restoreEmpty();
  assert.equal(driver.listener, null);
  driver.setListener(owner);
  const restore = driver.useTestListener({});
  restore();
  assert.equal(driver.listener, owner);
  const stale = driver.useTestListener({});
  driver.setListener(replacement);
  stale();
  assert.equal(driver.listener, replacement);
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

test('DDK PCM resets only a confirmed alt zero and verifies silence before resuming', async () => {
  for (const race of [false, true]) {
    const f = pcmFixture();
    const ready = f.pcm.open(f.pad);
    f.complete(0);
    assert.ok(await ready);
    let checks = 0;
    f.usbManager.usbControlTransfer = async (_, req) => {
      checks++;
      req.data[0] = race && checks === 1 ? 1 : 0;
      return 1;
    };
    const submit = f.usbManager.usbSubmitTransfer;
    if (race) f.usbManager.usbSubmitTransfer = t => {
      f.usbManager.usbSubmitTransfer = submit;
      throw Object.assign(new Error('I/O'), { code: 14400012 });
    };
    const pulse = new Int16Array(960).fill(23).buffer;
    f.pcm.push(1, 1, pulse, 1);
    await new Promise(setImmediate);
    assert.equal(checks, race ? 2 : 1);
    assert.equal(f.events.filter(x => x === 'alt 1').length, 2);
    assert.ok(f.pending[1].buffer.every(x => !x));
    f.pcm.push(2, 0, new Int16Array(960).fill(42).buffer, 1);
    assert.equal(f.pending.length, 2);
    f.complete(1);
    assert.equal(f.pending[2].buffer[4], 42);
    f.complete(2);
    f.pcm.close();
  }
});

test('DDK PCM never forces an unknown or still active alternate after rejection', async () => {
  for (const n of [1, -1]) {
    const f = pcmFixture();
    const ready = f.pcm.open(f.pad);
    f.complete(0);
    assert.ok(await ready);
    f.usbManager.usbControlTransfer = async (_, req) => { req.data[0] = 1; return n; };
    f.usbManager.usbSubmitTransfer = () => { throw Object.assign(new Error('I/O'), { code: 14400012 }); };
    f.pcm.push(1, 1, new ArrayBuffer(1920), 1);
    await new Promise(setImmediate);
    assert.equal(f.events.filter(x => x === 'alt 1').length, 1);
    assert.equal(f.modes.at(-1), 'closed');
  }
});

test('DDK PCM cannot resurrect a closed pipe while checking alt', async () => {
  const f = pcmFixture();
  const ready = f.pcm.open(f.pad);
  f.complete(0);
  assert.ok(await ready);
  f.usbManager.usbControlTransfer = async (_, req) => { req.data[0] = 0; return 1; };
  f.pcm.push(1, 1, new ArrayBuffer(1920), 1);
  f.pcm.close();
  await new Promise(setImmediate);
  assert.equal(f.events.at(-1), 'close');
  assert.equal(f.pending.length, 1);
  assert.equal(f.events.filter(x => x === 'alt 1').length, 1);
  assert.ok(!f.events.includes('alt 0'));
});

test('DDK PCM leaves a replacement audio owner alone on close', async () => {
  for (const loss of ['alt changed', 'conflict during query', 'conflict while writing', 'conflict after write']) {
    const f = pcmFixture();
    let conflict;
    f.deviceInfo.apiAvailable = () => true;
    f.usbManager.claimInterfaceExclusive = (_, iface, force, cb) => { conflict = cb; };
    const ready = f.pcm.open(f.pad);
    f.complete(0);
    assert.ok(await ready);
    f.usbManager.usbControlTransfer = async (_, req) => {
      req.data[0] = loss === 'alt changed' ? 2 : 1;
      if (loss === 'conflict during query') conflict({});
      return 1;
    };
    f.pcm.push(1, 1, new ArrayBuffer(1920), 1);
    await new Promise(setImmediate);
    if (loss === 'conflict while writing' || loss === 'conflict after write') {
      if (loss === 'conflict after write') f.complete(1);
      conflict({});
      f.pcm.close();
    } else {
      assert.equal(f.pending.length, 1);
    }
    assert.equal(f.events.at(-1), 'close', loss);
    assert.ok(!f.events.includes('alt 0') && !f.events.includes('cancel 1'), loss);
  }
});

test('DDK PCM idle releases rumble mode without losing a continuing silent half batch', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const f = pcmFixture();
  const ready = f.pcm.open(f.pad);
  f.complete(0);
  assert.ok(await ready);
  f.pcm.push(1, 1, new Int16Array(960).fill(30).buffer, 1);
  await new Promise(setImmediate);
  f.complete(1);
  t.mock.timers.tick(73);
  f.pcm.push(2, 0, new Int16Array(480).fill(1).buffer, 1);
  t.mock.timers.tick(7);
  assert.deepEqual(f.modes, [true, false]);
  assert.equal(f.pending.length, 2);
  t.mock.timers.tick(1);
  f.pcm.push(2, 0, new ArrayBuffer(960), 1); // duplicate
  f.pcm.push(3, 0, new Int16Array(480).fill(-1).buffer, 1);
  assert.equal(f.pending.length, 3);
  const samples = new Int16Array(f.pending[2].buffer.buffer);
  for (let i = 0; i < 1920; i += 4) {
    const value = i < 960 ? 1 : -1;
    assert.deepEqual([...samples.subarray(i, i + 4)], [0, 0, value, value]);
  }
  f.complete(2);
  f.pcm.close();
});

test('DDK drains status 5 callbacks before a single silent rearm, even when submit races them', async () => {
  for (const code of [0, 401, 14400012]) {
    const f = pcmFixture();
    let checks = 0;
    f.usbManager.usbControlTransfer = async (_, req) => { req.data[0] = ++checks === 1 ? 1 : 0; return 1; };
    const ready = f.pcm.open(f.pad);
    f.complete(0);
    assert.ok(await ready);
    const pulse = new Int16Array(960).fill(37).buffer;
    f.pcm.push(1, 1, pulse, 1);
    await new Promise(setImmediate);
    f.pcm.push(2, 0, pulse, 1);
    f.pcm.push(3, 0, pulse, 1);
    const submit = f.usbManager.usbSubmitTransfer;
    if (code) {
      f.usbManager.usbSubmitTransfer = () => { throw Object.assign(new Error(), {code}); };
      f.pcm.push(4, 0, pulse, 1);
      f.usbManager.usbSubmitTransfer = submit;
    }
    f.pending[2].callback(null, {status: 5});
    f.complete(1);
    assert.equal(checks, 1);
    f.pending[3].callback(null, {status: 5});
    await new Promise(setImmediate);
    assert.equal(checks, 2);
    assert.equal(f.pending.length, 5);
    assert.ok(f.pending[4].buffer.every(x => !x));
    f.complete(4);
    assert.equal(f.pending.length, 5);
    f.pcm.push(5, 1, pulse, 1);
    f.pending[5].callback(null, {status: 5});
    assert.equal(f.modes.at(-1), 'closed');
    assert.equal(checks, 2);
  }
});

test('USB/IP status 5 never enters DDK recovery', async () => {
  const f = audioFixture();
  let checks = 0;
  f.usbManager.usbControlTransfer = async () => ++checks;
  await f.beginTunnel();
  f.dispatch('select', 1);
  f.dispatch('submit', 2);
  f.pending[0].callback(null, {status: 5});
  f.dispatch('submit', 3);
  assert.equal(checks, 0);
  assert.deepEqual(f.replies, [[1, 0], [2, -5], [3, -5]]);
  assert.equal(f.pending.length, 1);
  f.service.endStreamForwarding();
});

test('DDK warns once for USB game audio, never for the built-in speaker', async () => {
  for (const deviceType of [2, 22, 25]) {
    const f = pcmFixture();
    f.routing.getPreferredOutputDeviceForRendererInfoSync = () => [{ deviceType }];
    const ready = f.pcm.open(f.pad);
    f.complete(0);
    assert.ok(await ready);
    f.pcm.push(1, 1, new ArrayBuffer(1920), 1);
    await new Promise(setImmediate);
    f.pending[1].callback(null, {status: 5});
    await new Promise(setImmediate);
    assert.equal(f.notices.length, deviceType === 2 ? 0 : 1);
    if (deviceType !== 2) assert.match(f.notices[0], /控制中心/);
    f.pcm.close();
  }
});
