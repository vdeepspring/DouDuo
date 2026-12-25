// 选档不能选到 format=dash（只有画面没有声音）。
const { readSource } = require('./source_files.js');
const fs = require('fs'), path = require('path'), assert = require('assert');
const s = readSource(path.join(__dirname, '..', 'DouDuo', 'DouyinFeedView.swift'));
const cut = (from, to) => { const i = s.indexOf(from); assert(i > 0, from); return s.slice(i, s.indexOf(to, i)); };
const unesc = t => t.replace(/\\\\/g, '\\');
eval(unesc(cut('const pickPlay = l =>', 'const mapA = a =>')).replace(/const (\w+) =/g, 'var $1 ='));
const g = (n, br, fmt, h265) => ({ gear_name: n, bit_rate: br, format: fmt, is_h265: h265 ? 1 : 0, play_addr: { url_list: ['https://v/' + n + '/' + fmt] } });
const v = { bit_rate: [
  g('normal_1080_0', 887632, 'mp4'), g('normal_1080_0', 825611, 'dash'), g('normal_540_0', 767142, 'mp4'),
  g('low_540_0', 575350, 'mp4'), g('adapt_low_540_0', 417319, 'mp4'), g('adapt_low_540_0', 355326, 'dash'),
  g('540_2_1', 277465, 'mp4', 1), g('540_2_1', 225025, 'dash', 1), g('540_3_1', 188243, 'mp4', 1), g('540_3_1', 150000, 'dash', 1),
] };
for (const [name, pick] of [['bestRate', bestRate], ['fastRate', fastRate], ['saverRate', saverRate]]) {
  const r = pick(v); assert(r, name); assert.strictEqual(r.format, 'mp4', name + ' picked ' + r.gear_name + ' ' + r.format);
}
assert.strictEqual(saverRate(v).gear_name, '540_3_1', '省流量档 = 带声音里码率最低的 ≥540p');
// 老数据没有 format 字段：照常可选
assert(saverRate({ bit_rate: [{ gear_name: '540_2_1', bit_rate: 1, play_addr: { url_list: ['x'] } }] }));
const gs = gearList(v);
assert.deepStrictEqual(gs.map(x => x.res), [1080, 540], '每个分辨率一档，高到低');
assert.strictEqual(gs[0].url, 'https://v/normal_1080_0/mp4', '1080 选带声音的 mp4');
assert.strictEqual(gs[1].url, 'https://v/normal_540_0/mp4', '540 选有效码率最高的一档');
// 帧率：画质相近优先高帧；高帧档清晰度更低或码率差太多就不换
const f = (n, br, h265, FPS) => {
  const r = { ...g(n, br, 'mp4', h265), FPS }, m = /_(720|1080|1440|4)_/.exec(n), w = m[1] === '4' ? 2160 : +m[1];
  r.play_addr = { ...r.play_addr, width: w, height: w * 16 / 9 }; return r; // 4K 档名只写 4，清晰度要看宽高
};
const best = (...r) => bestRate({ bit_rate: r }).gear_name;
assert.strictEqual(best(f('normal_1080_0', 485, 0, 30), f('adapt_lowest_1440_1', 306, 1, 60)), 'adapt_lowest_1440_1', '画质相近选 60 帧');
assert.strictEqual(best(f('normal_1080_0', 485, 0, 30), f('adapt_lowest_1440_1', 100, 1, 60)), 'normal_1080_0', '高帧档码率差太多不换');
assert.strictEqual(best(f('normal_1080_0', 485, 0, 30), f('normal_720_0', 480, 0, 60)), 'normal_1080_0', '不为高帧降清晰度');
assert.strictEqual(best(f('adapt_lowest_4_1', 900, 1, 60), f('adapt_lowest_1440_1', 600, 1, 60)), 'adapt_lowest_4_1', '本来就是高帧照旧');
assert.strictEqual(best(f('normal_1080_0', 485, 0, 30), { ...f('adapt_lowest_1440_1', 400, 1, 60), format: 'dash' }), 'normal_1080_0', '没声音的高帧档不选');
console.log('ok gear audio');
