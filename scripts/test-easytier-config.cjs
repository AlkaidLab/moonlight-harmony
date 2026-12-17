const assert = require('node:assert/strict');
const { test } = require('node:test');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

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

test('a stale TLS result and an old lease cannot tear down a newer tunnel', async () => {
  const removed = [];
  const { EasyTierDirectService } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierDirectService.ets', {
      ...bindings, instanceName, EASYTIER_LOOPBACK: '127.0.0.3', EASYTIER_HTTPS_OFFSET: -5,
      DirectState: { IDLE: 0, CONNECTING: 1, CONNECTED: 2, ERROR: 3 },
      EasyTierEnrollmentStore: { readClientCertPem: () => '', getActiveRecord: record },
      ComputerManager: { getInstance: () => ({ setDirectRoute() {}, clearDirectRoute() {} }) },
      renderEasyTierConfig: () => '', writeTrustedHosts() {},
      EasyTierBridge: {
        available: () => true, parseConfig: () => 0, runInstance: () => 0,
        deleteInstance: name => { removed.push(name); return 0; }
      }
    }, ['EasyTierDirectService']);
  EasyTierDirectService.isFeatureEnabled = async () => true;
  const service = EasyTierDirectService.getInstance();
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
  assert.equal(service.getActiveRoute('b'), null);
});

test('enrollment mutations preserve other hosts and reject late completion after removal', async () => {
  let data = '{';
  const { EasyTierEnrollmentStore: store } = loadArkTsModule(
    'entry/src/main/ets/service/easytier/EasyTierEnrollmentStore.ets', {
      ...bindings, PreferencesUtil: {
        getStrict: async () => data, put: async (_, value) => { data = value; }
      }
    }, ['EasyTierEnrollmentStore']);
  await assert.rejects(store.removeByHost('b'));
  assert.equal(data, '{');
  store.certSha256FromBase64 = store.pemSha256 = store.binding = store.encryptDeviceKey = async x => x;
  const pending = hostUuid => ({ hostUuid, clientPublicKeyHex: CLIENT_KEY, state: 'pending' });
  data = JSON.stringify({ a: pending('a'), b: pending('b') });
  const activate = id => store.activate(id, 'host', 'client', CLIENT_KEY, 'key', validConfig());
  await Promise.all([activate('a'), store.removeByHost('b')]);
  assert.equal(JSON.parse(data).a.state, 'active');
  assert.equal(JSON.parse(data).b, undefined);
  await assert.rejects(activate('b'), /失效/);
});
