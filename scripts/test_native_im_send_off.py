#!/usr/bin/env python3
"""原生发私信必须关：imapi 发送会被风控 KICK 并作废登录。
转发见 test_forward_share_safety.py；发文字走网页输入框。"""
from source_files import read_source
from pathlib import Path
import re
root = Path(__file__).resolve().parent.parent / "DouDuo"
im = (root / "DYNativeIM.swift").read_text()
msg = read_source(root / "DouyinMessages.swift")
every = "\n".join(p.read_text() for p in root.glob("*.swift"))
checks = [
    ("没有发文字的原生开关", "imText" not in every),
    ("没有原生发消息的命令和地址", "case send = 100" not in every and "/message/send\"" not in every),
    ("没有原生直发的函数", not re.search(r"func (sendText|sendTextReceipt|sendContent)\(", every)),
    ("经网页签名的命令必须写明是哪条", "_ cmd: Cmd, _ payload: Data, identity:" in im),
]
streak = (root / "DYStreakKeeper.swift").read_text()
sender = (root / "DYChatWebSender.swift").read_text()
live = (root / "DouyinLiveChat.swift").read_text()
checks += [
    ("续火花不再直发", "sendTextReceipt" not in streak and "DYChatWebSender.send(body, conversationID: c.id)" in streak),
    ("续火花未确认不补发", "reason=unconfirmed-stop" in streak),
    ("后台代发走官方输入框", "DYChatComposerBridge.edit(web" in sender and "action: .send" in sender),
    ("直播点赞走官网双击", "await likeViaWeb(count: count, targetRoom: targetRoom, token: token)" in live and "#LikeLayout > div" in live),
]
cm = (root / "DYChatComposerModel.swift").read_text()
checks += [
    ("进聊天输入框立刻可用", "func attachNative(id: String) {\n        guard id.hasPrefix(\"conversation:\") else { return }" in cm),
    ("发文字排队后台走网页输入框", "sendQueued()" in cm and "DYChatComposerBridge.act(web, id: id, action: .send" in cm),
    ("网页连不上改开后台网页代发", "composer.detachedSend = Self.detachedChatSend" in msg and "DYChatWebSender.send(text, conversationID: convID)" in msg),
    ("排队发送不直发 imapi", "sendTextReceipt" not in cm.split("private func sendQueued()")[1].split("func perform(")[0]),
]
bad = [n for n, ok in checks if not ok]
assert not bad, "失败: " + ", ".join(bad)
print("✅ 原生发私信已关（发文字走网页输入框）")
