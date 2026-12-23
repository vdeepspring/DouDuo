#!/usr/bin/env node
// 「发送」位置的网页按钮：只有选中的那个人能点，且必须是真人点击、视频对得上。合成 DOM，不联网、不发送。
'use strict';
const assert = require('node:assert/strict'), fs = require('node:fs'), path = require('node:path'), vm = require('node:vm');
const swift = fs.readFileSync(path.join(__dirname, '../DouDuo/DYForwardTapSend.swift'), 'utf8');
const script = swift.match(/static let aimJS = #"""([\s\S]*?)"""#/)[1];
const panelSel = '[data-e2e="video-share-container"]';
class El {
  constructor(a = {}) { this.attrs = a; this.children = []; this.style = {}; this.textContent = ''; this.isConnected = true; }
  setAttribute(k, v) { this.attrs[k] = v; } getAttribute(k) { return this.attrs[k] ?? null; }
  hasAttribute(k) { return Object.hasOwn(this.attrs, k); } removeAttribute(k) { delete this.attrs[k]; }
  appendChild(n) { this.children = this.children.filter(c => c !== n); n.parentElement = this; this.children.push(n); return n; }
  get lastElementChild() { return this.children.at(-1); }
  contains(e) { return e === this || this.children.some(c => c.contains(e)); }
  matches(s) { return s.startsWith('[') && this.hasAttribute(s.slice(1, -1).split('=')[0]); }
  querySelectorAll(s) { return this.children.flatMap(c => [...(c.matches(s) ? [c] : []), ...c.querySelectorAll(s)]); }
  closest(s) { return this.matches(s) ? this : this.parentElement?.closest(s) ?? null; }
}
function load() {
  const panel = new El({'data-e2e': 'video-share-container'}), mid = panel.appendChild(new El()), list = mid.appendChild(new El());
  const env = {now: 0, posts: [], panel, bound: '222', location: {pathname: '/video/222'}, on: {}, covered: false, observers: []};
  env.add = (id, y) => list.appendChild(new El({style: `transform: translateY(${y}px)`})).appendChild(new El()).appendChild(new El({'data-userid': id}));
  const head = new El();
  const document = {head, documentElement: {}, querySelector: s => s === panelSel ? env.panel : null,
    querySelectorAll: s => s === '[data-dd-aim]' ? env.panel.querySelectorAll(s) : [],
    getElementById: id => head.children.find(e => e.id === id), createElement: () => new El(),
    elementFromPoint: () => env.covered ? new El() : env.panel.querySelectorAll('[data-dd-aim]')[0] ?? null,
    addEventListener(k, f) { env.on[k] = f; }};
  const window = {__ddNativeForward: {boundWork: () => env.bound}, webkit: {messageHandlers: {ddPick: {postMessage: s => env.posts.push(JSON.parse(s))}}}};
  vm.runInNewContext(script, {document, window, location: env.location, performance: {now: () => env.now}, Date, JSON,
    MutationObserver: class { constructor(f) { env.observers.push(f); } observe() {} }, setTimeout: f => { f(); }, clearTimeout() {}});
  env.api = window.__ddAim;
  env.set = (uid, session = 's1', work = '222') => env.api.set({uid, session, work, h: 48, w: 300, label: '发送给 甲'});
  env.down = (t, trusted = true) => env.on.pointerdown({target: t, isPrimary: true, isTrusted: trusted});
  env.up = (t, {trusted = true, detail = 1} = {}) => {
    let stop = 0;
    env.on.click({target: t, isTrusted: trusted, detail, preventDefault() { stop++; }, stopImmediatePropagation() { stop++; }});
    assert.ok(stop === 0 || stop === 2);
    return stop === 0;
  };
  env.tap = (t, o) => { env.down(t, o?.trusted ?? true); return env.up(t, o); };
  return env;
}
let n = 0; const check = (name, f) => { f(); n++; console.log('PASS', name); };

check('选中的人就绪，点一下只放行一次', () => {
  const e = load(), a = e.add('a', 0), b = e.add('b', 80);
  assert.equal(e.set('a'), 'ready');
  assert.ok(a.hasAttribute('data-dd-aim') && !b.hasAttribute('data-dd-aim'));
  assert.equal(e.tap(a), true);
  assert.deepEqual(e.posts.at(-1), {k: 'tap', session: 's1', uid: 'a', trusted: true});
  assert.equal(e.tap(a), false, '没出结果前不能再点');
});
check('别人的按钮、脚本点击一律拦住', () => {
  const e = load(), a = e.add('a', 0), b = e.add('b', 80);
  e.set('a');
  assert.equal(e.tap(b), false);
  assert.equal(e.tap(a, {trusted: false}), false);
  e.down(a, false); assert.equal(e.up(a), false, '按下是脚本触发也不行');
  assert.equal(e.posts.filter(p => p.k === 'tap').length, 0);
});
check('按下后换人，抬起不能发给新人', () => {
  const e = load(), a = e.add('a', 0), b = e.add('b', 80);
  e.set('a'); e.down(a); e.set('b', 's2');
  assert.equal(e.up(a), false); assert.equal(e.up(b), false);
  assert.equal(e.tap(b), true);
});
check('同一个按钮被网页换成别人，不能发', () => {
  const e = load(), a = e.add('a', 0); e.set('a'); e.down(a); a.setAttribute('data-userid', 'z');
  assert.equal(e.up(a), false);
});
check('组件还绑着上一条视频，不能点', () => {
  const e = load(), a = e.add('a', 0); e.bound = '111';
  assert.equal(e.set('a'), 'wait'); assert.ok(!a.hasAttribute('data-dd-aim'));
  e.bound = '222'; assert.equal(e.set('a'), 'ready');
  e.down(a); e.bound = '111'; assert.equal(e.up(a), false, '抬手前视频变了也要拦');
});
check('名单没到齐时等，稳定后才说没有这个人', () => {
  const e = load(); e.add('b', 0);
  assert.equal(e.set('a'), 'wait');
  e.now = 1900; assert.equal(e.set('a'), 'wait');
  e.now = 2100; assert.equal(e.set('a'), 'missing');
  e.add('a', 80); assert.equal(e.set('a'), 'ready');
});
check('同一个编号出现两次不猜', () => { const e = load(); e.add('a', 0); e.add('a', 80); e.set('a'); e.now = 2500; assert.equal(e.set('a'), 'missing'); });
check('按钮没铺满或不可用时不算就绪', () => {
  const e = load(), a = e.add('a', 0); e.covered = true; assert.equal(e.set('a'), 'covered');
  e.covered = false; a.disabled = true; assert.equal(e.set('a'), 'wait');
});
check('旁白激活没有按下事件也能发', () => { const e = load(), a = e.add('a', 0); e.set('a'); assert.equal(e.up(a, {detail: 0}), true); });
check('没选人时脚本不干预官网页', () => { const e = load(), a = e.add('a', 0); assert.equal(e.tap(a), true); assert.equal(e.posts.length, 0); });
console.log(`forward aim: ${n} checks passed; real sends=0`);
