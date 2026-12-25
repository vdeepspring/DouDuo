#!/usr/bin/env python3
"""推荐列表为空时（冷启动 / 下拉刷新）拿到第一条就返回，不为凑满 6 条连拉好几页。"""
from source_files import read_source
import pathlib, re, sys
src = read_source(pathlib.Path(__file__).resolve().parent.parent / "DouDuo/DouyinFeedView.swift")
body = src[src.index("func loadMore(_ bridge: DouyinBridge"):]
body = body[:body.index("func reset()")]
errs = []
if "let firstScreen = items.isEmpty" not in body: errs.append("没有区分首屏")
if not re.search(r"while added < enough &&", body): errs.append("循环仍按 want 凑满")
if "let enough = firstScreen ? 1 : want" not in body: errs.append("首屏门槛不是 1 条")
if errs: print("FAIL:", "; ".join(errs)); sys.exit(1)
print("PASS: first screen returns after the first playable item")
