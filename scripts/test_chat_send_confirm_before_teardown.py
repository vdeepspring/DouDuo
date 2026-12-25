#!/usr/bin/env python3
"""后台网页代发私信：送达回查必须在后台网页拆掉之前做完。

3.0.4~3.0.5 反馈日志：DDCHATWEB send submitted 之后回查全是 missing，12-15 改网页代发后一条 delivered 都没有。
根因：输入框一清空 send() 就 stopLoading + 移除网页，网页随后异步发出的发送请求被掐掉。
"""
import pathlib, re, unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"


class ConfirmBeforeTeardown(unittest.TestCase):
    def setUp(self):
        self.sender = (ROOT / "DYChatWebSender.swift").read_text(encoding="utf-8")
        self.messages = (ROOT / "DouyinMessages.swift").read_text(encoding="utf-8")
        self.im = (ROOT / "DYNativeIM.swift").read_text(encoding="utf-8")

    def test_sender_takes_confirm_and_runs_it_before_return(self):
        self.assertIn("confirm: (() async -> Bool)? = nil", self.sender)
        body = self.sender[self.sender.index("static func send("):self.sender.index("private static func run(")]
        # 拆网页写在 defer 里；confirm 必须在 send 函数体内被 await（defer 在 return 之后才跑）
        self.assertIn("defer {", body)
        self.assertIn("web.removeFromSuperview()", body)
        self.assertRegex(body, r"let ok = await confirm\(\)")

    def test_detached_send_confirms_inside_send(self):
        body = self.messages[self.messages.index("static func detachedChatSend("):]
        m = re.search(r"DYChatWebSender\.send\(text, conversationID: convID\) \{(.*?)\n        \}", body, re.S)
        self.assertIsNotNone(m, "代发的回查没放进 send 的 confirm 闭包")
        self.assertIn("deliveryState(", m.group(1))
        # send 返回后不许再单独回查（那时网页已拆）
        after = body[m.end():body.index("\n    }\n", m.end())]
        self.assertNotIn("deliveryState(", after)

    def test_delivery_accepts_single_fresh_message(self):
        self.assertIn("?? (fresh.count == 1 ? fresh.first : nil)", self.im)
        self.assertIn('DDNATIVEIM delivery missing conv=', self.im)


if __name__ == "__main__":
    unittest.main()
