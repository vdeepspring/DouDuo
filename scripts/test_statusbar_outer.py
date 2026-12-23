#!/usr/bin/env python3
"""时间 / 信号只有沉浸时才藏；直板机默认不藏，Duo 外屏由设置决定。不联网、不编译。"""
from pathlib import Path
import sys
feed = (Path(__file__).resolve().parents[1] / "DouDuo" / "DouyinFeedView.swift").read_text()
ok = all([
    "if !DYDuoMetrics.isDuoHardware { return immersiveOn && DYImmersiveState.shared.on && barImmersiveHide }" in feed,
    "        if hingeClosed && outerStatusShown { return false }\n        // 时间 / 信号本来就在侧栏顶上，不挡画面，只有沉浸才藏\n        return DYImmersiveState.shared.on\n" in feed,
    "guard immersiveOn, DYDuoMetrics.isDuoHardware else { return false }" in feed,
    ".onChange(of: statusBarHidden, initial: true)" in feed,
    # 设置「外屏显示时间 / 电池」打开时外屏不藏
    "if hingeClosed && outerStatusShown { return false }" in feed,
    "guard tab != .live, !DYPlaybackVisibility.shared.paused else { return false }" in feed,
])
print(("PASS" if ok else "FAIL") + " 时间 / 信号只有沉浸时才藏")
sys.exit(0 if ok else 1)
