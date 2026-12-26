const test = require('node:test');
const assert = require('node:assert/strict');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

const report = loadArkTsModule('entry/src/main/ets/components/StreamSessionReport.ets',
  { APP_NAME: 'Moonlight', deviceInfo: { sdkApiVersion: 22 } },
  ['StreamReportStats', 'StreamReportConfigSnapshot', 'buildStreamReportDataFromSnapshot',
    'buildStreamDiagnosticsText', 'markStreamReportAiLoading', 'createStreamReportConfigSnapshot']);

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
    else if (expected) assert.match(text, /hdr-sent: not-reported/);
  });
}

test('immediate timestamps require developer mode and an explicit opt-in', async () => {
  const valueIds = loadArkTsModule('entry/src/main/ets/model/SettingValueIds.ets', {}, [
    'AudioConfigIds', 'AudioVibrationSceneIds', 'FpsValues', 'GridPositionIds',
    'PerfOverlayOrientationIds', 'ScreenCombinationModeIds', 'VibrationModeIds',
    'VideoFormatIds', 'normalizeSettingValue'
  ]);
  const model = loadArkTsModule('entry/src/main/ets/model/StreamConfig.ets', valueIds, [
    'getDefaultStreamConfig', 'getRecommendedBitrate', 'normalizeVideoFecPercentage', 'VIDEO_FEC_HOST',
    'normalizeGameVibrationStrength', 'GAME_VIBRATION_STRENGTH_DEFAULT', 'AudioConfiguration', 'ColorRange',
    'HdrMode', 'RemoteConfig', 'ScreenCombinationMode', 'PerfOverlayOrientation', 'PerfOverlayPosition'
  ]);
  const { SettingsService, SettingsKeys } = loadArkTsModule('entry/src/main/ets/service/SettingsService.ets',
    { ...valueIds, ...model, OVERLAY_PADDING_KEY: 'padding', OVERLAY_FONT_SIZE_KEY: 'font' }, ['SettingsService', 'SettingsKeys']);
  const service = SettingsService.getInstance();
  const saved = new Map();
  service.getString = service.getNumber = service.getBoolean = async (key, fallback) => saved.get(key) ?? fallback;
  assert.equal(model.getDefaultStreamConfig().timestampImmediateFrames, false);
  assert.equal(report.createStreamReportConfigSnapshot({}).timestampImmediateFrames, false);
  for (const [developer, optIn, expected] of [
    [false, undefined, false], [true, undefined, false], [true, true, true],
    [false, true, false], [true, false, false]
  ]) {
    saved.set(SettingsKeys.DEVELOPER_MODE, developer);
    saved.set(SettingsKeys.TIMESTAMP_IMMEDIATE_FRAMES, optIn);
    const config = await service.getStreamConfig();
    assert.equal(config.timestampImmediateFrames, expected);
    const snapshot = report.createStreamReportConfigSnapshot(config);
    assert.equal(snapshot.timestampImmediateFrames, expected);
  }
});

test('target lead distinguishes late frames from small positive lead and retains the aggregate', () => {
  const stats = Object.assign(new report.StreamReportStats(), {
    presentationLeadUnder1Ms: 10, presentationLeadLateOver2Ms: 1,
    presentationLeadLateUpTo2Ms: 2, presentationLeadUnder500Us: 3, presentationLead500UsTo1Ms: 4
  });
  const text = report.buildStreamDiagnosticsText(stats, null, 'game', 20000);
  assert.ok(text.includes('target-lead: <1ms=10,'));
  assert.ok(text.includes('target-lead-detail: <-2ms=1, [-2,0)ms=2, [0,0.5)ms=3, [0.5,1)ms=4'));
});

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
