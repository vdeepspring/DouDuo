#!/usr/bin/env python3
"""唯一一套界面：画面摆放的几何（编译真代码跑）、接入点，旧界面模式没有残留。"""
from source_files import read_source
import pathlib, re, subprocess, sys, tempfile
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
col = (R / "DYSideColumn.swift").read_text()
feed = read_source(R / "DouyinFeedView.swift")
chrome = (R / "DYConceptChrome.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

every = "\n".join(p.read_text() for p in R.glob("*.swift"))
check(not re.search(r"DDChromeMode|douyin_chrome_mode|chromeModeRaw|usesClassicLayout|DYTikTok|DYCapsuleSize|DYNavTint|DYConceptNavSlots|DYSideColumn\.isOn", every), "只有一套界面，旧模式和专用设置没有残留")
check("#available(iOS" not in every and "@available(iOS" not in every and (R.parent / "DouDuo.xcodeproj/project.pbxproj").read_text().count("IPHONEOS_DEPLOYMENT_TARGET = 27.1;") == 2, "最低 iOS 27.1，没有旧系统分支")
check("static let navItems = 3" in col and "TabView(selection: columnTab)" in feed, "三格导航是系统标签栏")
check("DDPlayback.shared.releaseCover()   // 系统标签栏切页没有 onDismiss" in feed and "messagesNavDock" not in feed, "信息 / 我的同级切换，不再整页弹出；切回来解除停播")
check("seam: true" not in (R / "ShortVideoPlayer.swift").read_text() and "seamWidth" not in col, "过渡只画在画面外面，不盖视频")
icons = R / "Assets.xcassets/ColumnIcons"
check(all((icons / f"dy.{n}{s}.imageset/dy.{n}{s}.svg").exists() for n in ("home", "message", "person", "heart", "comment", "star", "share", "people", "eye") for s in ("", ".fill")), "自绘图标描边 / 实心两态齐全")
check("contextMenu: immersed ? nil : { moreItems }" in feed, "长按画面中间弹系统菜单，沉浸时不弹")
check("guard immersiveOn, DYDuoMetrics.isDuoHardware, !DYImmersiveState.shared.fullPicture else { return false }\n        return DYImmersiveState.shared.on\n" in feed, "外屏时间 / 信号不藏，沉浸除外")
check("conceptTopRail(entries.filter { $0.tab == tab })" in feed and "previewMenu: { liveMoreItems }" in feed and "ellipsis" not in col[col.index("struct DYSideColumnTabs"):col.index("struct DYSystemEdgeProbe")], "直播页没有右侧栏，长按画面弹菜单；频道栏各页一样，没有三个点")
check("final class Control: UISegmentedControl" in col and "DYChannelPicker(tab: tab, onTab: onTab)" in col, "频道选中态是系统分段控件，重复点当前频道照样刷新")
check("static var fillsByDefault: Bool { shared.barAtBottom && !shared.wide && !shared.closed && !shared.narrow }" in col and "fillWidth: DYSideColumn.fillsByDefault ? !immersed : autoFit && !hingeClosed" in feed and "if DYSideColumn.fillsByDefault { setImmersed(!fill) } else { autoFit = fill }" in feed, "内屏竖拿默认铺满，捏拢看完整画面，不改铺满偏好")
check(col.count(".modifier(DYSideColumnGlass())") == 1 and ".modifier(DYSideColumnGlass(shadesContent: false))" in col and "ViewThatFits(in: .horizontal)" in col, "顶部频道和搜索各一块玻璃，跟按钮列同一种，频道居中")
check("view.selectedSegmentTintColor = .black" in col, "频道选中是压暗的一块，跟底部标签栏一致")
check("|| commentRailSettle }" in feed, "评论打开时整列收起")

check(".glassEffect(.clear.interactive(), in: .capsule)" in col and ".background(.black.opacity(" not in col and ".shadow: shade" in col and chrome.count("DYSideColumnGlass()") == 1, "按钮列是高透玻璃，下面不垫黑，靠图标和字的淡阴影看清")
check(feed.count("DYSideColumn.railBottom(") == 2 and feed.count("bottomInset: insets.bottom)") == 2 and "tabsBesideClock(width: feedHost.width) ? 30" in feed, "内屏竖拿：按钮列在标签栏上面，频道跟时间同一行")
check('DYSideColumn.icon("heart", "heart", on: liked)' in feed and 'DYSideColumn.icon("star", "star", on: collected)' in feed, "图标描边，点过才实心")
check("hingeClosed && feedHost.height > feedHost.width ? DYSideColumn.width : 0" in feed, "顶部频道按画面宽度居中")

i = col.index("nonisolated static func placement")
fn = col[i:col.index("\n    }\n", i) + 7].replace("nonisolated ", "")
j = col.index("nonisolated static func clearing")
fn += col[j:col.index("\n    }\n", j) + 7].replace("nonisolated ", "").replace(".zero", "CGSize(width: 0, height: 0)")
src = "import Foundation\nenum G {\n" + fn + """}
func ok(_ c: Bool, _ m: String) { print((c ? "PASS " : "FAIL ") + m); if !c { exit(1) } }
let v = CGSize(width: 466, height: 678), c: CGFloat = 84
let tall = G.placement(viewport: v, videoAspect: 9.0 / 16, column: c)
let tallW = 678 * 9.0 / 16
ok(tall.scale == 1, "9:16 满高不缩")
ok(abs((466 - tallW) / 2 + tall.x) < 0.01, "9:16 左缘贴屏幕左边")
let wide = G.placement(viewport: v, videoAspect: 16.0 / 9, column: c)
ok(wide.scale == 1 && wide.x == 0, "横屏视频和直播铺满屏宽")
let near = G.placement(viewport: v, videoAspect: 3.0 / 4, column: c)
let nearW = 466 * near.scale
ok(abs(nearW - 382) < 0.01 && abs((466 - nearW) / 2 + near.x) < 0.01, "3:4 竖视频缩到侧栏左边，不进侧栏")
let open = G.placement(viewport: CGSize(width: 951, height: 669), videoAspect: 9.0 / 16, column: c)
ok(open.scale == 1 && open.x == 0, "横着的屏不挪画面")
let p = CGSize(width: 669, height: 951)
func still(_ s: CGSize) -> Bool { s.width == 0 && s.height == 0 }
func s(_ a: Double, _ v: CGSize) -> CGSize { G.clearing(viewport: v, videoAspect: a, railWidth: 80, railTop: 361, topLimit: 64) }
let t = s(9.0 / 16, p), l = s(16.0 / 9, p)
ok(t.height == 0 && abs((669 - 951 * 9.0 / 16) / 2 - t.width - 80) < 0.01, "内屏竖拿：竖视频左移刚好让开按钮列")
ok(l.width == 0 && abs((951 - 669 * 9.0 / 16) / 2 - l.height - 361) < 0.01, "内屏竖拿：横视频上移到按钮列上方")
ok(still(s(3.0 / 4, p)) && still(s(1, p)), "让不开的保持居中")
ok(still(s(16.0 / 9, CGSize(width: 951, height: 669))), "内屏横拿不挪")
"""
with tempfile.TemporaryDirectory() as d:
    f = pathlib.Path(d) / "main.swift"; f.write_text(src)
    b = subprocess.run(["swiftc", str(f), "-o", d + "/t"], capture_output=True, text=True)
    if b.returncode: check(False, "几何代码能单独编译\n" + b.stderr)
    else:
        r = subprocess.run([d + "/t"], capture_output=True, text=True); print(r.stdout, end="")
        if r.returncode: fails.append("几何")
sys.exit(1 if fails else 0)
