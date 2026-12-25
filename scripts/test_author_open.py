"""作者页点开视频：先滑再装内容、提前下开头、停着或关掉的视频不乱下。"""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1] / "DouDuo"
SLIDE = (ROOT / "DYSlideCover.swift").read_text()
AUTHOR = (ROOT / "DYAuthorScreen.swift").read_text()
STREAM = (ROOT / "DYStreamCache.swift").read_text()
PLAYER = (ROOT / "ShortVideoPlayer.swift").read_text()


class AuthorOpen(unittest.TestCase):
    def test_slides_before_building_the_player(self):
        self.assertIn(".dySlideCover(item: $player, slidesFirst: .black", AUTHOR)
        start = SLIDE.index("t.onStart")
        self.assertLess(SLIDE.index("CATransaction.flush()", start), SLIDE.index("releaseContent()", start))

    def test_heads_are_wifi_only_and_capped(self):
        warm = AUTHOR[AUTHOR.index("func warm("):AUTHOR.index("func resume()")]
        self.assertIn("!DYNetPath.shared.cellular", warm)
        self.assertIn("media: Self.headBytes", warm)

    def test_closed_or_covered_video_stops_downloading(self):
        self.assertIn("DYStreamStore.shared.deactivate(last)", AUTHOR)
        self.assertIn("setResting(id, true)", PLAYER)
        self.assertIn("setResting(id, false)", PLAYER)
        self.assertIn("restingID != id && Date()", STREAM)
        # 要在拿 e.lock 之前算好：store 的锁和 e.lock 反着拿会死锁
        self.assertLess(STREAM.index("let resting = DYStreamStore.shared.isResting(e.id)"),
                        STREAM.index("if fetch == nil, !resting"))


if __name__ == "__main__":
    unittest.main()
