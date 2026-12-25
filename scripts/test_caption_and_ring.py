#!/usr/bin/env python3
"""视频标题区（日期行、展开、宽度）和灵动岛彩虹进度圈的线宽。不联网、不编译。"""
from source_files import read_source
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
FEED = read_source(ROOT / "DouDuo" / "DouyinFeedView.swift")


class CaptionAndRing(unittest.TestCase):
    def test_caption(self):
        title = (ROOT / "DouDuo" / "DouyinExpandableTitle.swift").read_text()
        # 三层：作者、文案（最多两行，「…展开」接在末尾）、日期；文案和日期共用展开状态
        info = FEED[FEED.index("private func info(_ fg: Color)"):FEED.index("private var followButton")]
        self.assertLess(info.index("item.author.name"), info.index("DYExpandableTitle("))
        self.assertLess(info.index("DYExpandableTitle("), info.index("DYWorkMetadataText("))
        self.assertIn("expanded: $captionExpanded", info)
        self.assertIn("compact: !captionExpanded", info)
        self.assertNotIn('systemImage: "music.note"', FEED)
        self.assertIn("maxLines: 2)", title)
        self.assertNotIn("weight: .bold", title.split("struct DYVideoCaptionHeader")[0])
        # 暗色渐变画在进度条下面
        player = (ROOT / "DouDuo" / "ShortVideoPlayer.swift").read_text()
        self.assertLess(player.index("DYInfoScrim(height: infoScrim)"), player.index('accessibilityIdentifier("douyin.progress")'))
        # 标题宽度随屏幕自适应（Duo 内屏 / 横屏不缩成一小截）
        self.assertIn(".frame(maxWidth: maxWidth, alignment: .leading)", title)
        self.assertIn("min(container, max(minInlineWidth, container * 0.62))", title)

    def test_ring_progress_width(self):
        ring = (ROOT / 'DouDuo' / 'DYConceptChrome.swift').read_text().split('final class DYRainbowCapsuleView: UIView')[1]
        self.assertIn('progressScale: CGFloat = 1.5', ring)
        self.assertIn('progressScale = 1', ring.split('func setStyle(')[1].split('}')[0])
        self.assertIn('lineMask, progressWidth)', ring)
        self.assertIn('track.lineWidth = lineWidth', ring)
        self.assertIn('glowMask, lineWidth * 3.5', ring)


if __name__ == "__main__":
    unittest.main()
