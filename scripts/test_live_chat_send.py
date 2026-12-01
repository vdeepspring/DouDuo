#!/usr/bin/env python3
"""直播间发言：原生直发优先，网页编辑器只做兜底。

检查点：
1. 原生直发走 /webcast/room/chat/，参数带 room_id 和 content，host 是 live.douyin.com
2. 发送顺序：先调 DYNative.sendLiveChat，再回落到网页 JS
3. 结果不明（unknown）不许回落网页——原生可能已经发出去了，再发一次就是重复
4. 数字 room_id 从网页里取（URL 末尾是 web_rid，不能直接当 room_id）

Run: python3 scripts/test_live_chat_send.py -v
不联网、不编译 App。
"""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
API = (ROOT / "DouDuo/DYNativeAPI.swift").read_text(encoding="utf-8")
CHAT = (ROOT / "DouDuo/DouyinLiveChat.swift").read_text(encoding="utf-8")


class LiveChatSendTests(unittest.TestCase):
    def test_native_endpoint_and_params(self):
        self.assertIn('"/webcast/room/chat/"', API)
        self.assertIn('("room_id", roomID)', API)
        self.assertIn('("content", content)', API)
        self.assertIn('base: "https://live.douyin.com"', API)

    def test_native_runs_before_web(self):
        native = CHAT.index("DYNative.sendLiveChat(")
        web = CHAT.index("Self.sendJS")
        self.assertLess(native, web, "原生直发必须排在网页兜底之前")

    def test_unknown_does_not_fall_back(self):
        call = CHAT.index("DYNative.sendLiveChat(")
        unknown = CHAT.index("case .unknown", call)
        web = CHAT.index("Self.sendJS", call)
        body = CHAT[unknown:web]
        self.assertIn("return", body, "结果不明时必须直接返回，不能回落网页重发")
        self.assertNotIn("case .rejected", body, "unknown 分支不该掉进 rejected 的逻辑")

    def test_numeric_room_id_resolved_from_page(self):
        self.assertIn("roomIDJS", CHAT)
        self.assertIn("room_id_str", CHAT)
        self.assertIn("nativeRoomID", CHAT)

    def test_login_wall_detected(self):
        self.assertIn("需先登录", CHAT)
        self.assertIn(".loginRequired", CHAT)


if __name__ == "__main__":
    unittest.main(verbosity=2)
