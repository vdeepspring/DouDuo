#!/usr/bin/env python3
"""弹幕列表不能挂在视频页本身的可观察对象上：拉取时每秒追加一批，
会让整页（含右侧「更多」菜单、半折叠触控板里的功能栏）重算，展开的菜单滚动位置被重置。"""
from source_files import read_source
import pathlib, re, sys
root = pathlib.Path(__file__).resolve().parent.parent / 'DouDuo'
model = (root / 'DYDanmakuInput.swift').read_text(encoding='utf-8')
feed = read_source(root / 'DouyinFeedView.swift')
errs = []
m = re.search(r'final class DYDanmakuModel: ObservableObject \{(.*?)\n\}\n', model, re.S)
if not m: errs.append('找不到 DYDanmakuModel')
elif re.search(r'@Published var items', m.group(1)):
    errs.append('DYDanmakuModel 不能再直接 @Published items（视频页会跟着每批弹幕重算）')
if 'final class DYDanmakuFeed: ObservableObject' not in model or '@Published var items' not in model:
    errs.append('缺少独立的 DYDanmakuFeed')
if 'dm.items' in feed:
    errs.append('视频页不能直接读 dm.items，要经 DYDanmakuFed 包装')
if feed.count('DYDanmakuFed(feed: dm.feed') != 1:
    errs.append('视频页的播放器要挂在 DYDanmakuFed 里')
print('\n'.join(errs) or 'ok'); sys.exit(1 if errs else 0)
