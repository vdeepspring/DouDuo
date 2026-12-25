// Executes the actual DouyinBridge.diggJS payload from DouDuo/DouyinFeedView.swift in Node vm.
const { readSource } = require('./source_files.js');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const assert = require('node:assert/strict');

const feedSource = readSource(path.join(__dirname, '../DouDuo/DouyinFeedView.swift'));
const match = feedSource.match(/private static let diggJS = #"""\n([\s\S]*?)\n\s*"""#/);
assert(match, 'missing DouyinBridge.diggJS');
const diggJS = match[1];

let failed = 0;
async function test(name, fn) {
  try {
    await fn();
    console.log('PASS', name);
  } catch (e) {
    failed++;
    console.error('FAIL', name, e.stack || e.message);
  }
}

async function runDigg({
  id = '7001',
  type = '1',
  itemType = '0',
  sdkOk = true,
  response = { s: 200, t: JSON.stringify({ status_code: 0 }), h: '' },
} = {}) {
  let reqCount = 0;
  let sentMethod = null;
  let sentURL = null;
  let sentBody = null;
  const ctx = {
    id,
    type,
    itemType,
    URLSearchParams,
    q: () => 'device_platform=webapp&aid=6383',
    parse: t => { try { return JSON.parse(t); } catch { return null; } },
    sdkReady: async () => sdkOk,
    req: async (method, url, body) => {
      reqCount++;
      sentMethod = method;
      sentURL = url;
      sentBody = new URLSearchParams(body);
      return response;
    },
  };
  const raw = await vm.runInNewContext(`(async () => {\n${diggJS}\n})()`, ctx);
  return { out: JSON.parse(raw), reqCount, sentMethod, sentURL, sentBody };
}

(async () => {
  await test('valid HTTP 200 with status_code 0 returns ok payload', async () => {
    const { out, reqCount, sentMethod, sentURL, sentBody } = await runDigg({
      id: '71234',
      type: '1',
      itemType: '0',
      response: { s: 200, t: JSON.stringify({ status_code: 0, is_digg: 0 }), h: '' },
    });
    assert.equal(reqCount, 1);
    assert.equal(sentMethod, 'POST');
    assert.match(sentURL, /^\/aweme\/v1\/web\/commit\/item\/digg\/\?/);
    assert.equal(sentBody.get('aweme_id'), '71234');
    assert.equal(sentBody.get('item_type'), '0');
    assert.equal(sentBody.get('type'), '1');
    assert.equal(out.status, 200);
    assert.equal(out.statusCode, 0);
    assert.equal(out.hooked, true);
    assert.equal(out.verify, null);
    assert.equal(out.bdt, 0);
  });

  await test('xigua video passes item_type 1 in POST body', async () => {
    const { out, sentBody } = await runDigg({
      id: '79999',
      type: '0',
      itemType: '1',
      response: { s: 200, t: JSON.stringify({ status_code: 0 }), h: '' },
    });
    assert.equal(sentBody.get('item_type'), '1');
    assert.equal(sentBody.get('type'), '0');
    assert.equal(out.statusCode, 0);
  });

  await test('sdkReady failure aborts before POST and marks hooked=false', async () => {
    const { out, reqCount } = await runDigg({ sdkOk: false });
    assert.equal(reqCount, 0);
    assert.equal(out.status, 403);
    assert.equal(out.statusCode, null);
    assert.equal(out.hooked, false);
    assert.match(out.msg, /未就绪/);
  });

  await test('empty HTTP 200 sets null statusCode and explicit failure message', async () => {
    const { out } = await runDigg({ response: { s: 200, t: '', h: '' } });
    assert.equal(out.status, 200);
    assert.equal(out.statusCode, null);
    assert.equal(out.hooked, true);
    assert.match(out.msg, /空响应/);
  });

  await test('HTTP 200 {} without status_code leaves statusCode null', async () => {
    const { out } = await runDigg({ response: { s: 200, t: '{}', h: '' } });
    assert.equal(out.status, 200);
    assert.equal(out.statusCode, null);
  });

  await test('passport verify header on blocked response surfaces verify decision', async () => {
    const { out } = await runDigg({
      response: {
        s: 200,
        t: '',
        h: '\nx-tt-logid: 123\r\nx-tt-verify-passport-decision: {"decision":"sms"}\r\n',
      },
    });
    assert.equal(out.statusCode, null);
    assert.equal(out.verify, '{"decision":"sms"}');
    assert.equal(out.bdt, 0);
  });

  await test('bdturing header on blocked response sets bdt=1', async () => {
    const { out } = await runDigg({
      response: {
        s: 200,
        t: '',
        h: '\nx-vc-bdturing-parameters: {"subtype":"slide"}\r\n',
      },
    });
    assert.equal(out.bdt, 1);
  });

  await test('status -10 reports missing native signing ticket', async () => {
    const { out } = await runDigg({ response: { s: -10, t: '', h: '' } });
    assert.equal(out.status, -10);
    assert.equal(out.statusCode, null);
    assert.match(out.msg, /票据/);
  });

  await test('successful status_code 0 ignores stray verification headers', async () => {
    const { out } = await runDigg({
      response: {
        s: 200,
        t: JSON.stringify({ status_code: 0 }),
        h: '\nx-tt-verify-passport-decision: {"decision":"ignored"}\r\nx-vc-bdturing-parameters: 1\r\n',
      },
    });
    assert.equal(out.statusCode, 0);
    assert.equal(out.verify, null);
    assert.equal(out.bdt, 0);
  });

  process.exitCode = failed ? 1 : 0;
})();
