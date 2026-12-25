#!/usr/bin/env python3
"""左下角小黄车横屏贴左缘时要避开灵动岛：相交就整行往屏内让。不联网、不编译。"""
from source_files import read_source
from pathlib import Path
import sys
root = Path(__file__).resolve().parents[1] / "DouDuo"
feed = read_source(root / "DouyinFeedView.swift")
lay = (root / "DouyinDuoLayout.swift").read_text()
row = feed.split("if let product = item.product {")[1].split("HStack(spacing: 10) {")[0]
ok = all([
    ".modifier(DYIslandSideAvoid())" in row,
    "struct DYIslandSideAvoid: ViewModifier" in lay,
    "DYCameraCutout.islandInWindow()" in lay,                       # 直板机灵动岛位置的来源（进度圈同一份）
    "!DYDuoMetrics.isDuoHardware, let island" in lay,               # Duo 外屏走系统遮挡区，不重复读
    "if island.midX < windowWidth / 2 { return island.maxX + gap - frame.minX }" in lay,
    "return island.minX - gap - frame.maxX" in lay,                 # 岛在右边（另一个横屏方向）往左让
    "guard frame.width > 1" in lay and "island.minY < frame.maxY, island.maxY > frame.minY" in lay,  # 竖向不相交（竖屏）不动
])
print(("PASS" if ok else "FAIL") + " 小黄车横屏避开灵动岛")
sys.exit(0 if ok else 1)
