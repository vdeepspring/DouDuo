#!/usr/bin/env python3
"""自动连播开关中途切换要立刻生效；播完被带走的那条滑回来要从头播。"""
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
src = (root / "DouDuo/ShortVideoPlayer.swift").read_text()

life = re.search(r"final class PageLife \{(.*?)\n\}", src, re.S).group(1)
assert "var onEnded: (() -> Void)?" in life, "PageLife 要带一份随渲染更新的 onEnded"

page = src.split("struct PlayerPage: View", 1)[1] if "struct PlayerPage: View" in src else src
body = page.split("    var body: some View {", 1)[1][:400]
assert "pageLife.onEnded = onEnded" in body, "每次渲染都要把最新的 onEnded 写进 PageLife"

# 播放结束的三个回调（AVPlayer 结束通知、后台音频播完、VLC 播完）都要读 PageLife 里的最新值
end_block = src.split("AVPlayerItem.didPlayToEndTimeNotification", 1)[1].split("单条循环", 1)[0]
assert "if let onEnded = pageLife.onEnded" in end_block, "AVPlayer 播完要读最新的 onEnded"
bg = src.split("seamAudio.onBackgroundEnded = {", 1)[1].split("\n        }\n", 1)[0]
assert "pageLife.onEnded" in bg, "后台播完要读最新的 onEnded"
vlc = src.split("v.onEnd = {", 1)[1].split("vlc = v", 1)[0]
assert "pageLife.onEnded" in vlc, "VLC 播完要读最新的 onEnded"
for name, block in (("AVPlayer", end_block), ("后台", bg), ("VLC", vlc)):
    assert not re.search(r"if let onEnded \{", block), f"{name} 播完回调不能再直接用挂回调时的 onEnded"

# 滑回已播完的那条：停在片尾时从头播
change = src.split(".onChange(of: isActive) { _, active in", 1)[1].split("} else {\n                ffWatch.stop()", 1)[0]
replay = change.split("DDREPLAY", 1)
assert len(replay) == 2, "回到停在片尾的视频要有从头播的分支"
cond = replay[0].rsplit("if active, let d", 1)[1]
assert "p.currentTime().seconds >= d - 0.3" in cond, "按是否到片尾判断"
assert "p.seek(to: .zero" in replay[1].split("return", 1)[0], "要回到开头"
assert change.index("DDREPLAY") < change.index("DYSwipeProbe.active(id)"), "从头播要在普通起播之前判断"
print("PASS auto-next toggle reads latest value; ended video replays from start")
