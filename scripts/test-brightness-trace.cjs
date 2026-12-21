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
