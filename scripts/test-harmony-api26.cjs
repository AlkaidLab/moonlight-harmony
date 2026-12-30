const assert = require('node:assert/strict');
const { test } = require('node:test');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

const { RawMouseMotion } = loadArkTsModule('entry/src/main/ets/utils/RawMouseMotion.ets', {}, ['RawMouseMotion']);

test('API 24 and 26 produce the same hardware counts at each display scale', () => {
  for (const scale of [1, 1.25, 1.5, 2, 2.75, 3.5]) {
    for (const count of [-40, -7, -1, 0, 1, 7, 40]) {
      const old = new RawMouseMotion().consume(count / scale, -count / scale, 24, scale);
      const current = new RawMouseMotion().consume(count, -count, 26, scale);
      assert.equal(current.x, count);
      assert.equal(current.y, -count || 0);
      assert.ok(Math.abs(old.x - current.x) <= 1);
      assert.ok(Math.abs(old.y - current.y) <= 1);
    }
  }
});

test('fractional movement accumulates symmetrically, and resets between sessions', () => {
  const motion = new RawMouseMotion();
  let x = 0;
  let y = 0;
  for (let i = 0; i < 100; i++) {
    const step = motion.consume(0.25, -0.25, 26, 3);
    x += step.x;
    y += step.y;
  }
  assert.equal(x, 25);
  assert.equal(y, -25);
  motion.consume(0.75, -0.75, 26, 1);
  motion.reset();
  const next = motion.consume(0.25, -0.25, 26, 1);
  assert.ok(next.x === 0 && next.y === 0);
});

test('nonfinite events cannot poison later mouse movement', () => {
  const motion = new RawMouseMotion();
  motion.consume(NaN, Infinity, 26, 1);
  const next = motion.consume(3, -3, 26, NaN);
  assert.equal(next.x, 3);
  assert.equal(next.y, -3);
});

/** Load the production service with controllable platform failures and a deterministic timer queue. */
function fixture(apiVersion = 26, capability = true, duplicateDescriptors = false) {
  const calls = [];
  const listeners = new Set();
  let state = 'foreground';
  let failEnter = -1;
  let failLeave = -1;
  let failureCode = 500;
  let failSceneEvent = -1;
  let sceneFailureCode = 500;
  let currentFlows = null;
  let connectionActive = true;
  let failConnectionQuery = false;
  let failedRetain = -1;
  const retained = [];
  const released = [];
  const timers = new Map();
  let nextTimer = 0;
  const { NetworkBoostService } = loadArkTsModule(
    'entry/src/main/ets/service/network/NetworkBoostService.ets', {
      deviceInfo: { sdkApiVersion: apiVersion },
      canIUse: () => capability,
      Logger: { info() {}, warn() {} },
      MoonBridge: {
        isConnectionActive: () => {
          if (failConnectionQuery) throw new Error('connection query failed');
          return connectionActive;
        },
        getStreamSocketFds: () => currentFlows,
        retainStreamSocket: fd => {
          retained.push(fd);
          return fd === failedRetain ? -1 : duplicateDescriptors ? fd + 1000 : fd;
        },
        releaseStreamSocket: fd => released.push(fd)
      },
      setTimeout: callback => { const id = ++nextTimer; timers.set(id, callback); return id; },
      clearTimeout: id => timers.delete(id),
      AppState: { FOREGROUND: 'foreground' },
      AppStateService: { getInstance: () => ({
        getCurrentState: () => state,
        addListener: listener => listeners.add(listener),
        removeListener: listener => listeners.delete(listener)
      }) },
      netQuality: {
        on() {}, off() {}, reportQoe: qoe => calls.push({ qoe })
      },
      netBoost: {
        SceneEvent: { SCENE_EVENT_ENTER: 0, SCENE_EVENT_LEAVE: 2 },
        PriorityLevel: { PRIO_HIGH: 1 },
        setSceneDesc: scene => {
          calls.push({ scene: scene.sceneEvent });
          if (scene.sceneEvent === failSceneEvent) {
            throw Object.assign(new Error('scene failed'), { code: sceneFailureCode });
          }
        },
        setDataFlowDesc: desc => {
          calls.push({ fd: desc.dataFlowInfo, event: desc.sceneEvent });
          if ((desc.sceneEvent === 0 && desc.dataFlowInfo === failEnter) ||
              (desc.sceneEvent === 2 && desc.dataFlowInfo === failLeave)) {
            throw Object.assign(new Error('unsupported or failed'), { code: failureCode });
          }
        }
      }
    }, ['NetworkBoostService']);
  const service = NetworkBoostService.getInstance();
  service.start();
  return {
    service, calls, listeners,
    retained, released,
    snapshot(value) { currentFlows = value; },
    connectionActive(value) { connectionActive = value; },
    failConnectionQuery() { failConnectionQuery = true; },
    failRetain(fd) { failedRetain = fd; },
    enter: () => calls.filter(call => call.event === 0).map(call => call.fd),
    leave: () => calls.filter(call => call.event === 2).map(call => call.fd),
    scenes: () => calls.filter(call => call.scene !== undefined).map(call => call.scene),
    timerCallbacks: () => [...timers.values()],
    timerCount: () => timers.size,
    tick() {
      const pending = [...timers.values()];
      timers.clear();
      for (const callback of pending) callback();
    },
    state(next) { state = next; for (const listener of listeners) listener(next); },
    failEnter(fd, code = 500) { failEnter = fd; failureCode = code; },
    failLeave(fd) { failLeave = fd; },
    failScene(event, code = 500) { failSceneEvent = event; sceneFailureCode = code; }
  };
}

/** Create socket metadata with overridable descriptors for reconnect and fallback scenarios. */
function flows(control = 30, video = 10, audio = 20) {
  return { control: { fd: control, localPort: 5000 + control },
    videoRtp: { fd: video, localPort: 5000 + video },
    audioRtp: { fd: audio, localPort: 5000 + audio } };
}

test('socket replacement releases retained flows before registering the new snapshot', () => {
  const f = fixture(26, true, true);
  f.service.registerStreamingFlows(flows());
  f.snapshot(flows(30, 11, 20));
  f.tick();
  assert.deepEqual(f.leave(), [1030, 1010]);
  assert.deepEqual(f.enter(), [1030, 1010, 1030, 1011]);
  assert.deepEqual(f.released, [1030, 1010]);
  f.service.stop();
  assert.deepEqual(f.released, [1030, 1010, 1030, 1011]);
});

test('unchanged sockets do not re-register and a foreground return reads the latest snapshot', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  f.snapshot(flows());
  f.tick();
  assert.deepEqual(f.enter(), [30, 10]);
  assert.deepEqual(f.leave(), []);
  f.state('background');
  f.snapshot(flows(30, 11, 20));
  f.tick();
  assert.deepEqual(f.enter(), [30, 10]);
  f.state('foreground');
  assert.deepEqual(f.enter(), [30, 10, 30, 11]);
  f.service.stop();
});

test('audio replacement refreshes only when audio occupies a flow slot', () => {
  const activeVideo = fixture();
  activeVideo.service.registerStreamingFlows(flows());
  activeVideo.snapshot(flows(30, 10, 21));
  activeVideo.tick();
  assert.deepEqual(activeVideo.leave(), []);
  assert.deepEqual(activeVideo.enter(), [30, 10]);
  activeVideo.service.stop();

  const audioFallback = fixture();
  audioFallback.service.registerStreamingFlows(flows(30, -1, 20));
  audioFallback.snapshot(flows(30, -1, 21));
  audioFallback.tick();
  assert.deepEqual(audioFallback.leave(), [30, 20]);
  assert.deepEqual(audioFallback.enter(), [30, 20, 30, 21]);
  audioFallback.service.stop();
});

test('a reused descriptor with a new local port triggers a refresh', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  const replacement = flows();
  replacement.videoRtp.localPort++;
  f.snapshot(replacement);
  f.tick();
  assert.deepEqual(f.leave(), [30, 10]);
  assert.deepEqual(f.enter(), [30, 10, 30, 10]);
  f.service.stop();
});

test('failed socket retention is retried within a fixed budget and does not outlive the session', () => {
  const f = fixture();
  f.failRetain(10);
  f.service.registerStreamingFlows(flows());
  f.snapshot(flows());
  for (let i = 0; i < 8; i++) f.tick();
  assert.equal(f.retained.filter(fd => fd === 10).length, 4);
  f.service.stop();
  const attempts = f.retained.length;
  f.tick();
  assert.equal(f.retained.length, attempts);
});

test('failed flow cleanup retains the old duplicate until it can be unregistered', () => {
  const f = fixture(26, true, true);
  f.service.registerStreamingFlows(flows());
  f.failLeave(1010);
  f.snapshot(flows(30, 11, 20));
  f.tick();
  assert.deepEqual(f.enter(), [1030, 1010]);
  assert.deepEqual(f.released, [1030]);
  f.failLeave(-1);
  f.tick();
  assert.deepEqual(f.enter(), [1030, 1010, 1030, 1011]);
  assert.deepEqual(f.released, [1030, 1010]);
  f.service.stop();
});

test('background cleanup retries are bounded and release sockets without waiting for foreground', () => {
  const f = fixture(26, true, true);
  f.service.registerStreamingFlows(flows());
  f.failLeave(1010);
  f.state('background');
  assert.deepEqual(f.released, [1030]);
  for (let i = 0; i < 6; i++) f.tick();
  assert.deepEqual(f.released, [1030, 1010]);
  assert.equal(f.timerCount(), 0);
  assert.equal(f.leave().filter(fd => fd === 1010).length, 4);
  f.failLeave(-1);
  f.snapshot(flows(30, 11, 20));
  f.state('foreground');
  assert.deepEqual(f.enter(), [1030, 1010, 1030, 1011]);
  f.service.stop();
});

test('an already queued monitor from an old session cannot affect a new session', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  const oldMonitor = f.timerCallbacks()[0];
  f.service.stop();
  f.service.start();
  f.service.registerStreamingFlows(flows(31, 11, 21));
  f.snapshot(flows(31, 11, 21));
  const callsBefore = f.calls.length;
  oldMonitor();
  assert.equal(f.calls.length, callsBefore);
  assert.equal(f.timerCount(), 1);
  f.service.stop();
});

test('an already queued cleanup retry cannot unregister a new session', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  f.failLeave(30);
  f.service.stop();
  const oldRetry = f.timerCallbacks()[0];
  f.failLeave(-1);
  f.service.start();
  f.service.registerStreamingFlows(flows(31, 11, 21));
  const callsBefore = f.calls.length;
  oldRetry();
  assert.equal(f.calls.length, callsBefore);
  assert.equal(f.timerCount(), 1);
  f.service.stop();
});

test('a stale session owner cannot stop Network Boost for a newer session', () => {
  const f = fixture();
  const oldGeneration = f.service.start();
  f.service.registerStreamingFlows(flows());
  f.service.stop(oldGeneration);
  const newGeneration = f.service.start();
  f.service.registerStreamingFlows(flows(31, 11, 21));
  const callsBefore = f.calls.length;
  f.service.stop(oldGeneration);
  assert.equal(f.calls.length, callsBefore);
  assert.equal(f.timerCount(), 1);
  f.service.stop(newGeneration);
  assert.equal(f.timerCount(), 0);
});

test('a late app-state callback cannot cancel cleanup after the session stops', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  const oldListener = [...f.listeners][0];
  f.failLeave(30);
  f.service.stop();
  assert.equal(f.timerCount(), 1);
  oldListener('background');
  assert.equal(f.timerCount(), 1);
  f.failLeave(-1);
  f.tick();
  assert.equal(f.timerCount(), 0);
  assert.deepEqual(new Set(f.released), new Set([30, 10]));
});

test('an already queued background cleanup cannot unregister foreground flows', () => {
  const f = fixture(26, true, true);
  f.service.registerStreamingFlows(flows());
  f.failLeave(1010);
  f.state('background');
  const oldRetry = f.timerCallbacks()[0];
  f.failLeave(-1);
  f.snapshot(flows(30, 11, 20));
  f.state('foreground');
  const callsBefore = f.calls.length;
  oldRetry();
  assert.equal(f.calls.length, callsBefore);
  assert.equal(f.timerCount(), 1);
  f.service.stop();
});

test('monitor stops and releases resources if the native connection has ended', () => {
  const f = fixture(26, true, true);
  f.service.registerStreamingFlows(flows());
  f.connectionActive(false);
  f.tick();
  assert.deepEqual(f.released, [1030, 1010]);
  assert.equal(f.timerCount(), 0);
  assert.equal(f.listeners.size, 0);
});

test('monitor releases resources when checking the native connection throws', () => {
  const f = fixture(26, true, true);
  f.service.registerStreamingFlows(flows());
  f.failConnectionQuery();
  f.tick();
  assert.deepEqual(f.released, [1030, 1010]);
  assert.equal(f.timerCount(), 0);
  assert.equal(f.listeners.size, 0);
});

test('repeated sessions release every retained flow and leave no monitor timers', () => {
  const f = fixture(26, true, true);
  for (let i = 0; i < 25; i++) {
    f.service.registerStreamingFlows(flows());
    f.service.stop();
    assert.equal(f.timerCount(), 0);
    assert.equal(f.listeners.size, 0);
    if (i < 24) f.service.start();
  }
  assert.equal(f.retained.length, 50);
  assert.equal(f.released.length, 50);
});

test('at most two flows, prioritizing control and video', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  assert.deepEqual(new Set(f.enter()), new Set([30, 10]));
  f.service.stop();
  assert.deepEqual(new Set(f.leave()), new Set([30, 10]));
  assert.equal(f.listeners.size, 0);
});

test('background releases descriptors; foreground restores only the current connection', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  f.state('background');
  assert.deepEqual(f.leave(), [30, 10]);
  f.service.registerStreamingFlows(flows(31, 11, 21));
  assert.deepEqual(f.enter(), [30, 10]);
  f.state('foreground');
  assert.deepEqual(f.enter(), [30, 10, 31, 11]);
  f.service.stop();
  f.state('foreground');
  assert.deepEqual(f.enter(), [30, 10, 31, 11]);
});

test('stop retries failed flow or scene cleanup and stops after success', () => {
  for (const [fail, target] of [['failLeave', 30], ['failScene', 2]]) {
    const f = fixture();
    f.service.registerStreamingFlows(flows());
    f[fail](target);
    f.service.stop();
    assert.equal(f.listeners.size, 0);
    const attempts = f.calls.length;
    f[fail](-1);
    f.tick();
    assert.ok(f.calls.length > attempts, fail + ' must be retried');
    assert.equal(f.scenes().at(-1), 2);
    const finished = f.calls.length;
    f.tick();
    assert.equal(f.calls.length, finished, 'successful cleanup must stop retrying');
  }
});

test('permanent cleanup failure releases retained sockets after bounded retries', () => {
  const f = fixture(26, true, true);
  f.service.registerStreamingFlows(flows());
  f.failLeave(1030);
  f.service.stop();
  for (let i = 0; i < 10; i++) f.tick();
  const attempts = f.leave().filter(fd => fd === 1030).length;
  assert.ok(attempts > 1 && attempts <= 4, 'cleanup must retry within its budget');
  f.tick();
  assert.equal(f.leave().filter(fd => fd === 1030).length, attempts);
  assert.deepEqual(new Set(f.released), new Set([1030, 1010]));
  f.service.start();
  f.failLeave(-1);
  f.service.registerStreamingFlows(flows(31, 11, 21));
  assert.deepEqual(f.enter(), [1030, 1010, 1031, 1011]);
  f.service.stop();
});

test('starting a new session cancels old cleanup timers before registering new flows', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  f.failLeave(30);
  f.service.stop();
  f.failLeave(-1);
  f.service.start();
  f.service.registerStreamingFlows(flows(31, 11, 21));
  const released = f.leave().length;
  f.tick();
  assert.equal(f.leave().length, released, 'old cleanup must not release new session flows');
  assert.deepEqual(f.enter(), [30, 10, 31, 11]);
  f.service.stop();
});

test('failed flow or scene cleanup blocks replacement until it succeeds', () => {
  for (const [fail, target] of [['failLeave', 30], ['failScene', 2]]) {
    const f = fixture();
    f.service.registerStreamingFlows(flows());
    f[fail](target);
    f.service.registerStreamingFlows(flows(31, 11, 21));
    assert.deepEqual(f.enter(), [30, 10], 'failed cleanup must block replacement');
    if (fail === 'failLeave') assert.ok(!f.scenes().includes(2));
    f[fail](-1);
    f.service.registerStreamingFlows(flows(31, 11, 21));
    assert.deepEqual(f.enter(), [30, 10, 31, 11]);
    f.service.stop();
  }
});

test('re-registration releases old descriptors before taking new slots', () => {
  const f = fixture();
  f.service.registerStreamingFlows(flows());
  f.calls.length = 0;
  f.service.registerStreamingFlows(flows(31, 11, 21));
  assert.deepEqual(new Set(f.leave()), new Set([30, 10]));
  assert.deepEqual(new Set(f.enter()), new Set([31, 11]));
  assert.ok(f.calls.findLastIndex(call => call.event === 2) <
    f.calls.findIndex(call => call.event === 0), 'release old flows before registering replacements');
});

test('invalid or duplicate descriptors leave room for audio fallback', () => {
  for (const [control, video, expected] of [[-1, 10, [10, 20]], [10, 10, [10, 20]], [NaN, 10, [10, 20]]]) {
    const f = fixture();
    f.service.registerStreamingFlows(flows(control, video));
    assert.deepEqual(f.enter(), expected);
  }
});

test('one registration failure can use audio fallback without exceeding the quota', () => {
  const f = fixture();
  f.failEnter(30);
  f.service.registerStreamingFlows(flows());
  assert.deepEqual(f.enter(), [30, 10, 20]);
  f.service.stop();
  assert.deepEqual(f.leave(), [10, 20]);
});

test('unsupported optional flow or scene API keeps QoE reporting enabled', () => {
  for (const [fail, target] of [['failEnter', 30], ['failScene', 0]]) {
    const f = fixture();
    f[fail](target, 801);
    f.service.registerStreamingFlows(flows());
    f.service.reportConnectionStatus(true);
    assert.equal(f.calls.at(-1).qoe?.qoeType, 'highLatency');
    const attempts = f.enter().length + f.scenes().filter(event => event === 0).length;
    f.service.registerStreamingFlows(flows());
    assert.equal(f.enter().length + f.scenes().filter(event => event === 0).length, attempts,
      'unsupported setup must not be retried');
    f.service.stop();
  }
});

test('API 12/24 and unsupported devices never invoke API 26 flow descriptions', () => {
  for (const [version, capability] of [[12, true], [24, true], [26, false]]) {
    const f = fixture(version, capability);
    f.service.registerStreamingFlows(flows());
    assert.equal(f.timerCount(), 0);
    assert.deepEqual(f.retained, []);
    f.state('background');
    f.state('foreground');
    f.service.stop();
    assert.deepEqual(f.enter(), []);
    assert.deepEqual(f.leave(), []);
    assert.equal(f.listeners.size, 0);
  }
});

/** Exercise the real session startup and termination callbacks without device APIs. */
function sessionFixture(socketsAvailable = true) {
  const calls = { boostStart: 0, boostStop: 0, boostStopGenerations: [] };
  let callbacks;
  const gamepad = {
    setSensorDataCallback() {}, setControllerTouchCallback() {}, setControllerBatteryCallback() {},
    async prepareDs5Pcm() { return null; },
    stopAllSensors() {}, stopAllVibration() {}
  };
  const { StreamingSession } = loadArkTsModule('entry/src/main/ets/service/streaming/StreamingSession.ets', {
    nativeLib: {}, MoonlightButton: {},
    Logger: { info() {}, warn() {}, error() {}, debug() {} },
    sampleDisplayBrightness: async () => null,
    GamepadManager: { getInstance: () => gamepad },
    ComputerManager: { getInstance: () => ({ invalidateServerInfoCache() {} }) },
    UsbForwardingService: { getInstance: () => ({ endStreamForwarding() {} }) },
    NetworkBoostService: { getInstance: () => ({
      start: () => {
        calls.boostStart++;
        return calls.boostStart;
      },
      stop: generation => {
        calls.boostStop++;
        calls.boostStopGenerations.push(generation);
      },
      registerStreamingFlows() {}
    }) },
    // Session startup also probes the path and applies optional remote settings.
    ConnectionPathService: { inspect: async () => ({ path: 'lan' }) },
    SettingsService: { getInstance: () => ({ applyRemoteStreamSettings: async () => false }) },
    MoonBridge: { getStreamSocketFds: () => socketsAvailable ? flows() : null }
  }, ['StreamingSession']);
  const session = Object.assign(Object.create(StreamingSession.prototype), {
    networkBoostGeneration: null,
    nativeModule: {
      init(value) { callbacks = value; },
      setPerformanceModeEnabled() {},
      stopConnection() {},
      releaseVideoSurface() {}
    },
    audioVibrationService: { stop() {} },
    resolveComputer: async () => {}, applyInitialBitratePolicy: async () => {},
    generateInputKey() {}, fetchServerInfo: async () => {},
    applyPreConnectionSettings() {}, setupVideoSurface: async () => {},
    getCachedCurrentGame: () => 0, launchApp: async () => {},
    applyPostConnectionSettings() {}, registerBrightnessProbe() {}, stopBrightnessUpdates() {},
    readHostFeatureFlags() {}, scheduleBrightnessResample() {}, startMicrophoneIfNeeded() {},
    stopMicrophone() {}, stopAbr: async () => {},
    connectToServer: async () => {
      callbacks.connectionStarted();
    }
  });
  return { session, calls, callbacks: () => callbacks };
}

test('shared cleanup stops an owned Network Boost session once', async () => {
  const f = sessionFixture();
  await f.session.start('host', 1, { width: 1, height: 1, fps: 60, bitrate: 1 }, 'surface');
  assert.equal(f.calls.boostStart, 1);
  assert.equal(f.calls.boostStop, 0);
  await f.session.cleanup();
  await f.session.cleanup();
  assert.equal(f.calls.boostStop, 1);
  assert.deepEqual(f.calls.boostStopGenerations, [1]);
});

test('missing socket snapshot stops Network Boost without interrupting the stream', async () => {
  const f = sessionFixture(false, false);
  await f.session.start('host', 1, { width: 1, height: 1, fps: 60, bitrate: 1 }, 'surface');
  assert.equal(f.calls.boostStart, 1);
  assert.equal(f.calls.boostStop, 1);
  await f.session.cleanup();
  assert.equal(f.calls.boostStop, 1);
  assert.deepEqual(f.calls.boostStopGenerations, [1]);
});

function navigationFixture(deviceInfo) {
  class NavPathInfo {
    constructor(name, param) { this.name = name; this.param = param; }
  }
  class NavPathStack {
    requests = [];
    pushes = [];
    preloadPath(info, options) {
      this.requests.push({ info, options });
      return Promise.resolve();
    }
    pushPath(info) { this.pushes.push(info); }
    pushPathByName(name, param) { this.pushes.push({ name, param }); }
  }
  return loadArkTsModule('entry/src/main/ets/common/AppNav.ets',
    { NavPathInfo, NavPathStack, deviceInfo, Logger: { info() {}, warn() {} } }, ['AppNav']).AppNav;
}

test('navigation uses the ordinary route on API 12 and 26.0.0', () => {
  for (const device of [{ sdkApiVersion: 12 }, { sdkApiVersion: 26, apiAvailable: () => false }]) {
    const nav = navigationFixture(device);
    nav.preload('SettingsPageV2');
    nav.push('SettingsPageV2');
    assert.equal(nav.stack.requests.length, 0);
    assert.equal(nav.stack.pushes[0].name, 'SettingsPageV2');
  }
});

test('navigation reuses only the paired host requested, and handles late eviction', async () => {
  const nav = navigationFixture({ sdkApiVersion: 26, apiAvailable: v => v === '26.0.1' });
  const { requests, pushes } = nav.stack;
  nav.preload('AppListPageV2', 'a');
  nav.preload('AppListPageV2', 'b');
  nav.preload('SettingsPageV2');
  await Promise.resolve();
  assert.equal(requests.length, 2);
  assert.equal(pushes.length, 0);
  nav.push('AppListPageV2', { computerId: 'b' });
  assert.equal(pushes[0].param.computerId, 'b');
  nav.push('AppListPageV2', { computerId: 'a' });
  assert.equal(pushes[1], requests[0].info);
  nav.preload('AppListPageV2', 'c');
  requests[0].options.onDestroy();
  nav.push('AppListPageV2', { computerId: 'c' });
  assert.equal(pushes[2], requests[2].info);
  requests[1].options.onDestroy();
  nav.push('SettingsPageV2');
  assert.notEqual(pushes[3], requests[1].info);
  assert.equal(pushes[3].name, 'SettingsPageV2');
});

test('failed preloads leave settings and stream navigation usable', async () => {
  const nav = navigationFixture({ sdkApiVersion: 26, apiAvailable: () => true });
  nav.stack.preloadPath = () => Promise.reject(new Error('memory'));
  nav.preload('SettingsPageV2');
  await new Promise(resolve => setImmediate(resolve));
  nav.push('SettingsPageV2');
  nav.stack.preloadPath = () => { throw new Error('unsupported'); };
  nav.preload('SettingsPageV2');
  nav.push('StreamPage', { appId: 4 });
  assert.deepEqual(nav.stack.pushes, [{ name: 'SettingsPageV2', param: undefined },
    { name: 'StreamPage', param: { appId: 4 } }]);
});

const { appGridRows, needsBoxArtBackdrop } = loadArkTsModule(
  'entry/src/main/ets/components/AppCard.ets',
  { AppSpacing: { Small: 8, Medium: 12, XLarge: 24 } }, ['appGridRows', 'needsBoxArtBackdrop']);

test('landscape stays on one row, portrait switches only above five filtered apps', () => {
  for (const count of [0, 1, 5, 6, 12, 50]) {
    assert.equal(appGridRows(680, 500, count, 410), 1);
    assert.equal(appGridRows(1250, 700, count, 600), 1);
    assert.equal(appGridRows(360, 720, count, 364), count > 5 ? 2 : 1);
    assert.equal(appGridRows(900, 1200, count, 1000), count > 5 ? 2 : 1);
  }
  assert.equal(appGridRows(0, 0, 12, 0), 1);
  assert.equal(appGridRows(360, 500, 6, 363), 1);
  assert.equal(appGridRows(360, 500, 6, 364), 2);
});

test('box art fills 2:3 through 16:9 and preserves tall posters and wide banners', () => {
  for (const [width, height] of [[599, 900], [1080, 1920], [460, 215], [1921, 1080]]) {
    assert.equal(needsBoxArtBackdrop(width, height), true);
  }
  for (const [width, height] of [[600, 900], [414, 573], [360, 480], [512, 512], [500, 400],
    [800, 600], [600, 400], [640, 400],
    [396, 223], [1920, 1080], [0, 0]]) {
    assert.equal(needsBoxArtBackdrop(width, height), false);
  }
});

test('box art bounds decoding, shares work and refreshes only stale backgrounds', async () => {
  const original = { mtimeNs: 1n, size: 1200, ino: 10 };
  const files = new Map([['a', original], ['b', { mtime: 1, size: 500, ino: 11 }]]);
  let shortWrite = false;
  const fileIo = {
    OpenMode: { CREATE: 1, WRITE_ONLY: 2, TRUNC: 4 },
    async stat(path) {
      if (!files.has(path)) throw new Error('missing');
      return files.get(path);
    },
    async open(path) { return { fd: path }; },
    async write(fd, data) {
      files.set(fd, { size: data.byteLength, mtimeNs: 2, mtime: 2 });
      return shortWrite ? 0 : data.byteLength;
    },
    async close() {},
    async rename(from, to) { files.set(to, files.get(from)); files.delete(from); },
    async unlink(path) { files.delete(path); }
  };
  const { BoxArtCache, backdropDecodeSize } = loadArkTsModule(
    'entry/src/main/ets/service/BoxArtCache.ets', { fileIo, Logger: { debug() {}, warn() {} } },
    ['BoxArtCache', 'backdropDecodeSize']);
  assert.deepEqual({ ...backdropDecodeSize(8000, 100) }, { width: 160, height: 36 });
  assert.deepEqual({ ...backdropDecodeSize(100, 8000) }, { width: 48, height: 120 });
  const renders = [];
  BoxArtCache.render = async path => { renders.push(path); return new ArrayBuffer(12); };
  const first = BoxArtCache.get('a');
  assert.equal(BoxArtCache.get('a'), first);
  const [a, b] = await Promise.all([first, BoxArtCache.get('b')]);
  assert.ok(a && b && a !== b);
  assert.equal(await BoxArtCache.get('a'), a);
  files.set('a', { ...original, mtimeNs: 3n });
  shortWrite = true;
  assert.equal(await BoxArtCache.get('a'), '');
  assert.equal(files.size, 4);
  shortWrite = false;
  const updated = await BoxArtCache.get('a');
  assert.ok(updated && updated !== a);
  assert.equal(await BoxArtCache.get('a'), updated);
  assert.equal(await BoxArtCache.get('b'), b);
  assert.deepEqual(renders, ['a', 'b', 'a', 'a']);

  // Simulate a replacement between decoding and publishing the file.
  const previousSize = files.size;
  files.set('b', { mtime: 2, size: 500, ino: 11 });
  BoxArtCache.render = async () => {
    files.set('b', { mtime: 2, size: 500, ino: 12 });
    return new ArrayBuffer(12);
  };
  assert.equal(await BoxArtCache.get('b'), '');
  assert.equal(files.size, previousSize);
  const replaced = await BoxArtCache.get('b');
  assert.ok(replaced && replaced !== b);
  assert.equal(await BoxArtCache.get('b'), replaced);
});
