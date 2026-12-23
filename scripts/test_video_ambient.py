#!/usr/bin/env python3
"""环境光：省电和接缝的几条底线，改坏了画面上不容易马上看出来。"""
from pathlib import Path
import sys

root = Path(__file__).resolve().parent.parent
a = (root / "DouDuo/DYVideoAmbient.swift").read_text()
p = (root / "DouDuo/ShortVideoPlayer.swift").read_text()
fails = 0


def check(ok, name):
    global fails
    print(("ok   " if ok else "FAIL ") + name)
    fails += 0 if ok else 1


check("sourceWidth = 96" in a and "kCVPixelBufferWidthKey" in a, "只向播放器要小图")
check("420YpCbCr8BiPlanarFullRange" in a and "32BGRA," not in a, "要视频原生格式，不让系统整张转色")
check("isLowPowerModeEnabled" in a and "thermalState" in a and "powerChanged" in a, "低电量 / 发热停取帧，恢复后叫醒")
check("static let band: CGFloat = 3" in a, "只盖进画面几个点，不挡视频")
check("- 1 / k) / Self.band" in a, "渐变从画面里面开始，边界外不透出暗线")
check("hasNewPixelBuffer" in a and "peak > 1" in a, "画面没变就不换图")
check("isActive && isPlaying" in p, "只有当前页在播才取帧")
# 每个播放器都要在起播前挂好：起播中再挂会让画面和声音顿一下
check(p.count("ambient.attach(") == 5, "五处新建播放器都提前挂好取帧")
check(p.count("ambient.detach()") == 3, "离开、重建、还给预热池都摘掉")
i, d, l = p.index("DYAmbientStage("), p.index("DYDanmakuLayer("), p.index("DYCoverBackdrop(url: posterURL)")
check(l < i < d, "层次：封面底、画面、环境光、弹幕")
sys.exit(1 if fails else 0)
