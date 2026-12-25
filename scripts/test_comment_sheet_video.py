#!/usr/bin/env python3
"""普通竖屏手机打开评论（底部面板）：横屏视频要移到面板上方，不被盖住。"""
from source_files import read_source
from pathlib import Path
import re
root = Path(__file__).resolve().parents[1]
duo = (root / 'DouDuo/DouyinDuoLayout.swift').read_text()
stage = (root / 'DouDuo/DYCommentStage.swift').read_text()

fn = re.search(r'static func sheetVideoFrame\(.*?\n    }\n', duo, re.S).group()
assert 'isLandscapeVideo(aweme)' in fn, '普通手机只对横屏视频生效'
assert 'foldIsActive' in fn and 'legacyWideMin' in fn, '折叠/宽屏不走这条'
assert 'bottom * 0.38' in fn, '落点区域要和底部面板上沿(38%)一致'

# 面板高度是 62%，视频区域上沿 = 面板上沿，两处比例要对得上
assert re.search(r'case \.comments: min\(geo\.size\.height, \(geo\.size\.height \+ geo\.safeAreaInsets\.bottom\) \* 0\.62\)', duo)

# 两个评论入口都把面板落点交给 overlay，环境值由 overlay 统一下发
assert duo.count('sheetVideoFrame: DYInlineCommentPlacement.sheetVideoFrame(') == 1
assert stage.count('sheetVideoFrame: DYInlineCommentPlacement.sheetVideoFrame(') == 1
assert 'placement?.videoFrame ?? sheetVideoFrame' in duo
# 折叠屏：竖视频、图文也缩到评论上方；面板和画面同一条快动画；画面层不重建
player = (root / 'DouDuo/ShortVideoPlayer.swift').read_text()
gallery = (root / 'DouDuo/DYGalleryMusic.swift').read_text()
assert 'return !aweme.images.isEmpty || aweme.play != nil' in duo
assert 'static let seconds = DYMotion.panelSeconds' in duo and 'DYCommentMotion.animation, value: placement != nil' in duo
assert 'DYCommentLift(progress: showsVideoAboveComments ? 1 : 0)' in player
assert 'DYCommentMotion.animation, value: showsVideoAboveComments' in player
assert 'needed(zoom: videoScale, moved: restrictsPlaybackToPane)' in player
assert 'DYCommentMotion.animation, value: commentFrame != nil' in gallery
# 评论面板不透明；首页先藏标签栏再关竖排，免得底部闪一条
assert 'if opaque { self.background(Color.ddBackground, in: shape) }' in duo
assert 'opaque: true, onClose: onClose' in duo and 'opaque: kind == .comments' in duo
assert 'hasTabBar: true' in read_source(root / 'DouDuo/DouyinFeedView.swift')
print('PASS comment sheet video placement')
