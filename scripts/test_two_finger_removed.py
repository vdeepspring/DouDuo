#!/usr/bin/env python3
"""双指上滑 / 下滑 / 左右滑和首次手势说明都删了；左滑进作者页、双指捏合看完整画面留着。"""
from source_files import read_source
import pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
every = "".join(p.read_text() for p in R.glob("*.swift"))
for gone in ("手势说明", "DYGestureGuide", "DYTwoFinger", "dyTwoFingerSwipe", "handleTwoFinger", "listPages"):
    assert gone not in every, gone
feed = read_source(R / "DouyinFeedView.swift")
player = (R / "PlayerGestureView.swift").read_text()
assert "onSwipeLeft: swipesToAuthor ?" in feed, "左滑进作者页"
assert "UIPinchGestureRecognizer(target: c" in player and "setImmersed(!fill)" in feed, "捏合看完整画面"
assert "self?.dropSingleFingerDrags()" in player, "第二根手指落下，单指翻页和左滑作废"
assert '"douyin.immersive"' in feed and "setImmersed(true)" in feed, "沉浸从更多菜单进"
assert "onBack == nil ? immersive.on : immersive.listOn" in feed, "首页和点进去的视频各记各的沉浸"
assert ".dySwipeRightToClose { closeAuthorFull() }" in feed, "作者整页右滑能关"
print("ok two finger removed")
