#!/usr/bin/env python3
"""分享用系统卡片：视频和直播同一个外壳，内屏横着拿停在右边，不再有自画的尖角气泡。"""
from source_files import read_source
from pathlib import Path
root = Path(__file__).resolve().parents[1] / "DouDuo"
panel = (root / "DouyinForwardPanel.swift").read_text()
card = panel.split("struct DYShareCardPresentation", 1)[1].split("struct DYNativeForwardPanel", 1)[0]
assert "content.sheet(isPresented: $isPresented)" in card, "要用系统卡片"
assert ".presentationPlacement(onSide ? .trailing : .automatic)" in card, "内屏横着拿停在右边"
assert ".background(DYShareCardSync(height: height, onSide: onSide))" in card, "选人变高、转屏后要直接告诉系统卡片，否则「确认发送」在屏幕外"
assert ".frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)" in card, "少了 minWidth: 0 横屏左边会被切掉"
assert "colorScheme" not in panel, "颜色跟随系统，不锁深色"
for name in ("DouyinFeedView.swift", "DYFeedLivePage.swift"):
    assert ".modifier(DYShareCardPresentation(isPresented:" in read_source(root / name), name
for f in root.glob("*.swift"):
    assert "DYSpeechBubble" not in f.read_text(), f.name + "：尖角气泡已经去掉"
# 没登录只给一个登录按钮，不再同时列好友
people = panel.split("private var people", 1)[1].split("private var contactRow", 1)[0]
assert people.index("if let onLogin") < people.index("contactRow"), "没登录时先看登录"
# 提示都在屏幕下方，标签栏在底部时停在它上面
for name in ("DYActionHUD.swift", "DouyinFeedView.swift", "DouyinMessages.swift"):
    assert ".padding(.bottom, DYSideColumn.noticeBottom)" in read_source(root / name), name + "：提示要在下方"
print("ok share card")
