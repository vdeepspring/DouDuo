#!/usr/bin/env python3
"""横屏收起标签栏时按钮列怎么摆；按钮列的玻璃底。"""
from source_files import read_source
import pathlib, sys
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
feed = read_source(R / "DouyinFeedView.swift")
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

dock = feed[feed.index("    private var hidesConceptNavForLandscape: Bool {"):feed.index("    /// Duo 展开横放：系统把时间/电池放进右侧竖列")]
check("return hingeClosed && (vSize == .compact || feedHost.width > feedHost.height)" in dock and "return vSize == .compact" in dock, "直板机横屏、Duo 外屏横放都收起标签栏")
_land = dock[dock.index("if hidesConceptNavForLandscape {"):dock.index("        } else if DYImmersiveState", dock.index("if hidesConceptNavForLandscape {"))]
check("DYOrientationLock.landscape.rawValue" in _land, "横屏时只在锁横屏时留一颗解锁按钮")
rail = feed[feed.index("    private func conceptTopRail("):feed.index("    private var hidesConceptNavForLandscape: Bool {")]
check("let navHidden = hidesConceptNavForLandscape" in rail and "DYConceptRailLayout.fitting(h - 24" in rail, "标签栏收起时按钮列按整屏高度取尺寸")
check("navHidden ? max(12, (h - layout.height) / 2)" in rail, "标签栏收起时按钮列上下居中")
chrome = (R / "DYConceptChrome.swift").read_text()
live = (R / "DYFeedLivePage.swift").read_text()
check("func ddConceptRailBackground() -> some View { modifier(DYSideColumnGlass()) }" in chrome, "按钮列共用一种玻璃底")
col = feed[feed.index("    private func conceptColumn("):]
col = col[:col.index(".modifier(DYHoldBoostArea")]
check(".ddConceptRailBackground()" in col and ".ddMediaGlassCapsule()" not in col, "视频按钮列有玻璃底")
check(".ddConceptRailBackground()" in live, "直播卡按钮列有玻璃底")
sys.exit(1 if fails else 0)
