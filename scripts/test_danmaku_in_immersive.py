#!/usr/bin/env python3
"""沉浸模式弹幕照常显示，只跟随弹幕开关（不跟清屏 / 沉浸走）。"""
from source_files import read_source
import pathlib, re, sys
src = (pathlib.Path(__file__).resolve().parent.parent / 'DouDuo' / 'ShortVideoPlayer.swift').read_text(encoding='utf-8')
errs = []
m = re.search(r'if ([^\n{]*)\{\s*DYDanmakuLayer\(items: danmaku', src)
if not m: errs.append('找不到弹幕层')
else:
    cond = m.group(1)
    if 'cleanScreen' in cond: errs.append('弹幕层不能再挂 cleanScreen：沉浸时弹幕会消失')
    if 'isActive' not in cond: errs.append('弹幕层必须只在当前页显示（isActive）')
# 弹幕层不能吃点击
dm = read_source(pathlib.Path(__file__).resolve().parent.parent / 'DouDuo' / 'DouyinExtras.swift')
seg = dm[dm.index('struct DYDanmakuLayer'):].split('// MARK:')[0]
if '.allowsHitTesting(false)' not in seg: errs.append('弹幕层必须 allowsHitTesting(false)，否则会挡按钮')
print('\n'.join(errs) or 'ok'); sys.exit(1 if errs else 0)
