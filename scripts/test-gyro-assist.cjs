const test = require('node:test');
const assert = require('node:assert/strict');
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
    ...device, Date: { now: () => now },
    setInterval(fn) { poll = fn; return 1; }, clearInterval() { poll = null; }
  }, ['GyroAssistService']);
  const assist = gyro.GyroAssistService.getInstance();
  assist.setStatusCallback(text => { status = text; });
  assist.setSendCallback((...args) => packets.push(args));
  assist.updateGamepadState(0, state, 2);
  const manager = {
    gamepadMotionSensorsEnabled: false, requestedPhysicalMotion: new Set(),
    usbControllerIdToSlot: new Map([[10, 0], [20, 1]]), sensorDataCallback: (...args) => host.push(args)
  };
  const source = require('node:fs').readFileSync(root + 'GamepadManager.ets', 'utf8');
  const method = source.match(/^  reportControllerMotion\([\s\S]*?^  }/m)[0];
  const report = require('node:vm').runInNewContext(
    stripTypes('class Manager {\n' + method + '\n}\nManager.prototype.reportControllerMotion'),
    { ...gyro, ...device }).bind(manager);
  const tablet = (x, y) => listeners.get(2)({ x, y, z: 0, timestamp: now * 1e6 });
  return { assist, service, manager, report, host, packets, listeners, tablet,
    tick(ms) { now += ms; poll?.(); }, status: () => status };
}

test('auto prefers live USB gyro without host requests and recovers after lost reports', () => {
  const f = fixture();
  const { assist, report, listeners, packets } = f;
  assert.equal(assist.source, 'auto');
  assist.setEnabled(true);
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
  assert.match(f.status(), /未收到/);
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
  assist.updateGamepadState(1, held, 3);
  report(20, 2, 90, 0, 90);
  assert.deepEqual(packets.at(-1), [1, 16, 1000, 2000, 32767, -16383, 51, 0, 3]);
  assert.equal(assist.updateGamepadState(0, state, 2).x, 0);
  assert.equal(assist.updateGamepadState(1, { ...held, leftTrigger: 0 }, 3).x, 25000);
  assist.setActivationKey(1);
  assist.updateGamepadState(1, { ...held, rightTrigger: 255 }, 3);
  f.tick(10);
  report(20, 2, -90, 0, -90);
  assert.equal(packets.at(-1)[5], 16383);
  assist.setSource('device');
  assert.match(f.status(), /不可用/);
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
    const src = require('node:fs').readFileSync(usb + name + '.ets', 'utf8')
      .replace(/^import\s[\s\S]*?;\s*$/gm, '').replace(/^export /gm, '');
    const js = require('node:module').stripTypeScriptTypes(src, { mode: 'transform' });
    ctx[name] = require('node:vm').runInNewContext(js + '\n' + name, { ...ctx });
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
