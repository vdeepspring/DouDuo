#!/usr/bin/env python3
"""默认 / 简洁 / 极简：视频上横滑不再拖进度，左滑进作者主页（首页推荐 / 关注全屏打开），右滑不做事；拖进度用底部进度条。"""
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
check("onSwipeLeft: { if !boost.blocksTap { (onSwipeLeft ?? onAuthor)() } }," in page, "视频左滑进作者主页（有导航回调就不再快进）")
check("onSwipeRight:" not in page, "右滑不做事")
check("onSwipeLeft: onNavigateLeft)" in feed, "DYVideoPage 把左滑回调传给默认界面")
check("onNavigateLeft: { authorFullTarget = item.author })" in host, "首页推荐左滑全屏打开作者主页")
check("onAuthorFull: { a in authorFullTarget = a.author }," in host and "onAuthorFull.map { full in { full(item) } }" in extras, "关注左滑同样全屏")
check(".fullScreenCover(item: $authorFullTarget" in host and "authorFullTarget != nil }" in host, "全屏呈现，打开时视频停")
check(".sheet(item: $authorTarget)" in host and ".presentationDetents([.medium, .large])" in host, "点头像仍是半屏弹出")
sys.exit(1 if fails else 0)
