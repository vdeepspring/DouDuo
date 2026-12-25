#!/usr/bin/env python3
"""关注开播只走直播页顶部展开的头像条一处入口，关注页不挂直播头像。

Run: python3 scripts/test_follow_live_strip.py -v
不联网、不开模拟器。
"""
from source_files import read_source
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIVE = read_source(ROOT / "DouDuo/DouyinLiveRoom.swift")
EXTRAS = read_source(ROOT / "DouDuo/DouyinExtras.swift")


class FollowLivePickerTests(unittest.TestCase):
    def test_live_discovery_has_one_followed_entry(self):
        feed = LIVE.split("struct DYLiveFeed", 1)[1].split("struct DYLiveRoomPage", 1)[0]
        self.assertNotIn("DYFollowLiveStrip", LIVE)
        self.assertNotIn("DYFollowLiveStrip", EXTRAS)
        self.assertIn('位正在直播', feed)
        self.assertIn("followStripExpanded", feed)
        self.assertNotIn('Label("我的关注"', feed)
        self.assertNotIn('Label("关注直播"', feed)
        self.assertIn("struct DYFollowFeed", EXTRAS)

    def test_follow_feed_has_no_live_row(self):
        """"""
        follow = EXTRAS.split("struct DYFollowFeed", 1)[1]
        follow = follow.split("\nstruct ", 1)[0]
        for banned in ("liveRow", "loadLiveNow", "followLiveResult", "DYFollowLiveStrip", 'Text("直播中")', "onLive"):
            self.assertNotIn(banned, follow, f"关注页不应出现 {banned}")


if __name__ == "__main__":
    unittest.main()
