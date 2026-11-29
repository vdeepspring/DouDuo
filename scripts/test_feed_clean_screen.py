#!/usr/bin/env python3
"""默认模式首页：右栏搜索键换成清屏键；清屏收起顶栏 / 右栏 / 左下信息 / 进度条 / （弹幕照常），轻点恢复；不动画中画与声音。
左下信息区不再显示音乐名，底部间距收紧。"""
import sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
feed = (R / "DouyinFeedView.swift").read_text()
player = (R / "ShortVideoPlayer.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

page = feed[feed.index("struct DYUpstreamVideoPage: View"):feed.index("struct DYClassicVideoPage: View")]
classic = feed[feed.index("struct DYClassicVideoPage: View"):feed.index("enum DYFormat")]
host = feed[feed.index("struct DYUpstreamFeedScreen: DYRecommendFeedHost"):feed.index("struct DYWebTarget")]
check('DYRailSlot(id: "douyin.cleanScreen", icon: "eye.slash"' in page, "右栏有清屏键")
check("feedCleanAvailable && onBack == nil" in page and 'DYRailSlot(id: "douyin.search", icon: "magnifyingglass", tint: fg, action: onSearch)' in page,
      "只在首页换成清屏，带返回键的页面仍是搜索")
check('Button("搜索", systemImage: "magnifyingglass") { onSearch() }' in page, "搜索挪进「更多」")
check(".opacity(boost.boosting || feedClean ? 0 : 1)" in page and ".allowsHitTesting(!feedClean)" in page, "清屏时右栏和左下信息收起且点不到")
check("!feedCleanActive" in host and "topBar" in host, "清屏时顶栏收起")
check(".environment(\\.dyFeedCleanScreen, feedCleanActive)" in host and ".environment(\\.dyFeedCleanAvailable, true)" in host, "只给首页推荐注入清屏")
check("cleanState.exit()" in host and "onChange(of: chromeModeRaw)" in host, "切频道 / 换模式 / 划到直播间退出清屏")
check("if isActive && !cleanScreen && !feedClean && !progressOnRail" in player, "清屏收起进度条")
check("!feedClean && !cleanScreen && isActive && !touchpadEngaged" not in player and "!cleanScreen && isActive && !touchpadEngaged" in player, "清屏时弹幕照常显示")
check('onToast?("已清屏' not in page, "点清屏键不弹提示")
check("onSingleTap: { if feedClean { DYFeedCleanScreen.shared.exit() } else { togglePlay() } }" in player, "清屏时轻点恢复界面")
check("bindsNativeAudio(preference: autoPiP, cleanScreen: cleanScreen)" in player and "cleanScreen: feedClean" not in player,
      "首页清屏不改声音绑定 / 画中画")
check("hidesIndex: feedClean" in page and "DYFeedCleanScreen.shared.exit()" in page, "图集清屏：隐藏页码，轻点恢复")
check("Label(item.music" not in page and "Label(item.music" not in classic, "左下信息不再显示音乐名")
check("(item.images.isEmpty ? 20 : 12)" in page and "(item.images.isEmpty ? 36 : 24)" not in page, "默认模式底部间距收紧")
sys.exit(1 if fails else 0)
