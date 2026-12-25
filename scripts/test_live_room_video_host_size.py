#!/usr/bin/env python3
"""直播间画面层按画面本身大小摆放：合屏左贴边时右侧不能留下 VLC 留边的黑条。"""
from source_files import read_source
from pathlib import Path
import os, re, subprocess

root = Path(__file__).resolve().parents[1]
room = read_source(root / "DouDuo/DouyinLiveRoom.swift")
feed = room.split("struct DYLiveFeed: View", 1)[1].split("struct DYLiveRoomPage", 1)[0]
host = feed.split("DYLiveVideoHost(", 1)
before, after = host[0], host[1].split("if model.rooms.isEmpty", 1)[0]
assert "DYVideoFit.contentSize(container: videoFrame.size" in before, "画面层尺寸要按画面比例算"
assert ".frame(width: hostSize.width, height: hostSize.height)" in after, "DYLiveVideoHost 要用画面尺寸"
assert ".frame(width: videoFrame.width, height: videoFrame.height)" not in after, "DYLiveVideoHost 不能再铺满整格"

# 真跑几何：合屏左贴边后，画面层右边缘必须等于画面右边缘（不留黑条），左边缘贴住窗格
layout = (root / "DouDuo/DouyinDuoLayout.swift").read_text()
fit = (root / "DouDuo/DYVideoFit.swift").read_text()
off = re.search(r"    static func closedPortraitVideoOffset\(.*?\n    }", layout, re.S).group()
cs = re.search(r"    static func contentSize\(.*?\n    }", fit, re.S).group()
pres = re.search(r"    static func presentation\(.*?\n    }", fit, re.S).group()
same = re.search(r"    static func sameOrientation\(.*?\n    }", fit, re.S)
same = same.group() if same else ""
code = "import Foundation\nimport CoreGraphics\nenum Presentation { case aspectFill, aspectFit }\nenum M {\n" + off + "\n" + cs + "\n" + pres + "\n" + same + "\n}\n" + """
let pane = CGSize(width: 699, height: 1017)
let aspect = 572.0 / 1017.0
let host = M.contentSize(container: pane, videoAspect: aspect, fillWidth: false)
let dx = M.closedPortraitVideoOffset(viewport: pane, videoAspect: aspect, fills: false, isDuo: true, isClosed: true)
let left = pane.width / 2 + dx - host.width / 2
let right = left + host.width
precondition(abs(left) < 0.5, "left=\\(left)")
precondition(abs(right - 572) < 0.5, "right=\\(right)")
// 铺满时画面层仍是整格
let filled = M.contentSize(container: pane, videoAspect: aspect, fillWidth: true)
precondition(filled == pane)
print("PASS live room host fits video; closed alignment leaves no right strip")
"""
p = Path(os.environ.get("TMPDIR", "/tmp")) / "live-room-host-size.swift"
p.write_text(code.replace("presentation(", "M.presentation(").replace("static func M.presentation(", "static func presentation(").replace("sameOrientation(", "M.sameOrientation(").replace("static func M.sameOrientation(", "static func sameOrientation("))
subprocess.run(["swift", str(p)], check=True)
print("PASS source wiring")
