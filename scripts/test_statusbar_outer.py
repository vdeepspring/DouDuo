#!/usr/bin/env python3
"""时间 / 信号：Duo 沉浸播放时藏、暂停就回来；直板机不藏。不联网、不编译。"""
from source_files import read_source
from pathlib import Path
import sys
feed = read_source(Path(__file__).resolve().parents[1] / "DouDuo" / "DouyinFeedView.swift")
ok = all([
    "guard immersiveOn, DYDuoMetrics.isDuoHardware, !DYImmersiveState.shared.fullPicture else { return false }\n        return DYImmersiveState.shared.on\n" in feed,
    ".onChange(of: statusBarHidden, initial: true)" in feed,
    "guard tab != .live, !DYPlaybackVisibility.shared.paused else { return false }" in feed,
])
print(("PASS" if ok else "FAIL") + " 时间 / 信号只有沉浸时才藏")
sys.exit(0 if ok else 1)
