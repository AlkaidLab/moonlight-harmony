// Runs the transient-error group of the production startup self-check
// (NetworkErrorClassifierSelfCheck.ets) in Node. On device that group only writes to
// hilog, so a classifier regression stayed invisible unless someone read the log.
const assert = require('node:assert/strict');
const { test } = require('node:test');
const { loadArkTsModule } = require('./test-helpers/load-arkts.cjs');

const NV_HTTP = 'entry/src/main/ets/service/streaming/NvHttp.ets';
const SELF_CHECK = 'entry/src/main/ets/utils/NetworkErrorClassifierSelfCheck.ets';

test('startup self-check transient-error cases hold against the real NvHttp classifier', () => {
  // The self-check reports each broken case through Logger (tag first, then the text).
  const said = { info: [], warn: [], error: [] };
  const Logger = {
    debug() {},
    info: (tag, ...args) => said.info.push(args.join(' ')),
    warn: (tag, ...args) => said.warn.push(args.join(' ')),
    error: (tag, ...args) => said.error.push(args.join(' '))
  };

  // NvHttp copies the port constants into static fields when the class is defined;
  // nothing else of it runs because the cases only call isTransientNetworkError.
  const { NvHttp } = loadArkTsModule(NV_HTTP,
    { DEFAULT_HTTP_PORT: 47989, DEFAULT_HTTPS_PORT: 47984 }, ['NvHttp']);
  // The self-check reaches the classifier through this binding, so each call can be counted.
  let classified = 0;
  const countedNvHttp = {
    isTransientNetworkError(error) {
      classified++;
      return NvHttp.isTransientNetworkError(error);
    }
  };
  // Only runTransientErrorCases() is invoked, so the self-check's other groups
  // (NetHelper, WakeOnLan, ConnectionPathService, ...) need no bindings here.
  const { NetworkErrorClassifierSelfCheck } = loadArkTsModule(SELF_CHECK,
    { NvHttp: countedNvHttp, Logger }, ['NetworkErrorClassifierSelfCheck']);

  const failed = NetworkErrorClassifierSelfCheck.runTransientErrorCases();

  // A changed KNOWN_AMBIGUOUS_CASE is a notice to review, not a failure, same as on device.
  for (const notice of said.warn) {
    console.log(notice);
  }
  assert.strictEqual(failed, 0, said.error.join('\n'));

  // The summary states how many cases the list holds. An emptied list, or a runner that
  // skips it, would still "pass" on device, so require every listed case to be classified.
  const summary = said.info.find(text => text.includes('transient error classifier self-check'));
  console.log(summary);
  const declared = summary && /\((\d+) cases? \+ equivalence\)/.exec(summary);
  assert.ok(declared && Number(declared[1]) > 0 && classified >= Number(declared[1]),
    `self-check classified ${classified} messages, summary says: ${summary}`);
});
