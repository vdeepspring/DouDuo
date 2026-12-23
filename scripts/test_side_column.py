#!/usr/bin/env python3
"""概念模式单列侧栏：画面摆放的几何（编译真代码跑）、生效范围、接入点。"""
import pathlib, re, subprocess, sys, tempfile
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
col = (R / "DYSideColumn.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
chrome = (R / "DYConceptChrome.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

check("DDChromeMode.conceptRail.rawValue" in col and "DYDuoMetrics.isDuoHardware" in col, "只在 Duo 的概念模式生效")
check("videoVisible ? 3 : 4" in col and "44 : 36" in chrome, "看视频时三格，每格 44pt")
check("onContextMenu: sideColumn && onBack == nil" in feed, "没有「更多」键时长按画面中间打开")
check("if hingeClosed && sideColumn { return DYImmersiveState.shared.on }" in feed, "外屏时间 / 信号不藏，沉浸除外")
check("|| commentRailSettle }" in feed, "评论打开时整列收起")

check(".glassEffect(.clear.interactive(), in: .capsule)" in col and chrome.count("DYSideColumnGlass()") == 2, "两根胶囊同一种高透明玻璃")
check("0.35 * min(1, max(0, (luma - 0.2) / 0.35))" in col, "亮画面才在胶囊背后垫暗，最多 35%")
check('DYSideColumn.icon("heart", on: liked)' in feed and 'DYSideColumn.icon("star", on: collected)' in feed, "图标描边，点过才实心")
check("hingeClosed && feedHost.height > feedHost.width ? DYSideColumn.width : 0" in feed, "顶部频道按画面宽度居中")

i = col.index("nonisolated static func placement")
fn = col[i:col.index("\n    }\n", i) + 7].replace("nonisolated ", "")
src = "import Foundation\nenum G {\n" + fn + """}
func ok(_ c: Bool, _ m: String) { print((c ? "PASS " : "FAIL ") + m); if !c { exit(1) } }
let v = CGSize(width: 466, height: 678), c: CGFloat = 84
let tall = G.placement(viewport: v, videoAspect: 9.0 / 16, column: c)
let tallW = 678 * 9.0 / 16
ok(tall.scale == 1, "9:16 满高不缩")
ok(abs((466 - tallW) / 2 + tall.x) < 0.01, "9:16 左缘贴屏幕左边")
let wide = G.placement(viewport: v, videoAspect: 16.0 / 9, column: c)
let wideW = 466 * wide.scale
ok(abs(wideW - 382) < 0.01 && abs((466 - wideW) / 2 + wide.x) < 0.01, "横屏视频缩到侧栏左边，不进侧栏")
let open = G.placement(viewport: CGSize(width: 951, height: 669), videoAspect: 9.0 / 16, column: c)
ok(open.scale == 1 && open.x == 0, "横着的屏不挪画面")
"""
with tempfile.TemporaryDirectory() as d:
    f = pathlib.Path(d) / "main.swift"; f.write_text(src)
    b = subprocess.run(["swiftc", str(f), "-o", d + "/t"], capture_output=True, text=True)
    if b.returncode: check(False, "几何代码能单独编译\n" + b.stderr)
    else:
        r = subprocess.run([d + "/t"], capture_output=True, text=True); print(r.stdout, end="")
        if r.returncode: fails.append("几何")
sys.exit(1 if fails else 0)
