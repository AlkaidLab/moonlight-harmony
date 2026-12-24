const test = require('node:test');
const assert = require('node:assert/strict');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

const webUrl = 'https://example.com/profile';
const appUri = 'bilibili://space/123';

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
      const { openSocialLink } = loadArkTsModule('entry/src/main/ets/utils/SocialLink.ets', {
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

      await openSocialLink(webUrl, scenario === 'no scheme configured' ? undefined : appUri);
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
