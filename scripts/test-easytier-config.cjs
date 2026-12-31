const assert = require('node:assert/strict');
const { test } = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { loadArkTsModule, stripTypes } = require('./test-helpers/load-arkts.cjs');

const { enrollmentApproval } = loadArkTsModule('entry/src/main/ets/viewmodel/EnrollmentApproval.ets',
  {}, ['enrollmentApproval']);

const bindings = {
  CryptoUtil: {
    hexToBytes: (hex) => {
      const bytes = new Uint8Array(hex.length / 2);
      for (let i = 0; i < bytes.length; i++) {
        bytes[i] = parseInt(hex.slice(i * 2, i * 2 + 2), 16);
      }
      return bytes;
    }
  },
  Logger: { warn: () => {}, error: () => {}, info: () => {} }
};

const {
  validateEasyTierConfiguration,
  trustedHostsJson,
  renderEasyTierConfig,
  instanceName
} = loadArkTsModule(
  'entry/src/main/ets/service/easytier/EasyTierConfig.ets',
  bindings,
  ['validateEasyTierConfiguration', 'trustedHostsJson', 'renderEasyTierConfig', 'instanceName']
);

const HOST_KEY = '11'.repeat(32);
const CLIENT_KEY = '22'.repeat(32);

function directService(overrides = {}) {
  const { EasyTierDirectService } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierDirectService.ets', {
      ...bindings, instanceName, EASYTIER_LOOPBACK: '127.0.0.3', EASYTIER_HTTPS_OFFSET: -5, ...overrides
    }, ['EasyTierDirectService']);
  EasyTierDirectService.isFeatureEnabled = async () => true;
  return EasyTierDirectService.getInstance();
}

function loadPcActions(overrides) {
  const { PcListActions } = loadArkTsModule('entry/src/main/ets/viewmodel/PcListActions.ets', {
    enrollmentApproval,
    PairState: { PAIRED: 'paired' },
    ComputerManager: { getInstance: () => ({ getComputer: uuid => ({ uuid }) }) },
    UI: { get: () => ({
      getHostContext: () => ({}),
      getPromptAction: () => ({
        showDialog: async config => {
          const dialog = { config, close() { closed.push(dialog); } };
          opened.push(dialog);
          return { index: 1 };
        }
      })
    }) },
    ...overrides
  }, ['PcListActions']);
  return PcListActions;
}

function validConfig() {
  return {
    networkName: 'moonlight-test',
    hostPublicKeyHex: HOST_KEY,
    hostVirtualIpv4: '10.127.0.1',
    clientVirtualIpv4: '10.127.0.2',
    discoveryPeer: 'udp://192.0.2.10:11010',
    httpPort: 47989,
    discoveryBackupPeers: []
  };
}

function record() {
  return {
    hostUuid: '12345678-1234-1234-1234-123456789abc',
    hostCertSha256: 'aa'.repeat(32),
    clientCertSha256: 'bb'.repeat(32),
    clientPublicKeyHex: CLIENT_KEY,
    devicePrivateKeyHex: '33'.repeat(32),
    configuration: validConfig()
  };
}

test('validates the Sunshine configuration contract', () => {
  assert.equal(validateEasyTierConfiguration(validConfig()), true);
  const differentSubnet = validConfig();
  differentSubnet.clientVirtualIpv4 = '10.128.0.2';
  assert.equal(validateEasyTierConfiguration(differentSubnet), false);
  const sameAddress = validConfig();
  sameAddress.clientVirtualIpv4 = sameAddress.hostVirtualIpv4;
  assert.equal(validateEasyTierConfiguration(sameAddress), false);
  const badPort = validConfig();
  badPort.httpPort = 65515;
  assert.equal(validateEasyTierConfiguration(badPort), false);
  const badPeer = validConfig();
  badPeer.discoveryPeer = 'tcp://192.0.2.10:11010';
  assert.equal(validateEasyTierConfiguration(badPeer), true);
  badPeer.discoveryPeer = 'http://192.0.2.10:11010';
  assert.equal(validateEasyTierConfiguration(badPeer), false);
  const badKey = validConfig();
  badKey.hostPublicKeyHex = '00'.repeat(32);
  assert.equal(validateEasyTierConfiguration(badKey), false);
});

test('trust file is keyed by host public key and forbids relay', () => {
  const parsed = JSON.parse(trustedHostsJson(HOST_KEY));
  const entry = parsed[HOST_KEY];
  assert.ok(entry);
  assert.equal(entry.allow_relay, false);
  assert.equal(entry.reusable, true);
  assert.deepEqual(entry.groups, []);
  assert.match(entry.pubkey, /^[A-Za-z0-9+/]{43}=$/);
});

test('renders the strict no-tun port-forward configuration', () => {
  const toml = renderEasyTierConfig(instanceName(record().hostUuid), record(),
    record().devicePrivateKeyHex, '/data/storage/el2/base/haps/entry/files/hosts.json');
  assert.match(toml, /instance_name = "ml-direct-/);
  assert.match(toml, /ipv4 = "10\.127\.0\.2\/24"/);
  assert.match(toml, /network_name = "moonlight-test"/);
  assert.match(toml, /no_tun = true/);
  assert.match(toml, /p2p_only = true/);
  assert.match(toml, /enable_encryption = true/);
  assert.match(toml, /disable_relay_data = true/);
  assert.match(toml, /require_v1 = true/);
  assert.match(toml, /expected_peer_keys = \["0:1111/);
  // HTTPS 47984, HTTP 47989, RTSP 48010 and the four UDP stream ports.
  const forwards = toml.split('[[port_forward]]').slice(1);
  assert.equal(forwards.length, 7);
  for (const port of [47984, 47989, 48010, 47998, 47999, 48000, 48001]) {
    const proto = [47984, 47989, 48010].includes(port) ? 'tcp' : 'udp';
    const block = forwards.find(item => item.includes(`bind_addr = "127.0.0.3:${port}"`));
    assert.ok(block?.includes(`proto = "${proto}"`), `${proto}:${port}`);
    assert.ok(block.includes(`dst_addr = "10.127.0.1:${port}"`));
  }
  assert.match(toml, /uri = "udp:\/\/192\.0\.2\.10:11010"/);
});

test('instance names are stable and EasyTier-safe', () => {
  assert.equal(instanceName('12345678-1234-1234-1234-123456789ABC'),
    'ml-direct-12345678123412341234123456789abc');
  assert.equal(instanceName(''), 'ml-direct-host');
});

test('temporary and permanent tunnels only retry a binding failure after releasing the instance', async () => {
  const service = directService();
  for (const computer of [null, { uuid: 'pc' }]) {
    const addresses = [];
    let failure = 'EADDRNOTAVAIL';
    service.startInstance = async (record, target, context, instance, path, loopback) => {
      assert.equal(target, computer);
      addresses.push(loopback);
      if (loopback === '127.0.0.3') throw new Error(failure);
      return 'connected';
    };
    const open = () => service.startWithLoopbackFallback(record(), computer, {}, 'instance', '/test', () => {});
    assert.equal(await open(), 'connected');
    assert.deepEqual(addresses.splice(0), ['127.0.0.3', '127.0.0.1']);
    service.active = { state: 'retired' };
    await assert.rejects(open(), /EADDRNOTAVAIL/);
    assert.deepEqual(addresses.splice(0), ['127.0.0.3']);
    service.active = null;
    failure = 'TLS mismatch';
    await assert.rejects(open(), /TLS mismatch/);
    assert.deepEqual(addresses, ['127.0.0.3']);
  }
});

test('a stale TLS result and an old lease cannot tear down a newer tunnel', async () => {
  const removed = [];
  const service = directService({
    EasyTierEnrollmentStore: { readClientCertPem: () => '', getActiveRecord: record },
    ComputerManager: { getInstance: () => ({ setDirectRoute() {}, clearDirectRoute() {} }) },
    renderEasyTierConfig: () => '', writeTrustedHosts() {},
    EasyTierBridge: {
      available: () => true, parseConfig: () => 0, runInstance: () => 0,
      deleteInstance: name => { removed.push(name); return 0; }
    }
  });
  let start, finish;
  const started = new Promise(resolve => { start = resolve; });
  const tls = new Promise(resolve => { finish = resolve; });
  service.waitForDirectRoute = async () => {};
  service.verifyHostTls = async (_, host) => {
    if (host.uuid === 'a') {
      start();
      await tls;
    }
  };
  const first = service.openDirect({ uuid: 'a' }, {});
  await started;
  const second = () => service.openDirect({ uuid: 'b' }, {});
  await second();
  const old = service.retain('b');
  finish();
  await assert.rejects(first, /取消/);
  assert.deepEqual(removed, [instanceName('a')]);
  await service.disconnect('b');
  await second();
  const current = service.retain('b');
  old.release();
  assert.equal(service.active.leases, 1);
  current.release();
  service.disable();
  assert.equal(service.retain('b'), null);
});

test('enrollment mutations preserve other hosts and reject late completion after removal', async () => {
  let data = '{';
  const { EasyTierEnrollmentStore: store } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierEnrollmentStore.ets', {
      ...bindings, normalizeEasyTierConfiguration: config => config, PreferencesUtil: {
        getStrict: async () => data, put: async (_, value) => { data = value; }
      }
    }, ['EasyTierEnrollmentStore']);
  await assert.rejects(store.removeByHost('b'));
  assert.equal(data, '{');
  store.certSha256FromBase64 = store.pemSha256 = store.binding = store.encryptDeviceKey = async x => x;
  const pending = hostUuid => ({ hostUuid, clientPublicKeyHex: CLIENT_KEY, state: 'pending' });
  data = JSON.stringify({ a: pending('a'), b: pending('b') });
  const issued = '44'.repeat(32);
  const activate = id => store.activate(id, 'host', 'client', CLIENT_KEY,
    { publicKeyHex: issued, privateKeyHex: 'key' }, validConfig());
  await Promise.all([activate('a'), store.removeByHost('b')]);
  assert.equal(JSON.parse(data).a.state, 'active');
  assert.equal(JSON.parse(data).a.clientPublicKeyHex, issued);
  await assert.rejects(activate('a'), /失效/);
  assert.equal(JSON.parse(data).b, undefined);
  await assert.rejects(activate('b'), /失效/);
  // The status-only lookup must not require access to the private key.
  store.decryptDeviceKey = async () => { throw new Error('locked'); };
  assert.equal(await store.getGrantState('a', 'host', 'client'), 'active');
  await assert.rejects(store.getActiveRecord('a', 'host', 'client'), /locked/);
  store.decryptDeviceKey = async x => x;
  const active = () => store.getActiveRecord('a', 'host', 'client');
  const original = await active();
  assert.equal(await store.revoke(original), true);
  assert.equal(await active(), null);
  assert.equal(await store.getGrantState('a', 'host', 'client'), 'revoked');
  const revoked = await store.prepareIdentity('a', 'host', 'client');
  assert.equal(revoked.revoked, true);
  assert.equal(revoked.configuration.hostPublicKeyHex, HOST_KEY);
  assert.equal(revoked.clientPublicKeyHex, issued);
  const renew = revision => store.activate('a', 'host', 'client', issued,
    { publicKeyHex: issued, privateKeyHex: 'key' }, validConfig(), revision);
  await assert.rejects(renew(original.revision), /失效/);
  await renew(revoked.revision);
  assert.equal(await store.getGrantState('a', 'host', 'client'), 'active');
  assert.equal(await store.revoke(original), false);
  assert.ok(await active());

  // Existing R12 records predate revision tracking.
  const legacy = JSON.parse(data);
  delete legacy.a.revision;
  data = JSON.stringify(legacy);
  const old = await active();
  assert.equal(old.revision, 0);
  assert.equal(await store.revoke(old), true);
  assert.equal(await active(), null);
});

const grant = {
  version: 1, network_name: 'moonlight-test', host_public_key: HOST_KEY,
  host_virtual_ipv4: '10.127.0.1', client_virtual_ipv4: '10.127.0.2', http_port: 47989,
  discovery_peers: ['tcp://example.com:1000', 'udp://example.com:1001', 'tcp://example.com:1002'],
  client_public_key: '44'.repeat(32), client_private_key: '55'.repeat(32)
};

async function enrollFixture(body, peerList = 1, invitation, mode = 'paired', status = 200, active = true) {
  const revoked = [];
  const activated = [];
  const requests = [];
  const replies = [
    { version: 1, challenge: 'aa'.repeat(32), host_ephemeral_public_key: 'bb'.repeat(32),
      peer_list_version: peerList || undefined },
    body
  ];
  const { EasyTierEnrollmentClient: client } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierEnrollmentClient.ets', {
      ...bindings, validateEasyTierConfiguration, formatAddressForUrl: x => x,
      StringUtil: { arrayBufferToString: x => x }, rcp: { Request: class {
        constructor(url, method, headers, payload) { requests.push({ url, headers, payload }); }
      } },
      EasyTierBridge: { createProof: (_, __, secret, pub) =>
        (secret === grant.client_private_key && pub === grant.client_public_key) ||
        (secret === record().devicePrivateKeyHex && pub === CLIENT_KEY) ? 'proof' : '' },
      EasyTierEnrollmentStore: {
        prepareIdentity: async () => { assert.notEqual(mode, 'refresh'); return { ...record(), revoked: !active }; },
        revoke: async identity => { revoked.push(identity); return true; },
        getActiveRecord: async () => active ? record() : null,
        activate: async (...args) => { activated.push(args); return record(); }
      }
    }, ['EasyTierEnrollmentClient']);
  client.createSession = () => ({
    close() {},
    fetch: async () => ({ statusCode: replies.length === 1 ? status : 200, body: JSON.stringify(replies.shift()), headers: {
      'X-EasyTier-Enrollment-Approval': '1', 'X-EasyTier-Discovery-Peer': 'udp://legacy:2000',
      'X-EasyTier-Approval-Code': 'abcd1234'
    } })
  });
  const result = await client.enroll('pc', 'cert', 'client', '', '', '192.168.1.2', 47984, mode, invitation);
  return { state: result.state, message: result.message, activated, requests, revoked };
}

test('only explicit refresh marks complete, never challenge, pairing or invitation enrollment', async () => {
  const header = 'X-EasyTier-Refresh-Only';
  for (const mode of ['fresh', 'paired', 'refresh']) {
    const { state, requests } = await enrollFixture(grant, 1, undefined, mode);
    assert.equal(state, 'enrolled');
    assert.equal(requests.length, 2);
    assert.ok(requests[0].url.endsWith('/challenge'));
    assert.equal(header in requests[0].headers, false);
    assert.ok(requests[1].url.endsWith('/complete'));
    assert.equal(header in requests[1].headers, mode === 'refresh');
    if (mode === 'refresh') assert.equal(requests[1].headers[header], '1');
    assert.deepEqual(Object.keys(JSON.parse(requests[1].payload)).sort(),
      ['challenge', 'client_public_key', 'proof', 'version']);
  }
  const invite = await enrollFixture(grant, 1, record(), 'fresh');
  assert.equal(header in invite.requests[1].headers, false);
});

test('refresh preserves credentials on rejection and does not silently retry enrollment', async () => {
  const missing = await enrollFixture(grant, 1, undefined, 'refresh', 200, false);
  assert.equal(missing.state, 'refreshRejected');
  assert.equal(missing.requests.length, 0);
  for (const [status, error, state] of [[403, 'enrollment_rejected', 'refreshRejected'],
    [410, 'enrollment_rejected', 'failed'], [403, 'enrollment_revoked', 'unsupported'],
    [403, 'paired_lan_required', 'unsupported'], [409, 'approval_required', 'approval']]) {
    const result = await enrollFixture({ error }, 1, undefined, 'refresh', status);
    assert.equal(result.state, state);
    if (state === 'refreshRejected') assert.match(result.message, /暂停/);
    assert.equal(result.requests.length, 2);
    assert.equal(result.activated.length, 0);
    assert.equal(result.revoked.length, 0);
  }
});

test('pending, missing and unbound identities have no usable grant', async () => {
  const { EasyTierEnrollmentStore: store } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierEnrollmentStore.ets', {}, ['EasyTierEnrollmentStore']);
  store.resolveBinding = async host => ({ key: host });
  store.readAll = async () => ({ pc: { state: 'pending' } });
  assert.equal(await store.getGrantState('pc', 'host', 'client'), null);
  assert.equal(await store.getGrantState('missing', 'host', 'client'), null);
  assert.equal(await store.getGrantState('pc', '', 'client'), null);
  assert.equal(await store.getGrantState('pc', 'host', ''), null);
});

test('only a known revoked grant offers explicit reapplication on an online paired host', () => {
  const { ComputerMenuHelper } = loadArkTsModule('entry/src/main/ets/viewmodel/ComputerMenuHelper.ets',
    {}, ['ComputerMenuHelper']);
  const pc = { isOnline: true, isPaired: true, isDirectActive: false };
  const actions = [];
  const callbacks = { onDirectAuthorization: (host, mode) => {
    assert.equal(host, pc);
    actions.push(mode);
  } };
  for (const revoked of [false, true]) {
    const menu = ComputerMenuHelper.generateMenu(pc, callbacks, revoked);
    assert.equal(menu.options.some(item => item.title === '异地直连'), !revoked);
    const option = menu.options.find(item => item.title.endsWith('异地直连授权'));
    assert.equal(option.title, revoked ? '重新申请异地直连授权' : '刷新异地直连授权');
    assert.ok(menu.options.some(item => item.title === '取消配对'));
    const before = actions.length;
    menu.actionMap.get(option.value)();
    assert.equal(actions.length, before + 1);
  }
  assert.deepEqual(actions, ['refresh', 'request']);
  for (const flags of [{ isOnline: false }, { isPaired: false }, { isDirectActive: true }]) {
    const menu = ComputerMenuHelper.generateMenu({ ...pc, ...flags }, callbacks, true);
    assert.equal(menu.options.some(item => item.title.endsWith('异地直连授权')), false);
  }
});

test('only a refresh with 410 enrollment_revoked disables the grant and blocks automatic enrollment', async () => {
  const body = { error: 'enrollment_revoked' };
  const result = await enrollFixture(body, 1, undefined, 'refresh', 410);
  assert.equal(result.state, 'revoked');
  assert.deepEqual(result.revoked, [record()]);
  assert.equal(result.requests.length, 2);
  assert.equal(result.activated.length, 0);
  const normal = await enrollFixture(body, 1, undefined, 'paired', 410);
  assert.equal(normal.state, 'failed');
  assert.equal(normal.revoked.length, 0);
  const automatic = await enrollFixture(grant, 1, undefined, 'paired', 200, false);
  assert.equal(automatic.requests.length, 0);
  assert.equal(automatic.state, 'refreshRejected');
  const invited = await enrollFixture(grant, 1, record(), 'paired', 200, false);
  assert.equal(invited.state, 'enrolled');
  assert.equal(invited.activated.length, 1);
  const retry = await enrollFixture(grant, 1, undefined, 'request', 200, false);
  assert.equal(retry.state, 'enrolled');
  assert.equal(retry.requests[1].headers['X-EasyTier-Refresh-Only'], undefined);
  const changed = await enrollFixture({ ...grant, host_public_key: '66'.repeat(32) },
    1, undefined, 'request', 200, false);
  assert.equal(changed.state, 'failed');
  assert.equal(changed.activated.length, 0);
});

test('uses issued tunnel keys and ordered peers, retaining proof identity for the atomic update', async () => {
  const { state, activated } = await enrollFixture(grant);
  assert.equal(state, 'enrolled');
  const [, , , proofPublic, { privateKeyHex: secret, publicKeyHex: pub }, config] = activated[0];
  assert.equal(proofPublic, CLIENT_KEY);
  assert.equal(secret, grant.client_private_key);
  assert.equal(pub, grant.client_public_key);
  assert.deepEqual([config.discoveryPeer, ...config.discoveryBackupPeers], grant.discovery_peers);
  assert.ok(!JSON.stringify(config).includes(secret));
});

test('old grants use local keys and header backups only without peer list negotiation', async () => {
  const legacy = { ...grant, discovery_peer: 'udp://example.com:1000',
    discovery_peers: undefined, client_public_key: undefined, client_private_key: undefined };
  const { activated } = await enrollFixture(legacy, false);
  assert.equal(activated[0][4].privateKeyHex, record().devicePrivateKeyHex);
  assert.equal(activated[0][4].publicKeyHex, CLIENT_KEY);
  assert.deepEqual([...activated[0][5].discoveryBackupPeers], ['udp://legacy:2000']);
  assert.equal((await enrollFixture(legacy)).state, 'failed');
});

test('bad credentials, changed host keys and malformed peer lists never replace stored keys', async () => {
  for (const change of [
    { client_private_key: undefined }, { client_public_key: '00'.repeat(32) },
    { client_private_key: '66'.repeat(32) }, { host_public_key: '77'.repeat(32) },
    { discovery_peers: [] }, { discovery_peers: [null] }, { discovery_peers: ['udp://a:1', 'udp://a:1'] },
    { discovery_peers: [...grant.discovery_peers, 'tcp://x:1'] }
  ]) {
    const { state, activated } = await enrollFixture({ ...grant, ...change });
    assert.equal(state, 'failed');
    assert.equal(activated.length, 0);
  }
});

test('enrollment ignores WAN and loopback addresses and preserves the pairing policy', async () => {
  const disconnected = [];
  const net = loadArkTsModule('entry/src/main/ets/utils/NetHelper.ets', {},
    ['isLanAddress', 'isLoopbackIPv4', 'isIPv6Loopback', 'parseAddressAndPort']);
  const calls = [];
  const { EasyTierEnrollmentService: service } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierEnrollmentService.ets', {
      ...bindings, ...net, PairState: { PAIRED: 1 },
      EasyTierBridge: { available: () => true },
      EasyTierDirectService: { isFeatureEnabled: async () => true,
        getInstance: () => ({ disconnect: async (...args) => disconnected.push(args) }) },
      EasyTierEnrollmentStore: { readClientCertPem: () => 'client' },
      EasyTierEnrollmentClient: { enroll: async (...args) => {
        calls.push(args.slice(-3));
        if (args.at(-1) === 'refresh') return { state: 'revoked', message: '已撤销' };
        return { state: 'enrolled' };
      } }
    }, ['EasyTierEnrollmentService']);
  const host = { uuid: 'pc', pairState: 1, serverCert: 'cert', httpsPort: 47984,
    preferredAddress: '203.0.113.5', address: '127.0.0.3', localAddress: '192.168.1.2:47989' };
  await service.enrollPairedHost(host, {});
  await service.enrollAfterPairing(host, {});
  assert.equal((await service.refreshPairedHost(host, {})).state, 'refreshRejected');
  assert.deepEqual(disconnected, [['pc', false]]);
  await service.enrollPairedHost(host, {}, true);
  host.localAddress = '[::1]:47989';
  assert.equal((await service.enrollPairedHost(host, {})).state, 'unsupported');
  assert.deepEqual(calls, ['paired', 'fresh', 'refresh', 'request'].map(mode => ['192.168.1.2', 47984, mode]));
});

test('approval dialogs require a short code and preserve the caller retry action', () => {
  const retry = () => {};
  for (const state of ['failed', 'unsupported', 'refreshRejected', 'enrolled', 'approval']) {
    assert.equal(enrollmentApproval({ state }, retry), null);
  }
  const dialog = enrollmentApproval({ state: 'approval', approvalCode: 'abcd1234' }, retry);
  assert.match(dialog.message, /abcd1234/);
  assert.equal(dialog.confirmButton.onClick, retry);
});

test('manual approval retry never switches to the fresh pairing trust policy', async () => {
  let confirm;
  let attempts = 0;
  const PcListActions = loadPcActions({
    EasyTierDirectService: { getInstance: () => ({ hasEnrollment: async () => false }) },
    EasyTierEnrollmentService: { enrollPairedHost: async () => {
      attempts++;
      return { state: 'approval', approvalCode: 'abcd1234' };
    } }
  });
  const actions = new PcListActions({ showConfirmDialog: dialog => { confirm = dialog.confirmButton; } });
  await actions.connectDirect({ uuid: 'pc' });
  confirm.onClick();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(attempts, 2);
});

test('rejected refresh waits for explicit reapplication and approval without opening a tunnel', async () => {
  let confirm;
  let attempts = 0;
  const messages = [];
  const PcListActions = loadPcActions({
    ToastQueue: { show: ({ message }) => messages.push(message) },
    EasyTierDirectService: { getInstance: () => ({ hasEnrollment: async () => true }) },
    EasyTierEnrollmentService: {
      refreshPairedHost: async () => ({ state: 'refreshRejected', message: '拒绝刷新' }),
      enrollPairedHost: async (_, __, reapply) => {
        assert.equal(reapply, true);
        return ++attempts === 1 ? { state: 'approval', approvalCode: 'abcd1234' } : { state: 'enrolled' };
      } }
  });
  const actions = new PcListActions({ showConfirmDialog: dialog => { confirm = dialog.confirmButton; } });
  await actions.connectDirect({ uuid: 'pc' }, 'refresh');
  assert.equal(attempts, 0);
  assert.equal(confirm.text, '重新申请');
  confirm.onClick();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(attempts, 1);
  assert.equal(confirm.text, '我已完成授权');
  confirm.onClick();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(attempts, 2);
  assert.deepEqual(messages, ['异地直连授权和节点已更新']);
});
const INVITE_PREFIX = 'moonlight://remote-connect#';
test('a remote grant must match the invited host and replace the invitation key', async () => {
  const invite = record();
  assert.equal((await enrollFixture(grant, 1, invite)).state, 'enrolled');
  invite.clientPublicKeyHex = grant.client_public_key;
  assert.equal((await enrollFixture(grant, 1, invite)).activated.length, 0);
  invite.clientPublicKeyHex = CLIENT_KEY;
  invite.configuration.hostPublicKeyHex = '99'.repeat(32);
  assert.equal((await enrollFixture(grant, 1, invite)).activated.length, 0);
});

test('cold and warm links are consumed once and only a revision is published to AppStorage', () => {
  const signals = [];
  const { RemoteInviteInbox: inbox } = loadArkTsModule('entry/src/main/ets/common/RemoteInviteInbox.ets', {
    AppStorage: { setOrCreate: (key, value) => signals.push([key, value]) }
  }, ['RemoteInviteInbox']);
  inbox.offer('moonlight://pair?test');
  assert.equal(inbox.take(), '');
  inbox.offer(INVITE_PREFIX + 'first');
  assert.equal(inbox.take(), INVITE_PREFIX + 'first');
  assert.equal(inbox.take(), '');
  inbox.offer(INVITE_PREFIX + 'second');
  assert.equal(inbox.take(), INVITE_PREFIX + 'second');
  assert.deepEqual(signals, [['remoteInviteRevision', 1], ['remoteInviteRevision', 2]]);
});
const invitePath = 'entry/src/main/ets/service/easytier/RemoteInviteService.ets';
const inviteFixture = () => ({
  host_uuid: record().hostUuid, expires_at: Math.floor(Date.now() / 1000) + 295, config: grant
});
function inviteLink(body) {
  return INVITE_PREFIX + Buffer.from(JSON.stringify(body)).toString('base64url');
}

test('invitation parser checks expiration, envelope, key pair and ordered discovery nodes', () => {
  const { EasyTierEnrollmentClient } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierEnrollmentClient.ets',
    { validateEasyTierConfiguration }, ['EasyTierEnrollmentClient']);
  const { RemoteInviteService: service } = loadArkTsModule(invitePath, {
    INVITE_PREFIX, buffer: Buffer, EasyTierEnrollmentClient,
    EasyTierBridge: { createProof: (_, __, secret, pub) =>
      secret === grant.client_private_key && pub === grant.client_public_key ? 'ok' : '' }
  }, ['RemoteInviteService']);
  const data = inviteFixture();
  const invite = service.parse(inviteLink(data));
  assert.equal(invite.record.hostUuid, data.host_uuid);
  assert.equal(invite.expiresAt, data.expires_at * 1000);
  assert.equal(invite.record.configuration.discoveryPeer, grant.discovery_peers[0]);
  const past = Math.floor(Date.now() / 1000) - 1;
  assert.equal(service.parse(inviteLink({ ...data, expires_at: past })), 'expired');
  for (const patch of [{ expires_at: 0 }, { expires_at: String(past) }, { expires_at: past, config: {} },
    { expires_at: data.expires_at + 500 },
    { host_uuid: '../test' }, { config: { ...grant, client_private_key: '11'.repeat(32) } },
    { config: { ...grant, discovery_peers: ['https://bad:42'] } }]) {
    assert.equal(service.parse(inviteLink({ ...data, ...patch })), null);
  }
  for (const text of [INVITE_PREFIX + 'bad!', INVITE_PREFIX + 'A'.repeat(8192), 'moonlight://pair']) {
    assert.equal(service.parse(text), null);
  }
});

function invitePage(overrides = {}) {
  // Exercise the page methods without loading the ArkUI layout in Node.
  const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/PcListPageV2.ets'), 'utf8');
  const methods = ['onPageHide', 'showConfirmDialog', 'receiveInvite', 'cancelInvite', 'clearInviteTimer', 'leaveConnectionPage',
    'async checkFirstLaunchRestore', 'async initializeAsync', 'async acceptInvite', 'async handleQrPairing'].map(name => {
    const start = source.indexOf(name === 'onPageHide' ? '  onPageHide(' : `  private ${name}(`);
    assert.ok(start >= 0, name);
    return source.slice(start, source.indexOf('\n  }', start) + 4);
  });
  let expire;
  const opened = [];
  const closed = [];
  const Page = vm.runInNewContext(stripTypes(`(class Page {\n${methods.join('\n')}\n})`), {
    deviceInfo: { sdkApiVersion: 24 }, VisibilityChangeReason: { APP_STATE: 2 },
    RemoteInviteInbox: { take: () => 'fixture' },
    RemoteInviteService: { parse: () => ({
      expiresAt: Date.now() + 5000,
      record: { hostUuid: 'pc', configuration: { discoveryPeer: 'tcp://example.test:1000', discoveryBackupPeers: [] } }
    }) },
    ToastQueue: { show() {} },
    UI: { get: () => ({ getHostContext: () => ({}) }) },
    PreferencesUtil: { get: async () => false, put: async () => {} },
    setTimeout: callback => { expire = callback; return 1; },
    clearTimeout: () => { expire = null; },
    DialogAlignment: { Center: 1 }, Color: { Transparent: 0 },
    AppColors: { Primary: '#ffffff', TextSecondary: '#ffffff' },
    SettingsBackupService: { importFromFile: async () => {} },
    ConfirmDialog: ({ config }) => config,
    CustomDialogController: class {
      constructor({ builder, cancel }) { this.config = builder; this.back = cancel; }
      open() { opened.push(this); }
      close() { closed.push(this); }
    },
    ...overrides
  });
  const page = new Page();
  page.backgroundPageVisible = true;
  page.getUIContext = () => ({
    getPromptAction: () => ({
      showDialog: async config => {
        const dialog = { config, close() { closed.push(dialog); } };
        opened.push(dialog);
        return { index: 1 };
      }
    })
  });
  page.invite = null;
  page.preflight = { stop() {} };
  page.cancelPreload = page.cancelDeferredRefresh = page.stopShakeDetection = () => {};
  page.viewModel = { computers: [] };
  page.computerManager = {
    getComputer: () => null, getComputers: async () => [], init: async () => {}, stopPolling() {},
    setOnComputerListChangedListener() {}, startBackgroundScan() {}, refreshAllComputers: async () => {}, startPolling() {}
  };
  page.syncViewModelFromManager = () => {};
  return { page, opened, closed, timer: () => expire };
}

test('expired and invalid links give separate recovery instructions without starting pairing', () => {
  for (const [parsed, message] of [['expired', /已过期.*重新生成/], [null, /无效.*完整/]]) {
    const notices = [];
    const { page, opened, timer } = invitePage({
      RemoteInviteService: { parse: () => parsed },
      ToastQueue: { show: notice => notices.push(notice.message) }
    });
    page.receiveInvite();
    assert.equal(notices.length, 1);
    assert.match(notices[0], message);
    assert.equal(opened.length, 0);
    assert.equal(timer(), undefined);
  }
});

test('ArkUI can bind each confirmation controller to its own page field', () => {
  // ArkUI derives setController(this.field) from the constructor assignment.
  // A factory returning new CustomDialogController directly emits setController() instead.
  const page = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/pages/PcListPageV2.ets'), 'utf8');
  assert.match(page, /this\.confirmDialogController\s*=\s*new CustomDialogController\(/);
  assert.match(page, /this\.inviteDialogController\s*=\s*new CustomDialogController\(/);
});

test('system back dismisses just the current invite and releases the next one', () => {
  const { page, opened, timer } = invitePage();
  page.receiveInvite();
  opened[0].back();
  assert.equal(page.invite, null);
  assert.equal(page.inviteDialogController, null);
  assert.equal(timer(), null);
  page.receiveInvite();
  opened[0].back();
  assert.equal(page.inviteDialogController, opened[1]);
  assert.equal(typeof timer(), 'function');
});

test('system back on fresh enrollment acts like Later without retrying or leaving approval pending', async () => {
  const { page, opened } = invitePage();
  let attempts = 0;
  const PcListActions = loadPcActions({
    EasyTierEnrollmentService: { async enrollAfterPairing() {
      attempts++;
      return { state: 'approval', approvalCode: 'abcd1234' };
    } }
  });
  const actions = new PcListActions({
    showConfirmDialog: config => page.showConfirmDialog(config, config.cancelButton.onClick)
  });
  const approval = actions.tryEnrollAfterPairing({ uuid: 'pc' }, () => true);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(actions.awaitingApproval, true);
  opened[0].back();
  await approval;
  assert.equal(actions.awaitingApproval, false);
  assert.equal(attempts, 1);
});

test('invite expiry and cancellation leave a later confirmation open', () => {
  const { page, opened, closed, timer } = invitePage();
  page.receiveInvite();
  page.showConfirmDialog({ title: '异地直连授权未更新' });
  timer()();
  assert.deepEqual(closed, [opened[0]]);
  assert.equal(page.invite, null);
  assert.equal(page.inviteDialogController, null);

  page.receiveInvite();
  opened[0].config.cancelButton.onClick(); // Late callback from the expired invitation.
  assert.equal(page.inviteDialogController, opened[2]);
  opened[2].config.cancelButton.onClick();
  opened[2].close(); // ConfirmDialog closes itself after calling the handler.
  assert.equal(timer(), null);
  assert.equal(page.invite, null);
  assert.deepEqual(closed, [opened[0], opened[2]]);
});

test('first launch resumes restore once after invalid, cancelled or expired invites', async () => {
  for (const outcome of ['invalid', 'cancel', 'expire', 'hidden', 'saved']) {
    const { page, opened, timer } = invitePage(outcome === 'invalid' ? { RemoteInviteService: { parse: () => null } } : {});
    await page.initializeAsync();
    const restores = () => opened.filter(dialog => dialog.config.title === '恢复设置').length;
    if (outcome !== 'invalid') {
      assert.equal(restores(), 0);
      if (outcome === 'hidden') page.backgroundPageVisible = false;
      if (outcome === 'saved') page.computerManager.getComputers = async () => [{ uuid: 'pc' }];
      if (outcome === 'expire') timer()();
      else opened[0].config.cancelButton.onClick();
    }
    await new Promise(resolve => setImmediate(resolve));
    if (outcome === 'hidden') {
      assert.equal(restores(), 0);
      page.backgroundPageVisible = true;
      await page.checkFirstLaunchRestore();
    }
    assert.equal(restores(), outcome === 'saved' ? 0 : 1, outcome);
    await page.checkFirstLaunchRestore();
    assert.equal(restores(), outcome === 'saved' ? 0 : 1);
  }
});

test('restore prompt is shown even when the prompted marker cannot be persisted', async () => {
  const { page, opened } = invitePage({
    RemoteInviteService: { parse: () => null },
    PreferencesUtil: {
      get: async () => false,
      put: async () => { throw new Error('storage unavailable'); }
    }
  });
  await page.initializeAsync();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(opened.filter(dialog => dialog.config.title === '恢复设置').length, 1);
});

test('restore prompt is deferred when the page hides while loading the computer list', async () => {
  let resolveComputers;
  const { page, opened } = invitePage({
    PreferencesUtil: { get: async () => false, put: async () => {} }
  });
  page.computerManager.getComputers = () => new Promise(resolve => { resolveComputers = resolve; });
  page.restoreCheckPending = true;
  const checking = page.checkFirstLaunchRestore();
  await new Promise(resolve => setImmediate(resolve));
  resolveComputers([]);
  page.backgroundPageVisible = false;
  await checking;
  assert.equal(opened.filter(dialog => dialog.config.title === '恢复设置').length, 0);
  assert.equal(page.restoreCheckPending, true);
});

test('only backgrounding preserves a pending enrollment confirmation', async () => {
  for (const [reason, top, expected] of [
    [2, 'PcListPageV2', 2], [0, 'PcListPageV2', 1], [1, 'PcListPageV2', 1],
    [undefined, 'PcListPageV2', 2], [undefined, 'SettingsPageV2', 1]
  ]) {
    const { page } = invitePage({
      deviceInfo: { sdkApiVersion: reason === undefined ? 12 : 24 },
      AppNav: { stack: { getAllPathName: () => [top] } }
    });
    let attempts = 0;
    let confirm;
    const PcListActions = loadPcActions({
      EasyTierEnrollmentService: { async enrollPairedHost(_, __, reapply) {
        assert.equal(reapply, true);
        attempts++;
        return { state: 'approval', approvalCode: 'abcd1234' };
      } }
    });
    page.actions = new PcListActions({ showConfirmDialog(dialog) { confirm = dialog.confirmButton; } });
    await page.actions.connectDirect({ uuid: 'pc' }, 'request');
    page.onPageHide(reason);
    page.backgroundPageVisible = true;
    confirm.onClick();
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(attempts, expected, `reason=${reason}, top=${top}`);
  }
});

test('late local pairing results cannot dismiss the invitation PIN or navigate away', async () => {
  for (const outcome of ['paired', 'wrong', 'error']) {
    const { page, opened } = invitePage({
      RemoteInviteService: {
        parse: () => ({ expiresAt: Date.now() + 5000, record: {
          hostUuid: 'pc', configuration: { discoveryPeer: 'tcp://example.test:1000', discoveryBackupPeers: [] }
        } }),
        connect: (_invite, _context, ui) => {
          ui.progress('connecting');
          ui.pin('5678', 'remote');
          return new Promise(() => {});
        }
      }
    });
    let finish;
    let saved = false;
    let navigated = false;
    const PcListActions = loadPcActions({
      ComputerManager: { getInstance: () => ({
        updateComputer: async () => { saved = true; }, getComputer: () => null
      }) },
      PairingManager: class {
        static generatePin() { return '1234'; }
        pair() { return new Promise((resolve, reject) => {
          finish = () => outcome === 'error' ? reject(new Error('timeout')) : resolve({ state: outcome });
        }); }
      },
      selectBestAddress: () => 'localhost', PMPairState: { PAIRED: 'paired', PIN_WRONG: 'wrong' },
      ToastQueue: { show() {} }, AppNav: { push() { navigated = true; } }
    });
    page.actions = new PcListActions({
      showPinDialog() { page.showPinDialog = true; }, hidePinDialog() { page.showPinDialog = false; },
      syncViewModel() {}
    });
    const pairing = page.actions.pairWithComputer({ isOnline: true, uuid: 'local' });
    page.showPinDialog = false; // Dismiss the local PIN while the host is still responding.
    page.receiveInvite();
    opened[0].config.confirmButton.onClick();
    assert.equal(page.currentPin, '5678');
    finish();
    await pairing;
    assert.equal(page.showPinDialog, true, outcome);
    assert.equal(saved, outcome === 'paired');
    assert.equal(navigated, false);
  }
});

test('a newer invitation takes ownership during QR discovery, pairing, saving or enrollment', async () => {
  for (const interrupt of ['add', 'pair', 'save', 'enroll', 'approval', 'retry', 'none']) {
    const events = [];
    const host = { uuid: 'qr-host', pairState: 'unpaired' };
    const step = name => {
      events.push(name);
      if (interrupt === name) page.receiveInvite();
    };
    const { page } = invitePage();
    page.computerManager = {
      addComputer: async () => { step('add'); return host; },
      updateComputer: async () => step('save'),
      stopPolling() {}, getComputer: uuid => uuid === host.uuid ? host : null
    };
    const PcListActions = loadPcActions({
      PMPairState: { PAIRED: 'paired' },
      selectBestAddress: () => '192.0.2.1',
      PairingManager: class {
        async pair() { step('pair'); return { state: 'paired' }; }
      },
      AppNav: { push() { events.push('navigate'); } },
      ToastQueue: { show() {} },
      ComputerManager: { getInstance: () => page.computerManager },
      EasyTierEnrollmentService: { enrollAfterPairing: async () => {
        step('enroll');
        if (approval) return { state: 'enrolled' };
        return { state: 'approval', approvalCode: 'abcd1234' };
      } }
    });
    let approval;
    page.actions = new PcListActions({ syncViewModel() {}, showConfirmDialog(dialog) {
      events.push('approval');
      approval = dialog;
    } });
    const pairing = page.handleQrPairing('moonlight://pair?host=192.0.2.1&pin=1234');
    await new Promise(resolve => setImmediate(resolve));
    if (interrupt === 'retry') {
      page.onPageHide(2);
      page.backgroundPageVisible = true;
      approval.confirmButton.onClick();
      await pairing;
      assert.deepEqual(events.slice(-3), ['approval', 'enroll', 'navigate']);
      continue;
    }
    if (interrupt === 'approval') {
      page.receiveInvite();
      approval.confirmButton.onClick();
      approval.cancelButton.onClick();
    }
    if (interrupt === 'none') {
      assert.equal(events.at(-1), 'approval');
      approval.cancelButton.onClick();
    }
    await pairing;
    const expected = ['add', 'pair', 'save', 'enroll', 'approval', 'navigate'];
    const count = { add: 1, pair: 3, save: 3, enroll: 4, approval: 5, none: 6 }[interrupt];
    assert.deepEqual(events, expected.slice(0, count), interrupt);
    if (interrupt !== 'none') assert.equal(page.invite.record.hostUuid, 'pc');
  }
});

test('late invitation approval and grant cannot replace the next invitation or clear its timer', async () => {
  let old;
  const { page, timer } = invitePage({
    EasyTierDirectService: { getInstance: () => ({ cancelInvitation() {} }) },
    RemoteInviteService: {
      parse: () => ({ expiresAt: Date.now() + 5000, record: {
        hostUuid: 'pc', configuration: { discoveryPeer: 'tcp://example.test:1000', discoveryBackupPeers: [] }
      } }),
      connect: (_, __, ui) => {
        old = ui;
        ui.progress(''); // Cancellation must not depend on the displayed text.
        return new Promise(() => {});
      }
    }
  });
  page.receiveInvite();
  page.acceptInvite();
  assert.equal(page.inviteRunning, true);
  page.cancelInvite();
  assert.equal(page.inviteRunning, false);
  page.receiveInvite();
  const expire = timer();
  assert.equal(typeof expire, 'function');
  old.granted();
  assert.equal(timer(), expire);
  assert.equal(await old.approve('1234', 'old'), false);
  assert.equal(page.inviteMessage, '');
  assert.equal(page.inviteCode, '');
});

for (const stage of ['lookup', 'success', 'failure', 'refresh', 'request', 'retry', 'reapply', 'quick', 'resume', 'hide']) {
  test(`superseded connection cannot update the page after ${stage}`, async () => {
    const { page } = invitePage();
    const events = [];
    const host = { uuid: 'local', isPaired: true, isOnline: true, pairState: 'paired' };
    let dialog;
    const interrupt = () => {
      if (stage === 'hide') page.onPageHide(2);
      else page.receiveInvite();
      events.length = 0;
    };
    const direct = {
      async hasEnrollment() {
        if (stage === 'lookup') interrupt();
        return !['lookup', 'retry'].includes(stage);
      },
      async openDirect(_, __, progress, current) {
        interrupt();
        assert.equal(current(), false);
        progress('late');
        if (stage === 'failure') throw new Error('late error');
      }
    };
    const PcListActions = loadPcActions({
      ComputerManager: { getInstance: () => ({ getComputer: () => host }) },
      NvHttp: { fromComputer: () => ({ async getAppList() {
        interrupt();
        if (stage === 'resume') throw new Error('late failure');
        return [];
      } }) },
      ToastQueue: { show: ({ message }) => events.push(message) },
      AppNav: { push: () => events.push('navigation') },
      EasyTierDirectService: { getInstance: () => direct },
      EasyTierEnrollmentService: {
        async refreshPairedHost() {
          if (stage === 'refresh') interrupt();
          return { state: 'refreshRejected' };
        },
        async enrollPairedHost() {
          events.push('request');
          if (stage === 'request') interrupt();
          return { state: 'approval', approvalCode: 'abcd1234' };
        }
      }
    });
    page.actions = new PcListActions({
      showConfirmDialog(config) { events.push('dialog'); dialog = config; },
      showInfoDialog() { events.push('error'); }
    });
    if (stage === 'quick') await page.actions.handleQuickStream(host);
    else if (stage === 'resume') await page.actions.resumeGame(host);
    else await page.actions.connectDirect(host, ['refresh', 'reapply'].includes(stage) ? 'refresh' :
      stage === 'request' ? 'request' : 'connect');
    if (stage === 'retry' || stage === 'reapply') {
      interrupt();
      dialog.confirmButton.onClick();
      await new Promise(resolve => setImmediate(resolve));
    }
    assert.deepEqual(events, [], stage);
    if (stage !== 'hide') assert.equal(page.invite.record.hostUuid, 'pc', stage);
    else assert.equal(page.backgroundPageVisible, false);
  });
}

test('a cancelled open cannot block an invitation or poison a second tap on the same host', async () => {
  const direct = directService({
    EasyTierBridge: { available: () => true }
  });
  const pending = [];
  direct.openInternal = async (host, _, check) => {
    await new Promise(resolve => pending.push(resolve));
    check();
    return host;
  };
  direct.startWithLoopbackFallback = async () => ({});
  const invite = () => direct.withInvitation(record(), {}, Date.now() + 30000, () => true, async () => {});
  const open = id => direct.openDirect({ uuid: 'host' }, {}, undefined, () => id === epoch);
  let epoch = 1;
  const first = open(epoch);
  await assert.rejects(invite(), /请先结束/);
  const second = open(++epoch);
  assert.equal(pending.length, 2);
  pending.shift()();
  await assert.rejects(first, /取消/);
  await assert.rejects(invite(), /请先结束/);
  pending.shift()();
  assert.equal((await second).uuid, 'host');
  const third = open(++epoch);
  epoch++;
  await invite();
  pending.shift()();
  await assert.rejects(third, /取消/);
});

test('route timeout guidance distinguishes a missing host from failed direct connectivity', async () => {
  for (const seen of [false, true]) {
    let now = 10000;
    const service = directService({
      Date: { now: () => now },
      setTimeout: callback => { now += 40000; callback(); }
    });
    service.observeRoute = () => ({ hostRoute: seen && now === 10000, directHostRoute: false });
    await assert.rejects(service.waitForDirectRoute({ record: record() }, () => {}),
      seen ? /65 秒.*已发现主机.*防火墙.*NAT/ : /65 秒.*服务已启动.*绑定节点.*两端网络.*客户端配对.*暂停或移除/);
  }
});

test('temporary tunnel only forwards pairing ports and cannot be leased, published or reused', async () => {
  const removed = [];
  let toml;
  const direct = directService({
    renderEasyTierConfig, writeTrustedHosts() {},
    EasyTierBridge: { available: () => true, parseConfig: () => 0,
      runInstance: text => { toml = text; return 0; },
      deleteInstance: name => { removed.push(name); return 0; } }
  });
  direct.waitForDirectRoute = async () => {};
  const run = callback => direct.withInvitation(record(), { filesDir: '/test' }, Date.now() + 30000,
    () => true, callback);
  await run(async route => {
    assert.equal(route.address, '127.0.0.3:47989');
    assert.equal(route.httpsPort, 47984);
    assert.equal(direct.retain(route.uuid), null);
    assert.equal(direct.canPreflight(), false);
    await direct.disconnect(route.uuid, false); // A revoked permanent grant must not cancel a new invitation.
    assert.equal(removed.length, 0);
    await assert.rejects(direct.openDirect({ uuid: route.uuid }, {}), /邀请/);
    assert.equal(toml.split('[[port_forward]]').length - 1, 2);
    assert.doesNotMatch(toml, /proto = "udp"|48010/);
  });
  await assert.rejects(run(async () => direct.cancelInvitation()), /取消/);
  await assert.rejects(run(async () => { throw new Error('pair failed'); }), /pair failed/);
  assert.equal(removed.length, 3);
  assert.equal(direct.canPreflight(), true);
});

function inviteManager(put) {
  const model = loadArkTsModule('entry/src/main/ets/model/ComputerInfo.ets', {},
    ['ComputerInfoBuilder', 'PairState', 'ComputerState']);
  const { ComputerPersistence } = loadArkTsModule('entry/src/main/ets/service/ComputerPersistence.ets', {
    ...bindings, ...model, PreferencesUtil: { put }, SettingsBackupService: { scheduleAutoSave() {} }
  }, ['ComputerPersistence']);
  const { ComputerManager } = loadArkTsModule('entry/src/main/ets/service/ComputerManager.ets', {
    ...bindings, ...model, ComputerPersistence, UsbTetherMonitor: class {}
  }, ['ComputerManager']);
  return ComputerManager.getInstance();
}

test('invited pair is published only after a successful write and can retry after failure', async () => {
  let fail = true;
  let stored;
  let notifications = 0;
  const manager = inviteManager(async (_, value) => {
    if (fail) throw new Error('flush failed');
    stored = JSON.parse(value);
  });
  manager.setOnComputerListChangedListener(() => notifications++);
  const save = () => manager.saveInvitedPair('pc', 'desktop', 47989, 'cert', 'client');
  await assert.rejects(save(), /保存失败/);
  assert.equal(manager.getComputer('pc'), undefined);
  assert.equal(notifications, 0);
  await manager.saveComputers(); // ordinary background writes remain best effort
  fail = false;
  await save();
  assert.equal(stored[0].pairState, 'PAIRED');
  assert.equal(stored[0].serverCert, 'cert');
  assert.equal(manager.getComputer('pc').serverCert, 'cert');
  assert.equal(notifications, 1);
  fail = true;
  await assert.rejects(manager.saveInvitedPair('pc', 'desktop', 47989, 'cert', 'new name'), /保存失败/);
  assert.equal(manager.getComputer('pc').pairName, 'client');
  assert.equal(notifications, 1);
});

test('invite persistence respects host table replacement and serialized saves', async () => {
  let release;
  const gate = new Promise(resolve => { release = resolve; });
  const writes = [];
  const manager = inviteManager(async (_, value) => {
    writes.push(JSON.parse(value));
    await gate;
  });
  const save = () => manager.saveInvitedPair('pc', 'desktop', 47989, 'cert', 'client');
  await manager.withHostTableReplaced(async () => {
    await assert.rejects(save(), /导入主机列表/);
  });
  assert.equal(writes.length, 0);
  const pairing = save();
  const background = manager.saveComputers();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(writes.length, 1);
  assert.equal(manager.getComputer('pc'), undefined);
  release();
  await Promise.all([pairing, background]);
  assert.deepEqual(writes.map(list => list[0].serverCert), ['cert', 'cert']);
});

test('remote enrollment checks UUID, skips PIN for known hosts and stops temporary route before streaming', async () => {
  const events = [];
  let saved;
  let uuid = record().hostUuid;
  let approved = false;
  let failSave = true;
  const manager = {
    getComputer: () => saved,
    saveInvitedPair: async (id, name, port, cert) => {
      if (failSave) throw new Error('flush failed');
      saved = { uuid: id, serverCert: cert, pairState: 1 };
      events.push('save');
    }
  };
  const { RemoteInviteService: service } = loadArkTsModule(invitePath, {
    buffer: Buffer, PairState: { PAIRED: 1 }, PinState: { PAIRED: 1 },
    ComputerManager: { getInstance: () => manager },
    EasyTierDirectService: { getInstance: () => ({
      withInvitation: async (_, __, ___, ____, run) => {
        try { await run({ address: '127.0.0.3:47989', httpsPort: 47984 }, () => {}); }
        finally { events.push('stop'); }
      },
      openDirect: async () => events.push('stream')
    }) },
    NvHttp: class { async getServerInfo() { return { uniqueId: uuid, hostname: 'pc' }; } },
    PairingManager: class {
      static generatePin() { return '1234'; }
      async pair(pin) { assert.equal(pin, '1234'); return { state: 1, serverCert: Buffer.from('cert') }; }
    },
    EasyTierEnrollmentStore: { readClientCertPem: () => 'pem' },
    EasyTierEnrollmentClient: { enroll: async (id, cert, pem, path, key, host, https, mode) => {
      assert.equal(cert, Buffer.from('cert').toString('base64'));
      assert.equal(host, '127.0.0.3');
      assert.equal(https, 47984);
      events.push(mode);
      return approved ? { state: 'enrolled' } : { state: 'approval', approvalCode: 'abcd1234' };
    } }
  }, ['RemoteInviteService']);
  const connect = () => service.connect({ record: record() }, { filesDir: '/test' }, {
    current: () => true, progress() {}, granted() {}, pin: () => events.push('pin'),
    approve: async code => { events.push(code); approved = true; return true; }
  });
  await assert.rejects(connect(), /flush failed/);
  assert.deepEqual(events.splice(0), ['pin', 'stop']);
  failSave = false;
  await connect();
  assert.deepEqual(events.splice(0), ['pin', 'save', 'fresh', 'abcd1234', 'fresh', 'stop', 'stream']);
  await connect();
  assert.deepEqual(events.splice(0), ['paired', 'stop', 'stream']);
  // Sunshine #1805 can grant remote access together with a new PIN pairing.
  saved = undefined;
  await connect();
  assert.deepEqual(events.splice(0), ['pin', 'save', 'fresh', 'stop', 'stream']);
  uuid = 'different';
  await assert.rejects(connect(), /身份不一致/);
  assert.deepEqual(events, ['stop']);
});
