#!/usr/bin/env python3
"""默认界面和单列侧栏：视频上横滑不再拖进度，左滑进作者主页（首页推荐 / 关注全屏打开），右滑不做事；拖进度用底部进度条。"""
import sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
feed = (R / "DouyinFeedView.swift").read_text()
extras = (R / "DouyinExtras.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

page = feed[feed.index("struct DYUpstreamVideoPage: View"):feed.index("struct DYClassicVideoPage: View")]
host = feed[feed.index("struct DYUpstreamFeedScreen: DYRecommendFeedHost"):feed.index("struct DYWebTarget")]
check("onSwipeLeft: swipesToAuthor ? { if !boost.blocksTap { (onSwipeLeft ?? onAuthor)() } } : nil," in page
      and "var swipesToAuthor: Bool { sideColumn || !chromeMode.usesRail }" in page, "视频左滑进作者主页（有导航回调就不再快进）")
check("onSwipeRight:" not in page, "右滑不做事")
check("onSwipeLeft: onNavigateLeft)" in feed, "DYVideoPage 把左滑回调传给默认界面")
check("onNavigateLeft: { openAuthorFull(item.author) })" in host, "首页推荐左滑全屏打开作者主页")
check("onAuthorFull: { a in openAuthorFull(a.author) }," in host and "onAuthorFull.map { full in { full(item) } }" in extras, "关注左滑同样全屏")
check(".fullScreenCover(item: $authorFullTarget" not in host
      and "if !authorInPane, let a = authorFullTarget {" in host and ".transition(.move(edge: .trailing))" in host,
      "窄屏整页从右侧推入（不再用 fullScreenCover 从底部弹）")
check("private var authorCovers: Bool { authorFullTarget != nil && !authorInPane }" in host
      and "|| authorCovers || (authorWorkOpen && authorFullTarget != nil) }" in host, "整页盖住时视频停；宽屏侧栏时视频照播")
check(".onChange(of: authorFullTarget == nil) { _, gone in" in host and "if gone { authorWorkOpen = false }" in host,
      "右滑关栏时格子误认点击：作者页没了就把 authorWorkOpen 归零，首页不会永远不激活")
gesture = (R / "PlayerGestureView.swift").read_text()
check("abs(dx) >= 32 || (abs(dx) > 12 && abs(velocity) > 400)" in gesture and "DDSWIPEH dx=" in gesture,
      "横滑导航门槛 32pt / 12pt+400pt/s，松手写 DDSWIPEH 日志")
check("authorPane: (id: authorInPane ? authorFullTarget?.id : nil," in host
      and "authorPaneSlides: true," in host and "inlineChrome: true," in host,
      "宽屏（Duo 内屏）右侧作者栏，从右滑入，关注 / ✕ 在栏顶")
check("onExpand: { authorExpanded = true })" in host and "authorExpanded = false }" in host,
      "侧栏「进入主页」切成整页，关掉时复位")
check("minColumns: inlineChrome ? 3 : 2)" in extras, "侧栏作品至少 3 列")
check(host.count(".dySwipeRightToClose { closeAuthorFull() }") == 2, "侧栏和整页作者页都能任意位置右滑关闭")
check("publisher(for: DYTwoFingerCurrentVideo.changed)" in host
      and "guard authorInPane, !authorWorkOpen, let shown = authorFullTarget," in host,
      "侧栏开着时换视频，作者栏跟着换成新作者（作品播放器开着时不跟）")
check(".padding(.trailing, inlineChrome ? DYDuoMetrics.windowRightInset : 0)" in extras,
      "侧栏资料头部整块让开右侧状态栏列")
check(".sheet(item: $authorTarget)" in host and ".presentationDetents([.medium, .large])" in host, "点头像仍是半屏弹出")
sys.exit(1 if fails else 0)
