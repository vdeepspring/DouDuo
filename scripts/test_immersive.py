#!/usr/bin/env python3
"""沉浸模式（默认 / 简洁 / 极简，上游 2.0.1 起）自改：弹幕照常显示、轻点屏幕退出、不锁原生声音 / 不借经典清屏；
右栏：赞 / 评论 / 分享 / 更多（搜索收进更多，不再有单独的清屏键）。左下信息区不显示音乐名，底部间距收紧。"""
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
check(".environment(\\.dyImmersiveVideo, immersed)" in page and ".environment(\\.duoCleanScreen, immersed)" not in page,
      "沉浸用自己的 dyImmersiveVideo，不借经典清屏（不锁声音、不进画中画）")
# 2.2.0 起原作者清屏时也显示弹幕（条件里去掉了 !cleanScreen）；自改只要求沉浸不藏弹幕，评论上移时不画
check("if isActive && !touchpadEngaged && !showsVideoAboveComments && (!danmaku.isEmpty" in player
      and "!immersiveVideo && !cleanScreen && isActive && !touchpadEngaged" not in player, "沉浸时弹幕照常显示")
check("if isActive && !cleanScreen && !immersiveVideo && !progressOnRail" in player, "沉浸时收起进度条")
check("if immersiveVideo { withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.on = false } } else { togglePlay() }" in player,
      "沉浸时轻点退出（不暂停）")
check("bindsNativeAudio(preference: autoPiP, cleanScreen: cleanScreen)" in player and "cleanScreen: immersiveVideo" not in player,
      "沉浸不改声音绑定")
check("hidesIndex: immersed" in page and "onSingleTap: immersed ? { withAnimation(.easeOut(duration: 0.2)) { immersive.on = false } } : nil" in page,
      "图集沉浸：隐藏页码，轻点退出（不暂停音乐）")
check('Button("搜索", systemImage: "magnifyingglass") { onSearch() }' in page and 'DYRailSlot.menu(id: "douyin.more"' in page
      and "douyin.cleanScreen" not in page and "DYFeedCleanScreen" not in feed, "搜索收进胶囊里的「更多」，自加清屏键已撤掉")
check('Button("沉浸模式"' in page, "「更多」里有沉浸模式")
check("Label(item.music" not in page and "Label(item.music" not in classic, "左下信息不再显示音乐名")
check("(item.images.isEmpty ? 20 : 12)" in page and "(item.images.isEmpty ? 36 : 24)" not in page, "默认模式底部间距收紧")
sys.exit(1 if fails else 0)
