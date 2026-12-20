const assert = require('node:assert/strict');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');
const root = 'entry/src/main/ets/service/input/';
const quirk = loadArkTsModule(root + 'DualSenseGckQuirk.ets', {}, ['DualSenseGckQuirk', 'DS5_TOUCHPAD_CODE']);
const { DualSenseGckQuirk: Mapping, DS5_TOUCHPAD_CODE } = quirk;
const product = 0x0CE6;
const pad = (deviceId, physicalAddress) => ({ deviceId, physicalAddress, product });
const source = (id, phys) => ({ id, phys, product, vendor: 0x054C, bus: 5 });
const devices = [pad('one', 'AA'), pad('two', 'BB')];
const inputs = [source(8, 'bb'), source(9, 'aa')];

const m = new Mapping();
m.configure(devices, inputs);
assert.equal(m.source(8), 'two');
assert.equal(m.source(9), 'one');
assert.equal(m.source(7), undefined);
assert.equal(Mapping.mapKeyEvent(2306), 2308);
assert.equal(Mapping.mapKeyEvent(2313), undefined);
for (const [raw, expected] of [[2301, 2304], [2302, 2301], [2303, 2302], [2304, 2307],
  [2305, 2305], [2307, 2309], [2308, 2310], [2309, 2303], [2310, 2312], [2311, 2314],
  [2312, 2315], [2314, DS5_TOUCHPAD_CODE], [2313, 2313], [2012, 2012], [2320, 2320]]) {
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
m.configure([], []);
assert.equal(m.source(8), undefined);
m.configure([pad('one')], [source(9)]);
assert.equal(m.source(9), 'one');
m.mapAxis('one', 4, 0.5, 0, emit);
assert.deepEqual(axes.pop(), [1, 0, 0]);
for (const other of [{ bus: 3 }, { vendor: 1 }, { product: 0x0DF2 }]) {
  m.configure([pad('one')], [{ ...source(9), ...other }]);
  assert.equal(m.enabled('one'), false);
}
m.configure([pad('one'), pad('two')], inputs);
assert.equal(m.source(9), undefined);

let enabled = true;
const native = {
  getDeviceCount: () => devices.length, getDeviceInfo: i => devices[i],
  setDeviceCallback(cb) { this.device = cb; },
  setButtonCallback(cb) { this.button = cb; },
  setAxisCallback(cb) { this.axis = cb; }
};
const { gameControllerService: service } = loadArkTsModule(root + 'GameControllerService.ets', {
  ...quirk, nativeLib: { GameController: native }, SettingsKeys: {}, Logger: console,
  PreferencesUtil: { get: async () => enabled },
  inputDevice: { getDeviceList: async () => [8, 9], getDeviceInfoSync: id => inputs.find(i => i.id === id) }
}, ['gameControllerService']);
async function run() {
  const events = [];
  service.setDeviceCallback(() => {});
  service.setButtonCallback((...args) => events.push(args));
  service.setAxisCallback((...args) => events.push(args));
  native.button('one', 2302, true);
  assert.equal(events.length, 0);
  await new Promise(setImmediate);
  native.axis('two', 1, -1, 1);
  native.button('usb', 2302, false);
  assert.deepEqual(events, [['one', 2301, true], ['two', 3, 0, 0], ['two', 4, 1, 0], ['usb', 2302, false]]);
  enabled = false;
  native.device('one', true, devices[0]);
  await new Promise(setImmediate);
  native.axis('one', 1, -1, 1);
  assert.deepEqual(events.pop(), ['one', 1, -1, 1]);
  enabled = true;
  native.device('one', true, devices[0]);
  service.setDeviceCallback(null);
  await new Promise(setImmediate);
  assert.equal(service.dualSenseKeySource(8), undefined);
  console.log('DualSense GCK mapping tests passed');
}
run().catch(error => { console.error(error); process.exitCode = 1; });
