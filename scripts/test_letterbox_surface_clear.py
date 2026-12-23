#!/usr/bin/env python3
"""视频画面层留边必须透明，否则不套遮罩时会盖住黑边填充的封面模糊底。"""
import pathlib, re, sys
src = (pathlib.Path(__file__).resolve().parent.parent / "DouDuo/ShortVideoPlayer.swift").read_text()
init = src[src.index("final class PlayerUIView"):]
init = init[:init.index("let nc = NotificationCenter.default")]
errs = []
if "backgroundColor = .clear" not in init: errs.append("PlayerUIView 留边不是透明")
if re.search(r"backgroundColor\s*=\s*\.black", init): errs.append("PlayerUIView 仍设了纯黑底")
if not re.search(r"VLCPlayerSurface\(controller: vlc, fillWidth: fills, letterbox: \.clear\)", src):
    errs.append("短视频页 VLC 画面层留边不是透明")
if "Color.black" not in src[src.index("var body: some View {\n        let offlinePosition"):][:600]:
    errs.append("页面底层纯黑没了，关掉填充时会透出背景")
if errs: print("FAIL:", "; ".join(errs)); sys.exit(1)
print("PASS: letterbox surfaces are transparent")
