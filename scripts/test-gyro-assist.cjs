const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const { loadArkTsModule, stripTypes } = require('./test-helpers/load-arkts.cjs');
const root = 'entry/src/main/ets/service/input/';
const state = { buttons: 4, leftStickX: 1000, leftStickY: 2000, rightStickX: 0, rightStickY: 0,
  leftTrigger: 0, rightTrigger: 0 };

function fixture(withDevice = true) {
  let now = 1000, poll, status;
  const listeners = new Map(), host = [], packets = [];
  const sensor = {
    SensorId: { GYROSCOPE: 2, ACCELEROMETER: 1 },
    once(type) { if (type === 2 && !withDevice) throw Error('no gyro'); },
    on(type, callback) { listeners.set(type, callback); },
    off(type) { listeners.delete(type); }
  };
  const device = loadArkTsModule(root + 'DeviceSensorService.ets', {
    sensor, display: { getDefaultDisplaySync: () => ({ rotation: 0 }) },
    Logger: { info() {}, warn() {}, error() {} }
  }, ['DeviceSensorService', 'LI_MOTION_TYPE_GYRO']);
  const service = device.DeviceSensorService.getInstance();
  service.setDataCallback((...args) => host.push(args));
  const gyro = loadArkTsModule(root + 'GyroAssistService.ets', {
    ...loadArkTsModule(root + 'GamepadTypes.ets', {},
      ['GYRO_SOURCE_AUTO', 'GYRO_SOURCE_CONTROLLER', 'GYRO_SOURCE_DEVICE', 'normalizeGyroSource']),
    ...device, Date: { now: () => now },
    setInterval(fn) { poll = fn; return 1; }, clearInterval() { poll = null; }
  }, ['GyroAssistService']);
  const assist = gyro.GyroAssistService.getInstance();
  assist.setStatusCallback(value => { status = value; });
  // Exercise the same wire packet assembly as ordinary stick reports.
  const page = fs.readFileSync(require('node:path').resolve(__dirname, '../entry/src/main/ets/pages/StreamPage.ets'), 'utf8');
  const methods = page.match(/^  private (?:async )?(?:handleGamepadInput|initializeGyroAssist|launchStream)\([\s\S]*?^  }/gm);
  const js = stripTypes('class Page {\n' + methods.join('\n') + '\n}');
  const stream = require('node:vm').runInNewContext(js + '\nnew Page()', {
    ...gyro, TouchMode: { DS5_TOUCHPAD_ZONE: 1 }, MoonlightControllerType: { XBOX: 1 }
  });
  stream.controllerTypes = new Map([[0, 2], [1, 3]]);
  stream.viewModel = { isConnected: true, sendGamepadState: (...args) => packets.push(args) };
  assist.setSendCallback(stream.handleGamepadInput.bind(stream));
  assist.updateGamepadState(0, state);
  const manager = {
    gamepadMotionSensorsEnabled: false, requestedPhysicalMotion: new Set(),
    usbControllerIdToSlot: new Map([[10, 0], [20, 1]]), sensorDataCallback: (...args) => host.push(args)
  };
  const { GamepadManager } = loadArkTsModule(root + 'GamepadManager.ets', { ...gyro, ...device, Logger: { info() {} } }, ['GamepadManager']);
  manager.deviceRemoved = GamepadManager.prototype.deviceRemoved;
  const report = GamepadManager.prototype.reportControllerMotion.bind(manager);
  const tablet = (x, y) => listeners.get(2)({ x, y, z: 0, timestamp: now * 1e6 });
  return { assist, service, manager, report, host, packets, listeners, tablet, stream,
    tick(ms) { now += ms; poll?.(); }, status: () => status };
}

test('LT at 7.5x suppresses static device readings and returns to held input without an exact zero', () => {
  const { assist, tablet, packets, tick } = fixture();
  assist.loadSettings({ source: 'device', sensitivity: 7.5, invertX: false, invertY: false, activationKey: 0 });
  assist.setEnabled(true);
  assist.updateGamepadState(0, { ...state, leftTrigger: 100, rightStickX: 900 });
  const move = (x, z) => tablet(x * Math.PI / 180, -z * Math.PI / 180);
  move(0.062, 0.162);
  move(-0.4, 0.1);
  assert.equal(packets.length, 0);
  move(12, 0.1);
  assert.deepEqual(packets.at(-1).slice(4, 6), [900, 16383]);
  move(-0.063, 0.090);
  assert.deepEqual(packets.at(-1).slice(4, 7), [900, 0, 100]);
  move(0.07, -0.02);
  assert.equal(packets.length, 2);
  move(0, -0.75);
  assert.ok(packets.at(-1)[4] > 900 && packets.at(-1)[4] < 900 + 1024);
  tick(350);
  assert.deepEqual(packets.at(-1).slice(4, 6), [900, 0]);
});

test('small LT adjustments reject a single pitch spike but track sustained turns on both sources', () => {
  for (const source of ['device', 'controller']) {
    const f = fixture();
    f.assist.loadSettings({ source, sensitivity: 7.5, invertX: false, invertY: false, activationKey: 0 });
    f.assist.setEnabled(true);
    f.assist.updateGamepadState(0, { ...state, leftTrigger: 255 });
    function pitch(rate) {
      f.tick(10);
      if (source === 'device') f.tablet(rate * Math.PI / 180, 0);
      else f.report(10, 2, rate, 0, 0);
      return f.packets.at(-1)[5];
    }
    assert.equal(pitch(4), 5461);
    assert.equal(pitch(40), 5461);
    assert.equal(pitch(4), 5461);
    assert.equal(pitch(0), 0);
    assert.equal(pitch(40), 0);
    assert.equal(pitch(4), 5461);
    assert.equal(pitch(-40), 5461);
    assert.equal(pitch(-40), -32766);
    f.tick(80);
    assert.equal(f.packets.at(-1)[5], 0);
    assert.equal(f.status(), source);
    assert.equal(pitch(4), 5461);
    assert.equal(pitch(0), 0);
  }
});

test('200 Hz device and rapid USB direction changes do not queue ordinary aiming behind a previous sample', () => {
  const f = fixture();
  f.assist.setEnabled(true);
  assert.equal(f.service.getGyroReportRate(), 200);
  for (const rate of [4, 5, -5, 0]) {
    f.tick(5);
    f.tablet(rate * Math.PI / 180, 0);
    assert.equal(f.packets.at(-1)[5], Math.round(rate * 32766 / 90));
  }
  f.report(10, 2, 4, 0, -4);
  for (const rate of [-4, 0, 4]) {
    f.tick(1);
    f.report(10, 2, rate, 0, -4);
    assert.equal(f.packets.at(-1)[5], Math.round(rate * 32766 / 90));
  }
  f.tick(4);
  f.report(10, 2, 6, 0, -4);
  assert.equal(f.packets.at(-1)[5], Math.round(6 * 32766 / 90));
});

test('controller throttle eventually sends a changed value when the same sample repeats', () => {
  const f = fixture(false);
  f.assist.setSource('controller');
  f.assist.setEnabled(true);
  f.report(10, 2, 4, 0, 0);
  const firstCount = f.packets.length;
  f.tick(1);
  f.report(10, 2, 10, 0, 0);
  assert.equal(f.packets.length, firstCount);
  f.tick(1);
  f.report(10, 2, 10, 0, 0);
  assert.equal(f.packets.length, firstCount);
  f.tick(2);
  f.report(10, 2, 10, 0, 0);
  assert.equal(f.packets.length, firstCount + 1);
  assert.equal(f.packets.at(-1)[5], Math.round(10 * 32766 / 90));
});

test('controller bias is suppressed only for assist, including within the send throttle', () => {
  const { assist, report, packets, manager, host } = fixture(false);
  manager.gamepadMotionSensorsEnabled = true;
  manager.requestedPhysicalMotion.add('0:2');
  assist.setEnabled(true);
  report(10, 2, 45, 0, -45);
  report(10, 2, 0.625, 0, -0.875);
  assert.deepEqual(packets.at(-1).slice(4, 6), [0, 0]);
  assert.deepEqual(host.at(-1), [0, 2, 0.625, 0, -0.875]);
});

test('same-page launch after disposal restores the gyro source and packet callback', async () => {
  const { assist, stream, report, packets } = fixture();
  const noop = () => {};
  Object.assign(stream, {
    resetStreamFrameHints: noop, configureStreamFrameHints: noop, requestStreamFocus: noop,
    scheduleUnhandledUsbDetection: noop, xComponentController: { getXComponentSurfaceId: noop },
    gamepadManager: { isMouseEmulationActive: () => false },
    touchInputHandler: { setDs5TouchpadSink: noop, setDs5TouchpadFeedbackCallback: noop,
      setDs5TouchpadUnsupportedCallback: noop }
  });
  Object.assign(stream.viewModel, {
    displayInfo: {}, startStreaming: noop, getSession: noop,
    inputSettings: { gyroAssistEnabled: true, gyroSource: 'controller', gyroSensitivity: 2,
      gyroInvertX: false, gyroInvertY: false, gyroActivationKey: -1 }
  });
  for (let i = 0; i < 2; i++) {
    assist.dispose();
    await stream.launchStream();
    stream.handleGamepadInput(0, state);
    report(10, 2, 0, 0, -45);
    assert.equal(packets.at(-1)[4], 16383);
    assert.equal(assist.source, 'controller');
  }
});

test('USB IMU loss restores held GCK input before tablet fallback', () => {
  for (const source of ['auto', 'controller']) {
    const { assist, manager, report, packets, tablet } = fixture();
    Object.assign(manager, {
      useGameControllerKit: true, getUsbControllerSlot: () => 0, usbDeviceKeyToId: new Map(),
      controllerIdToDeviceKey: new Map(), usbControllerIdToGcDeviceId: new Map(),
      vibrationService: { clearControllerSource() {} }, cancelActiveTouchPoints() {}
    });
    assist.setSource(source);
    assist.setEnabled(true);
    assist.updateGamepadState(0, { ...state, rightStickX: 900, leftTrigger: 77 });
    report(10, 2, 0, 0, -45);
    assert.equal(packets.at(-1)[4], 17283);
    manager.deviceRemoved({ getControllerId: () => 10, getDeviceKey: () => 'usb' });
    assert.deepEqual(packets.at(-1), [0, 4, 1000, 2000, 900, 0, 77, 0, 2]);
    if (source === 'auto') {
      tablet(0, Math.PI / 4);
      assert.deepEqual(packets.at(-1), [0, 4, 1000, 2000, 17283, 0, 77, 0, 2]);
    }
  }
});

test('motion-only packets follow the current slot type and connection state', () => {
  const { assist, stream, tablet, packets } = fixture();
  assist.setEnabled(true);
  stream.controllerTypes.set(0, 3);
  tablet(0, Math.PI / 4);
  assert.equal(packets.at(-1)[8], 3);
  stream.viewModel.isConnected = false;
  tablet(0, 0);
  assert.equal(packets.length, 1);
});

test('auto prefers live USB gyro without host requests and recovers after lost reports', () => {
  const f = fixture();
  const { assist, report, listeners, packets } = f;
  assert.equal(assist.source, 'auto');
  assist.setEnabled(true);
  assert.equal(f.status(), 'device');
  const delayed = listeners.get(2);
  f.tablet(0, Math.PI / 4);
  assert.equal(packets.at(-1)[4], 16383);
  report(10, 1, 0, 0, 1); // accelerometer
  report(99, 2, 1, 2, 3); // unmapped
  report(10, 2, NaN, 0, 0);
  assert.equal(listeners.get(2), delayed);
  report(10, 2, 0, 0, 0); // a stationary hand controller still wins
  assert.equal(listeners.has(2), false);
  assert.equal(packets.at(-1)[4], 0);
  assert.equal(f.status(), 'controller');
  delayed({ x: 1, y: 1, z: 1, timestamp: 0 });
  assert.equal(packets.at(-1)[4], 0);
  f.tick(10);
  report(10, 2, 45, 0, 90);
  assert.deepEqual(packets.at(-1), [0, 4, 1000, 2000, -32766, 16383, 0, 0, 2]);
  assert.equal(f.host.length, 0);
  f.tick(350);
  assert.deepEqual(packets.at(-1).slice(4, 6), [0, 0]);
  assert.ok(listeners.has(2));
  f.tablet(Math.PI / 4, 0);
  assert.equal(packets.at(-1)[5], 16383);
  report(10, 2, 0, 0, 0);
  assert.equal(listeners.has(2), false);
  assist.removeController(0);
  assert.ok(listeners.has(2));
  assist.dispose();
  assert.equal(listeners.size, 0);
});

test('manual sources are exclusive, host gyro forwarding remains independent', () => {
  const f = fixture();
  const { assist, service, manager, listeners, report, host, packets } = f;
  assist.setSource('controller');
  assist.setEnabled(true);
  assert.equal(f.status(), 'unavailable');
  assert.equal(listeners.has(2), false);
  manager.gamepadMotionSensorsEnabled = true;
  manager.requestedPhysicalMotion.add('0:2');
  report(10, 2, -45, 0, -90);
  assert.deepEqual(host.pop(), [0, 2, -45, 0, -90]);
  assist.setSource('device');
  assert.deepEqual(packets.at(-1).slice(4, 6), [0, 0]);
  report(10, 2, 90, 0, 45);
  assert.deepEqual(host.pop(), [0, 2, 90, 0, 45]);
  assert.deepEqual(packets.at(-1).slice(4, 6), [0, 0]);
  service.setMotionEventState(2, 100);
  f.tablet(1, 0);
  assert.equal(host.length, 1);
  service.setMotionEventState(2, 0);
  host.length = 0;
  assert.ok(listeners.has(2));
  f.tablet(0, 0);
  assert.equal(host.length, 0);
  service.setMotionEventState(2, 100);
  assist.setEnabled(false);
  assert.ok(listeners.has(2));
  f.tablet(1, 0);
  assert.equal(host.length, 1);
  service.disableAll();
  assert.equal(listeners.size, 0);
});

test('controller-only hardware preserves trigger activation, physical input and slot isolation', () => {
  const f = fixture(false);
  const { assist, report, packets } = f;
  assist.loadSettings({ source: 'bad', sensitivity: 1, invertX: true, invertY: true, activationKey: 0 });
  assert.equal(assist.source, 'auto');
  assist.setEnabled(true);
  report(10, 2, 90, 0, 90);
  assert.equal(packets.length, 0);
  const held = { ...state, buttons: 16, leftTrigger: 51, rightStickX: 25000 };
  assist.updateGamepadState(1, held);
  report(20, 2, 90, 0, 90);
  assert.deepEqual(packets.at(-1), [1, 16, 1000, 2000, 32767, -16383, 51, 0, 3]);
  assert.equal(assist.updateGamepadState(0, state).x, 0);
  assert.equal(assist.updateGamepadState(1, { ...held, leftTrigger: 0 }).x, 25000);
  assist.setActivationKey(1);
  assist.updateGamepadState(1, { ...held, rightTrigger: 255 });
  f.tick(10);
  report(20, 2, -90, 0, -90);
  assert.equal(packets.at(-1)[5], 16383);
  assist.setSource('device');
  assert.equal(f.status(), 'unavailable');
  assert.deepEqual(packets.at(-1).slice(4, 6), [25000, 0]);
  assist.dispose();
});

test('DualSense short reports keep buttons but cannot replay old IMU samples', () => {
  const f = fixture();
  const usb = root + '../usbdriver/';
  const ctx = {
    ...loadArkTsModule(usb + 'ControllerConstants.ets', {},
      ['ControllerCapabilities', 'ButtonFlags', 'ControllerType', 'DualSense', 'DPadDirection', 'MotionType']),
    ...loadArkTsModule(root + 'GamepadTypes.ets', {}, ['MoonlightButton', 'readShortLE', 'TRIGGER_MAX']),
    Logger: { info() {}, warn() {} }
  };
  for (const name of ['AbstractController', 'AbstractDualSenseController', 'DualSenseController']) {
    ctx[name] = loadArkTsModule(usb + name + '.ets', ctx, [name])[name];
  }
  const motions = [];
  const pad = new ctx.DualSenseController({ vendorId: 0x54c, productId: 0xce6 }, {}, 10, {
    reportControllerMotion(...args) { motions.push(args); f.report(...args); },
    reportTouchpadInput() {}, reportTouchPoint() {}, reportControllerBattery() {}
  });
  const data = Buffer.alloc(64);
  data[0] = 1;
  data[8] = 8;
  data[33] = data[37] = 128;
  data.writeInt16LE(720, 16);
  data.writeInt16LE(-1440, 20);
  function feed(length) {
    assert.ok(pad.handleRead(data.subarray(0, length)));
    pad.reportExtendedInput();
  }
  f.assist.setEnabled(true);
  feed(64);
  assert.deepEqual(f.packets.at(-1).slice(4, 6), [32766, 16383]);
  assert.equal(motions.length, 2);
  data[8] |= 0x20;
  for (const length of [11, 12, 22, 27]) {
    f.tick(100);
    feed(length);
  }
  assert.ok(pad.buttonFlags & ctx.ButtonFlags.A_FLAG);
  assert.equal(motions.length, 2);
  assert.ok(f.listeners.has(2));
  assert.deepEqual(f.packets.at(-1).slice(4, 6), [0, 0]);
  data.writeInt16LE(720, 20);
  feed(28);
  assert.equal(f.listeners.has(2), false);
  assert.deepEqual(f.packets.at(-1).slice(4, 6), [-16383, 16383]);
  f.assist.dispose();
});
