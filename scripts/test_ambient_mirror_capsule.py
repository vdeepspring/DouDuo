#!/usr/bin/env python3
"""自改：环境光两侧为清楚可见的镜像 + 模糊（小红书式）；右侧点赞评论胶囊宽度跟系统侧栏状态胶囊（时间 / Wi-Fi）一样宽。"""
import sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
amb = (R / "DYVideoAmbient.swift").read_text()
rail = (R / "DYRailCapsule.swift").read_text()
duo = (R / "DouyinDuoLayout.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)
check("let mscale = 160 / max(src.extent.width, 1)" in amb and "applyingGaussianBlur(sigma: 6.5)" in amb, "镜像用 160px 图、适中模糊")
check("CIExposureAdjust" in amb, "镜像轻微压暗")
check("alpha: 0.96" in amb and "alpha: 0.72" in amb and "alpha: 0.4).cgColor" not in amb, "镜像靠缝几乎完整，往外只轻微变淡")
check("static var width: CGFloat { DYSystemCapsule.current ?? defaultWidth }" in rail and "static let defaultWidth: CGFloat = 44" in rail,
      "胶囊宽度跟系统状态胶囊，量不到 44pt")
check("static var columnWidth: CGFloat { max(54, width + 10) }" in rail, "外列宽跟着胶囊变")
check("statusBarManager?.statusBarFrame" in duo and "TabBarItemPlatterView" in duo and "DDCAPSULE" in duo, "运行时量状态栏 / 标签栏胶囊并记日志")
check("min(64, max(44," in duo, "量到的宽度夹在 44~64")
root = feed[feed.index("private func rootActionRail"):feed.index("private var layoutAModuleButton")]
check("width: 54" not in root and "- 54" not in root, "简洁 / 极简右侧列不再写死 54")
check("private var actionColumnWidth: CGFloat { DYRailCapsule.columnWidth }" in feed, "默认模式右侧列跟着变")
sys.exit(1 if fails else 0)
