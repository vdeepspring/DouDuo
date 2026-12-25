#!/usr/bin/env python3
"""直播飘屏弹幕（带昵称、视频弹幕同区域）+ 博主名上方「弹」发弹幕入口。不联网、不编译。"""
from source_files import read_source
from pathlib import Path
import sys
R = Path(__file__).resolve().parents[1] / "DouDuo"
dv = (R / "DYLiveDanmakuView.swift").read_text()
room = read_source(R / "DouyinLiveRoom.swift")
feed = read_source(R / "DouyinFeedView.swift")
fails = 0
def check(ok, msg):
    global fails
    print(("PASS " if ok else "FAIL ") + msg); fails += 0 if ok else 1
check('out.append(NSAttributedString(string: e.user + "："' in dv and "if showsName, !e.user.isEmpty" in dv, "飘屏弹幕前面带昵称")
check("let top = max(0, topInset) + 100" in dv and "size.height / 3" in dv, "飘屏区域与视频弹幕一致")
check('Toggle("飘屏弹幕", systemImage: "captions.bubble", isOn: $floatDanmaku)' in room, "直播间「更多」里能切")
check("isCurrent && model.entered && !isLandscape && floatDanmaku" in room, "竖屏打开后顶部飘")
check(room.count("DYLiveChatOverlay(messages: floatDanmaku ? giftNote : messages") == 2, "飘屏时左下评论列不再重复显示")
note = room[room.index("private var giftNote"):][:260]
check("$0.kind == .gift || $0.kind == .social" in note and ".chat" not in note, "飘屏时左下只留礼物 / 关注，不留文字评论")
check('"发弹幕"' in feed and "dm.showInput = true" in feed and 'Text("弹")' not in feed, "发弹幕在长按菜单里，左下角不放按钮")
sys.exit(1 if fails else 0)
