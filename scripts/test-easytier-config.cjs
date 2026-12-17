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
  for (const port of [47984, 47989, 48010]) {
    assert.match(toml, new RegExp(`bind_addr = "127\\.0\\.0\\.3:${port}"`));
    assert.match(toml, new RegExp(`dst_addr = "10\\.127\\.0\\.1:${port}"`));
  }
  for (const port of [47998, 47999, 48000, 48001]) {
    assert.match(toml, new RegExp(`proto = "udp"[\\s\\S]*bind_addr = "127\\.0\\.0\\.3:${port}"`));
  }
  assert.match(toml, /uri = "udp:\/\/192\.0\.2\.10:11010"/);
});

test('instance names are stable and EasyTier-safe', () => {
  assert.equal(instanceName('12345678-1234-1234-1234-123456789ABC'),
    'ml-direct-12345678123412341234123456789abc');
  assert.equal(instanceName(''), 'ml-direct-host');
});
