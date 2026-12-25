#!/usr/bin/env python3
"""转发视频只能是人的手指点网页自己的按钮。程序化发送会让抖音作废登录：
2.2.0.6 真机两次、2026-12-11 私信直发一次、3.1.2.x 后台代发（合并上游 3.0.3 时带回来的）又一次。
只读源码，不联网、不发消息。"""
from source_files import read_source
from pathlib import Path
import re
R = Path(__file__).resolve().parents[1] / "DouDuo"
src = {p.name: read_source(p) for p in R.glob("*.swift")}
code = {n: "\n".join(l for l in t.splitlines() if not l.strip().startswith("//")) for n, t in src.items()}
every, msg, tap = "\n".join(code.values()), src["DouyinMessages.swift"], src["DYForwardTapSend.swift"]
comp, cm, feed = src["DYForwardCompose.swift"], src["DYChatComposerModel.swift"], src["DYFeedLifecycle.swift"]
aim = tap.split('static let aimJS = #"""')[1].split('"""#')[0]
model = msg.split("final class DYForwardWebModel")[1].split("static let officialRuntimeJS")[0]
note = msg.split("private func sendNote(")[1].split("func requiresVerification(")[0]
checks = [
    ("全工程没有网页发送函数", "confirmSharee" not in every),
    ("没有视频卡片直发", "sendVideoCard" not in every and '"aweType"] = 800' not in every),
    ("转发模型没有程序化发送", not re.search(r"__ddNativeForward\.send|sendInBackground|sendNative\(", every)),
    ("点选脚本不合成点击", not re.search(r"\.click\(|dispatchEvent|\.onClick", aim)),
    ("转发模型不合成点击", not re.search(r"\.click\(\)|MouseEvent|PointerEvent", model)),
    ("不是真人点击就拦住", "!e.isTrusted ? 'script'" in aim and "e.trusted == true" in model),
    ("点击前核对人和视频", "uid !== cfg.uid" in aim and "!sameWork() ? 'work'" in aim),
    ("发送位置放的是网页按钮", ".overlay { surface }" in comp and "Button {" not in comp),
    ("容器用 UIKit 裁剪触摸", "host.clipsToBounds = true" in tap),
    ("点下去立即失效，收起动画里不会重新就位", "aimed = nil; presented = false" in model.split("private func tapped(")[1].split("onTapped?()")[0]),
    ("失败和超时都不自动重发", model.count("result=timeout") == 1 and "auto-retry" not in model),
    ("捎的话要等视频成功后才发", model.count("sendNote(done)") == 1 and "if ok {" in model.split("private func finish(")[1].split("sendNote(done)")[0]),
    ("捎的话走聊天输入框", "DYMessagesScreen.detachedChatSend(conversation, done.note)" in note and "sendTextReceipt" not in note),
    ("没发出的话留给人自己发", "DYChatComposerModel.handoff[" in note and "takeHandoff(id)" in cm),
    ("分享网页启动后只加载一次", "!baseRequested" in model and "baseRequested = true" in model and feed.count("loadBase(item)") == 1),
    ("刷视频时不碰分享网页", not re.search(r"cachedNative\.(prepareShare|loadBase)", src["DouyinFeedView.swift"])),
    ("换视频在网页内切换", "history.pushState" in model and "DDFORWARD switch-fallback" in model),
]
bad = []
for name, ok in checks:
    print("PASS" if ok else "FAIL", name)
    if not ok: bad.append(name)
raise SystemExit(bool(bad))
