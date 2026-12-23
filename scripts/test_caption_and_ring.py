#!/usr/bin/env python3
"""视频标题区（日期行、展开、宽度）和灵动岛彩虹进度圈的线宽、弹幕设置分组。不联网、不编译。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
FEED = (ROOT / "DouDuo" / "DouyinFeedView.swift").read_text()


class CaptionAndRing(unittest.TestCase):
    def test_caption(self):
        title = (ROOT / "DouDuo" / "DouyinExpandableTitle.swift").read_text()
        # 日期行缩小、「展开」紧跟标题、不放音乐行
        self.assertEqual(FEED.count(".font(.system(size: 11))\n                .foregroundStyle(theme.media.onMediaSecondary"), 1)
        self.assertEqual(FEED.count("inlineToggle: true"), 1)
        self.assertNotIn('systemImage: "music.note"', FEED)
        self.assertIn("if canExpand, !expanded { toggleButton }", title)
        # 标题宽度随屏幕自适应（Duo 内屏 / 横屏不缩成一小截）
        self.assertIn(".frame(maxWidth: Self.inlineMaxWidth(container: containerWidth), alignment: .leading)", title)
        self.assertIn("min(container, max(minInlineWidth, container * 0.62))", title)

    def test_ring_progress_width(self):
        ring = (ROOT / 'DouDuo' / 'DYConceptChrome.swift').read_text().split('final class DYRainbowCapsuleView: UIView')[1]
        self.assertIn('progressScale: CGFloat = 1.5', ring)
        self.assertIn('progressScale = 1', ring.split('func setStyle(')[1].split('}')[0])
        self.assertIn('lineMask, progressWidth)', ring)
        self.assertIn('track.lineWidth = lineWidth', ring)
        self.assertIn('glowMask, lineWidth * 3.5', ring)

    def test_danmaku_settings_group(self):
        settings = (ROOT / 'DouDuo' / 'DYSettingsScreen.swift').read_text()
        self.assertLess(settings.index('douyin.danmaku.opacity'), settings.index('settings.danmakuEntry'))
        self.assertIn('header: { Text("弹幕") }', settings)


if __name__ == "__main__":
    unittest.main()
