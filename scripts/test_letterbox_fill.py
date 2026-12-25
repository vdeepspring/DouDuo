#!/usr/bin/env python3
"""黑边填充：封面模糊铺底（只处理一次封面、不取帧）；实时环境光已删。"""
from source_files import read_source
import pathlib, sys
ROOT = pathlib.Path(__file__).resolve().parent.parent
R = ROOT / "DouDuo"
f = (R / "DYLetterboxFill.swift").read_text()
sv = (R / "ShortVideoPlayer.swift").read_text()
lp = (R / "DYFeedLivePage.swift").read_text()
lr = read_source(R / "DouyinLiveRoom.swift")
fv = read_source(R / "DouyinFeedView.swift")
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

check("ImageCache.shared.loadThumb(url, maxPixel: 96)" in f and "NSCache<NSURL, DYCoverArt>" in f, "封面只取小图、处理一次并缓存")
check("CADisplayLink" not in f and "Timer(" not in f and "copyPixelBuffer" not in f, "不跑定时器、不取帧")
# 视频的环境光已按省电做法重写（底线见 test_video_ambient.py），直播和桌面光不要回来
for gone in ("DYLiveAmbient.swift", "DYDeskLight.swift"):
    check(not (R / gone).exists(), f"逐帧环境光已删：{gone}")
allsrc = "".join(p.read_text() for p in R.glob("*.swift"))
for gone in ("DYAmbientBackdrop(", "DYLiveAmbientBackdrop(", "DYVideoAmbient.", ".dyDeskLight("):
    check(gone not in allsrc, f"没有残留引用：{gone}")
check("DYCoverBackdrop(url: posterURL)" in sv, "短视频：封面模糊铺底")
check("DYCoverBackdrop(url: live.cover" in lp, "推荐直播：封面模糊，不截画面")
check("letterbox: shown.layout == .existing ? .clear : .black" in lr, "直播间：画面留边透明")
check("_ = await DYCoverArt.load(c)" in fv, "预热池提前算好封面模糊图")
check("if let hit = DYCoverArt.cached(url)" in f and ".animation(" not in f, "已缓存的同步显示、不淡入")
sys.exit(1 if fails else 0)
