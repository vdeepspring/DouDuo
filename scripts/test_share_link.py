#!/usr/bin/env python3
"""剪贴板抖音链接识别：作品长链 / 主页长链 / 抖音口令短链 / 无关链接。

Run: python3 scripts/test_share_link.py -v
不联网，也不启动模拟器。
"""
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PARSE = ROOT / "DouDuo/DYShareLinkParse.swift"
WATCHER = ROOT / "DouDuo/DYShareLink.swift"

MAIN = r'''
import Foundation
func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL " + name); exit(1) } }
let sec = "MS4wLjABAAAAngpQC5c8sepqe-05JX9zV8agpTy34e9rOeLOLUGIWZQ"
check(DYShareLink.target(in: "https://www.douyin.com/video/7705001843541851839") == .video("7705001843541851839"), "作品长链")
check(DYShareLink.target(in: "https://www.douyin.com/user/\(sec)") == .user(sec), "主页长链")
check(DYShareLink.target(in: "https://www.iesdouyin.com/share/user/\(sec)?iid=1&app=aweme") == .user(sec), "分享页主页")
check(DYShareLink.landing(URL(string: "https://www.iesdouyin.com/share/user/\(sec)?from_ssr=1")!) == .user(sec), "短链落地到主页")
check(DYShareLink.landing(URL(string: "https://www.iesdouyin.com/share/video/7705001843541851839/")!) == .video("7705001843541851839"), "短链落地到作品")
let text = "1- 长按复制此条消息，打开抖音搜索，查看TA的更多作品。 https://v.douyin.com/m2Yb2f8fpAU/ 8@4.com :4pm"
check(DYShareLink.target(in: text) == .short(URL(string: "https://v.douyin.com/m2Yb2f8fpAU/")!), "主页口令短链")
check(DYShareLink.target(in: "https://www.douyin.com/user/MS4wLjABAAAA") == nil, "残缺 sec_uid 不认")
check(DYShareLink.target(in: "https://example.com/user/\(sec)") == nil, "非抖音域名不认")
check(DYShareLink.target(in: "没有链接的文字") == nil, "无链接")
print("DYShareLinkTests passed")
'''


class ShareLinkTests(unittest.TestCase):
    def test_parse(self):
        with tempfile.TemporaryDirectory(prefix="douduo-share-link-") as tmp:
            main = Path(tmp) / "main.swift"
            main.write_text(MAIN)
            binary = Path(tmp) / "share-link"
            built = subprocess.run(["swiftc", str(PARSE), str(main), "-o", str(binary)],
                                   check=False, capture_output=True, text=True)
            if built.returncode != 0:
                self.fail(built.stdout + built.stderr)
            ran = subprocess.run([str(binary)], check=False, capture_output=True, text=True)
        self.assertEqual(ran.returncode, 0, ran.stdout + ran.stderr)
        self.assertIn("DYShareLinkTests passed", ran.stdout)

    def test_user_link_opens_author_page(self):
        src = WATCHER.read_text()
        self.assertIn("pendingUserSec", src, "主页链接要单独交给打开器")
        self.assertIn("DYAuthorScreen(", src, "主页链接用原生作者主页打开（能关注）")
        self.assertIn("landing(final)", src, "短链跳转后作品和主页都要认")


if __name__ == "__main__":
    unittest.main()
