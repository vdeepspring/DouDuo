#!/usr/bin/env python3
"""「更多」里的屏幕方向锁：接线检查。"""
from source_files import read_source
import pathlib, re, unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
APP = (ROOT / "DouDuo" / "DouDuoApp.swift").read_text()
LAND = (ROOT / "DouDuo" / "DYLiveLandscape.swift").read_text()
FEED = read_source(ROOT / "DouDuo" / "DouyinFeedView.swift")


class OrientationLock(unittest.TestCase):
    def test_app_delegate_honours_lock_after_live_room(self):
        live = APP.index("DYLiveOrientation.lock")
        mine = APP.index("DYOrientationLock.current.mask")
        self.assertLess(live, mine, "直播间的方向锁要排在「更多」的锁前面")

    def test_live_room_exit_returns_to_user_lock(self):
        self.assertIn("mask ?? DYOrientationLock.current.mask ?? DYOrientationLock.systemDefault", LAND)

    def test_toggle_landscape_lock(self):
        # 只有「自动」和「锁横屏」两档：竖屏时点一下锁横屏，解锁回系统自动
        self.assertIn("case auto, landscape", LAND)
        self.assertIn("var next: Self { self == .auto ? .landscape : .auto }", LAND)
        # 先让系统重新问支持方向，再请求旋转
        a = LAND.index("static func apply()")
        body = LAND[a:a + 600]
        self.assertLess(body.index("setNeedsUpdateOfSupportedInterfaceOrientations"), body.index("requestGeometryUpdate"))

    def test_landscape_lock_has_escape_when_nav_hidden(self):
        # 横屏会收起标签栏，锁横屏时必须留解锁按钮
        i = FEED.index("private var conceptNavDock")
        block = FEED[i:i + 1000]
        self.assertIn("DYOrientationLock.landscape.rawValue", block)
        self.assertIn("DYOrientationLock.set(.auto)", block)
        # 解锁按钮常驻，不随播放淡出（横屏播放时也要点得到）
        self.assertNotIn("DYHiddenWhilePlaying", block[:block.index("douyin.orientation.unlock")])

    def test_unlock_follows_physical_orientation(self):
        self.assertIn("current.mask ?? physicalMask ?? systemDefault", LAND)

    def test_every_more_menu_has_it(self):
        # 长按视频和半折叠「更多」共用一份菜单
        self.assertEqual(FEED.count("id: DYOrientationLock.moreIdentifier"), 1)
        self.assertEqual(FEED.count("DYOrientationLockMenu()"), 0)


if __name__ == "__main__":
    unittest.main()
