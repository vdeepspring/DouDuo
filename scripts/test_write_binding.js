#!/usr/bin/env node
// A write sent before the page binds it to the login gets the login revoked. Runs the real snippet on a fake clock.
const { readSource } = require('./source_files.js');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const read = f => readSource(path.join(__dirname, '../DouDuo', f));
const feed = read('DouyinFeedView.swift');
const start = feed.indexOf('static let bindingJS = #"""');
const snippet = feed.slice(feed.indexOf('\n', start), feed.indexOf('"""#', start));

// `page(ms)` is what the page looks like `ms` after the write was asked for.
async function run(page) {
  let now = 1_000_000;
  const begin = now, window = {}, document = {};
  const refresh = () => { const { readyState = 'complete', ...rest } = page(now - begin); document.readyState = readyState; Object.assign(window, rest); };
  refresh();
  const ctx = { window, document, Promise, Date: { now: () => now }, setTimeout: (ok, ms) => { now += ms; refresh(); setImmediate(ok); } };
  const sent = await vm.runInNewContext(`(async () => {${snippet}\nreturn 'sent'; })()`, ctx);
  return { sent, after: now - begin, again: () => vm.runInNewContext(`(async () => {${snippet}\nreturn 'sent'; })()`, ctx) };
}

(async () => {
  let r = await run(ms => ({ bdms: {}, DTraitSDK: ms >= 2000 ? {} : undefined }));
  assert.equal(r.sent, 'sent');
  assert.ok(r.after >= 2500 && r.after < 2800, 'waits for DTraitSDK plus half a second, got ' + r.after);
  assert.equal(await r.again(), 'sent');

  r = await run(() => ({ bdms: {}, DTraitSDK: undefined }));
  assert.equal(r.sent, 'ddUnbound', 'a page that never binds must not send');
  assert.ok(r.after >= 10000 && r.after < 10300);

  r = await run(ms => ({ bdms: {}, DTraitSDK: {}, ucSecureConsumerSDK: { getStatus: () => ({ state: ms >= 3000 ? 'ready' : 'init' }) } }));
  assert.ok(r.sent === 'sent' && r.after >= 3500, 'an SDK that reports a status must report ready');

  r = await run(ms => ({ readyState: ms >= 1000 ? 'complete' : 'interactive', bdms: {}, DTraitSDK: {} }));
  assert.ok(r.sent === 'sent' && r.after >= 1500);

  // One place sends every page script, so one place holds writes back.
  const call = feed.slice(feed.indexOf('func call(_ body: String'), feed.indexOf('func reportWatch('));
  assert.match(call, /isWrite && !DYNativeJS\.isPostRead\(body\) \? Self\.bindingJS : ""/);
  assert.match(call, /s == Self\.unboundReply/);
  assert.equal(feed.match(/static let unboundReply = "(\w+)"/)[1], 'ddUnbound');
  assert.equal((call.match(/callAsyncJavaScript/g) || []).length, 1);
  console.log('PASS writes wait until the page binds them to the login');
})().catch(e => { console.error(e); process.exit(1); });
