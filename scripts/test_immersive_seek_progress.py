#!/usr/bin/env python3
"""沉浸模式横滑快进：要有预览 / 目标时间，并临时显示进度条；平时仍不画。"""
import pathlib, re, sys
p = (pathlib.Path(__file__).resolve().parent.parent / "DouDuo" / "ShortVideoPlayer.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

check("if seeking && !cleanScreen {\n                seekHUD" not in p, "快进预览不再被沉浸挡住")
check(re.search(r"if seeking \{\n\s+seekHUD", p) is not None, "拖动中显示预览和目标时间")
check("isActive && (seeking || fullPicture || userPaused && !cleanScreen)" in p and "if showsProgress {" in p, "暂停后才画进度条；沉浸只在拖动时临时画")
check(".allowsHitTesting(!cleanScreen || fullPicture)" in p, "沉浸里的临时进度条不吃手势")
sys.exit(1 if fails else 0)
