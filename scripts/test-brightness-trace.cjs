const test = require('node:test');
const assert = require('node:assert/strict');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');
const { BrightnessTrace, BrightnessReading } = loadArkTsModule(
  'entry/src/main/ets/service/streaming/BrightnessTrace.ets', {}, ['BrightnessTrace', 'BrightnessReading']);

test('headroom and SDR are paired per sample, including readings below launch thresholds', () => {
  const trace = new BrightnessTrace();
  for (const [sdr, max] of [[200, 6], [240, 5], [300, 4]]) {
    assert.ok(trace.add(0, new BrightnessReading(sdr, 1.5, max)));
  }
  assert.equal(trace.low, 1200);
  assert.equal(trace.high, 1200);
  assert.equal(trace.last.currentNits, 450);
  assert.equal(trace.add(0, new BrightnessReading(NaN, 1, 2)), false);
  assert.equal(trace.count, 3);
  trace.add(0, new BrightnessReading(10, 1, 8, 0));
  assert.equal(trace.low, 80);
  assert.equal(trace.csv().split('\n')[1].split(',')[2], '');
  assert.equal(trace.csv().split('\n')[4].split(',')[2], '0');
});

test('a display change clears extrema and rolling CSV keeps chronological order', () => {
  const trace = new BrightnessTrace();
  trace.add(0, new BrightnessReading(500, 1, 8));
  for (let i = 1; i <= 2500; i++) trace.add(1, new BrightnessReading(i, 1, 1));
  assert.equal(trace.count, 2500);
  assert.equal(trace.low, 1);
  assert.equal(trace.high, 2500);
  const lines = trace.csv().split('\n');
  assert.equal(lines.length, 2401);
  assert.equal(lines[1].split(',')[3], '101');
  assert.equal(lines[2400].split(',')[3], '2500');
});

const Logger = { info() {}, warn() {}, error() {} };
const nv = loadArkTsModule('entry/src/main/ets/service/streaming/NvHttp.ets', {
  Logger, DEFAULT_HTTPS_PORT: 47984, DEFAULT_HTTP_PORT: 47989
}, ['NvHttp', 'DEFAULT_HDR_MIN_BRIGHTNESS_NITS', 'DEFAULT_HDR_MAX_BRIGHTNESS_NITS',
  'DEFAULT_HDR_MAX_FULL_FRAME_BRIGHTNESS_NITS']);
const { StreamingSession } = loadArkTsModule('entry/src/main/ets/service/streaming/StreamingSession.ets', {
  ...nv, Logger, nativeLib: { getDecoderCapabilities: () => ({ supportsHEVC: true }) },
  MoonlightButton: {}, AudioVibrationService: class {}, GamepadManager: { getInstance: () => ({}) },
  getSurroundAudioInfo: () => 0, HdrMode: { SDR: 0, HLG: 2 }, LI_FF_DYNAMIC_SDR_WHITE: 256
}, ['StreamingSession']);

for (const verb of ['launch', 'resume']) {
  test(verb + ' omits brightness by default and keeps manual calibration independent', async () => {
    const session = new StreamingSession();
    session.riKey = new ArrayBuffer(16);
    session.appId = 1;
    session.hostFeatureFlags = 256;
    session.isRunning = true;
    let query;
    function capture(config) {
      query = new URLSearchParams(nv.NvHttp.prototype.buildLaunchQuery(1, config, verb));
      return 'rtsp://test';
    }
    session.nvHttp = {
      launchApp: (_, config) => { assert.equal(verb, 'launch'); return capture(config); },
      resumeApp: config => { assert.equal(verb, 'resume'); return capture(config); }
    };
    async function check(hdr, auto, manual, expected) {
      session.config = { hdr, hdrMode: 2, autoReportHdrBrightness: auto,
        hdrBrightnessOverride: manual, hdrPeakBrightnessNits: 1500 };
      session.brightnessSamplePromise = Promise.resolve({ sdrNits: 200, maxBrightness: 1200, maxAverageBrightness: 500 });
      await session.launchApp(verb === 'launch' ? 0 : 1);
      assert.equal(query.has('hdrMode'), hdr);
      const keys = ['minBrightness', 'maxBrightness', 'maxAverageBrightness', 'sdrBrightness'];
      assert.deepEqual(keys.map(k => query.get(k)), expected);
      assert.equal(session.stats.sentPeakNits, Number(expected[1]));
      assert.equal(session.stats.sentSdrWhiteNits, Number(expected[3]));
      assert.equal(session.isDynamicSdrWhiteSupported(), hdr && auto && !manual);
    }
    const absent = [null, null, null, null];
    await check(true, false, false, absent);
    await check(true, true, false, ['0.001', '1200', '500', '200']);
    await check(true, false, true, ['0.001', '1500', '300', null]);
    await check(true, true, true, ['0.001', '1500', '300', null]);
    await check(false, true, true, absent);
  });
}
