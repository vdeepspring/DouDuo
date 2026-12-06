const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const swift = fs.readFileSync(path.join(__dirname, '../DouDuo/DouyinMessages.swift'), 'utf8');
const script = swift.match(/static let pickerJS = #"""([\s\S]*?)"""#/)[1];
const panelSelector = '[data-e2e="video-share-container"]';
class Element {
  constructor(attrs = {}) { this.attrs = attrs; this.style = {}; this.children = []; this.textContent = ''; }
  setAttribute(k, v) { this.attrs[k] = v; }
  getAttribute(k) { return this.attrs[k] ?? null; }
  removeAttribute(k) { delete this.attrs[k]; }
  appendChild(node) { node.parentElement = this; this.children.push(node); return node; }
  contains(el) { return el === this || this.children.some(c => c.contains(el)); }
  matches(s) { return s.startsWith('[') && Object.hasOwn(this.attrs, s.slice(1, -1).split('=')[0]); }
  querySelectorAll(s) { return this.children.flatMap(c => [...(c.matches(s) ? [c] : []), ...c.querySelectorAll(s)]); }
  querySelector(s) { return this.querySelectorAll(s)[0] ?? null; }
  closest(s) { return this.matches(s) ? this : this.parentElement?.closest(s); }
}
let panel = new Element({'data-e2e': 'video-share-container'});
let list = panel.appendChild(new Element());
const add = (id, offset) => {
  const cell = list.appendChild(new Element({style: `transform: translateY(${offset}px)`}));
  const row = cell.appendChild(new Element());
  return row.appendChild(new Element({'data-userid': id}));
};
const handlers = {};
const posts = [];
let now = 0;
const head = new Element();
const document = {head, documentElement: new Element(), querySelector: s => s === panelSelector ? panel : panel.querySelector(s),
  querySelectorAll: () => [], getElementById: id => head.children.find(e => e.id === id), createElement: () => new Element(),
  addEventListener: (type, handler) => { handlers[type] = handler; }};
const window = {webkit: {messageHandlers: {ddPick: {postMessage: value => posts.push(JSON.parse(value))}}}};
const observers = [];
let scheduled;
vm.runInNewContext(script, {document, window, performance: {now: () => now}, Date,
  MutationObserver: class { constructor(callback) { this.callback = callback; } observe(target) { observers.push({callback: this.callback, target}); } },
  setTimeout: fn => { scheduled = fn; }, clearTimeout: () => { scheduled = undefined; }});
const apply = () => window.__ddPicker.apply({});
const press = target => handlers.pointerdown?.({target, isPrimary: true});
const click = (target, detail = 0) => {
  let stopped = false, prevented = false;
  handlers.click({target, detail, isTrusted: true, preventDefault() { prevented = true; }, stopImmediatePropagation() { stopped = true; }});
  assert.equal(stopped, prevented);
  return !prevented;
};
const first = add('first', 80);
assert.equal(apply(), 0, 'partial contacts must not immediately open the picker');
assert.equal(click(first), false, 'partial list must not send');
now = 1100;
for (let i = 1; i < 11; i++) add(`initial-${i}`, 80 * (i + 1));
assert.equal(apply(), 0);
now = 1750;
for (let i = 0; i < 51; i++) add(`extra-${i}`, 80 * (i + 12));
assert.equal(apply(), 0);
now = 2100;
const incoming = add('incoming', 0);
add('incoming-2', 4800);
assert.equal(apply(), 0, 'late insertion must extend the waiting period');
now = 2900;
assert.equal(apply(), 64);
assert.equal(click(incoming), true);
assert.equal(posts.filter(e => e.k === 'tap').at(-1).uid, 'incoming');
now = 2950;
const late = add('late', -80);
assert.equal(click(late), false, 'unretagged late row must also be blocked');
assert.equal(click(incoming), false, 'late roster change must block existing buttons too');
now = 3800;
assert.equal(apply(), 65);
assert.equal(click(late), true);
assert.equal(posts.filter(e => e.k === 'tap').at(-1).uid, 'late');
press(late);
now = 3900;
late.parentElement.parentElement.setAttribute('style', 'transform: translateY(200px)');
assert.equal(apply(), 0);
now = 4700;
assert.equal(apply(), 65);
assert.equal(click(incoming, 1), false, 'press must not retarget after a same-size reorder');
press(incoming);
assert.equal(click(incoming, 1), true, 'a fresh press can dispatch after the reorder');
panel = new Element({'data-e2e': 'video-share-container'});
list = panel.appendChild(new Element());
const replacement = add('replacement', 0);
for (const o of observers.filter(o => o.target === document.documentElement)) {
  o.callback([{type: 'childList', target: document.documentElement, addedNodes: [panel]}]);
}
scheduled?.();
assert.notEqual(replacement.getAttribute('data-dd-hit'), null, 'a replaced panel is retagged without another apply');
assert.equal(click(replacement), false);
now = 6800;
assert.equal(click(replacement), true);
console.log('PASS: partial batches, late changes, press retargeting and replaced panels');
