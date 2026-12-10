const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, '../DouDuo/DYPassportVerify.swift'), 'utf8');
const body = source.match(/static let runJS = #"""([\s\S]*?)"""#/)[1];

function page({ noSDK = false, noRuntime = false, runtimeDelay = 0, origin = 'https://www.douyin.com' } = {}) {
    let calls = 0;
    let loads = 0;
    let complete;
    const sdk = { init() {}, verify(conf) {
        assert.equal(conf.challenge, 'fixture');
        calls++;
        return new Promise(resolve => { complete = resolve; });
    } };
    const req = () => noSDK ? null : sdk;
    req.e = async () => {};
    const self = noRuntime ? {} : { webpackChunkdouyin_web: { push([, , load]) {
        if (++loads > runtimeDelay) load(req);
    } } };
    const key = '__fixture';
    const context = vm.createContext({ self, key, location: { origin }, decision: '{"challenge":"fixture"}', setTimeout: f => { queueMicrotask(f); } });
    return {
        probe: () => vm.runInContext(`(async () => { ${body} })()`, context),
        calls: () => calls,
        overwriteResult: () => Reflect.set(self, key, () => '{"status":true,"stage":"done"}'),
        complete: async status => {
            complete({ status });
            await new Promise(setImmediate);
        },
    };
}

(async () => {
    const old = page();
    const read = async p => JSON.parse(await Promise.race([
        p.probe(), new Promise((_, reject) => setTimeout(() => reject(new Error('WebKit call must return before the user completes verification')), 100)),
    ]));
    assert.equal((await read(old)).stage, 'preparing');
    assert.equal((await read(old)).stage, 'verifying');
    assert.equal(old.calls(), 1, 'polling must not start duplicate challenges');
    assert.equal(old.overwriteResult(), false, 'the page cannot overwrite the getter with a success result');

    // Full document replacement loses the old challenge state; start from the new page.
    const fresh = page();
    assert.equal((await read(fresh)).stage, 'preparing');
    await old.complete(true);
    assert.equal((await read(fresh)).status, false, 'old document cannot confirm the new one');
    assert.equal(fresh.calls(), 1);
    await fresh.complete(true);
    assert.deepEqual(await read(fresh), { status: true, stage: 'done', msg: null });

    const denied = page();
    await read(denied);
    await denied.complete(false);
    assert.equal((await read(denied)).status, false);
    assert.equal((await read(denied)).stage, 'done');

    const missing = page({ noSDK: true });
    await read(missing);
    assert.equal((await read(missing)).stage, 'no-sdk');
    assert.equal(missing.calls(), 0);

    const lateRuntime = page({ runtimeDelay: 3 });
    assert.equal((await read(lateRuntime)).stage, 'preparing');
    await new Promise(setImmediate);
    assert.equal((await read(lateRuntime)).stage, 'verifying', 'transient runtime failure must retry');
    assert.equal(lateRuntime.calls(), 1);

    const unloaded = page({ noRuntime: true });
    await read(unloaded);
    await new Promise(setImmediate);
    assert.equal((await read(unloaded)).stage, 'no-require');
    assert.equal(unloaded.calls(), 0);

    const foreign = page({ origin: 'https://example.test' });
    assert.equal(await foreign.probe(), null);
    assert.equal(foreign.calls(), 0);
    console.log('Passport verification: pending challenge, navigation replacement, success, rejection and missing SDK passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
