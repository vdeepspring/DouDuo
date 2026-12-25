#!/usr/bin/env python3
"""切换账号后「我的」作品 / 喜欢按新账号的 sec_uid 拉：bridge 重载清掉 sec_uid 缓存，读到资料后回写。

Run: python3 scripts/test_self_secuid_reset.py -v
不联网，也不启动模拟器。
"""
from source_files import read_source
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FEED = ROOT / "DouDuo/DouyinFeedView.swift"
EXTRAS = ROOT / "DouDuo/DouyinExtras.swift"


def func_body(src: str, signature: str) -> str:
    start = src.index(signature)
    brace = src.index("{", start)
    depth = 0
    for i in range(brace, len(src)):
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
            if depth == 0:
                return src[brace:i + 1]
    raise AssertionError("unbalanced braces for " + signature)


class SelfSecUidResetTests(unittest.TestCase):
    def test_reload_clears_cache(self):
        body = func_body(read_source(FEED), "func reload() {")
        # fixture 分支之后、真正重载网页之前要清缓存
        after_fixture = body.split("#endif", 1)[-1]
        self.assertRegex(after_fixture, r"selfSecCache\s*=\s*nil")

    def test_load_self_writes_back_current_account(self):
        body = func_body(read_source(EXTRAS), "private func loadSelf() async {")
        self.assertRegex(body, r"bridge\.selfSecCache\s*=\s*u\.secUid")

    def test_post_and_like_use_self_sec_uid(self):
        body = func_body(read_source(EXTRAS), "func myList(_ kind: DYListKind")
        self.assertEqual(len(re.findall(r"try await selfSecUid\(\)", body)), 3)


if __name__ == "__main__":
    unittest.main()
