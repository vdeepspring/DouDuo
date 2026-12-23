#!/usr/bin/env python3
"""直播预览态横屏钮：简洁 / 极简模式右缘有功能栏时，横屏钮要让到功能栏左侧。

Run: python3 scripts/test_live_landscape_button_rail.py -v
不联网、不开模拟器，只检查源码约束。
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text()


class LandscapeButtonRailTests(unittest.TestCase):
    def test_feed_passes_rail_flag(self):
        self.assertIn("avoidsRail: true", SOURCE)

    def test_inset_clears_rail_column(self):
        m = re.search(r"landscapeButtonInset\(_ geo: GeometryProxy, besideRail: Bool = false\).*?\n    \}", SOURCE, re.S)
        self.assertIsNotNone(m)
        # 功能栏一列 54pt + 外边距 12pt，横屏钮半宽 20pt：中心至少离右缘 86pt
        n = int(re.search(r"max\(edge, (\d+)\)", m.group(0)).group(1))
        self.assertGreaterEqual(n, 86)

    def test_only_preview_state_shifts(self):
        self.assertIn("besideRail: avoidsRail && !model.entered", SOURCE)

    def test_preview_fill_button_follows_preview_chrome(self):
        # 预览态铺满钮跟「发现更多」同一行，不能再用进房后的顶部 inset 压到顶栏的信息 / 我的上
        self.assertIn("previewFillTop: previewFillChrome.top", SOURCE)
        self.assertIn(".padding(.top, previewFillTop)", SOURCE)
        self.assertIn(".padding(.trailing, previewFillTrailing)", SOURCE)

    def test_entered_header_reaches_right_edge(self):
        # 进房后顶部一排（缩放 / 退出）贴右边缘，右侧预留列只给底部一排
        self.assertIn(".padding(.trailing, hSize == .compact ? 64 : 0)", SOURCE)


if __name__ == "__main__":
    unittest.main()
