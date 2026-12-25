#!/usr/bin/env python3
"""图集：手指滑动不算单击；单独打开的视频：返回键停在系统状态栏下面（静音等图标出现时跟着让）。"""
from source_files import read_source
from pathlib import Path
import subprocess, tempfile

R = Path(__file__).resolve().parents[1] / "DouDuo"
G = (R / "DYGalleryMusic.swift").read_text()
S = (R / "DYSideColumn.swift").read_text()
C = (R / "DYConceptChrome.swift").read_text()
F = read_source(R / "DouyinFeedView.swift")

gallery = G[G.index("struct DYImageGallery: View"):]
assert ".simultaneousGesture(TapGesture" not in gallery, "系统点按容差太大，会和翻图一起触发"
assert "DYStillTap(taps: 2)" in gallery and "DYStillTap(taps: 1)" in gallery
tap = G[G.index("struct DYStillTap"):G.index("/// 图集画面（多图左右翻）")]
slop = float(tap.split("slop: CGFloat = ")[1].split()[0])
assert slop < 10, "容差要小于翻页的起滑距离（10 点）"
assert tap.count("if moved(touches) { state = .failed }") == 2, "移动和抬手都要判断"
assert "scroll.isDragging || scroll.isDecelerating" in tap, "翻页没停稳时不算点"

probe = S[S.index("private struct DYBarTopProbe"):S.index("/// 按钮列和顶部频道的底")]
assert ".bar(onEdge:" in probe and "extent:" in probe, "用系统 bar 布局区域（27.1 起可用的带宽度写法）"
rail = F[F.index("private func conceptStandaloneRail"):F.index("private func actions(")]
assert "DYSideColumn.belowStatus(" in rail and "fullPicture ? 34 : place.bottom" in rail

fn = S[S.index("    nonisolated static func clearTop"):S.index("    /// 单独打开的视频：点赞列上面")] + S[S.index("    nonisolated static func belowStatus"):S.index("    /// 标签栏在底部时，文案和进度条往上让这么多")]
layout = C[C.index("struct DYConceptRailLayout: Equatable"):C.index("extension View {\n    /// 右侧按钮列的底")]
metrics = C[C.index("enum DYConceptMetrics {"):C.index("extension EnvironmentValues {\n    /// 概念简洁")]
code = "import Foundation\nimport CoreGraphics\n" + metrics + layout + "enum Col {\n" + fn + "}\n" + r"""
var bad = 0
func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { bad += 1 } }
let above: CGFloat = 48 + 12
func run(_ h: CGFloat, _ bar: CGFloat) -> (top: CGFloat, bottom: CGFloat, l: DYConceptRailLayout, base: CGFloat) {
    let l = DYConceptRailLayout.forScreen(height: h, avatar: false, items: 3)
    let b = DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: l.height, items: 3)
    let r = Col.belowStatus(height: h, barTop: bar, above: above, bottom: b, layout: l)
    return (h - r.bottom - r.layout.height - above, r.bottom, r.layout, b)
}
let camera = CGRect(x: 14, y: 14, width: 68, height: 68)
check(Col.clearTop(bar: CGRect(x: 24, y: 17, width: 48, height: 432), blocked: [camera]) == 82, "外屏横放：让开摄像头")
check(Col.clearTop(bar: CGRect(x: 394, y: 174, width: 48, height: 470), blocked: [CGRect(x: 400, y: 29, width: 37, height: 37), CGRect(x: 382, y: 0, width: 84, height: 174)]) == 174, "外屏竖拿：系统已经让开的不重复加")
check(Col.clearTop(bar: CGRect(x: 394, y: 17, width: 48, height: 432), blocked: [camera]) == 17, "另一侧的摄像头不管")
let landscape = run(466, 82)
check(landscape.top >= 81.5 && landscape.l == DYConceptRailLayout.forScreen(height: 466, avatar: false, items: 3), "外屏横放：整列下移，不缩小")
let none = run(678, 0)
check(none.bottom == none.base, "没有竖栏时位置不变")
for bar: CGFloat in [174, 183, 200, 260] {
    let r = run(678, bar)
    check(r.top >= bar - 0.5 && r.bottom >= 34, "外屏竖拿 状态栏到 \(Int(bar)) → 返回键顶 \(Int(r.top))")
    check(r.l == none.l, "放得下就不缩小按钮")
}
let low = run(1000, 174)
check(low.bottom == low.base, "屏幕高、本来就碰不到时位置不变")
let short = run(466, 174)
check(short.top >= 173.5 && short.bottom >= 33.5 && short.l.height < none.l.height, "外屏横拿：放不下才缩小，仍不碰状态栏 顶=\(Int(short.top)) 底=\(Int(short.bottom))")
exit(bad == 0 ? 0 : 1)
"""
with tempfile.TemporaryDirectory(prefix="douduo-back-") as d:
    d = Path(d)
    (d / "main.swift").write_text(code)
    subprocess.run(["swiftc", "-module-cache-path", str(d / "m"), str(d / "main.swift"), "-o", str(d / "v")], check=True)
    subprocess.run([str(d / "v")], check=True)
print("PASS gallery tap and back button")
