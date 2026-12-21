const test = require('node:test');
const assert = require('node:assert/strict');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

const report = loadArkTsModule('entry/src/main/ets/components/StreamSessionReport.ets',
  { APP_NAME: 'Moonlight', deviceInfo: { sdkApiVersion: 22 }, $r: key => key },
  ['StreamReportStats', 'StreamReportConfigSnapshot', 'buildStreamReportDataFromSnapshot',
    'buildStreamDiagnosticsText', 'markStreamReportAiLoading']);

for (const [name, mode, current, expected] of [
  ['HLG switched to SDR before exit', 2, false, true],
  ['HDR10 without config', 1, null, true],
  ['HDR enabled after launch', 0, true, true],
  ['SDR only', 0, false, false],
  ['SDR without config', 0, null, false]
]) {
  test(name, () => {
    const config = current === null ? null : Object.assign(new report.StreamReportConfigSnapshot(), { hdr: current });
    const stats = new report.StreamReportStats();
    stats.hdrMode = mode;
    stats.hdrBrightnessSource = mode === 2 ? 'manual-override' : 'not-reported';
    if (mode === 2) stats.sentPeakNits = 1500;
    const data = report.buildStreamReportDataFromSnapshot(stats, config, 'game', 20000);
    const text = report.buildStreamDiagnosticsText(stats, config, 'game', 20000);
    assert.equal(data.hdr, expected);
    assert.equal(report.markStreamReportAiLoading(data).hdr, expected);
    assert.ok(data.configLine.endsWith(expected ? 'HDR' : 'SDR'));
    assert.equal(text.includes('hdr-mode:'), expected);
    if (mode === 2) assert.match(text, /hdr-sent: .*peak=1500 nit/);
    else if (expected) assert.match(text, /hdr-sent: 未上报/);
  });
}

test('display follows the streaming window across screens', async () => {
  let displayId = 0;
  const win = {
    getWindowProperties: () => ({ id: 42, displayId }),
    setWindowKeepScreenOn: async () => {}, enableLandscapeMultiWindow: async () => {},
    on: () => {}
  };
  const { StreamWindowManager } = loadArkTsModule('entry/src/main/ets/service/streaming/StreamWindowManager.ets',
    { window: { getLastWindow: async () => win }, Logger: { info() {}, error(...args) { assert.fail(args.join(' ')); } } },
    ['StreamWindowManager']);
  const manager = new StreamWindowManager({});
  manager.enterImmersiveFullscreen = async () => {};
  await manager.configureWindow();
  assert.equal(manager.displayId, 0);
  displayId = 7;
  assert.equal(manager.displayId, 7);
});
