const assert = require('node:assert/strict');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');
const root = 'entry/src/main/ets/service/input/';
const types = loadArkTsModule(root + 'GamepadTypes.ets', {},
  ['AxisType', 'ButtonCode', 'DeviceBusType', 'ProductId', 'VendorId']);
const quirk = loadArkTsModule(root + 'DualSenseGckQuirk.ets', types, ['DualSenseGckQuirk']);
const { DualSenseGckQuirk: Mapping } = quirk;
const product = 0x0CE6;
const pad = (deviceId, physicalAddress) => ({ deviceId, physicalAddress, product });
const source = (id, phys) => ({ id, phys, product, vendor: 0x054C, bus: 5 });
const devices = [pad('one', 'AA'), pad('two', 'BB')];
const inputs = [source(8, 'bb'), source(9, 'aa')];

const m = new Mapping();
function connect(pads, sources) {
  m.retainConnected(new Set());
  m.configure(pads, sources, new Set(pads.map(p => p.deviceId)));
}
connect(devices, inputs);
assert.equal(m.source(8), 'two');
assert.equal(m.source(9), 'one');
assert.equal(m.source(7), undefined);
assert.equal(Mapping.mapKeyEvent(2306), 2308);
assert.equal(Mapping.mapKeyEvent(2313), undefined);
for (const [raw, expected] of [[2301, 2304], [2302, 2301], [2303, 2302], [2304, 2307],
  [2305, 2305], [2307, 2309], [2308, 2310], [2309, 2303], [2310, 2312], [2311, 2314],
  [2312, 2315], [2314, types.ButtonCode.TOUCHPAD], [2313, 2313], [2012, 2012], [2320, 2320]]) {
  assert.equal(Mapping.mapButton(raw), expected);
}
const axes = [];
const emit = (...args) => axes.push(args);
m.mapAxis('one', 1, -1, -1, emit);
m.mapAxis('one', 1, 0, 1, emit);
m.mapAxis('one', 3, 0.5, 0, emit);
m.mapAxis('one', 4, 1, 0, emit);
m.mapAxis('two', 3, 0, 0, emit);
m.mapAxis('one', 3, 1, 0, emit);
assert.equal(m.mapAxis('one', 0, 1, 1, emit), false);
assert.deepEqual(axes, [[3, 0, 0], [4, 0, 0], [3, 0.5, 0], [4, 1, 0],
  [1, 0, 0], [1, 0, 1], [1, -1, 0], [1, 1, 1]]);
connect([], []);
assert.equal(m.source(8), undefined);
connect([pad('one')], [source(9)]);
assert.equal(m.source(9), 'one');
m.mapAxis('one', 4, 0.5, 0, emit);
assert.deepEqual(axes.pop(), [1, 0, 0]);
for (const other of [{ bus: 3 }, { vendor: 1 }, { product: 0x0DF2 }]) {
  connect([pad('one')], [{ ...source(9), ...other }]);
  assert.equal(m.enabled('one'), false);
}
connect([pad('one'), pad('two')], inputs);
assert.equal(m.source(9), undefined);

let enabled = true;
let enumerate = async () => [8, 9];
const tick = () => new Promise(setImmediate);
const timers = [];
const wait = (fn, delay) => timers.push({ fn, delay });
const native = {
  getDeviceCount: () => devices.length, getDeviceInfo: i => devices[i],
  setDeviceCallback(cb) { this.device = cb; },
  setButtonCallback(cb) { this.button = cb; },
  setAxisCallback(cb) { this.axis = cb; }
};
const { gameControllerService: service } = loadArkTsModule(root + 'GameControllerService.ets', {
  ...types, ...quirk, nativeLib: { GameController: native }, SettingsKeys: {}, Logger: console,
  PreferencesUtil: { get: async () => { if (enabled === null) throw Error('preferences'); return enabled; } },
  setTimeout: wait, inputDevice: { getDeviceList: () => enumerate(), getDeviceInfoSync: id => inputs.find(i => i.id === id) }
}, ['gameControllerService']);
function gamepadMethods(bindings = {}) {
  return loadArkTsModule(root + 'GamepadManager.ets', bindings, ['GamepadManager']).GamepadManager.prototype;
}
// Only the ArkUI test component needs method extraction.
function loadMethod(file, name, bindings) {
  const text = require('node:fs').readFileSync(require('node:path').resolve(__dirname, '..', root, file), 'utf8');
  const method = text.match(new RegExp('^  (?:private )?(?:async )?' + name + '\\([\\s\\S]*?^  }', 'm'))[0];
  const js = require('node:module').stripTypeScriptTypes('class Handler {\n' + method + '\n}');
  return require('node:vm').runInNewContext(js + '\nHandler.prototype.' + name, bindings);
}
function testKeyEvents() {
  const ids = [];
  const route = gamepadMethods({
    ...quirk, buttonMap: new Map(),
    gameControllerService: { handleDualSenseKey: id => { ids.push(id); } }
  }).handleKeyEvent;
  const manager = {
    modeInitialized: true, useGameControllerKit: false, deviceStates: new Map([[0, {}], [7, {}]]),
    isSpecialKeyCode: () => false, resolveDeviceIdForKeyEvent(id) { ids.push(id); return id; }
  };
  route.call(manager, -1, 2301, true);
  route.call(manager, 7, 2301, true);
  manager.useGameControllerKit = true;
  route.call(manager, -1, 2306, true);
  assert.deepEqual(ids, [0, 7, -1]);

  const testPage = loadMethod('../../components/test/GameControllerTestView.ets', 'handleKeyEvent', {
    ...quirk, ButtonEventLog: { getButtonName: () => 'Z' },
    gameControllerService: { handleDualSenseKey: (id, code, pressed) => events.push([id, code, pressed]) }
  });
  const events = [];
  const view = { internalKeyEventLogs: [], addLog() {}, onButtonEvent: (...args) => events.push(args) };
  for (const isMonitoring of [false, true, false]) {
    view.isMonitoring = isMonitoring;
    testPage.call(view, { keyCode: 2306, deviceId: 9, type: 0 });
  }
  assert.deepEqual(events, [[9, 2306, true]]);
  const stopListening = loadMethod('../../components/test/GameControllerTestView.ets', 'stopMonitoring', {
    ControllerInputState: class { buttons = 0; }
  });
  Object.assign(view, { isMonitoring: true, internalState: { buttons: 32 }, restoreGamepadManagerCallbacks() {} });
  stopListening.call(view);
  assert.equal(view.internalState.buttons, 0);
  assert.equal(view.stateDirty, true);
}
function testUsbSessionRestore() {
  const pads = [true, false, true].map((ready, id) => ({ isReady: () => ready, getControllerId: () => id }));
  const restored = [];
  const manager = { usbDriverService: { getControllers: () => pads }, connectedDevices: new Map(),
    deviceAdded(pad) { restored.push(pad); this.connectedDevices.set(pad.getControllerId(), pad); } };
  const restore = gamepadMethods().restoreUsbControllers.bind(manager);
  restore();
  restore();
  assert.deepEqual(restored, [pads[0], pads[2]]);
  manager.connectedDevices.clear();
  manager.useGameControllerKit = true;
  restore();
  assert.equal(restored.length, 2);
}

async function testPcmFallback() {
  const { ControllerCapabilities } = loadArkTsModule(root + '../usbdriver/ControllerConstants.ets', {},
    ['ControllerCapabilities']);
  const motors = [];
  class DualSenseController {
    caps = 0x47f;
    ready = true;
    isReady() { return this.ready; }
    isDdkPolling() { return true; }
    getProductId() { return 0x0ce6; }
    id = 10;
    getControllerId() { return this.id; }
    getDeviceKey() { return 'pad-' + this.id; }
    getCapabilities() { return this.caps; }
    async openPcm() { this.caps |= 0x200; return true; }
    playPcm() { motors.push('pcm'); }
    closePcm() { motors.push('closed'); }
    rumble(low, high) { motors.push([low, high]); }
  }
  const pad = new DualSenseController();
  const pads = [pad];
  const usb = { getControllers: () => pads, getControllerCount: () => pads.length };
  const settings = { usbForwardingEnabled: true, ddkHighSpeedPolling: true, usbDriverEnabled: true };
  const Logger = { warn() {}, info() {} };
  const { GamepadVibrationService } = loadArkTsModule(root + 'GamepadVibrationService.ets', {
    ...loadArkTsModule(root + '../Ds5Haptics.ets', {}, ['Ds5IrFlag', 'pcmToIr']),
    DeviceVibrationCoordinator: { getInstance: () => ({ setSourceResumeCallback() {} }) },
    DS_EFFECT_RIGHT_TRIGGER: 4, DS_EFFECT_LEFT_TRIGGER: 8, DS_EFFECT_PAYLOAD_SIZE: 10,
    GAME_VIBRATION_STRENGTH_DEFAULT: 100, GAME_VIBRATION_STRENGTH_ORIGINAL: 100, RUMBLE_MAX: 65535, Logger
  }, ['GamepadVibrationService']);
  const methods = gamepadMethods({
    DualSenseController, ControllerCapabilities, ...types, Logger, MoonlightControllerType: { PS: 2 },
    SettingsService: { getInstance: () => ({ getInputSettings: async () => settings }) }
  });
  const slots = new Map([[10, 0]]);
  const manager = { usbDriverService: usb, getUsbControllerSlot: methods.getUsbControllerSlot,
    usbControllerIdToSlot: slots, usbControllerIdToGcDeviceId: new Map(),
    useGameControllerKit: true, gcDeviceIdToSlot: new Map([['wired', 0], ['bluetooth', 1]]) };
  const vibrationService = new GamepadVibrationService(usb, controller => manager.getUsbControllerSlot(controller));
  manager.vibrationService = vibrationService;
  vibrationService.renderMixedDevice = () => {};
  const prepare = methods.prepareDs5Pcm.bind(manager);
  assert.equal(await prepare(), null); // USB/IP owns the device.
  settings.usbForwardingEnabled = false;
  pads.push(new DualSenseController());
  assert.equal(await prepare(), null);
  pads.pop();
  const output = await prepare();
  assert.ok(output);
  const bytes = new Int16Array(480).fill(8000).buffer;
  output.push(0, 1, 1, bytes);
  assert.equal(vibrationService.irDeviceRumble.size, 0); // Automatic mode uses the USB actuator.
  vibrationService.vibrationMode = '协同';
  output.push(0, 2, 0, bytes);
  assert.ok(vibrationService.irDeviceRumble.has(0));
  output.push(1, 1, 1, bytes);
  assert.ok(vibrationService.irDeviceRumble.has(1));
  assert.equal(vibrationService.irUsbRumble.size, 0);
  assert.deepEqual(motors, ['pcm', 'pcm']); // Neither slot adds a second motor output.
  output.push(1, 2, 2, new ArrayBuffer(0));
  assert.equal(vibrationService.irDeviceRumble.has(1), false);
  vibrationService.vibrationMode = '自动';
  pad.caps &= ~0x200; // ISO short write or timeout closed the playback pipe.
  output.push(1, 2, 0, bytes);
  assert.deepEqual(motors, ['pcm', 'pcm']);
  output.push(0, 3, 0, bytes);
  assert.ok(motors[2][0] > 0 && motors[2][1] > 0);
  output.push(0, 1, 0, new ArrayBuffer(960));
  assert.equal(motors.length, 3); // Old silence cannot stop a newer effect.
  output.push(0, 4, 2, new ArrayBuffer(0));
  assert.deepEqual(motors.at(-1), [0, 0]);
  output.close();
  output.close();
  output.push(0, 4, 1, bytes);
  assert.equal(motors.at(-1), 'closed');
  assert.equal(motors.filter(x => x === 'closed').length, 1);

  for (const succeeds of [true, false]) {
    motors.length = 0;
    const original = new DualSenseController();
    pads[0] = original;
    const session = await prepare();
    original.ready = false;
    const replacement = new DualSenseController();
    // USB order [1, 0] after reconnect. Even stop packets must not reach slot 1.
    const other = Object.assign(new DualSenseController(), { id: 20 });
    other.rumble = other.rumbleTriggers = other.setAdaptiveTriggers = () => assert.fail('wrong USB pad');
    slots.set(20, 1);
    pads.splice(0, 1, other, replacement);
    let finish, probes = 0;
    replacement.openPcm = () => new Promise(resolve => { probes++; finish = resolve; });
    replacement.playPcm = () => motors.push('replacement');
    session.push(0, 1, 1, bytes);
    assert.ok(motors.at(-1)[0] > 0);
    if (succeeds) replacement.caps |= 0x200;
    finish(succeeds);
    await Promise.resolve();
    session.push(0, 2, 0, bytes);
    assert.equal(probes, 1);
    if (succeeds) {
      assert.ok(motors.includes('replacement'));
      assert.equal(vibrationService.irUsbRumble.has(0), false);
    } else {
      assert.ok(vibrationService.irUsbRumble.has(0));
    }
    session.push(0, 3, 2, new ArrayBuffer(0));
    session.close();
    assert.equal(motors.at(-1), 'closed');

    const triggers = [];
    replacement.rumbleTriggers = () => triggers.push('rumble');
    replacement.setAdaptiveTriggers = () => triggers.push('adaptive');
    const sendTriggers = () => {
      vibrationService.handleRumbleTriggers(0, 5000, 6000);
      vibrationService.handleAdaptiveTriggers({ controllerNumber: 0, eventFlags: 4,
        leftEffectType: 0, rightEffectType: 1, leftEffect: new Uint8Array(10), rightEffect: new Uint8Array(10) });
    };
    sendTriggers();
    slots.set(20, 0); // Ambiguous physical mapping.
    sendTriggers();
    slots.delete(20);
    slots.delete(10);
    pads.shift(); // A single remaining USB controller is not necessarily slot zero.
    sendTriggers();
    const count = motors.length;
    vibrationService.submitAudioUsbRumble(0, 2000, 3000);
    assert.equal(motors.length, count);
    assert.deepEqual(triggers, ['rumble', 'adaptive']);
    slots.set(10, 0);
    vibrationService.submitAudioUsbRumble(0, 0, 0);
  }

  // Sunshine can keep a virtual DS5 after the physical pad changes to an Xbox pad.
  pads[0] = new DualSenseController();
  const session = await prepare();
  const xboxMotors = [];
  const xbox = {
    getControllerId: () => 30, getDeviceKey: () => 'xbox', isReady: () => true,
    rumble: (low, high) => xboxMotors.push([low, high])
  };
  const other = Object.assign(new DualSenseController(), { id: 20 });
  other.rumble = other.playPcm = () => assert.fail('wrong PCM destination');
  pads[0].ready = false;
  pads.splice(0, 1, other, xbox);
  slots.delete(10);
  slots.set(20, 1);
  slots.set(30, 0);
  session.push(0, 1, 1, bytes);
  assert.ok(xboxMotors.length === 1 && xboxMotors[0].every(value => value > 0));
  session.push(0, 2, 2, new ArrayBuffer(0));
  assert.deepEqual(xboxMotors.at(-1), [0, 0]);
  slots.delete(30);
  session.push(0, 3, 1, bytes);
  assert.equal(xboxMotors.length, 2);
  session.close();
}

function testArrival() {
  const calls = [];
  const retries = [];
  let click = true;
  const usbPads = [];
  const usbConstants = loadArkTsModule(root + '../usbdriver/ControllerConstants.ets', {}, ['ControllerCapabilities']);
  const { DualSenseController } = loadArkTsModule(root + '../usbdriver/DualSenseController.ets', {
    ...usbConstants,
    AbstractDualSenseController: class {
      capabilities = 0x3b; // Analog triggers, rumble, touchpad, accelerometer and gyro.
      getCapabilities() { return this.capabilities; }
    }
  }, ['DualSenseController']);
  const methods = gamepadMethods(usbConstants);
  const padManager = {
    hasDualSenseClick: () => click,
    usbDriverService: { getControllers: () => usbPads },
    getUsbControllerSlot: pad => pad.slot,
    gamepadMotionSensorsEnabled: true,
    getPhysicalControllerCapabilities: methods.getPhysicalControllerCapabilities,
    getSensorCapabilities: methods.getSensorCapabilities
  };
  const { StreamingSession } = loadArkTsModule(root + '../streaming/StreamingSession.ets', {
    setTimeout: fn => retries.push(fn), clearTimeout() {}, // allow queued callbacks to run after cancellation
    ...loadArkTsModule(root + 'ControllerInputMerge.ets', {}, ['mergeControllerInput']),
    nativeLib: {}, MoonlightButton: {}, AudioVibrationService: class {}, Logger: { info() {}, warn() {} },
    GamepadManager: { getInstance: () => padManager }, LI_CCAP_ANALOG_TRIGGERS: 1,
    LI_CCAP_RUMBLE: 2, LI_CCAP_TRIGGER_RUMBLE: 4, LI_CCAP_TOUCHPAD: 8, LI_CCAP_BATTERY_STATE: 64, LI_CCAP_ACCEL: 16,
    LI_CCAP_GYRO: 32, LI_CCAP_DUALSENSE: 0x400, LI_CCAP_DS5_HAPTICS_PCM: 0x200,
    CONTROLLER_TYPE_PS: 2, CONTROLLER_TYPE_XBOX: 1, TOUCHPAD_FLAG: 0x100000
  }, ['StreamingSession']);
  const session = new StreamingSession();
  session.isRunning = true;
  session.nativeModule = {
    sendControllerArrivalEvent(...args) { calls.push(['arrival', ...args]); return 0; },
    sendMultiControllerInput(...args) { calls.push(['input', ...args]); return 0; }
  };
  // A slot can outlive its original owner. Only identical wire metadata may be reused.
  click = false;
  const ds5 = Object.assign(new DualSenseController(), { slot: 0 });
  ds5.capabilities |= 0x200;
  for (const first of ['virtual', 'xbox', 'other PS']) {
    session.resetControllerState();
    calls.length = 0;
    usbPads.length = 0;
    if (first === 'virtual') session.ensureVirtualControllerArrival(0);
    else {
      session.ensurePhysicalControllerArrival(0, first === 'xbox' ? 1 : 2);
      session.onPhysicalSlotChanged(0, false);
    }
    usbPads.push(ds5);
    session.pcmSession = ds5;
    session.onPhysicalSlotChanged(0, true);
    session.ensurePhysicalControllerArrival(0, 2);
    session.ensurePhysicalControllerArrival(0, 2);
    const sent = calls.filter(c => c[0] === 'arrival');
    assert.equal(sent.length, 2, first);
    assert.equal(sent[1][3], 2);
    assert.equal(sent[1][5], 0x67f);
    session.refreshPhysicalControllerCapabilities(0, 2);
    assert.equal(calls.filter(c => c[0] === 'arrival').length, 2, 'unchanged USB capabilities');
  }
  session.pcmSession = null;
  session.resetControllerState();
  usbPads.length = calls.length = 0;
  click = true;
  session.ensureVirtualControllerArrival(0);
  session.ensurePhysicalControllerArrival(0, 1);
  session.ensurePhysicalControllerArrival(0, 1);
  assert.deepEqual(calls.map(c => c[0]), ['arrival', 'input', 'arrival']);
  assert.equal(calls[1][2] & 1, 0);
  assert.equal(calls[2][3], 2);
  assert.equal(calls[2][4] & 0x100000, 0x100000);
  assert.equal(calls[2][5] & 8, 0);
  // A different controller takes the same slot. Fail removal, then fail arrival.
  click = false;
  calls.length = 0;
  let removals = 0;
  let arrivals = 0;
  session.nativeModule.sendMultiControllerInput = (...args) => {
    calls.push(['input', ...args]);
    return ++removals === 1 ? -1 : 0;
  };
  session.nativeModule.sendControllerArrivalEvent = (...args) => {
    calls.push(['arrival', ...args]);
    return ++arrivals === 1 ? -1 : 0;
  };
  session.sendGamepadState(0, 4, 0, 0, 0, 0, 0, 0, 1);
  assert.equal(session.activeGamepadMask, 1);
  assert.equal(calls.length, 1);
  retries.shift()();
  assert.equal(session.activeGamepadMask, 0);
  session.ensureVirtualControllerArrival(0);
  session.sendGamepadState(0, 8, 0, 0, 0, 0, 0, 0, 1);
  assert.equal(calls.length, 3);
  retries.shift()();
  assert.deepEqual(calls.map(c => c[0]), ['input', 'input', 'arrival', 'arrival', 'input']);
  assert.equal(calls[3][4] & 0x100000, 0);
  assert.equal(calls[4][3], 8);
  assert.equal(session.activeGamepadMask, 1);
  assert.equal(retries.length, 0);
  click = true;
  session.ensurePhysicalControllerArrival(0, 2);
  assert.equal(calls.at(-1)[4] & 0x100000, 0x100000);

  // The same removal / arrival path handles USB refresh and screen touchpad changes.
  calls.length = 0;
  click = false;
  usbPads.push(Object.assign(new DualSenseController(), { slot: 0 }));
  session.refreshPhysicalControllerCapabilities(0, 1);
  assert.deepEqual(calls.map(c => c[0]), ['input', 'arrival']);
  assert.equal(calls[1][3], 2);
  assert.equal(calls[1][4] & 0x100000, 0x100000);
  assert.equal(calls[1][5], 0x47f); // #237: trigger rumble and DS5 identity, without PCM.
  usbPads[0].capabilities |= 0x200;
  session.refreshPhysicalControllerCapabilities(0, 2);
  assert.equal(calls.at(-1)[5], 0x47f); // The streaming session has not negotiated PCM.
  session.pcmSession = usbPads[0];
  session.refreshPhysicalControllerCapabilities(0, 2);
  assert.equal(calls.at(-1)[5], 0x67f);
  padManager.gamepadMotionSensorsEnabled = false;
  session.refreshPhysicalControllerCapabilities(0, 2);
  assert.equal(calls.at(-1)[5], 0x64f); // Keep DS5 identity, triggers, touchpad, battery and PCM.
  padManager.gamepadMotionSensorsEnabled = true;
  session.pcmSession = null;
  usbPads.push({ slot: 1, getCapabilities: () => 0x7b });
  session.ensurePhysicalControllerArrival(1, 2);
  assert.equal(calls.at(-1)[5], 0x7b);
  click = true;
  session.resetControllerState();
  calls.length = 0;
  session.ensureVirtualControllerArrival(0);
  assert.equal(calls[0][5] & 0x404, 0);
  usbPads.length = 0;
  session.setDs5TouchpadEnabled(true);
  session.setDs5TouchpadEnabled(false);
  assert.deepEqual(calls.map(c => c[0]), ['arrival', 'input', 'arrival', 'input', 'arrival']);
  assert.equal(calls[2][5] & 8, 8);
  assert.equal(calls[4][5] & 8, 0);

  // LBQ_BOUND_EXCEEDED is positive. Failed arrivals must not enable the slot or send input.
  const full = 2;
  const virtual = () => session.sendVirtualControllerInput(16, 0, 0, 0, 0, 0, 0);
  const physical = () => session.sendGamepadState(0, 4, 0, 0, 0, 0, 0, 0, 2);
  let removalError = 0, arrivalError = full;
  session.nativeModule.sendMultiControllerInput = (...args) => {
    calls.push(['input', ...args]);
    return args[1] === 0 ? removalError : 0;
  };
  session.nativeModule.sendControllerArrivalEvent = (...args) => {
    calls.push(['arrival', ...args]);
    return arrivalError;
  };
  session.resetControllerState();
  arrivalError = 0;
  virtual();
  arrivalError = full;
  session.setDs5TouchpadEnabled(true);
  assert.equal(retries.length, 1);
  arrivalError = 0;
  retries.shift()();
  assert.ok(session.arrivals.has(0));
  assert.equal(calls.at(-2)[5] & 8, 8);
  assert.equal(calls.at(-1)[3], 16);
  session.setDs5TouchpadEnabled(false);
  session.resetControllerState();
  arrivalError = full;
  calls.length = 0;
  virtual();
  physical();
  assert.deepEqual(calls.map(c => c[0]), ['arrival', 'arrival']);
  assert.equal(session.activeGamepadMask, 0);

  for (const failRemoval of [true, false]) {
    session.resetControllerState();
    arrivalError = 0;
    virtual();
    calls.length = 0;
    removalError = failRemoval ? full : 0;
    arrivalError = full;
    physical();
    for (let i = 0; i < 3; i++) retries.shift()();
    assert.equal(retries.length, 0);
    assert.equal(session.replacingControllers.size, 0);
    assert.equal(session.activeGamepadMask, failRemoval ? 1 : 0);
    assert.deepEqual(calls.map(c => c[0]), failRemoval ?
      ['input', 'input', 'input', 'input'] : ['input', 'arrival', 'arrival', 'arrival', 'arrival']);
    calls.length = 0;
    arrivalError = removalError = 0;
    virtual();
    assert.deepEqual(calls.map(c => c[0]), failRemoval ? ['input'] : ['arrival', 'input']);
    assert.equal(calls.at(-1)[3], 16, 'no stale physical buttons on recovery');
  }

  // Disconnect after removal. A callback already queued must not mutate a new retry in slot 0.
  session.resetControllerState();
  virtual();
  arrivalError = full;
  physical();
  const stale = retries.shift();
  session.onPhysicalSlotChanged(0, false);
  assert.equal(session.controllerStates.has(0), false);
  calls.length = 0;
  arrivalError = 0;
  stale();
  assert.equal(calls.length, 0);
  session.onPhysicalSlotChanged(0, true);
  virtual();
  arrivalError = full;
  session.sendGamepadState(0, 8, 0, 0, 0, 0, 0, 0, 2);
  calls.length = 0;
  arrivalError = 0;
  stale();
  assert.equal(calls.length, 0);
  assert.ok(session.replacingControllers.get(0).timer !== undefined);
  retries.shift()();
  assert.deepEqual(calls.map(c => c[0]), ['arrival', 'input']);
  assert.equal(calls.at(-1)[3], 8 | 16);
  session.onPhysicalSlotChanged(0, false);
  assert.equal(calls.at(-1)[3], 16, 'disconnect releases physical buttons only');
}
function listen(events) {
  service.setCallbacks({ device() {}, button: (...args) => events.push(args), axis: (...args) => events.push(args) });
}
async function testListenerSwitch() {
  const old = [], next = [];
  listen(old);
  const staleButton = native.button, staleAxis = native.axis;
  native.button('one', 2302, true);
  native.axis('one', 1, 1, -1);
  service.handleDualSenseKey(8, 2306, true);
  listen(next);
  staleButton('one', 2303, true);
  staleAxis('one', 0, 1, 1);
  native.button('two', 2302, true);
  service.handleDualSenseKey(9, 2306, true);
  await tick();
  assert.deepEqual(old, []);
  assert.deepEqual(next, [['one', 2308, true], ['two', 2301, true]]);
  native.axis('one', 3, 1, 0);
  listen(old);
  native.axis('one', 4, 0.5, 0);
  assert.deepEqual(old, [['one', 1, 0, 0]]);
  service.setCallbacks(null);
}
async function run() {
  await testListenerSwitch();
  testKeyEvents();
  testArrival();
  testUsbSessionRestore();
  await testPcmFallback();
  const events = [];
  listen(events);
  native.button('one', 2302, true);
  assert.equal(events.length, 0);
  await new Promise(setImmediate);
  native.axis('two', 1, -1, 1);
  native.button('usb', 2302, false);
  assert.deepEqual(events, [['one', 2301, true], ['two', 3, 0, 0], ['two', 4, 1, 0], ['usb', 2302, false]]);
  // A second anonymous pad must not change the release code of a held button.
  service.setCallbacks(null);
  devices.splice(0, 2, pad('one'));
  enumerate = async () => [9];
  listen(events);
  native.button('one', 2302, true);
  await tick();
  assert.deepEqual(events.pop(), ['one', 2301, true]);
  assert.equal(service.dualSenseQuirk.source(8), undefined);
  devices.push(pad('two'));
  enumerate = async () => [];
  native.device('two', true, devices[1]);
  await tick();
  native.button('one', 2302, false);
  assert.deepEqual(events.pop(), ['one', 2301, false]);
  assert.equal(service.dualSenseQuirk.source(9), 'one');
  for (const delay of [80, 200, 400]) {
    const timer = timers.shift();
    assert.equal(timer.delay, delay);
    timer.fn();
    await tick();
  }
  assert.equal(timers.length, 0);
  native.button('two', 2302, true);
  assert.deepEqual(events.pop(), ['two', 2302, true]);
  service.setCallbacks(null);
  devices.splice(0, 2, pad('one', 'aa'));
  listen(events);
  native.button('one', 2302, true);
  await tick();
  assert.equal(service.isDualSense('one'), false);
  enumerate = async () => [9];
  timers.shift().fn();
  await tick();
  assert.deepEqual(events.pop(), ['one', 2301, true]);
  assert.equal(timers.length, 0);
  service.setCallbacks(null);
  enabled = null;
  devices.push(pad('two', 'bb'));
  enumerate = async () => [8, 9];
  events.length = 0;
  listen(events);
  service.handleDualSenseKey(-1, 2306, true);
  service.handleDualSenseKey(8, 2306, true);
  native.button('one', 2302, true);
  for (let i = 0; i < 400; i++) native.axis('one', 0, i, 0);
  service.handleDualSenseKey(8, 2306, false);
  await tick();
  assert.deepEqual(events, [['one', 2301, true], ['one', 0, 399, 0],
    ['two', 2308, true], ['two', 2308, false]]);
  service.setCallbacks(null);
  // Evict a held button, a released button and R1 into the compacted prefix.
  enabled = true;
  events.length = 0;
  listen(events);
  native.button('one', 2302, true);
  native.button('one', 2303, true);
  native.button('one', 2303, false);
  service.handleDualSenseKey(8, 2306, true);
  service.handleDualSenseKey(9, 2306, false);
  for (let i = 0; i < 400; i++) native.button('one', 2305, i % 2 === 0);
  await tick();
  const states = new Map(events.map(([id, code, down]) => [id + '/' + code, down]));
  assert.equal(states.get('one/2301'), true);
  assert.equal(states.get('one/2302'), false);
  assert.equal(states.get('one/2305'), false);
  assert.equal(states.get('one/2308'), false);
  assert.equal(states.get('two/2308'), true);
  assert.ok(events.length <= 128 + states.size);
  service.setCallbacks(null);
  enabled = false;
  listen(events);
  native.device('one', true, devices[0]);
  await new Promise(setImmediate);
  native.axis('one', 1, -1, 1);
  assert.deepEqual(events.pop(), ['one', 1, -1, 1]);
  service.setCallbacks(null);
  enabled = true;
  listen(events);
  native.device('one', true, devices[0]);
  service.setCallbacks(null);
  await new Promise(setImmediate);
  assert.equal(service.dualSenseQuirk.source(8), undefined);
  console.log('DualSense GCK mapping tests passed');
}
run().catch(error => { console.error(error); process.exitCode = 1; });
