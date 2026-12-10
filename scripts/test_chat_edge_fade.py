#!/usr/bin/env python3
"""原生私信聊天：消息列表在顶部联系人胶囊 / 返回键、底部输入框之前淡出，不再透过玻璃露出（并被折射成乱码似的字）。"""
import sys, pathlib
s = (pathlib.Path(__file__).resolve().parent.parent / "DouDuo/DYNativeChatView.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)
check(".mask { Self.edgeFadeMask(top: topInset, bottom: bottomInset) }" in s, "列表挂了上下淡出遮罩，跟随上下留白")
check("Color.clear.frame(height: max(0, top - edgeFade))" in s and "Color.clear.frame(height: max(0, bottom - edgeFade))" in s,
      "淡出带落在留白里，静止时第一条 / 最后一条不受影响")
check(".contentMargins(.bottom, bottomInset, for: .scrollContent)" in s and ".padding(.top, topInset)" in s, "原有上下留白不变")
sys.exit(1 if fails else 0)
