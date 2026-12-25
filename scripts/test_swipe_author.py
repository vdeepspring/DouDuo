#!/usr/bin/env python3
"""视频上横滑不再拖进度，左滑进作者主页（首页推荐 / 关注全屏打开），右滑不做事；拖进度用底部进度条。"""
from source_files import read_source
import sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
feed = read_source(R / "DouyinFeedView.swift")
extras = read_source(R / "DouyinExtras.swift")
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

page = feed[feed.index("struct DYUpstreamVideoPage: View"):feed.index("enum DYFormat {")]
host = feed[feed.index("struct DYUpstreamFeedScreen: DYRecommendFeedHost"):feed.index("struct DYWebTarget")]
check("onSwipeLeft: swipesToAuthor ? { if !boost.blocksTap { (onSwipeLeft ?? onAuthor)() } } : nil," in page
      and "var swipesToAuthor: Bool { true }" in page, "视频左滑进作者主页（有导航回调就不再快进）")
check("onSwipeRight:" not in page, "右滑不做事")
check("onSwipeLeft: onNavigateLeft)" in feed, "DYVideoPage 把左滑回调传给视频页")
check("onNavigateLeft: { openAuthorFull(item.author) })" in host, "首页推荐左滑全屏打开作者主页")
check("onAuthorFull: { a in openAuthorFull(a.author) }," in host and "onAuthorFull.map { full in { full(item) } }" in extras, "关注左滑同样全屏")
check(".fullScreenCover(item: $authorFullTarget" not in host
      and "DYPagePush(item: pushedAuthor" in host and ".transition(.move(edge: .trailing))" not in host,
      "整页由系统导航推入，不自己盖一层（盖一层时工具栏会跳、会残留）")
stack = host[host.index("        DYPagePush(item: pushedAuthor"):]
stack = stack[:stack.index("\n        }\n")]
check("DouyinBridgeHost" not in stack and "DouyinBridgeHost(bridge: bridge)" in host, "签名网页在导航外面，进作者页不会被移走")
push = (R / "DYPagePush.swift").read_text()
check("UINavigationController(rootViewController: host)" in push and "content.environment(\\.self, values)" in push
      and "NavigationStack {\n            tabbedChrome" not in host,
      "外层用 UIKit 导航：SwiftUI 的 NavigationStack 包在标签栏外面会让外屏信息页空白、合上后标签栏不回来")
check("private var authorCovers: Bool { authorFullTarget != nil && !authorInPane }" in host
      and "|| authorCovers || (authorWorkOpen && authorFullTarget != nil) }" in host, "整页盖住时视频停；宽屏侧栏时视频照播")
check(".onChange(of: authorFullTarget == nil) { _, gone in" in host and "if gone { authorWorkOpen = false }" in host,
      "右滑关栏时格子误认点击：作者页没了就把 authorWorkOpen 归零，首页不会永远不激活")
gesture = (R / "PlayerGestureView.swift").read_text()
check("abs(dx) >= 32 || (abs(dx) > 12 && abs(velocity) > 400)" in gesture and "DDSWIPEH dx=" in gesture,
      "横滑导航门槛 32pt / 12pt+400pt/s，松手写 DDSWIPEH 日志")
check("authorPane: (id: showsAuthorPane ? authorFullTarget?.id : nil," in host
      and "authorPaneSlides: true," in host and "inlineChrome: true," in host,
      "宽屏（Duo 内屏）右侧作者栏，从右滑入，关注 / ✕ 在栏顶")
check("onExpand: { authorPaneUnder = true; authorExpanded = true })" in host and "authorExpanded = false; authorPaneUnder = false }" in host,
      "侧栏「进入主页」切成整页，关掉时复位")
check("count: 3)" in extras and extras.count("LazyVGrid(columns: Self.columns") == 2, "作品网格固定 3 列")
check(host.count(".dySwipeRightToClose { closeAuthorFull() }") == 2, "侧栏和整页作者页都能任意位置右滑关闭")
check("publisher(for: DYCurrentVideo.changed)" in host
      and "guard authorInPane, !authorWorkOpen, let shown = authorFullTarget," in host,
      "侧栏开着时换视频，作者栏跟着换成新作者（作品播放器开着时不跟）")
check(".padding(.trailing, inlineChrome ? DYDuoMetrics.windowRightInset : 0)" in extras,
      "侧栏资料头部整块让开右侧状态栏列")
check("authorTarget" not in feed and "onAuthor: { openAuthorPage(item.author) }" in host
      and "private func openAuthorPage(_ a: DYAweme.Author) { authorExpanded = true; openAuthorFull(a) }" in host,
      "点头像直接进整页作者主页，没有半屏卡片")
player = (R / "ShortVideoPlayer.swift").read_text()
check("guard underPushedPage else { leavePage(); return }" in player and "DYPushedPage.shared.cancel(playbackID)" in player
      and ".environment(\\.dyUnderPushedPage, homeCovered)" in host and "DYPushedPage.shared.flush()" in host
      and "private var homeCovered: Bool { authorCovers || showMessages || messagesCovering }" in host,
      "进作者页不拆首页播放器，返回从停下的地方接着播；没再出现的页补收尾")
others = extras + read_source(R / "DouyinMessages.swift") + read_source(R / "DouyinLiveRoom.swift")
check(not any(f".sheet(item: ${n}" in others for n in ("authorSheet", "chatAuthor", "author)", "liveAuthor")),
      "作品播放器 / 私信 / 通知 / 直播间点头像也不弹卡片")
author_screen = extras[extras.index("struct DYAuthorScreen: View"):]
check('Text("网页版")' not in author_screen and "onWeb" not in feed[feed.index("struct DYUpstreamFeedScreen"):].split("DYAuthorScreen(")[1].split(")")[0],
      "作者页没有「网页版」入口")
sys.exit(1 if fails else 0)
