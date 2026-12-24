const test = require('node:test');
const assert = require('node:assert/strict');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

const source = 'entry/src/main/ets/utils/SocialLink.ets';
const profiles = ['BILIBILI', 'XIAOHONGSHU', 'DOUYIN', 'HEYBOX'];
const links = loadArkTsModule(source, {}, profiles);
const { appUri } = links.BILIBILI;

test('social profiles use HTTPS and only query declared schemes', () => {
  const manifest = require('node:fs').readFileSync(
    require('node:path').join(__dirname, '../entry/src/main/module.json5'), 'utf8');
  const { querySchemes } = JSON.parse(manifest).module;
  for (const link of Object.values(links)) {
    assert.equal(new URL(link.webUrl).protocol, 'https:');
    if (link.appUri) assert.ok(querySchemes.includes(new URL(link.appUri).protocol.slice(0, -1)));
  }
  assert.equal(new URL(appUri).pathname, new URL(links.BILIBILI.webUrl).pathname);
});

const cases = [
  ['verified link succeeds', ['app']],
  ['scheme succeeds', ['app', 'query', 'scheme']],
  ['scheme unavailable', ['app', 'query', 'web']],
  ['query fails', ['app', 'query', 'web']],
  ['scheme fails', ['app', 'query', 'scheme', 'web']],
  ['no scheme configured', ['app', 'web']],
  ['no browser', ['app', 'query', 'web', 'toast']]
];

for (const [scenario, expected] of cases) {
  for (const sdkApiVersion of [12, 20, 21, 26]) {
    test(`social link API ${sdkApiVersion}: ${scenario}`, async () => {
      const calls = [];
      const context = {
        async openLink(url, options) {
          calls.push([url, { ...options }]);
          if (options.appLinkingOnly && scenario !== 'verified link succeeds') throw Error('no app');
          if (url === appUri && scenario === 'scheme fails') throw Error('launch failed');
          if (scenario === 'no browser') throw Error('no browser');
        }
      };
      const { openSocialLink } = loadArkTsModule(source, {
        UI: { get: () => ({ getHostContext: () => context }) },
        deviceInfo: { sdkApiVersion },
        bundleManager: {
          canOpenLink(uri) {
            calls.push(['query', uri]);
            if (scenario === 'query fails') throw Error('query failed');
            return scenario === 'scheme succeeds' || scenario === 'scheme fails';
          }
        },
        ToastQueue: { show: ({ message }) => calls.push(['toast', message]) }
      }, ['openSocialLink']);

      const link = scenario === 'no scheme configured' ? links.DOUYIN : links.BILIBILI;
      const { webUrl } = link;
      await openSocialLink(link);
      const fallback = { appLinkingOnly: false };
      if (sdkApiVersion >= 21) fallback.hideFailureTipDialog = true;
      const steps = {
        app: [webUrl, { appLinkingOnly: true }],
        query: ['query', appUri],
        scheme: [appUri, fallback],
        web: [webUrl, fallback],
        toast: ['toast', '无法打开链接']
      };
      assert.deepEqual(calls, expected.map(step => steps[step]));
    });
  }
}
