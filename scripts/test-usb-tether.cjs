// USB 共享网络（issue #175）：链路探测、网段扫描调度，以及「发现 → 轮询竞速 → 合并守卫」的完整编排。
// 全部加载生产 ArkTS 模块；设备相关依赖（socket、HTTP、持久化）换成可控的桩，
// 定时器由测试显式触发，竞速里的 LAN 等待与扫描总超时都不依赖真实时间。
const assert = require('node:assert/strict');
const test = require('node:test');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

const USB_SUBNET = '192.168.11.0/24';
const USB_GATEWAY = '192.168.11.1';
const USB = '192.168.11.3';
const LAN = '192.168.2.20';
const QUIET = { info() {}, warn() {}, error() {} };

/** 等所有微任务落定：另一个 realm 里的 Promise 反应排在同一个队列 */
const settle = () => new Promise(resolve => setImmediate(resolve));

function deferred() {
  let resolve;
  const promise = new Promise(r => { resolve = r; });
  return { promise, resolve };
}

function serverInfo(uniqueId, localAddress) {
  return {
    uniqueId, hostname: `PC-${uniqueId}`, localAddress, externalAddress: '',
    macAddress: '00:11:22:33:44:55', paired: false, currentGame: 0,
    httpsPort: 47984, httpPort: 47989
  };
}

/** setTimeout 的回调由测试显式触发；setInterval 只登记，不自动运行 */
function manualClock() {
  let nextId = 1;
  const timeouts = new Map();
  const intervals = new Map();
  return {
    setTimeout(callback, ms) { const id = nextId++; timeouts.set(id, { callback, ms }); return id; },
    clearTimeout(id) { timeouts.delete(id); },
    fireAll() {
      for (const id of Array.from(timeouts.keys())) {
        const timer = timeouts.get(id);
        timeouts.delete(id);
        timer.callback();
      }
    },
    timeouts,
    setInterval(callback, ms) { const id = nextId++; intervals.set(id, { callback, ms }); return id; },
    clearInterval(id) { intervals.delete(id); },
    intervals
  };
}

const NET_EXPORTS = ['parseIPv4', 'isPrivateIPv4', 'isLoopbackIPv4', 'isLinkLocalIPv4', 'isIPv4Address', 'isIPv6Address',
  'isIPv6LinkLocal', 'isIPv6ULA', 'isIPv6SiteLocal', 'isIPv6_6to4', 'isIPv6Teredo', 'isIPv6Loopback',
  'isLanAddress', 'isPublicAddress', 'isLanIPv4Address', 'detectAddressType', 'getAddressTypeLabel',
  'getBestIpv6Address', 'isIPv6Global', 'parseAddressAndPort', 'parseRtspSessionHost', 'formatAddressForUrl'];
const POLICY_EXPORTS = ['ServerIdentityDisposition', 'classifyServerIdentity', 'collectKnownAddresses',
  'isAddressInSubnet', 'normalizeUsbSubnet', 'getUsbSubnetGateway', 'isUsbLinkAddress', 'mergeLocalAddress',
  'PollResultTier', 'classifyPollAddressTier', 'isHigherPollTier', 'listUsbScanTargets',
  'parseUsbSubnetList', 'parseStoredUsbSubnets'];
const MODEL_EXPORTS = ['ComputerState', 'PairState', 'ComputerInfoBuilder', 'selectBestAddress', 'isUsbActiveConnection'];
const TEST_NET = loadArkTsModule('entry/src/main/ets/utils/NetHelper.ets', {}, NET_EXPORTS);
const TEST_POLICY = loadArkTsModule('entry/src/main/ets/service/network/ComputerNetworkPolicy.ets', TEST_NET,
  POLICY_EXPORTS);

test('VPN LocalIP does not erase the saved LAN fallback or manual address', () => {
  const LAN = '10.123.172.245';
  const VPN = '10.6.22.1';
  assert.equal(TEST_POLICY.mergeLocalAddress(LAN, VPN, VPN, false, true), LAN);
});

/**
 * 一套隔离的网络环境：
 * - held：本机持有的网关地址（tether 网卡存在 ⇔ 网关地址可以 bind）
 * - polls / identify：轮询、主机识别各自看到的「地址 → serverinfo」；'refuse' 立即失败，
 *   传入 Promise 则由测试决定何时应答，未登记的地址视为连不上
 * - bindGates：依次让每次 socket bind 等待，用于制造探测重叠
 */
async function fixture() {
  const held = new Set();
  const polls = new Map();
  const identify = new Map();
  const pollRequests = [];
  const identifyRequests = [];
  const bindGates = [];
  const prefs = new Map();
  /** 底层 preferences 实例的数据；get / put 可以由测试替换来制造读取失败或延迟 */
  const rawPrefs = {
    get: async (key, fallback) => prefs.has(key) ? prefs.get(key) : fallback,
    put: async (key, value) => { prefs.set(key, value); },
    flush: async () => {},
    clear: async () => { prefs.clear(); }
  };
  const saved = [];
  const clock = manualClock();

  const net = loadArkTsModule('entry/src/main/ets/utils/NetHelper.ets', {}, NET_EXPORTS);
  const constants = loadArkTsModule('entry/src/main/ets/common/NetworkConstants.ets', {},
    ['DEFAULT_HTTP_PORT', 'DEFAULT_HTTPS_PORT', 'MAX_PORT']);
  const model = loadArkTsModule('entry/src/main/ets/model/ComputerInfo.ets', { ...constants, ...net },
    MODEL_EXPORTS);
  const policy = loadArkTsModule('entry/src/main/ets/service/network/ComputerNetworkPolicy.ets', net,
    POLICY_EXPORTS);
  const socket = {
    constructTCPSocketInstance: () => ({
      async bind({ address }) {
        const gate = bindGates.shift();
        if (gate) {
          await gate;
        }
        if (!held.has(address)) {
          throw new Error('bind failed: address not available');
        }
      },
      close() {}
    })
  };
  // PreferencesUtil 加载真实模块：读取失败是「吞成默认值」还是「上抛」走的都是真实路径
  const { PreferencesUtil } = loadArkTsModule('entry/src/main/ets/utils/PreferencesUtil.ets', {
    preferences: { getPreferences: async () => rawPrefs }, Logger: QUIET
  }, ['PreferencesUtil']);
  const { UsbTetherMonitor } = loadArkTsModule('entry/src/main/ets/service/network/UsbTetherMonitor.ets', {
    socket, PreferencesUtil, parseAddressAndPort: net.parseAddressAndPort, Logger: QUIET,
    SettingsKeys: { USB_TETHER_SUBNETS: 'settings_usb_tether_subnets' },
    getUsbSubnetGateway: policy.getUsbSubnetGateway, isAddressInSubnet: policy.isAddressInSubnet,
    normalizeUsbSubnet: policy.normalizeUsbSubnet, parseStoredUsbSubnets: policy.parseStoredUsbSubnets,
    ...clock
  }, ['UsbTetherMonitor']);
  const { UsbHostScanner } = loadArkTsModule('entry/src/main/ets/service/network/UsbHostScanner.ets', {
    socket, DEFAULT_HTTPS_PORT: constants.DEFAULT_HTTPS_PORT, Logger: QUIET,
    listUsbScanTargets: policy.listUsbScanTargets, ...clock
  }, ['UsbHostScanner']);

  async function serve(address, requests, behaviors) {
    requests.push(address);
    const behavior = behaviors.get(address);
    if (behavior === undefined || behavior === 'refuse') {
      throw new Error(`connection refused: ${address}`);
    }
    const info = await behavior;
    if (!info) {
      throw new Error(`unrecognized host: ${address}`);
    }
    return info;
  }
  // 发现用构造函数创建（kind=identify），轮询与 mDNS 验证用 fromAddress 创建（kind=poll）：
  // 两者看到的网络可以不同；httpClients 记下每个实例拿到的服务器证书与 context
  const httpClients = [];
  class NvHttp {
    constructor(address, serverCert, context) {
      this.address = address;
      this.kind = 'identify';
      httpClients.push({ address, serverCert, context, kind: 'identify', client: this });
    }
    static fromAddress(address) { return Object.assign(new NvHttp(address), { kind: 'poll' }); }
    getServerInfo() {
      const polling = this.kind === 'poll';
      return serve(this.address, polling ? pollRequests : identifyRequests, polling ? polls : identify);
    }
    getServerInfoRobust() { return this.getServerInfo(); }
  }
  NvHttp.DEFAULT_HTTP_PORT = constants.DEFAULT_HTTP_PORT;
  NvHttp.DEFAULT_HTTPS_PORT = constants.DEFAULT_HTTPS_PORT;
  // 持久化桩：测试可以替换 loadComputers，模拟备份恢复后整表重新加载
  const persistence = {
    loadComputers: async () => new Map(),
    cloneComputer: computer => ({ ...computer }),
    saveComputers: async computers => { saved.push(computers.size); }
  };
  const { ComputerManager } = loadArkTsModule('entry/src/main/ets/service/ComputerManager.ets', {
    ...model, ...net, ...policy,
    NvHttp, PairingManager: class {}, PMPairState: {},
    MdnsDiscovery: class { setOnComputerFoundListener() {} },
    ComputerPersistence: persistence,
    PreferencesUtil, CryptoUtil: {}, WakeOnLan: {},
    connection: {
      getAddressesByName: async () => [],
      createNetConnection: () => ({ on() {}, register() {}, unregister() {} })
    },
    UsbTetherMonitor, UsbHostScanner, Logger: QUIET, ...clock
  }, ['ComputerManager']);

  let notified = 0;
  const manager = ComputerManager.getInstance();
  await manager.init({}); // 与应用启动一致：注册链路监听
  manager.isPollingActive = true;
  manager.setOnComputerListChangedListener(() => { notified++; });

  /** 一台已保存主机在内存里的形态；备份恢复后的「从持久化重新加载」也用它生成新对象 */
  function newComputer(overrides = {}) {
    return {
      uuid: 'A', name: 'PC-A', address: LAN, localAddress: LAN, remoteAddress: '',
      manualAddress: undefined, ipv6Address: undefined, preferredAddress: undefined, usbAddress: undefined,
      macAddress: '', state: model.ComputerState.ONLINE, pairState: model.PairState.NOT_PAIRED,
      runningGameId: 0, serverCert: '', pairName: '', gpuType: '',
      maxSupportedResolution: { width: 1920, height: 1080 }, isNvidiaSoftware: false, boxArtUrl: '',
      httpPort: undefined, httpsPort: undefined, ...overrides
    };
  }

  function addComputer(overrides = {}) {
    const computer = newComputer(overrides);
    manager.computers.set(computer.uuid, computer);
    return computer;
  }
  return {
    held, polls, identify, pollRequests, identifyRequests, bindGates, prefs, rawPrefs, saved, clock, model, policy,
    httpClients,
    monitor: manager.usbTetherMonitor, UsbHostScanner, manager, addComputer, newComputer, persistence, PreferencesUtil,
    notified: () => notified,
    host: () => manager.computers.get('A'),
    /** 让网段扫描直接返回给定命中，取代真实的 TCP 探测 */
    stubScan(hits) { UsbHostScanner.scan = async () => hits.slice(); }
  };
}

/** 链路在线、上线边沿触发的发现已完成（无命中）、两侧都应答 */
async function usbOnline(f) {
  f.stubScan([]);
  f.held.add(USB_GATEWAY);
  f.polls.set(LAN, serverInfo('A', LAN));
  f.polls.set(USB, serverInfo('A', USB));
  await f.monitor.probe();
  await f.manager.discoverUsbHosts();
  await settle(); // 发现结束后立即发起的那次轮询
  return f;
}

// ───────────── 链路探测 ─────────────

test('probe reports the link online only while the device holds the subnet gateway, notifying on edges only', async () => {
  const f = await fixture();
  const events = [];
  f.monitor.setLinkListener(link => events.push(`${link.online}/${link.subnet}`));
  await f.monitor.probe();
  assert.deepEqual(events, []);
  assert.equal(f.monitor.getLinkState().online, false);

  f.held.add(USB_GATEWAY);
  await f.monitor.probe();
  assert.deepEqual(events, [`true/${USB_SUBNET}`]);
  assert.equal(f.monitor.isUsbTransport(`${USB}:47989`), true);
  assert.equal(f.monitor.isUsbTransport(LAN), false);

  await f.monitor.probe();
  assert.equal(events.length, 1, 'an unchanged state must not notify again');

  f.held.delete(USB_GATEWAY);
  await f.monitor.probe();
  assert.deepEqual(events, [`true/${USB_SUBNET}`, 'false/']);
  assert.equal(f.monitor.isUsbTransport(USB), false, 'link offline: subnet addresses are plain LAN again');
});

test('custom subnets are validated, persisted, probed and reloaded from preferences', async () => {
  const f = await fixture();
  f.held.add('10.0.0.1');
  const savedList = await f.monitor.setExtraSubnets(['192.168.50.5/24', 'bad', '192.168.50.9/24', '10.0.0.0/8']);
  assert.deepEqual([...savedList], ['192.168.50.0/24', '10.0.0.0/8']);
  assert.equal(f.prefs.get('settings_usb_tether_subnets'), '["192.168.50.0/24","10.0.0.0/8"]');
  assert.deepEqual([...f.monitor.getCandidates()], ['192.168.50.0/24', '10.0.0.0/8', USB_SUBNET]);
  assert.equal(f.monitor.getLinkState().subnet, '10.0.0.0/8', 'saving re-probes immediately');

  f.held.add('192.168.77.1');
  await f.monitor.restoreSubnets('["192.168.77.0/24"]'); // 导入备份
  assert.equal(f.monitor.getLinkState().subnet, '192.168.77.0/24',
    'a restored backup takes effect without a restart');

  f.held.delete('192.168.77.1');
  await f.monitor.restoreSubnets('not json');
  assert.equal(f.monitor.getLinkState().online, false);
  assert.deepEqual([...f.monitor.getExtraSubnets()], [], 'corrupted data falls back to the built-in subnet');
});

test('a probe requested while another one is still binding queues behind it and is not lost', async () => {
  const f = await fixture();
  const gates = [deferred(), deferred(), deferred(), deferred()];
  f.bindGates.push(...gates.map(gate => gate.promise));
  const events = [];
  f.monitor.setLinkListener(link => events.push(link.online));

  const first = f.monitor.probe();
  await settle(); // 第一轮卡在 bind 上
  let queuedDone = false;
  const queued = f.monitor.probe().then(() => { queuedDone = true; }); // 探测进行中：排到它后面
  gates[0].resolve();
  await settle();
  await settle();
  assert.deepEqual(events, [], 'the first round saw the link before tethering was turned on');
  assert.equal(queuedDone, false, 'the queued caller waits for a round of its own');
  f.held.add(USB_GATEWAY);
  gates[1].resolve();
  await Promise.all([first, queued]);
  assert.deepEqual(events, [true], 'the queued round re-read the interfaces and saw the link come up');
  assert.equal(f.monitor.getLinkState().online, true, 'a caller that awaits probe() sees the state after its own round');

  // 链路在排队的那一轮开始前才变化：排队者等到了变化后的状态
  const inFlight = f.monitor.probe();
  await settle();
  const behind = f.monitor.probe();
  gates[2].resolve(); // 进行中的这一轮看到的仍是旧状态
  await settle();
  await settle();
  assert.equal(f.monitor.getLinkState().online, true);
  f.held.delete(USB_GATEWAY);
  gates[3].resolve();
  await Promise.all([inFlight, behind]);
  assert.deepEqual(events, [true, false], 'the queued round picks up a change the in-flight round missed');
});

test('a failed preference read is retried by every probe and is never taken for an empty config', async () => {
  const f = await fixture();
  const read = f.rawPrefs.get;
  let failuresLeft = 2;
  const attempts = [];
  f.rawPrefs.get = async (key, fallback) => {
    attempts.push(key);
    if (failuresLeft > 0) {
      failuresLeft--; // 底层读取连续失败两轮
      throw new Error('preferences not ready');
    }
    return read(key, fallback);
  };
  f.prefs.set('settings_usb_tether_subnets', '["192.168.77.0/24"]');
  f.held.add('192.168.77.1');
  const events = [];
  f.monitor.setLinkListener(link => events.push(link.online));

  await f.monitor.probe();
  await f.monitor.probe();
  assert.equal(attempts.length, 2, 'every probe retries the read instead of keeping an empty list');
  assert.deepEqual(events, [], 'the link state is not concluded from the built-in subnets alone');

  await f.monitor.probe();
  assert.equal(attempts.length, 3);
  assert.deepEqual(events, [true]);
  assert.equal(f.monitor.getLinkState().subnet, '192.168.77.0/24',
    'the saved subnets are used as soon as a read succeeds, not after a restart');
});

test('a failed read while reloading after a restore keeps the link state instead of judging from built-in subnets alone', async () => {
  const f = await fixture();
  f.prefs.set('settings_usb_tether_subnets', '["192.168.77.0/24"]');
  f.held.add('192.168.77.1');
  const events = [];
  f.monitor.setLinkListener(link => events.push(link.online));
  await f.monitor.probe();
  assert.deepEqual(events, [true]);

  const read = f.rawPrefs.get;
  f.rawPrefs.get = async () => { throw new Error('preferences not ready'); };
  await f.monitor.restoreSubnets('["192.168.77.0/24"]'); // 导入备份，这次读取失败
  assert.equal(f.monitor.getLinkState().subnet, '192.168.77.0/24', 'the link is still the one on the custom subnet');
  assert.deepEqual(events, [true], 'an incomplete candidate list must not report the link offline');

  f.rawPrefs.get = read;
  f.prefs.set('settings_usb_tether_subnets', '[]'); // 还原默认设置之后的存储
  await f.monitor.probe();
  assert.deepEqual(events, [true, false], 'the next successful read completes the reload');
});

test('a restore overtaken by another restore does not probe with the reset, incomplete subnet list', async () => {
  const f = await fixture();
  f.prefs.set('settings_usb_tether_subnets', '["192.168.77.0/24"]');
  f.held.add('192.168.77.1');
  const events = [];
  f.monitor.setLinkListener(link => events.push(link.online));
  await f.monitor.probe();

  const read = f.rawPrefs.get;
  let slow = true;
  const slowRead = deferred();
  f.rawPrefs.get = async (key, fallback) => {
    if (slow) {
      slow = false;
      return slowRead.promise; // 第一次恢复发起的读取
    }
    return read(key, fallback);
  };
  const first = f.monitor.restoreSubnets('["192.168.77.0/24"]');
  await settle();
  const second = f.monitor.restoreSubnets('["192.168.77.0/24"]'); // 第二次恢复：上一次的读取作废
  slowRead.resolve('["10.0.0.0/24"]');
  await Promise.all([first, second]);
  assert.deepEqual(events, [true], 'the link neither drops nor flaps while the list is being reloaded');
  assert.equal(f.monitor.getLinkState().subnet, '192.168.77.0/24');
});

test('PreferencesUtil.get and getStrict read alike and differ only when the read itself fails', async () => {
  const store = new Map([['text', 'hello'], ['count', '42']]);
  const load = getPreferences => {
    const module = loadArkTsModule('entry/src/main/ets/utils/PreferencesUtil.ets', {
      preferences: { getPreferences }, Logger: QUIET
    }, ['PreferencesUtil']);
    module.PreferencesUtil.init({}); // 与应用启动一致：先初始化 context
    return module;
  };
  const { PreferencesUtil } = load(async () => ({
    get: async (key, fallback) => store.has(key) ? store.get(key) : fallback
  }));
  assert.equal(await PreferencesUtil.get('text', ''), 'hello');
  assert.equal(await PreferencesUtil.getStrict('text', ''), 'hello');
  assert.equal(await PreferencesUtil.get('missing', 'fallback'), 'fallback');
  assert.equal(await PreferencesUtil.getStrict('missing', 'fallback'), 'fallback');
  assert.equal(await PreferencesUtil.get('count', 0), 42, 'numeric strings are converted');
  assert.equal(await PreferencesUtil.getStrict('count', 0), 42);

  // 读取本身失败：get 给默认值，getStrict 上抛
  const { PreferencesUtil: failing } = load(async () => ({
    get: async () => { throw new Error('disk error'); }
  }));
  assert.equal(await failing.get('text', 'fallback'), 'fallback');
  await assert.rejects(failing.getStrict('text', 'fallback'), /disk error/);

  // context 没有初始化：get 的既有行为是上抛，两者保持一致
  const { PreferencesUtil: uninitialized } = loadArkTsModule('entry/src/main/ets/utils/PreferencesUtil.ets', {
    preferences: { getPreferences: async () => { throw new Error('unused'); } }, Logger: QUIET
  }, ['PreferencesUtil']);
  await assert.rejects(uninitialized.get('text', 'fallback'), /context not initialized/);
  await assert.rejects(uninitialized.getStrict('text', 'fallback'), /context not initialized/);
});

test('subnets saved while the first preference read is still pending are not overwritten by that read', async () => {
  const f = await fixture();
  const read = f.rawPrefs.get;
  let first = true;
  const slowRead = deferred();
  f.rawPrefs.get = async (key, fallback) => {
    if (first) {
      first = false;
      return slowRead.promise; // 探测发起的那次读取
    }
    return read(key, fallback);
  };
  const probing = f.monitor.probe();
  await settle();
  const saving = f.monitor.setExtraSubnets(['10.0.0.0/24']);
  await settle();
  assert.deepEqual([...f.monitor.getCandidates()], ['10.0.0.0/24', USB_SUBNET]);
  slowRead.resolve('["192.168.77.0/24"]');
  await Promise.all([probing, saving]);
  assert.deepEqual([...f.monitor.getCandidates()], ['10.0.0.0/24', USB_SUBNET],
    'the late answer of the older read must not bring back the previous list');
});

test('a read started before a backup restore cannot overwrite the restored subnets', async () => {
  const f = await fixture();
  const read = f.rawPrefs.get;
  let first = true;
  const slowRead = deferred();
  f.rawPrefs.get = async (key, fallback) => {
    if (first) {
      first = false;
      return slowRead.promise; // 恢复之前发起的那次读取
    }
    return read(key, fallback);
  };
  const probing = f.monitor.probe();
  await settle();
  f.held.add('192.168.77.1');
  const reloading = f.monitor.restoreSubnets('["192.168.77.0/24"]'); // 导入备份写入了新列表
  await settle();
  slowRead.resolve('["10.0.0.0/24"]');
  await Promise.all([probing, reloading]);
  assert.deepEqual([...f.monitor.getCandidates()], ['192.168.77.0/24', USB_SUBNET],
    'a read that predates the restore must not come back as the candidate list');
  assert.equal(f.monitor.getLinkState().subnet, '192.168.77.0/24');
});

test('a save that fails to persist is not adopted by the monitor', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  f.prefs.set(KEY, '["10.1.0.0/24"]');
  await f.monitor.probe();
  f.held.add('10.2.0.1'); // 设备其实已经在另一个网段上

  const write = f.rawPrefs.put;
  f.rawPrefs.put = async () => { throw new Error('disk full'); };
  await assert.rejects(() => f.monitor.setExtraSubnets(['10.2.0.0/24']), /disk full/);
  assert.deepEqual([...f.monitor.getCandidates()], ['10.1.0.0/24', USB_SUBNET],
    'the list that could not be saved is not used for probing');
  assert.equal(f.monitor.getLinkState().online, false);

  f.rawPrefs.put = write;
  await f.monitor.setExtraSubnets(['10.2.0.0/24']);
  assert.equal(f.monitor.getLinkState().subnet, '10.2.0.0/24', 'a later save that persists takes effect');
});

test('when the write reaches the preferences but the flush fails, the monitor follows what is stored', async () => {
  const f = await fixture();
  f.held.add('10.2.0.1');
  const flush = f.rawPrefs.flush;
  let failing = true;
  f.rawPrefs.flush = async () => {
    if (failing) {
      failing = false;
      throw new Error('flush failed');
    }
    return flush();
  };
  await assert.rejects(() => f.monitor.setExtraSubnets(['10.2.0.0/24']), /flush failed/);
  assert.deepEqual([...f.monitor.getExtraSubnets()], ['10.2.0.0/24'],
    'the value is already in the preferences, so that is what probing goes by');
});

test('a restore that starts while a save is still writing lands after it, wins, and is what the save reports', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const SAVED = '["10.2.0.0/24"]';
  const RESTORED = '["10.3.0.0/24"]';
  const write = f.rawPrefs.put;
  const gates = new Map(); // 网段的每一笔写入取走一个门，没有门就直接写入
  f.rawPrefs.put = async (key, value) => {
    const gate = key === KEY ? gates.get(value) : undefined;
    if (gate) {
      gates.delete(value);
      await gate.promise;
    }
    await write(key, value);
  };

  const saveWriting = deferred();
  const restoreTooEarly = deferred();
  gates.set(SAVED, saveWriting);
  gates.set(RESTORED, restoreTooEarly);
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']); // 设置页保存，写入还没落盘
  await settle();
  let restored = false;
  let saved = false;
  saving.then(() => { saved = true; });
  const restoring = f.monitor.restoreSubnets(RESTORED).then(() => { restored = true; }); // 这时导入备份
  await settle();
  assert.equal(restored, false, 'the restore waits for the save that is still writing');

  restoreTooEarly.resolve();
  await settle();
  assert.equal(f.prefs.has(KEY), false, 'the restore value is not written while the save is still pending');

  const restoreWriting = deferred();
  gates.set(RESTORED, restoreWriting); // 保存落盘之后，恢复值的写入也要一会儿
  saveWriting.resolve();
  await settle();
  assert.equal(restored, false, 'the save has landed, the restore value is still being written');
  assert.equal(saved, false, 'the save, taken over by the restore, waits for the restore value to land');
  restoreWriting.resolve();
  const [reported] = await Promise.all([saving, restoring]);
  assert.equal(f.prefs.get(KEY), '["10.3.0.0/24"]', 'the delayed save does not land on top of the restored value');
  assert.deepEqual([...reported], ['10.3.0.0/24'],
    'the save reports the list that is actually in effect, not the one it wrote');
  assert.deepEqual([...f.monitor.getExtraSubnets()], ['10.3.0.0/24'], 'the monitor ends on the restored list');
});

test('a save that is still waiting for its first read does not land on top of a restore called after it', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const read = f.rawPrefs.get;
  let slow = true;
  const slowRead = deferred();
  f.rawPrefs.get = async (key, fallback) => {
    if (slow) {
      slow = false;
      return slowRead.promise; // 监视器的首次读取迟迟不回来
    }
    return read(key, fallback);
  };
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']); // 设置页保存：卡在首次读取上
  await settle();
  let restored = false;
  const restoring = f.monitor.restoreSubnets('["10.3.0.0/24"]').then(() => { restored = true; }); // 这时导入备份
  await settle();
  assert.equal(restored, false, 'the restore queues behind the save that was called first');
  assert.equal(f.prefs.has(KEY), false);

  slowRead.resolve('[]'); // 首次读取这时才回来
  const reported = await Promise.all([saving, restoring]).then(([saved]) => saved);
  assert.equal(f.prefs.get(KEY), '["10.3.0.0/24"]', 'the save that predates the restore does not land on top of it');
  assert.deepEqual([...reported], ['10.3.0.0/24'], 'the save reports the list the restore put in effect');
  assert.deepEqual([...f.monitor.getExtraSubnets()], ['10.3.0.0/24']);
});

test('a backup import lets a save that is still writing land first, then writes the USB subnets through the monitor', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const write = f.rawPrefs.put;
  const writing = deferred();
  let delayed = true;
  f.rawPrefs.put = async (key, value) => {
    if (key === KEY && delayed) {
      delayed = false;
      await writing.promise; // 只有设置页的这一笔保存卡在写入上
    }
    await write(key, value);
  };
  const { SettingsBackupService } = loadArkTsModule('entry/src/main/ets/service/SettingsBackupService.ets', {
    PreferencesUtil: { getPreferences: async () => f.rawPrefs, getFilesDir: () => null, getContext: () => null },
    AppearanceSettingsWriter: { getInstance: () => ({ replacePreferences: replace => replace() }) },
    OVERLAY_PADDING_KEY: 'padding', OVERLAY_FONT_SIZE_KEY: 'font_size',
    preferences: { getPreferences: async () => { throw new Error('no shortcut preferences expected'); } },
    ComputerManager: { getInstance: () => f.manager },
    SettingsKeys: { USB_TETHER_SUBNETS: KEY },
    SettingsMigration: { runAfterImport: async () => {} },
    Logger: QUIET
  }, ['SettingsBackupService']);

  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']); // 设置页保存，写入还没落盘
  await settle();
  const backup = { version: 2, settings: { flag: true, [KEY]: '["10.3.0.0/24"]' } };
  const importing = SettingsBackupService.importAll(JSON.stringify(backup));
  await settle();
  assert.equal(f.prefs.has('flag'), false, 'the import replaces nothing before the save has landed');
  assert.equal(f.prefs.has(KEY), false);
  writing.resolve();
  const [count, reported] = await Promise.all([importing, saving]);
  assert.equal(count, 2);
  assert.deepEqual([...reported], ['10.3.0.0/24'],
    'the save is taken over by the import that was called after it and reports the imported list');
  assert.equal(f.prefs.get(KEY), '["10.3.0.0/24"]', 'the imported list is what stays in storage');
  assert.deepEqual([...f.monitor.getExtraSubnets()], ['10.3.0.0/24'], 'the monitor ends on the imported list');
});

/** 真实的 SettingsBackupService：偏好换成夹具的存储，外观写入器只执行回调，主机管理器用夹具的 */
function loadBackupService(f) {
  return loadArkTsModule('entry/src/main/ets/service/SettingsBackupService.ets', {
    PreferencesUtil: { getPreferences: async () => f.rawPrefs, getFilesDir: () => null, getContext: () => null },
    AppearanceSettingsWriter: { getInstance: () => ({ replacePreferences: replace => replace() }) },
    OVERLAY_PADDING_KEY: 'padding', OVERLAY_FONT_SIZE_KEY: 'font_size',
    preferences: { getPreferences: async () => { throw new Error('no shortcut preferences expected'); } },
    ComputerManager: { getInstance: () => f.manager },
    SettingsKeys: { USB_TETHER_SUBNETS: 'settings_usb_tether_subnets', USB_DUALSENSE_MIC: 'settings_usb_dualsense_mic' },
    SettingsMigration: { runAfterImport: async () => {} },
    Logger: QUIET
  }, ['SettingsBackupService']).SettingsBackupService;
}

test('backup cannot export or restore DualSense microphone consent', async () => {
  const f = await fixture();
  const key = 'settings_usb_dualsense_mic';
  const backup = loadBackupService(f);
  f.rawPrefs.getAll = async () => Object.fromEntries(f.prefs);
  f.prefs.set(key, true);
  f.prefs.set('flag', true);
  const exported = JSON.parse(await backup.exportAll());
  assert.equal(exported.settings.flag, true);
  assert.equal(Object.hasOwn(exported.settings, key), false);
  for (const enabled of [true, 'true']) {
    f.prefs.set(key, true);
    const settings = { flag: false, [key]: enabled };
    assert.equal(await backup.importAll(JSON.stringify({ version: 2, settings })), 1);
    assert.equal(f.prefs.has(key), false);
    assert.equal(f.prefs.get('flag'), false);
  }
});

test('importing a backup that has no USB subnets is not cut short by a failing subnets write after the clear', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  f.prefs.set(KEY, '["10.1.0.0/24"]');
  await f.monitor.probe();
  const { importAll } = loadBackupService(f);
  const write = f.rawPrefs.put;
  const clear = f.rawPrefs.clear;
  let cleared = false;
  f.rawPrefs.clear = async () => { cleared = true; await clear(); };
  f.rawPrefs.put = async (key, value) => {
    if (cleared && key === KEY) {
      throw new Error('disk full'); // 清空之后轮到网段的写入时存储已经坏了
    }
    await write(key, value);
  };
  const count = await importAll(JSON.stringify({ version: 2, settings: { flag: true } })); // 旧备份里没有这一项
  assert.equal(count, 1, 'the import goes through: nothing is written for the USB subnets');
  assert.equal(f.prefs.get('flag'), true);
  assert.equal(f.prefs.has(KEY), false, 'no key: the default subnets apply');
  assert.deepEqual([...f.monitor.getCandidates()], [USB_SUBNET]);
});

test('a backup without USB subnets lets a save that is still writing land first, then ends with the default subnets', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const write = f.rawPrefs.put;
  const writing = deferred();
  let delayed = true;
  f.rawPrefs.put = async (key, value) => {
    if (key === KEY && delayed) {
      delayed = false;
      await writing.promise; // 设置页的这一笔保存卡在写入上
    }
    await write(key, value);
  };
  const { importAll } = loadBackupService(f);
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']);
  await settle();
  const importing = importAll(JSON.stringify({ version: 2, settings: { flag: true } })); // 备份里没有这一项
  await settle();
  assert.equal(f.prefs.has('flag'), false, 'the import replaces nothing before the save has landed');
  writing.resolve();
  const [count, reported] = await Promise.all([importing, saving]);
  assert.equal(count, 1);
  assert.deepEqual([...reported], [],
    'the save is taken over by the import that was called after it and reports the default list');
  assert.equal(f.prefs.has(KEY), false, 'the list saved before the import is gone with the rest of the old settings');
  assert.deepEqual([...f.monitor.getCandidates()], [USB_SUBNET], 'and the monitor does not keep using it');
});

test('a subnet save submitted while the preferences are being cleared lands after the clear and stays in effect', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  f.prefs.set(KEY, '["10.1.0.0/24"]');
  await f.monitor.probe();
  const clearGate = deferred();
  const clear = f.rawPrefs.clear;
  let gated = true;
  f.rawPrefs.clear = async () => {
    if (gated) {
      gated = false;
      await clearGate.promise; // 清空还没完成，还原默认设置正在进行
    }
    await clear();
  };
  const resetting = f.monitor.withSubnetsReplaced(async () => { // 还原默认设置
    await f.rawPrefs.clear();
  }, '');
  await settle();
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']); // 这时设置页又保存了一次网段
  await settle();
  assert.equal(f.prefs.get(KEY), '["10.1.0.0/24"]', 'the save waits: it lands neither before the clear nor behind its back');
  clearGate.resolve();
  const reported = await Promise.all([resetting, saving]).then(([, saved]) => saved);
  assert.equal(f.prefs.get(KEY), '["10.2.0.0/24"]', 'the save submitted during the reset is what stays in storage');
  assert.deepEqual([...reported], ['10.2.0.0/24'], 'the save reports the list that is in effect');
  assert.deepEqual([...f.monitor.getExtraSubnets()], ['10.2.0.0/24'], 'the monitor ends on the list that is in effect');
});

test('a backup import holds the subnet queue while it replaces the preferences, so a save submitted meanwhile lands after it', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  f.prefs.set(KEY, '["10.1.0.0/24"]');
  await f.monitor.probe();
  const { importAll } = loadBackupService(f);
  const clearGate = deferred();
  const clear = f.rawPrefs.clear;
  let gated = true;
  f.rawPrefs.clear = async () => {
    if (gated) {
      gated = false;
      await clearGate.promise; // 导入进行到一半：偏好正在清空
    }
    await clear();
  };
  const importing = importAll(JSON.stringify({ version: 2, settings: { flag: true } })); // 旧备份里没有网段
  await settle();
  assert.equal(f.prefs.has('flag'), false, 'the import is still replacing the preferences');
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']); // 这时设置页又保存了一次网段
  await settle();
  assert.equal(f.prefs.get(KEY), '["10.1.0.0/24"]', 'the save waits behind the import instead of landing behind its clear');
  clearGate.resolve();
  const [count, reported] = await Promise.all([importing, saving]);
  assert.equal(count, 1);
  assert.equal(f.prefs.get('flag'), true);
  assert.equal(f.prefs.get(KEY), '["10.2.0.0/24"]', 'the save submitted during the import is what stays in storage');
  assert.deepEqual([...reported], ['10.2.0.0/24']);
  assert.deepEqual([...f.monitor.getExtraSubnets()], ['10.2.0.0/24']);
});

test('a restore write that fails rejects instead of leaving the old list in effect', async () => {
  const f = await fixture();
  f.prefs.set('settings_usb_tether_subnets', '["10.1.0.0/24"]');
  await f.monitor.probe();
  const write = f.rawPrefs.put;
  f.rawPrefs.put = async () => { throw new Error('disk full'); };
  await assert.rejects(() => f.monitor.restoreSubnets('["10.2.0.0/24"]'), /disk full/);
  assert.deepEqual([...f.monitor.getCandidates()], [USB_SUBNET],
    'a list whose restore did not land is not used for probing');
  f.rawPrefs.put = write;
  await f.monitor.restoreSubnets('["10.2.0.0/24"]');
  assert.deepEqual([...f.monitor.getCandidates()], ['10.2.0.0/24', USB_SUBNET]);
});

test('restoring an empty list needs no write, so a storage that fails after the clear cannot fail the reset', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  f.prefs.set(KEY, '["10.1.0.0/24"]');
  await f.monitor.probe();
  assert.deepEqual([...f.monitor.getCandidates()], ['10.1.0.0/24', USB_SUBNET]);
  await f.rawPrefs.clear(); // 还原默认设置已经清空偏好
  f.rawPrefs.put = async () => { throw new Error('disk full'); }; // 之后的写入都会失败
  await f.monitor.restoreSubnets('');
  assert.equal(f.prefs.has(KEY), false, 'an empty restore writes nothing: no key means the default subnets');
  assert.deepEqual([...f.monitor.getCandidates()], [USB_SUBNET], 'the list read before the clear is dropped');
});

test('a probe that reads the stored subnets while a restore value is still being written does not leave the old list in effect', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const RESTORED_SUBNET = '10.2.0.0/24';
  f.prefs.set(KEY, '["10.1.0.0/24"]');
  await f.monitor.probe(); // 旧列表已读进内存
  const write = f.rawPrefs.put;
  const writing = deferred();
  let delayed = true;
  f.rawPrefs.put = async (key, value) => {
    if (key === KEY && delayed) {
      delayed = false;
      await writing.promise; // 恢复值迟迟不落盘
    }
    await write(key, value);
  };
  f.held.add('10.2.0.1'); // 要恢复的网段才是链路所在的网段

  const restoring = f.monitor.restoreSubnets(JSON.stringify([RESTORED_SUBNET]));
  await settle();
  await f.monitor.probe(); // 等写入的时候来了一次探测（定时复查、网络事件）：读到的是落盘之前的旧值
  assert.deepEqual([...f.monitor.getCandidates()], ['10.1.0.0/24', USB_SUBNET],
    'that probe saw the old list, as expected while the write was still pending');
  writing.resolve();
  await restoring;
  assert.deepEqual([...f.monitor.getCandidates()], [RESTORED_SUBNET, USB_SUBNET],
    'the restore re-reads the stored value once its write has landed');
  assert.equal(f.monitor.getLinkState().subnet, RESTORED_SUBNET, 'so the link on the restored subnet is found');
});

test('a probe still running when the restore value lands publishes nothing from the old list it read', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const RESTORED_SUBNET = '10.2.0.0/24';
  f.prefs.set(KEY, '["10.1.0.0/24"]');
  await f.monitor.probe();
  const published = [];
  f.monitor.setLinkListener(state => { published.push(state.subnet); });
  const write = f.rawPrefs.put;
  const writing = deferred();
  let delayed = true;
  f.rawPrefs.put = async (key, value) => {
    if (key === KEY && delayed) {
      delayed = false;
      await writing.promise;
    }
    await write(key, value);
  };
  const binding = deferred();
  f.bindGates.push(binding.promise); // 这次探测读完旧列表后卡在 bind 上
  f.held.add('10.1.0.1');
  f.held.add('10.2.0.1');

  const restoring = f.monitor.restoreSubnets(JSON.stringify([RESTORED_SUBNET]));
  await settle();
  const stray = f.monitor.probe(); // 读完旧列表，开始按它探测
  await settle();
  writing.resolve(); // 恢复值落盘，恢复流程接着等这次探测
  await settle();
  binding.resolve();
  await Promise.all([stray, restoring]);
  assert.deepEqual([...f.monitor.getCandidates()], [RESTORED_SUBNET, USB_SUBNET]);
  assert.deepEqual(published, [RESTORED_SUBNET], 'only the link on the restored subnet is ever reported');
});

test('withSubnetsReplaced runs the preference clear only after the save that is still writing has landed', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const write = f.rawPrefs.put;
  const writing = deferred();
  let delayed = true;
  f.rawPrefs.put = async (key, value) => {
    if (key === KEY && delayed) {
      delayed = false;
      await writing.promise; // 设置页的这一笔保存卡在写入上
    }
    await write(key, value);
  };
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']);
  await settle();
  let cleared = false;
  const resetting = f.monitor.withSubnetsReplaced(async () => {
    cleared = true;
    await f.rawPrefs.clear();
  }, '');
  await settle();
  assert.equal(cleared, false, 'the clear waits for the save that is still writing');
  writing.resolve();
  await Promise.all([saving, resetting]);
  assert.equal(f.prefs.has(KEY), false, 'the list saved before the clear is gone with the rest of the old settings');
  assert.deepEqual([...f.monitor.getExtraSubnets()], []);
  let clearedNow = false;
  await f.monitor.withSubnetsReplaced(async () => { clearedNow = true; }, ''); // 没有在途保存时立刻执行
  assert.equal(clearedNow, true);
});

test('resetting the settings waits for a save that is still waiting for its first read', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const read = f.rawPrefs.get;
  let slow = true;
  const slowRead = deferred();
  f.rawPrefs.get = async (key, fallback) => {
    if (slow) {
      slow = false;
      return slowRead.promise; // 监视器的首次读取迟迟不回来
    }
    return read(key, fallback);
  };
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']); // 设置页保存：卡在首次读取上，还没写入
  await settle();
  let cleared = false;
  const resetting = f.monitor.withSubnetsReplaced(async () => {
    cleared = true; // 还原默认设置：清空排在写入队列里，等在途的保存落盘
    await f.rawPrefs.clear();
  }, '');
  await settle();
  assert.equal(cleared, false, 'the preferences are not cleared while a save has not even finished its first read');
  slowRead.resolve('[]'); // 首次读取这时才回来
  const reported = await Promise.all([saving, resetting]).then(([saved]) => saved);
  assert.deepEqual([...reported], [], 'the save is taken over by the reset and reports the default list');
  assert.equal(f.prefs.has(KEY), false,
    'the subnets saved before the reset do not come back after it: the cleared preferences stay cleared');
  assert.deepEqual([...f.monitor.getExtraSubnets()], []);
});

test('a config change that lands while a probe is waiting for its subnet read voids that round', async () => {
  const f = await fixture();
  f.prefs.set('settings_usb_tether_subnets', '["192.168.77.0/24"]');
  f.held.add('192.168.77.1'); // 只有自定义网段的网关能 bind，内置网段的不能
  const events = [];
  f.monitor.setLinkListener(link => events.push(link.online));
  await f.monitor.probe();
  assert.deepEqual(events, [true]);

  // 读取刚返回、探测还没接着往下走的那一小段里，配置被换掉（导入备份 / 还原默认设置）
  const load = f.monitor.loadExtraSubnets.bind(f.monitor);
  let restoring = null;
  f.monitor.loadExtraSubnets = async () => {
    const loaded = await load();
    if (!restoring) {
      restoring = f.monitor.restoreSubnets('["192.168.77.0/24"]');
    }
    return loaded;
  };
  const probing = f.monitor.probe();
  await settle();
  await Promise.all([probing, restoring]);
  assert.deepEqual(events, [true],
    'a round left with only the built-in subnet to probe must not publish an offline state');
  assert.equal(f.monitor.getLinkState().subnet, '192.168.77.0/24');
});

test('a probe that started before the subnets were replaced does not publish a result', async () => {
  const f = await fixture();
  f.prefs.set('settings_usb_tether_subnets', '["10.1.0.0/24"]');
  await f.monitor.probe();
  f.held.add('10.1.0.1'); // 设备仍持有旧网段的网关
  const gate = deferred();
  f.bindGates.push(gate.promise); // 这一轮卡在 bind 上
  const events = [];
  f.monitor.setLinkListener(link => events.push(link.online));

  const probing = f.monitor.probe(); // 按旧网段开始探测
  await settle();
  f.rawPrefs.get = async () => { throw new Error('preferences not ready'); }; // 排在后面的补测读不到新配置
  const replacing = f.monitor.restoreSubnets('["10.1.0.0/24"]'); // 自定义网段被换掉（导入备份、还原默认设置）
  gate.resolve();
  await Promise.all([probing, replacing]);
  assert.deepEqual(events, [], 'a result probed with the removed subnet is not published');
  assert.equal(f.monitor.getLinkState().online, false);
});

test('a probe that started before a save does not publish a result for the subnets that were just replaced', async () => {
  const f = await fixture();
  f.prefs.set('settings_usb_tether_subnets', '["10.1.0.0/24"]');
  f.held.add('10.1.0.1'); // 设备仍持有旧网段的网关
  const bindGate = deferred();
  f.bindGates.push(bindGate.promise); // 这一轮卡在 bind 上
  const events = [];
  f.monitor.setLinkListener(link => events.push(link.online));

  const write = f.rawPrefs.put;
  const writing = deferred();
  f.rawPrefs.put = async (key, value) => {
    await writing.promise; // 保存卡在写入上
    await write(key, value);
  };
  const saving = f.monitor.setExtraSubnets(['10.2.0.0/24']); // 用户把自定义网段改成了 10.2.0.0/24
  await settle();
  const probing = f.monitor.probe(); // 按 10.1.0.0/24 开始探测
  await settle();
  writing.resolve(); // 保存写入完成，新列表生效
  await settle();
  bindGate.resolve(); // 之后旧网段的 bind 才返回
  await Promise.all([probing, saving]);
  assert.deepEqual(events, [], 'the replaced subnet is not reported as online, not even for one round');
  assert.deepEqual([...f.monitor.getCandidates()], ['10.2.0.0/24', USB_SUBNET]);
});

test('a failed subnet read is retried on its own while the list page is polling', async () => {
  const f = await fixture();
  const read = f.rawPrefs.get;
  let failing = true;
  let attempts = 0;
  f.rawPrefs.get = async (key, fallback) => {
    attempts++;
    if (failing) {
      throw new Error('preferences not ready');
    }
    return read(key, fallback);
  };
  f.held.add(USB_GATEWAY); // USB 已开启，但没有任何主机保存过 USB 地址：复查定时器不会开
  const delays = () => Array.from(f.clock.timeouts.values(), timer => timer.ms);

  f.manager.stopPolling(); // fixture 默认把轮询标成进行中；这里要走真实的 startPolling
  f.manager.startPolling();
  await settle();
  await settle();
  assert.equal(f.monitor.getLinkState().online, false);
  assert.equal(attempts, 1);
  assert.deepEqual(delays(), [15_000], 'one retry is scheduled after the failed read');

  f.clock.fireAll(); // 15 秒后重试，还是读不到
  await settle();
  await settle();
  assert.equal(attempts, 2);
  assert.deepEqual(delays(), [30_000], 'the next retry backs off');

  failing = false;
  await f.monitor.probe(); // 另一个途径触发的探测先读到了
  await settle();
  assert.equal(f.monitor.getLinkState().online, true);
  assert.deepEqual(delays(), [], 'the pending retry is dropped once a read succeeds');
  f.manager.stopPolling();
});

test('leaving the list page cancels a pending subnet read retry', async () => {
  const f = await fixture();
  let attempts = 0;
  f.rawPrefs.get = async () => {
    attempts++;
    throw new Error('preferences not ready');
  };
  f.manager.stopPolling();
  f.manager.startPolling();
  await settle();
  await settle();
  assert.equal(f.clock.timeouts.size, 1);

  f.manager.stopPolling();
  assert.equal(f.clock.timeouts.size, 0, 'the retry is dropped with the page');
  f.clock.fireAll();
  await settle();
  assert.equal(attempts, 1, 'no probe runs once the page is gone');
});

test('closing the recheck while the subnet read is still failing schedules the retry', async () => {
  const f = await fixture();
  const read = f.rawPrefs.get;
  let failing = false;
  f.rawPrefs.get = async (key, fallback) => {
    if (failing) {
      throw new Error('preferences not ready');
    }
    return read(key, fallback);
  };
  // 一台主机缓存过 USB 地址：链路离线时复查定时器也开着；另一台没缓存过，留到重试成功后发现
  f.addComputer({ usbAddress: USB, address: USB, localAddress: USB });
  const B_USB = '192.168.11.5';
  f.addComputer({ uuid: 'B', name: 'PC-B', address: '192.168.2.21', localAddress: '192.168.2.21' });
  f.stubScan([B_USB]);
  f.identify.set(B_USB, serverInfo('B', B_USB));
  f.held.delete(USB_GATEWAY); // 链路离线
  const delays = () => Array.from(f.clock.timeouts.values(), timer => timer.ms);
  const firePollingTick = () => {
    for (const timer of f.clock.intervals.values()) {
      if (timer.ms === 5000) {
        timer.callback();
      }
    }
  };

  f.manager.stopPolling(); // fixture 默认把轮询标成进行中；这里要走真实的 startPolling
  f.manager.startPolling();
  await settle();
  await settle();
  assert.equal(f.monitor.getLinkState().online, false);
  assert.equal(Array.from(f.clock.intervals.values()).filter(timer => timer.ms === 15_000).length, 1,
    'the recheck interval is on while a host has a USB address');
  assert.deepEqual(delays(), [], 'a successful read schedules no retry');

  failing = true;
  await f.monitor.restoreSubnets('["192.168.77.0/24"]'); // 导入备份赶在偏好坏掉之后：这一轮读不到，复查开着，探测器不另设重试
  await settle();
  assert.equal(Array.from(f.clock.intervals.values()).filter(timer => timer.ms === 15_000).length, 1);
  assert.deepEqual(delays(), [], 'the monitor does not double-schedule while the recheck is running');

  f.manager.removeComputer('A'); // 最后一台缓存 USB 地址的主机被移走
  await settle();
  firePollingTick(); // 下一轮轮询关掉复查
  await settle();
  assert.equal(Array.from(f.clock.intervals.values()).filter(timer => timer.ms === 15_000).length, 0,
    'the recheck is off');
  assert.deepEqual(delays(), [15_000], 'the retry is picked up once the recheck is off');

  failing = false;
  f.held.add(USB_GATEWAY);
  f.clock.fireAll();
  await settle();
  await settle();
  assert.equal(f.monitor.getLinkState().online, true, 'the recovered preferences are picked up on the retry');
  await settle();
  await settle();
  assert.equal(f.manager.computers.get('B').usbAddress, B_USB,
    'the host without a cached USB address is discovered on the recovered link');
  f.manager.stopPolling();
});

// ───────────── 网段扫描调度 ─────────────

const targets = count => Array.from({ length: count }, (_value, index) => `10.0.0.${index + 1}`);

function fakeProbe(options) {
  let inFlight = 0;
  let maxInFlight = 0;
  const calls = [];
  const probe = async address => {
    calls.push(address);
    inFlight++;
    maxInFlight = Math.max(maxInFlight, inFlight);
    const index = Number(address.split('.')[3]);
    try {
      await Promise.resolve(); // 让出一次，模拟真实的网络往返
      if (options.hang?.includes(index)) {
        return await new Promise(() => {});
      }
      if (options.throwOn?.includes(index)) {
        throw new Error('probe failed');
      }
      return options.hits?.includes(index) ?? false;
    } finally {
      inFlight--;
    }
  };
  return { probe, calls, maxInFlight: () => maxInFlight };
}

test('scanTargets caps concurrency and reports hits in target order', async () => {
  const f = await fixture();
  const probe = fakeProbe({ hits: [200, 3] });
  const hits = await f.UsbHostScanner.scanTargets(targets(253), probe.probe, 32, 4000);
  assert.deepEqual([...hits], ['10.0.0.3', '10.0.0.200'], 'hits are listed in address order');
  assert.equal(probe.maxInFlight(), 32);
  assert.equal(probe.calls.length, 253);
  assert.equal(f.clock.timeouts.size, 0, 'the total-timeout timer is cleared once every probe finished');
});

test('scanTargets returns at the total timeout with the hits found so far and launches nothing new', async () => {
  const f = await fixture();
  const probe = fakeProbe({ hits: [1, 2], hang: Array.from({ length: 38 }, (_value, i) => i + 3) });
  let done = false;
  const scanning = f.UsbHostScanner.scanTargets(targets(40), probe.probe, 6, 4000)
    .then(result => { done = true; return result; });
  await settle();
  assert.equal(done, false, 'hung probes keep the scan pending');
  assert.equal(probe.calls.length, 8, 'the two workers that found a host each pick one more target');
  f.clock.fireAll();
  assert.deepEqual([...await scanning], ['10.0.0.1', '10.0.0.2']);
  assert.equal(probe.calls.length, 8, 'no new probe is launched after the timeout');
  assert.equal(f.clock.timeouts.size, 0);
});

test('throwing probes count as misses and an empty target list resolves immediately', async () => {
  const f = await fixture();
  const probe = fakeProbe({ hits: [2], throwOn: [1, 3] });
  assert.deepEqual([...await f.UsbHostScanner.scanTargets(targets(4), probe.probe, 8, 4000)], ['10.0.0.2']);
  assert.deepEqual([...await f.UsbHostScanner.scanTargets([], async () => true, 32, 4000)], []);
  assert.equal(f.clock.timeouts.size, 0);
});

test('scan probes every host of the gateway /24, skipping the network and gateway addresses', async () => {
  const f = await fixture();
  const probed = [];
  f.UsbHostScanner.probeTcpPort = async address => { probed.push(address); return address === USB; };
  assert.deepEqual([...await f.UsbHostScanner.scan(USB_SUBNET)], [USB]);
  assert.equal(probed.length, 253);
  assert.equal(probed[0], '192.168.11.2');
  assert.equal(probed.at(-1), '192.168.11.254');
  assert.equal(probed.includes(USB_GATEWAY), false);
});

// ───────────── 发现 → 竞速 → 合并守卫 ─────────────

test('a saved host found on the USB subnet is polled over USB and keeps its LAN address', async () => {
  const f = await fixture();
  f.addComputer();
  f.stubScan([USB, '192.168.11.4', '192.168.11.5']);
  f.identify.set(USB, serverInfo('A', USB));
  f.identify.set('192.168.11.4', serverInfo('STRANGER', '192.168.11.4'));
  f.identify.set('192.168.11.5', 'refuse'); // 端口开着，但不是 Sunshine
  f.polls.set(LAN, serverInfo('A', LAN));
  const usbAnswer = deferred();
  f.polls.set(USB, usbAnswer.promise);

  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 上线边沿：发现完成后立即轮询
  const result = await f.manager.discoverUsbHosts();
  assert.equal(`${result.linkOnline}/${result.matched}`, 'true/1');
  assert.deepEqual(f.identifyRequests, [USB, '192.168.11.4', '192.168.11.5'],
    'identification is requested for TCP hits only');
  assert.equal(f.manager.computers.size, 1, 'a stranger on the USB subnet is never added');
  const pc = f.host();
  assert.equal(pc.usbAddress, USB);
  assert.equal(f.saved.length, 1);

  // LAN 已应答而 USB 未答：竞速在等 USB，活动地址还没有改写
  await settle();
  assert.equal(f.clock.timeouts.size, 1, 'the LAN result is held back for the pending USB candidate');
  assert.equal(pc.address, LAN);
  usbAnswer.resolve(serverInfo('A', USB));
  await settle();
  assert.equal(f.clock.timeouts.size, 0, 'the USB win releases the held LAN result at once');
  assert.equal(pc.address, USB);
  assert.equal(pc.localAddress, LAN, 'the USB transport must not overwrite the LAN address');
  assert.equal(f.model.selectBestAddress(pc), USB, 'streaming follows the verified USB address');
  assert.equal(f.model.isUsbActiveConnection(pc, true), true);
  assert.equal(f.notified() > 0, true);
});

test('a refused USB candidate hands the active address back to LAN in the same poll', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  f.polls.set(USB, 'refuse');
  let done = false;
  const polling = f.manager.refreshAllComputers().then(() => { done = true; });
  await settle();
  assert.equal(done, true, 'no LAN wait is needed once every USB candidate has failed');
  assert.equal(f.clock.timeouts.size, 0);
  await polling;
  const pc = f.host();
  assert.equal(pc.address, LAN);
  assert.equal(pc.usbAddress, USB, 'the cached USB address survives for the next time the link is used');
  assert.equal(f.model.isUsbActiveConnection(pc, true), false);
});

test('a silent USB candidate holds the LAN result for the LAN wait, then LAN wins', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  f.polls.set(USB, new Promise(() => {}));
  let done = false;
  const polling = f.manager.refreshAllComputers().then(() => { done = true; });
  await settle();
  assert.equal(done, false);
  assert.equal(f.clock.timeouts.size, 1);
  f.clock.fireAll();
  await polling;
  assert.equal(f.host().address, LAN);
  assert.equal(f.clock.timeouts.size, 0);
});

test('a USB result that lands after the link went offline is dropped instead of displacing the LAN winner', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  await f.manager.refreshAllComputers();
  await settle();
  assert.equal(f.host().address, USB);

  const lateUsbAnswer = deferred();
  f.polls.set(USB, lateUsbAnswer.promise);
  const polling = f.manager.refreshAllComputers(); // 下线之前发出的那一轮：LAN 已应答，竞速在等 USB
  await settle();
  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 下线边沿：立即重新轮询，这一次由 LAN 胜出
  await settle();
  assert.equal(f.host().address, LAN);
  lateUsbAnswer.resolve(serverInfo('A', USB));
  await polling;
  assert.equal(f.host().address, LAN, 'the stale USB winner must not take the active address back');
  assert.equal(f.host().localAddress, LAN);
  assert.equal(f.host().usbAddress, USB);
});

test('a USB result that lands after the link dropped and came back on the same subnet is dropped as well', async () => {
  const f = await usbOnline(await fixture());
  const NEW_USB = '192.168.11.4';
  f.addComputer({ usbAddress: USB });
  await f.manager.refreshAllComputers();
  await settle();
  assert.equal(f.host().address, USB);

  const lateUsbAnswer = deferred();
  f.polls.set(USB, lateUsbAnswer.promise);
  const stale = f.manager.refreshAllComputers(); // 下线之前发出的那一轮：LAN 已应答，竞速在等 USB
  await settle();
  assert.equal(f.clock.timeouts.size, 1);

  // 快速断线重连：下线后又在同一个网段上线，电脑这次拿到的是另一个 USB 地址
  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 下线边沿：立即重新轮询，局域网胜出
  await settle();
  assert.equal(f.host().address, LAN);
  f.stubScan([NEW_USB]);
  f.identify.set(NEW_USB, serverInfo('A', NEW_USB));
  f.polls.set(NEW_USB, serverInfo('A', NEW_USB));
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 上线边沿：发现记下新地址，随后的轮询由新地址胜出
  await settle();
  await settle();
  await settle();
  assert.equal(f.host().usbAddress, NEW_USB);
  assert.equal(f.host().address, NEW_USB);

  // 这一份应答出发时链路还在线，到达时链路也在同一个网段上：只看「现在是否 USB 传输」拦不住它
  lateUsbAnswer.resolve(serverInfo('A', USB));
  await stale;
  assert.equal(f.host().address, NEW_USB, 'an answer that predates the link change must not take the active address back');
  assert.equal(f.host().usbAddress, NEW_USB, 'nor put the old USB address back into the cache');
  assert.equal(f.host().localAddress, LAN);
});

test('a LAN result from a round that started before a link edge does not displace the USB winner of the round after it', async () => {
  const f = await fixture(); // 链路离线
  f.stubScan([USB]);
  f.identify.set(USB, serverInfo('A', USB));
  f.addComputer();
  const slowLan = deferred();
  f.polls.set(LAN, slowLan.promise);
  const stale = f.manager.refreshAllComputers(); // 链路离线时开始的那一轮：局域网迟迟不应答
  await settle();
  assert.equal(f.clock.timeouts.size, 0);

  f.held.add(USB_GATEWAY);
  f.polls.set(USB, serverInfo('A', USB));
  await f.monitor.probe(); // 上线边沿：发现记下 USB 地址，随后的轮询由 USB 胜出
  await settle();
  await settle();
  await settle();
  assert.equal(f.host().usbAddress, USB);
  assert.equal(f.host().address, USB);

  slowLan.resolve(serverInfo('A', LAN)); // 边沿之前那一轮的局域网应答这时才到
  await stale;
  assert.equal(f.host().address, USB, 'a LAN answer that predates the link change must not write Wi-Fi back for a poll period');
  assert.equal(f.host().usbAddress, USB);
  assert.equal(f.host().localAddress, LAN);
});

test('a failure from a poll that started before a link edge does not count toward the offline threshold', async () => {
  const f = await usbOnline(await fixture());
  const host = f.addComputer({ usbAddress: USB, address: USB });
  const slow = deferred();
  f.polls.set(USB, 'refuse');
  f.polls.set(LAN, slow.promise);
  const stale = f.manager.pollComputer(host); // 边沿之前发出的这一轮：局域网地址迟迟不应答
  await settle();
  f.polls.set(LAN, 'refuse');

  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 下线边沿：代次加一，并触发新一轮轮询
  await settle();
  await settle();
  await f.manager.pollComputer(host); // 新的链路状态下第二次有效失败
  assert.equal(f.manager.offlineCount.get('A'), 2);

  slow.resolve(undefined); // 边沿之前那一轮这时才失败
  assert.equal(await stale, false);
  assert.equal(f.manager.offlineCount.get('A'), 2, 'a failure that predates the link change is not counted');
  assert.notEqual(host.state, f.model.ComputerState.OFFLINE, 'the host is not declared offline on two valid failures');

  await f.manager.pollComputer(host); // 同一链路状态下的第三次有效失败
  assert.equal(host.state, f.model.ComputerState.OFFLINE, 'three failures on the same link state still go offline');
});

test('failures counted before a link edge do not carry over to the link state after it', async () => {
  const f = await usbOnline(await fixture());
  const host = f.addComputer({ usbAddress: USB, address: USB });
  f.polls.set(USB, 'refuse');
  f.polls.set(LAN, 'refuse');
  await f.manager.pollComputer(host);
  await f.manager.pollComputer(host); // 旧的链路状态下已经失败两次
  assert.equal(f.manager.offlineCount.get('A'), 2);
  assert.notEqual(host.state, f.model.ComputerState.OFFLINE);

  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 下线边沿：新一轮轮询
  await settle();
  await settle();
  assert.equal(f.manager.offlineCount.get('A'), 1, 'counting starts over in the new link state');
  assert.notEqual(host.state, f.model.ComputerState.OFFLINE, 'one failure after the edge is not the third of a streak');
  await f.manager.pollComputer(host);
  await f.manager.pollComputer(host);
  assert.equal(host.state, f.model.ComputerState.OFFLINE, 'three failures in the same link state still go offline');
});

test('a failure for a host object that a backup import has replaced does not touch the new entry', async () => {
  const f = await usbOnline(await fixture());
  const old = f.addComputer({ usbAddress: USB, address: USB });
  const answer = deferred();
  f.polls.set(LAN, answer.promise);
  f.polls.set(USB, 'refuse');
  const polling = f.manager.pollComputer(old); // 请求在途
  await settle();
  const replacement = f.newComputer();
  f.manager.computers.set('A', replacement); // 导入备份：同一 UUID 换成了另一个对象
  answer.resolve(undefined);
  await polling;
  assert.equal(f.manager.offlineCount.has('A'), false, 'the failure belongs to the entry that was replaced');
});

test('a link edge that arrives while polling is stopped neither starts a new round nor invalidates the one in flight', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  const lateLan = serverInfo('A', LAN);
  lateLan.currentGame = 7;
  const answer = deferred();
  f.polls.set(USB, 'refuse');
  f.polls.set(LAN, answer.promise);
  const polling = f.manager.refreshAllComputers(); // 离开列表页之前发出的那一轮：USB 已拒绝，在等局域网
  await settle();
  f.manager.stopPolling(); // 用户离开了列表页
  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 下线边沿：不在列表页，没有新一轮
  answer.resolve(lateLan);
  await polling;
  assert.equal(f.host().runningGameId, 7, 'no newer round will come along, so the result still in flight is written');
});

test('a round left over from before the page was left cannot overwrite the first round after coming back', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  const answer = deferred();
  f.polls.set(USB, 'refuse');
  f.polls.set(LAN, answer.promise);
  f.manager.refreshAllComputers(); // 离开页面前发出的那一轮，局域网迟迟不应答
  await settle();

  f.manager.stopPolling();
  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 不在页面时下线
  const fresh = serverInfo('A', LAN);
  fresh.currentGame = 2;
  f.polls.set(LAN, fresh);
  f.manager.startPolling(); // 回到列表页：首轮刷新由局域网胜出
  await settle();
  await settle();
  assert.equal(f.host().runningGameId, 2);

  const stale = serverInfo('A', LAN);
  stale.currentGame = 1;
  answer.resolve(stale); // 离开之前那一轮这时才应答
  await settle();
  await settle();
  await settle();
  assert.equal(f.host().runningGameId, 2, 'the leftover round gives way to the first round of the new polling session');
  f.manager.stopPolling();
});

test("a response from the host's cached USB address never lands in localAddress while the link state lags", async () => {
  const f = await fixture(); // 探测器还不知道链路已经恢复
  f.addComputer({ usbAddress: USB, address: USB });
  f.polls.set(USB, serverInfo('A', USB));
  await f.manager.refreshAllComputers();
  assert.equal(f.host().address, USB);
  assert.equal(f.host().localAddress, LAN, 'LocalIP reported over the USB NIC is not a LAN address');
});

test('adding a USB address by hand keeps the LAN address even if the link goes offline before the response', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer(); // 已保存的主机，USB 地址还没有缓存
  const usbAnswer = deferred();
  f.identify.set(USB, usbAnswer.promise);
  const adding = f.manager.addComputer(USB);
  await settle(); // 请求已发出，链路在等待期间下线
  f.held.delete(USB_GATEWAY);
  await f.monitor.probe();
  usbAnswer.resolve(serverInfo('A', USB));
  await adding;
  assert.equal(f.manager.computers.size, 1);
  assert.equal(f.host().usbAddress, USB);
  assert.equal(f.host().localAddress, LAN, 'the request went out over USB: its LocalIP must not replace the LAN address');
});

test('adding an address from a custom subnet by hand waits for the stored subnets to be read', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const CUSTOM = '10.77.0.5';
  f.prefs.set(KEY, '["10.77.0.0/24"]');
  f.addComputer(); // 已保存的主机
  f.stubScan([]);
  f.held.add('10.77.0.1'); // 链路在这个自定义网段上
  f.identify.set(CUSTOM, serverInfo('A', CUSTOM));
  const read = f.rawPrefs.get;
  let slow = true;
  const slowRead = deferred();
  f.rawPrefs.get = async (key, fallback) => {
    if (key === KEY && slow) {
      slow = false;
      return slowRead.promise; // 应用刚启动，自定义网段还没读进内存
    }
    return read(key, fallback);
  };
  const adding = f.manager.addComputer(CUSTOM);
  await settle();
  slowRead.resolve('["10.77.0.0/24"]'); // 读取这时才回来
  const added = await adding;
  assert.equal(added.usbAddress, CUSTOM, 'the address is recognised as a USB one and cached for the next time');
  assert.equal(added.localAddress, LAN, 'so the LocalIP of a USB-side response does not replace the LAN address');
});

test('adding a LAN address by hand is refused while the stored subnets cannot be read', async () => {
  const f = await fixture();
  const KEY = 'settings_usb_tether_subnets';
  const CUSTOM = '10.77.0.5';
  f.prefs.set(KEY, '["10.77.0.0/24"]');
  f.addComputer(); // 已保存的主机，Wi-Fi 地址是回退
  f.stubScan([]);
  f.held.add('10.77.0.1'); // 链路在这个自定义网段上，只是认不出来
  f.identify.set(CUSTOM, serverInfo('A', CUSTOM));
  const read = f.rawPrefs.get;
  f.rawPrefs.get = async (key, fallback) => {
    if (key === KEY) {
      throw new Error('preferences not ready'); // 读取失败：候选只剩内置网段，链路状态也不再更新
    }
    return read(key, fallback);
  };
  await assert.rejects(() => f.manager.addComputer(CUSTOM), /USB 网段设置还没读取成功/,
    'an address that may sit on a USB subnet is not added while the subnets cannot be read');
  f.identify.set('203.0.113.5', serverInfo('A', '203.0.113.5'));
  await assert.rejects(() => f.manager.addComputer('203.0.113.5'), /USB 网段设置还没读取成功/,
    'custom IPv4 subnets are not restricted to private ranges');
  assert.equal(f.host().localAddress, LAN, 'the LocalIP of a USB-side response never gets a chance to replace it');
  assert.equal(f.identifyRequests.length, 0, 'the host is not even asked');

  f.identify.set('pc.example.com', serverInfo('A', LAN));
  const added = await f.manager.addComputer('pc.example.com'); // 域名不可能是 USB 地址，不受影响
  assert.equal(added.manualAddress, 'pc.example.com');
});

test('a manual refresh polls every host once', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  f.pollRequests.length = 0;
  const result = await f.manager.refreshAllComputersWithUsbDiscovery();
  assert.equal(`${result.linkOnline}/${result.matched}`, 'true/0');
  assert.deepEqual([...f.pollRequests].sort(), [LAN, USB].sort(), 'one poll covering every candidate');
  assert.equal(f.host().address, USB);
  await settle();
  assert.equal(f.pollRequests.length, 2, 'no second poll follows the one started at the end of discovery');
});

test('a link edge during a subnet scan makes the new subnet get scanned too', async () => {
  const f = await fixture();
  f.addComputer();
  f.prefs.set('settings_usb_tether_subnets', '["10.1.0.0/24"]');
  f.held.add('10.1.0.1');
  const firstScan = deferred();
  const scanned = [];
  f.UsbHostScanner.scan = async subnet => {
    scanned.push(subnet);
    if (scanned.length === 1) {
      await firstScan.promise; // 第一个网段的扫描还没结束
    }
    return [];
  };
  await f.monitor.probe(); // 上线边沿：开始扫描 10.1.0.0/24
  assert.deepEqual(scanned, ['10.1.0.0/24']);

  f.held.delete('10.1.0.1');
  await f.monitor.probe(); // 掉线
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 在另一个网段上线：这次边沿触发的发现并入了进行中的扫描
  firstScan.resolve();
  await settle();
  await settle();
  await settle();
  assert.deepEqual(scanned, ['10.1.0.0/24', USB_SUBNET], 'the subnet that came online during the scan is not skipped');
  assert.equal(f.manager.usbDiscoveryFlight, null);
});

test('a discovery round overtaken by a link change commits nothing and starts no poll of its own', async () => {
  const NEW_SUBNET = '192.168.12.0/24';
  const NEW_USB = '192.168.12.5';
  const f = await fixture();
  f.prefs.set('settings_usb_tether_subnets', `["${NEW_SUBNET}"]`); // 两个网段都是候选，换网段后链路仍在线
  await usbOnline(f);
  f.addComputer();
  f.UsbHostScanner.scan = async subnet => (subnet === USB_SUBNET ? [USB] : [NEW_USB]);
  const answer = deferred();
  f.identify.set(USB, answer.promise); // 旧网段里的识别迟迟不返回
  f.identify.set(NEW_USB, serverInfo('A', NEW_USB));
  f.polls.set(NEW_USB, serverInfo('A', NEW_USB));
  f.pollRequests.length = 0;

  const discovering = f.manager.discoverUsbHosts();
  await settle();
  // 识别期间链路换了网段；这次边沿触发的发现并入了进行中的这一轮
  f.held.delete(USB_GATEWAY);
  f.held.add('192.168.12.1');
  await f.monitor.probe();
  answer.resolve(serverInfo('A', USB));
  await discovering;
  await settle();
  await settle();
  assert.equal(f.host().usbAddress, NEW_USB, 'only the address found in the current subnet is cached');
  assert.equal(f.pollRequests.includes(USB), false, 'the address from the old subnet is never polled');
  assert.equal(f.pollRequests.filter(address => address === LAN).length, 1,
    'the overtaken round starts no poll; only the rescan does');
  assert.equal(f.host().address, NEW_USB);
});

test('a discovery that started before the page was left does not commit after the link changed subnet', async () => {
  const f = await fixture();
  f.addComputer();
  f.stubScan([USB]);
  const answer = deferred();
  f.identify.set(USB, answer.promise);
  f.prefs.set('settings_usb_tether_subnets', '["10.1.0.0/24"]'); // 两个网段都是候选
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 在列表页上线，边沿触发发现
  await settle();
  const discovering = f.manager.discoverUsbHosts(); // 识别卡在半路
  await settle();

  f.manager.stopPolling(); // 用户离开列表页
  f.held.delete(USB_GATEWAY);
  f.held.add('10.1.0.1');
  await f.monitor.probe(); // 离开页面后链路换到另一个网段：边沿不递增代次
  assert.equal(f.monitor.getLinkState().online, true, 'the link is online on the other subnet, not merely offline');
  assert.equal(f.monitor.getLinkState().subnet, '10.1.0.0/24');
  await settle();
  answer.resolve(serverInfo('A', USB)); // 旧网段的识别这时才回来
  await discovering;
  await settle();
  assert.equal(f.manager.computers.get('A').usbAddress, undefined, 'the stale subnet result is not committed');
  assert.equal(f.saved.length, 0, 'nothing is saved for the stale result');
  assert.deepEqual(f.pollRequests, [], 'no poll is started while the page is hidden');
});

test('a discovery that outlives an offline-online round trip on the same subnet while the page is hidden does not commit', async () => {
  const f = await fixture();
  f.addComputer();
  f.stubScan([USB]);
  const answer = deferred();
  f.identify.set(USB, answer.promise);
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 在列表页上线，边沿触发发现
  await settle();
  const discovering = f.manager.discoverUsbHosts(); // 识别卡在半路
  await settle();

  f.manager.stopPolling(); // 用户离开列表页
  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 掉线
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 同一个网段又上线：代次和网段都回到了扫描开始时的样子
  answer.resolve(serverInfo('A', USB)); // 中间断过的那一次识别这时才回来
  await discovering;
  await settle();
  assert.equal(f.manager.computers.get('A').usbAddress, undefined,
    'an address found before the link dropped is not cached as if the link never dropped');
  assert.equal(f.saved.length, 0, 'nothing is saved for that round');
  assert.deepEqual(f.pollRequests, [], 'no poll is started while the page is hidden');
});

test('a discovery whose link drops while its result is being saved reports the link offline and keeps the save', async () => {
  const f = await fixture();
  f.addComputer();
  f.stubScan([USB]);
  f.identify.set(USB, serverInfo('A', USB));
  const saving = deferred();
  const persist = f.persistence.saveComputers;
  f.persistence.saveComputers = async computers => { await saving.promise; await persist(computers); }; // 保存迟迟不落盘
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 上线边沿触发发现
  assert.notEqual(f.manager.usbDiscoveryFlight, null, 'the discovery is still waiting for its save');
  const discovering = f.manager.discoverUsbHosts(); // 并入这一次
  await settle();

  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 等保存的时候链路断了
  saving.resolve();
  const result = await discovering;
  assert.equal(f.host().usbAddress, USB, 'the address found before the link dropped stays cached');
  assert.deepEqual(f.saved, [1]);
  assert.equal(result.linkOnline, false, 'the refresh prompt is told the link is no longer online');
  assert.equal(result.matched, 0);
});

test('a discovery whose link drops and comes back while its result is being saved does not report the old hit count', async () => {
  const f = await fixture();
  f.addComputer();
  f.stubScan([USB]);
  f.identify.set(USB, serverInfo('A', USB));
  const saving = deferred();
  const persist = f.persistence.saveComputers;
  f.persistence.saveComputers = async computers => { await saving.promise; await persist(computers); }; // 保存迟迟不落盘
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 上线边沿触发发现
  assert.notEqual(f.manager.usbDiscoveryFlight, null, 'the discovery is still waiting for its save');
  const discovering = f.manager.discoverUsbHosts(); // 并入这一次
  await settle();

  f.manager.stopPolling(); // 等保存的时候离开列表页：之后的边沿不再递增代次，外层不会补扫
  f.held.delete(USB_GATEWAY);
  await f.monitor.probe(); // 掉线
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 同一个网段又上线：代次和网段都回到了扫描开始时的样子
  saving.resolve();
  const result = await discovering;
  assert.equal(f.host().usbAddress, USB, 'the address found before the link dropped stays cached');
  assert.deepEqual(f.saved, [1]);
  assert.equal(result.linkOnline, true, 'the refresh prompt is told the link is online');
  assert.equal(result.matched, 0, 'the hit count of a round that outlived a link edge is not reported');
  assert.deepEqual(f.pollRequests, [], 'no poll is started while the page is hidden');
});

test('a host that answers on two scan addresses is found once, at the first address scanned', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer();
  const OTHER_USB = '192.168.11.9';
  f.stubScan([USB, OTHER_USB]); // 命中按地址升序返回
  f.identify.set(USB, serverInfo('A', USB));
  f.identify.set(OTHER_USB, serverInfo('A', OTHER_USB)); // 同一台主机在第二个地址上也应答
  const result = await f.manager.refreshAllComputersWithUsbDiscovery();
  assert.deepEqual(f.identifyRequests, [USB, OTHER_USB]);
  assert.equal(result.matched, 1, 'one host answering on two addresses is not reported as two');
  assert.equal(f.host().usbAddress, USB, 'the first address in scan order is the one kept');
});

test('USB identification builds its client with the app context and without a server certificate', async () => {
  const f = await fixture();
  f.addComputer();
  f.stubScan([USB]);
  f.identify.set(USB, serverInfo('A', USB));
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 上线边沿触发发现
  await settle();
  const context = f.manager.context;
  assert.ok(context, 'the manager holds the app context');
  const identifyClient = f.httpClients.find(entry => entry.kind === 'identify' && entry.address === USB);
  assert.equal(identifyClient.serverCert, null, 'identification still goes over HTTP');
  assert.equal(identifyClient.context, context,
    'without the context the client cannot read unique_id.txt and caches a random id for the rest of the run');
});

test('a discovery that commits while a backup import is replacing the host table cannot write the old table back', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer();
  let stored = ['A']; // 存储里的主机表只记 UUID
  f.persistence.saveComputers = async computers => { stored = Array.from(computers.keys()); };
  const swapped = deferred();
  f.persistence.loadComputers = async () => {
    await swapped.promise; // 内存换表还没完成
    return new Map([['B', f.newComputer({ uuid: 'B', name: 'PC-B' })]]);
  };
  f.stubScan([USB]);
  const answer = deferred();
  f.identify.set(USB, answer.promise);

  const discovering = f.manager.discoverUsbHosts(); // USB 发现还在识别
  await settle();
  const importing = f.manager.withHostTableReplaced(async () => {
    stored = ['B']; // 导入把主机 B 写进了存储
    await f.manager.reloadFromPersistence();
    return 1;
  });
  answer.resolve(serverInfo('A', USB)); // 旧表里还能找到主机 A
  await discovering;
  assert.deepEqual(stored, ['B'], 'the old table is not written back over the imported one');
  assert.equal(f.manager.computers.has('A'), true, 'the in-memory table has not been swapped yet');

  swapped.resolve();
  await importing;
  assert.equal(f.manager.computers.has('A'), false);
  assert.equal(f.manager.computers.has('B'), true);
  await f.manager.saveComputers();
  assert.deepEqual(stored, ['B'], 'saves resume with the imported table once the swap is done');
});

test('saves resume after a host table replacement that failed', async () => {
  const f = await fixture();
  f.addComputer();
  let stored = null;
  f.persistence.saveComputers = async computers => { stored = Array.from(computers.keys()); };
  await assert.rejects(() => f.manager.withHostTableReplaced(async () => {
    throw new Error('import failed');
  }), /import failed/);
  await f.manager.saveComputers();
  assert.deepEqual(stored, ['A']);
});

test('the import waits for a host table save that started before it', async () => {
  const f = await fixture();
  await f.addComputer();
  const saveGate = deferred();
  const baseSave = f.persistence.saveComputers;
  let gated = true;
  f.persistence.saveComputers = async computers => {
    if (gated) {
      await saveGate.promise; // 这次保存卡在写入上
    }
    return baseSave(computers);
  };
  const saving = f.manager.saveComputers(); // 换表前已经开始的保存
  await settle();
  let imported = false;
  const importing = f.manager.withHostTableReplaced(async () => {
    imported = true;
    return 1;
  });
  await settle();
  assert.equal(imported, false, 'the import waits for the save that is still writing');
  saveGate.resolve();
  gated = false;
  await saving;
  await importing;
  assert.equal(imported, true);
});

test('overlapping host table replacements run one after the other, so the second import is not overwritten', async () => {
  const f = await fixture();
  let stored = ['initial'];
  const order = [];
  f.persistence.saveComputers = async computers => {
    stored = Array.from(computers.keys());
    order.push('save');
  };
  f.persistence.loadComputers = async () => new Map(stored.map(uuid => [uuid, f.newComputer({ uuid })]));
  const firstRelease = deferred();
  const secondRelease = deferred();
  const first = f.manager.withHostTableReplaced(async () => {
    order.push('first start');
    stored = ['A']; // 第一次导入写入存储
    await f.manager.reloadFromPersistence();
    await firstRelease.promise; // 它的换表还没结束
    return 1;
  });
  await settle();
  const second = f.manager.withHostTableReplaced(async () => {
    order.push('second start');
    stored = ['B']; // 第二次导入写入存储
    await secondRelease.promise; // 还没重新加载到内存
    await f.manager.reloadFromPersistence();
    return 2;
  });
  await settle();
  assert.deepEqual(order, ['first start'], 'the second replacement does not start while the first is still running');

  await f.manager.saveComputers(); // 第一次导入进行期间
  assert.deepEqual(stored, ['A']);
  firstRelease.resolve();
  await first;
  await f.manager.saveComputers(); // 两次换表的交接处：保存不恢复
  assert.equal(order.includes('save'), false, 'saves stay off from one replacement to the next');
  await settle(); // 第二次导入：已写入存储，还没重新加载
  assert.deepEqual(order, ['first start', 'second start']);
  assert.deepEqual(stored, ['B']);
  await f.manager.saveComputers(); // 第二次导入进行期间：第一次已经结束，保存仍然跳过
  assert.deepEqual(stored, ['B'], 'the table the first import left in memory is not written over the second');
  assert.deepEqual(order, ['first start', 'second start']);

  secondRelease.resolve();
  assert.equal(await second, 2);
  assert.deepEqual([...f.manager.computers.keys()], ['B']);
  await f.manager.saveComputers();
  assert.deepEqual(order, ['first start', 'second start', 'save'], 'saves resume once all replacements are done');
  assert.deepEqual(stored, ['B']);
});

test('a failed host table replacement neither blocks the one queued behind it nor poisons the queue', async () => {
  const f = await fixture();
  const failing = f.manager.withHostTableReplaced(async () => { throw new Error('import failed'); });
  const following = f.manager.withHostTableReplaced(async () => 2);
  await assert.rejects(failing, /import failed/);
  assert.equal(await following, 2);
  assert.equal(await f.manager.withHostTableReplaced(async () => 3), 3, 'the queue keeps working afterwards');
});

test('a host table replacement holds saves off from the moment it is called until it is done', async () => {
  const f = await fixture();
  f.addComputer();
  let stored = null;
  f.persistence.saveComputers = async computers => { stored = Array.from(computers.keys()); };
  const importing = f.manager.withHostTableReplaced(async () => 1); // 已登记、还没开始
  await f.manager.saveComputers();
  assert.equal(stored, null, 'a save issued after the import was queued, before it starts, is skipped too');
  assert.equal(await importing, 1);
  await f.manager.saveComputers();
  assert.deepEqual(stored, ['A'], 'saves resume once the replacement is done');
});

test('a backup restore in the middle of USB discovery keeps the addresses identified before it', async () => {
  const f = await fixture();
  const OTHER_USB = '192.168.11.4';
  const hostB = { uuid: 'B', name: 'PC-B', address: '192.168.2.21', localAddress: '192.168.2.21' };
  f.addComputer();
  f.addComputer(hostB);
  f.stubScan([USB, OTHER_USB]);
  const firstAnswer = deferred();
  const secondAnswer = deferred();
  f.identify.set(USB, firstAnswer.promise);
  f.identify.set(OTHER_USB, secondAnswer.promise);

  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 上线边沿：开始发现
  const discovering = f.manager.discoverUsbHosts(); // 与边沿触发的那一次合并
  await settle();
  assert.deepEqual(f.identifyRequests, [USB]);
  firstAnswer.resolve(serverInfo('A', USB));
  await settle();
  assert.deepEqual(f.identifyRequests, [USB, OTHER_USB]);

  // 第二台还在识别时，备份恢复把整张主机表换成了从持久化重新加载的对象
  f.persistence.loadComputers = async () => new Map([
    ['A', f.newComputer()], ['B', f.newComputer(hostB)]
  ]);
  await f.manager.reloadFromPersistence();
  secondAnswer.resolve(serverInfo('B', OTHER_USB));
  const result = await discovering;
  await settle();
  assert.equal(`${result.linkOnline}/${result.matched}`, 'true/2');
  assert.equal(f.manager.computers.get('A').usbAddress, USB, 'the address found before the restore is not lost');
  assert.equal(f.manager.computers.get('B').usbAddress, OTHER_USB);
  assert.equal(f.saved.length, 1, 'the current list is saved once');
});

test('a host that a backup restore removed during USB discovery is no longer counted as found', async () => {
  const f = await fixture();
  const OTHER_USB = '192.168.11.4';
  const hostB = { uuid: 'B', name: 'PC-B', address: '192.168.2.21', localAddress: '192.168.2.21' };
  f.addComputer();
  f.addComputer(hostB);
  f.stubScan([USB, OTHER_USB]);
  const firstAnswer = deferred();
  const secondAnswer = deferred();
  f.identify.set(USB, firstAnswer.promise);
  f.identify.set(OTHER_USB, secondAnswer.promise);

  f.held.add(USB_GATEWAY);
  await f.monitor.probe();
  const discovering = f.manager.discoverUsbHosts();
  await settle();
  firstAnswer.resolve(serverInfo('A', USB)); // A 在恢复之前就被认了出来
  await settle();
  assert.deepEqual(f.identifyRequests, [USB, OTHER_USB]);

  f.persistence.loadComputers = async () => new Map([['B', f.newComputer(hostB)]]); // 恢复后的列表里没有 A
  await f.manager.reloadFromPersistence();
  secondAnswer.resolve(serverInfo('B', OTHER_USB));
  const result = await discovering;
  await settle();
  assert.equal(`${result.linkOnline}/${result.matched}`, 'true/1',
    'a host that is no longer saved is not reported as found on the USB link');
  assert.equal(f.manager.computers.has('A'), false);
  assert.equal(f.manager.computers.get('B').usbAddress, OTHER_USB);
});

test('mDNS reports never move a USB address into localAddress', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB, address: USB, localAddress: '192.168.2.19' });
  f.polls.set(USB, serverInfo('A', USB));
  await f.manager.handleDiscoveredComputer({ name: 'PC-A', address: USB, port: 47989 });
  await settle();
  assert.equal(f.host().localAddress, '192.168.2.19', 'the Wi-Fi fallback survives an mDNS report carrying the USB address');
  assert.equal(f.host().address, USB);
});

test('a host added by its USB address alone gets its Wi-Fi address from a later mDNS report', async () => {
  const f = await usbOnline(await fixture());
  f.identify.set(USB, serverInfo('A', USB));
  const added = await f.manager.addComputer(USB);
  assert.equal(added.usbAddress, USB, 'the USB address is cached for the next time the link is used');
  assert.equal(added.localAddress, USB, 'with no LAN address known yet the entry keeps its conventional fallback');

  f.identify.set(LAN, serverInfo('A', LAN));
  await f.manager.handleDiscoveredComputer({ name: 'PC-A', address: LAN, port: 47989 });
  await settle();
  assert.equal(f.manager.computers.size, 1);
  assert.equal(f.host().localAddress, LAN, 'the Wi-Fi address arrives later without being overridden by the USB side');
  f.held.delete(USB_GATEWAY);
  f.polls.set(LAN, serverInfo('A', LAN));
  f.polls.delete(USB);
  await f.monitor.probe();
  await settle();
  assert.equal(f.host().address, LAN, 'tethering off falls back to the Wi-Fi address learned from mDNS');
});

test('leaving the page before the entry probe returns starts no USB discovery', async () => {
  const f = await fixture();
  f.addComputer();
  let scans = 0;
  f.UsbHostScanner.scan = async () => { scans++; return []; };
  const gate = deferred();
  f.bindGates.push(gate.promise);
  f.held.add(USB_GATEWAY);

  f.manager.stopPolling(); // 夹具默认视为正在轮询，这里从进入页面开始走真实流程
  f.manager.startPolling();
  f.manager.stopPolling();
  gate.resolve();
  await settle();
  await settle();
  assert.equal(f.manager.isUsbLinkOnline(), true, 'the probe itself still completes');
  assert.equal(scans, 0);

  f.manager.startPolling();
  await settle();
  await settle();
  assert.equal(scans, 1, 'the page is open: the link that was already up gets its one discovery');
});

test('link offline: the USB address is not a candidate and polling matches a host that never used USB', async () => {
  const f = await fixture();
  f.addComputer({ usbAddress: USB });
  f.polls.set(LAN, serverInfo('A', LAN));
  await f.monitor.probe();
  assert.equal(f.manager.isUsbLinkOnline(), false);
  await f.manager.refreshAllComputers();
  assert.equal(f.host().address, LAN);
  assert.deepEqual(f.pollRequests, [LAN], 'only the LAN address is polled');
  const plain = { ...f.host(), usbAddress: undefined };
  assert.equal(f.policy.collectKnownAddresses(f.host()).join(), f.policy.collectKnownAddresses(plain).join(),
    'candidate order and contents are unchanged for the offline case');
  assert.equal(f.model.isUsbActiveConnection(f.host(), true), false);
});

test('link edges switch the active address without waiting for the next poll', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  await f.manager.refreshAllComputers();
  await settle();
  assert.equal(f.host().address, USB);

  f.held.delete(USB_GATEWAY);
  f.polls.delete(USB); // 共享网络关闭后 USB 地址不再可达
  await f.monitor.probe();
  await settle();
  assert.equal(f.host().address, LAN, 'tethering off falls back to Wi-Fi at once');

  f.stubScan([USB]);
  f.identify.set(USB, serverInfo('A', USB));
  f.polls.set(USB, serverInfo('A', USB));
  f.held.add(USB_GATEWAY);
  await f.monitor.probe();
  await f.manager.discoverUsbHosts();
  await settle();
  await settle();
  assert.equal(f.host().address, USB, 'tethering on wins USB back after discovery');
});

test('mDNS re-discovery does not displace the USB active address', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB });
  await f.manager.refreshAllComputers();
  await settle();
  assert.equal(f.host().address, USB);

  f.pollRequests.length = 0;
  await f.manager.handleDiscoveredComputer({ name: 'PC-A', address: LAN, port: 47989 });
  await settle();
  assert.equal(f.host().address, USB, 'the mDNS LAN address must not become the active address');
  assert.deepEqual([...f.pollRequests].sort(), [LAN, USB].sort(), 'verification races every known address');

  const offline = await fixture();
  offline.addComputer({ usbAddress: USB, address: USB });
  offline.polls.set(LAN, serverInfo('A', LAN));
  await offline.manager.handleDiscoveredComputer({ name: 'PC-A', address: LAN, port: 47989 });
  assert.deepEqual(offline.pollRequests, [LAN], 'without a live link the mDNS quick verification is unchanged');
  assert.equal(offline.host().address, LAN);

  offline.polls.set(LAN, 'refuse');
  offline.pollRequests.length = 0;
  await offline.manager.handleDiscoveredComputer({ name: 'PC-A', address: LAN, port: 47989 });
  assert.equal(offline.pollRequests.length, 2, 'a failed quick verification still falls back to a full poll');
  assert.equal(offline.manager.offlineCount.get('A'), 1);
});

test('an mDNS verification that left while USB was offline does not write Wi-Fi back once USB is online', async () => {
  const f = await fixture(); // 链路离线
  f.stubScan([USB]);
  f.identify.set(USB, serverInfo('A', USB));
  f.addComputer({ usbAddress: USB, address: LAN });
  const answer = deferred();
  f.polls.set(LAN, answer.promise);
  const verifying = f.manager.handleDiscoveredComputer({ name: 'PC-A', address: LAN, port: 47989 }); // Wi-Fi 单地址验证
  await settle();
  assert.deepEqual(f.pollRequests, [LAN]);

  f.polls.set(USB, serverInfo('A', USB));
  f.held.add(USB_GATEWAY);
  await f.monitor.probe(); // 验证还在途时 USB 上线，随后的轮询由 USB 胜出
  await settle();
  await settle();
  await settle();
  assert.equal(f.host().address, USB);

  answer.resolve(serverInfo('A', LAN)); // 迟到的验证应答
  await verifying;
  await settle();
  assert.equal(f.host().address, USB,
    'a single-address answer that left before USB came online does not move the active address back to Wi-Fi');
});

test('discovery is skipped without saved hosts and survives a failing scan', async () => {
  const f = await fixture();
  let scans = 0;
  f.UsbHostScanner.scan = async () => { scans++; throw new Error('scan failed'); };
  f.held.add(USB_GATEWAY);
  await f.monitor.probe();
  assert.equal((await f.manager.discoverUsbHosts()).matched, 0);
  await settle();
  assert.equal(scans, 0, 'nothing can match, so the subnet is not scanned');

  f.addComputer();
  f.polls.set(LAN, serverInfo('A', LAN));
  const result = await f.manager.refreshAllComputersWithUsbDiscovery();
  assert.equal(`${result.linkOnline}/${result.matched}`, 'true/0');
  assert.equal(scans, 1);
  assert.equal(f.manager.usbDiscoveryFlight, null, 'a failed scan does not block later discoveries');
  assert.equal(f.host().address, LAN, 'hosts are still polled after a failed scan');
});

test('without USB the race keeps its historical behaviour between LAN and domain answers', async () => {
  const f = await fixture();
  const DOMAIN = 'pc.example.com';
  f.addComputer({ manualAddress: DOMAIN });
  f.polls.set(DOMAIN, serverInfo('A', LAN));
  const lanAnswer = deferred();
  f.polls.set(LAN, lanAnswer.promise);

  // 域名先应答：结果暂存，等待局域网
  let done = false;
  const polling = f.manager.refreshAllComputers().then(() => { done = true; });
  await settle();
  assert.equal(done, false);
  assert.equal(f.clock.timeouts.size, 1);
  lanAnswer.resolve(serverInfo('A', LAN));
  await polling;
  assert.equal(f.host().address, LAN, 'the LAN answer replaces the held domain result without waiting');
  assert.equal(f.clock.timeouts.size, 0);

  // 局域网始终不应答：等待到期后使用域名结果
  f.polls.set(LAN, new Promise(() => {}));
  const waiting = f.manager.refreshAllComputers();
  await settle();
  assert.equal(f.host().address, LAN, 'the previous winner stays active while the poll is pending');
  f.clock.fireAll();
  await waiting;
  assert.equal(f.host().address, DOMAIN);
  assert.equal(f.host().localAddress, LAN);
});

test('an mDNS address merged into an existing host is followed by a race while USB is live', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB, localAddress: '192.168.2.19' });
  f.identify.set('192.168.2.21', serverInfo('A', '192.168.2.21'));
  f.polls.set('192.168.2.21', serverInfo('A', '192.168.2.21'));
  await f.manager.handleDiscoveredComputer({ name: 'PC-A', address: '192.168.2.21', port: 47989 });
  await settle();
  assert.equal(f.host().address, USB);
  assert.equal(f.host().localAddress, '192.168.2.21', 'the Wi-Fi fallback follows the new LAN address');
});

test('an mDNS report from a new LAN address leaves the USB active address alone until the race has picked a winner', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB, address: USB, localAddress: '192.168.2.19' });
  const NEW_LAN = '192.168.2.21';
  // 主机自报的 LocalIP 是它另一块网卡：只有 mDNS 带来的这个地址刚刚应答过
  f.identify.set(NEW_LAN, { ...serverInfo('A', '192.168.3.30') });
  const usbAnswer = deferred();
  f.polls.set(USB, usbAnswer.promise); // 全地址竞速的 USB 应答迟迟不到
  f.polls.set(NEW_LAN, serverInfo('A', NEW_LAN));
  f.pollRequests.length = 0;
  const handling = f.manager.handleDiscoveredComputer({ name: 'PC-A', address: NEW_LAN, port: 47989 });
  await settle();
  assert.equal(f.host().localAddress, NEW_LAN, 'the LAN address that just answered is recorded as the fallback');
  assert.ok(f.pollRequests.includes(NEW_LAN), 'and takes part in the race');
  assert.equal(f.host().address, USB, 'the active address stays on USB while the race is still running');
  usbAnswer.resolve(serverInfo('A', USB));
  await handling;
  assert.equal(f.host().address, USB);

  const lanRace = await usbOnline(await fixture());
  lanRace.addComputer({ usbAddress: USB, address: USB, localAddress: '192.168.2.19' });
  lanRace.polls.delete(LAN);
  lanRace.polls.set(USB, 'refuse');
  lanRace.polls.set(NEW_LAN, serverInfo('A', NEW_LAN));
  lanRace.identify.set(NEW_LAN, serverInfo('A', NEW_LAN));
  await lanRace.manager.handleDiscoveredComputer({ name: 'PC-A', address: NEW_LAN, port: 47989 });
  await settle();
  assert.equal(lanRace.host().address, NEW_LAN, 'once the race picks Wi-Fi the active address follows as before');

  const ipv6 = await usbOnline(await fixture());
  ipv6.addComputer({ usbAddress: USB, address: USB, localAddress: '192.168.2.19' });
  const V6 = 'fe80::1a2b:3c4d:5e6f';
  ipv6.identify.set(V6, serverInfo('A', '192.168.3.30'));
  ipv6.polls.set(V6, 'refuse');
  ipv6.polls.set(USB, 'refuse');
  ipv6.polls.delete(LAN);
  await ipv6.manager.handleDiscoveredComputer({ name: 'PC-A', address: V6, port: 47989 });
  await settle();
  assert.equal(ipv6.host().ipv6Address, V6, 'an IPv6 literal from mDNS is kept as its own candidate');
  assert.equal(ipv6.host().localAddress, '192.168.3.30',
    'the IPv4 fallback still comes from what the server reports, never from the IPv6 literal');
});

test('re-adding a host by its LAN address while its USB race is active keeps USB until the race has decided', async () => {
  const f = await usbOnline(await fixture());
  f.addComputer({ usbAddress: USB, address: USB, localAddress: '192.168.2.19' });
  const NEW_LAN = '192.168.2.21';
  f.identify.set(NEW_LAN, serverInfo('A', NEW_LAN));
  const usbAnswer = deferred();
  f.polls.set(USB, usbAnswer.promise); // 竞速的 USB 应答迟迟不到
  f.pollRequests.length = 0;
  const adding = f.manager.addComputer(NEW_LAN);
  await settle();
  assert.equal(f.host().address, USB, 'the active address stays on USB while the race is still running');
  assert.equal(f.host().localAddress, NEW_LAN, 'the address that was just added is recorded as the fallback');
  usbAnswer.resolve(serverInfo('A', USB));
  assert.equal((await adding).address, USB);
  assert.deepEqual([...f.pollRequests].sort(), [NEW_LAN, USB].sort(), 'a race runs right after adding');

  const lanWins = await usbOnline(await fixture());
  lanWins.addComputer({ usbAddress: USB, address: USB, localAddress: '192.168.2.19' });
  lanWins.polls.set(USB, 'refuse');
  lanWins.polls.delete(LAN);
  lanWins.polls.set(NEW_LAN, serverInfo('A', NEW_LAN));
  lanWins.identify.set(NEW_LAN, serverInfo('A', NEW_LAN));
  assert.equal((await lanWins.manager.addComputer(NEW_LAN)).address, NEW_LAN,
    'when USB does not answer the race, the active address follows the LAN address that was added');
});

test('re-adding a LAN address keeps the previously saved manual endpoint port', async () => {
  const f = await fixture();
  const OLD_MANUAL = 'remote.example.com';
  const NEW_LAN = '192.168.2.21';
  f.addComputer({ address: OLD_MANUAL, manualAddress: OLD_MANUAL, localAddress: '192.168.2.19', httpPort: 48000 });
  f.identify.set(NEW_LAN, serverInfo('A', ''));

  const result = await f.manager.addComputer(`${NEW_LAN}:47989`);

  assert.equal(result.localAddress, NEW_LAN, 'the verified LAN endpoint becomes the fallback');
  assert.equal(result.manualAddress, `${OLD_MANUAL}:48000`,
    'the preserved manual endpoint retains the port it was originally using');
  assert.equal(result.httpPort, 47989, 'the new LAN endpoint keeps its own port');
});

test('re-adding a LAN address records it even when Sunshine omits LocalIP', async () => {
  const f = await fixture();
  const OLD_LAN = '192.168.2.19';
  const NEW_LAN = '192.168.2.21';
  f.addComputer({ address: OLD_LAN, localAddress: OLD_LAN });
  f.identify.set(NEW_LAN, serverInfo('A', ''));

  const result = await f.manager.addComputer(NEW_LAN);

  assert.equal(result.localAddress, NEW_LAN,
    'the explicitly verified LAN endpoint remains available as the fallback');
});

test('re-adding a host by a domain, a public address or a loopback address while its USB race is active leaves the LAN fallback alone', async () => {
  for (const BY of ['pc.example.com', '203.0.113.7', '127.0.0.1']) {
    const f = await usbOnline(await fixture());
    f.addComputer({ usbAddress: USB, address: USB, localAddress: '192.168.2.19' });
    f.identify.set(BY, serverInfo('A', LAN)); // 主机自报的 Wi-Fi 地址换成了 LAN
    const usbAnswer = deferred();
    f.polls.set(USB, usbAnswer.promise); // 竞速的 USB 应答迟迟不到
    const adding = f.manager.addComputer(BY);
    await settle();
    assert.equal(f.host().address, USB, `${BY}: the active address stays on USB while the race is still running`);
    assert.equal(f.host().localAddress, LAN, `${BY}: the fallback is the Wi-Fi address the host reported`);
    usbAnswer.resolve(serverInfo('A', USB));
    assert.equal((await adding).address, USB);
    assert.equal(f.host().localAddress, LAN, `${BY}: the fallback is unchanged after the race`);
    assert.equal(f.host().manualAddress, BY, `${BY}: what was typed is kept as the manual address`);
  }
});

test('the low-frequency link recheck runs only while USB is relevant', async () => {
  const f = await fixture();
  f.addComputer();
  f.polls.set(LAN, serverInfo('A', LAN));
  await f.manager.refreshAllComputers();
  assert.equal(f.clock.intervals.size, 0, 'no probe overhead for hosts that never used USB');

  f.host().usbAddress = USB;
  await f.manager.refreshAllComputers();
  assert.equal(f.clock.intervals.size, 1, 'a saved USB address keeps watching for tethering to come back');

  f.polls.set(USB, serverInfo('A', USB));
  f.held.add(USB_GATEWAY);
  await f.manager.refreshAllComputersWithUsbDiscovery();
  assert.equal(f.clock.intervals.size, 1);

  f.manager.stopPolling();
  assert.equal(f.clock.intervals.size, 0, 'leaving the page stops the recheck');
});

test('a lock on another address keeps the poll winner but the connection no longer counts as USB', async () => {
  const f = await fixture();
  const pc = f.addComputer({ address: USB, usbAddress: USB, preferredAddress: LAN });
  assert.equal(f.model.isUsbActiveConnection(pc, true), false);
  assert.equal(f.model.selectBestAddress(pc), LAN, 'the lock decides the actual connection target');
  pc.preferredAddress = `${USB}:47989`;
  assert.equal(f.model.isUsbActiveConnection(pc, true), true);
  assert.equal(f.model.isUsbActiveConnection({ ...pc, usbAddress: undefined }, true), false);
  assert.equal(f.model.isUsbActiveConnection(pc, false), false);
});
