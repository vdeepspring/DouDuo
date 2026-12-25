#!/usr/bin/env python3
"""「信息」入口红点：通知未读 + 私信会话未读，停在视频页也定时刷新。只读源码检查。"""
from source_files import read_source
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOST = (ROOT / "DouDuo/DYRecommendFeedHost.swift").read_text()
FEED = read_source(ROOT / "DouDuo/DouyinFeedView.swift")
MSG = read_source(ROOT / "DouDuo/DouyinMessages.swift")


class NoticeEntryBadge(unittest.TestCase):
    def test_badge_counts_private_messages(self):
        body = HOST.split("func refreshNoticeUnread()", 1)[1].split("func pollNoticeUnread()", 1)[0]
        self.assertIn("cache.conversationUnread", body)
        self.assertIn("lastNoticeBadge", body)
        self.assertIn("var conversationUnread: Int", MSG)
        self.assertIn("$0.muted != true", MSG)

    def test_both_feed_screens_poll(self):
        self.assertEqual(FEED.count(".task { await pollNoticeUnread() }"), 1)
        self.assertNotIn(".task { await refreshNoticeUnread() }", FEED)

    def test_poll_skips_background_and_open_messages(self):
        body = HOST.split("func pollNoticeUnread()", 1)[1]
        self.assertIn("applicationState == .active", body)
        self.assertIn("messagesAreVisible", body)

    def test_account_switch_drops_notice_count(self):
        self.assertIn("strangerUnread = nil; lastNoticeBadge = nil", MSG)


if __name__ == "__main__":
    unittest.main()
