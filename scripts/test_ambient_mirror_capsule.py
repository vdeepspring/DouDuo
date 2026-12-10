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
check("kCIInputEVKey: -0.12" in amb, "镜像只轻微压暗（接缝处亮度和画面接近）")
# 2.2.0 起原作者有「黑边样式」设置（延展 / 倒影），自改镜像作为第三种样式、默认
check("static let defaultStyle = mirrorStyle" in amb and "static var mirrorMode: Bool" in amb, "黑边样式里有镜像，没选过默认镜像")
check('Text("镜像").tag(DYVideoAmbient.mirrorStyle)' in (R / "DYSettingsScreen.swift").read_text(), "设置 → 黑边样式可选镜像")
check("if DYAmbientFrameView.mirrorMode {" in amb and "alpha: 0.96" in amb and "alpha: 0.72" in amb, "镜像靠缝几乎完整，往外只轻微变淡")
check("static var width: CGFloat { DYSystemCapsule.current ?? defaultWidth }" in rail and "static let defaultWidth: CGFloat = 44" in rail,
      "胶囊宽度跟系统状态胶囊，量不到 44pt")
check("static var columnWidth: CGFloat { max(54, width + 10) }" in rail, "外列宽跟着胶囊变")
check("statusBarManager?.statusBarFrame" in duo and "TabBarItemPlatterView" in duo and "DDCAPSULE" in duo, "运行时量状态栏 / 标签栏胶囊并记日志")
check("min(64, max(44," in duo, "量到的宽度夹在 44~64")
root = feed[feed.index("private func rootActionRail"):feed.index("private var layoutAModuleButton")]
check("width: 54" not in root and "- 54" not in root, "简洁 / 极简右侧列不再写死 54")
check("private var actionColumnWidth: CGFloat { DYRailCapsule.columnWidth }" in feed, "默认模式右侧列跟着变")
player = (R / "ShortVideoPlayer.swift").read_text()
check("videoFrame: showsVideoAboveComments ? nil : videoGlobalRect" in player and player.count("action: { videoContainerGlobal = $0 }") == 2,
      "播放器把画面真实位置交给环境光（两种布局都量）")
check("let local = convert(g, from: nil)" in amb and "if videoFrameGlobal != nil, let v = videoRect" in amb,
      "环境光按真实位置放镜像、判断是否取帧（Duo 外屏铺满时侧栏那一条也有镜像）")
check(".mask { DYVideoSpanMask(video: showsVideoAboveComments ? nil : videoGlobalRect) }" in player and "struct DYVideoSpanMask" in player,
      "弹幕只在画面左右范围内显示，不滚进侧栏")
check('source = "column"' in duo and "raw = column * 0.62" in duo and "DYDuoMetrics.isDuoHardware, column >= 60" in duo,
      "量不到时 Duo 按侧栏宽 × 0.62 估胶囊宽（只限 Duo，普通 iPhone 横屏刘海不受影响）")
check('DYLiveModel.log("DDCAPSULE probe "' in duo, "记录状态栏位置与侧栏宽度，便于校准")
check("CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)" in amb and "CAFrameRateRange(minimum: 10, maximum: 15, preferred: 15)" in amb,
      "两侧有镜像时取帧到 30（微热 15），只有色光时仍 6")
check("for m in mirrors { m.show(image, animated: false) }" in amb and amb.count("self.showMirror(UIImage(cgImage: mirrorImage)); self.noteLag(since: started)") == 2,
      "镜像换图不做淡入淡出（不再慢半拍）")
check("output.itemTime(forHostTime: target)" in amb and "view?.tick(target: link.targetTimestamp)" in amb,
      "按这一刷要上屏的时刻取帧（和播放层同一帧），不是按现在")
check('qos: .userInteractive' in amb, "镜像处理不排在低优先级队列后面")
check(".offset(x: hSize == .compact && DYDuoMetrics.isDuoHardware ? -9 + (actionColumnWidth - 54) / 2 : 0)" in feed,
      "默认模式外屏：外列变宽后补偏移，胶囊中心仍对准系统时间胶囊（直板机不内收，原作者 2.2.0）")
check("systemColumnInset / 2 - DYRailCapsule.columnWidth / 2" in feed, "经典模式按实际外列宽居中，不再写死 54")
check("let doGlow = !mirrorMode || one || !shown || desk || !mirrorsVisible || tickCount % Self.glowEvery == 0" in amb, "大面积色光仍低频更新省电")
check("struct DYAmbientFeather" in amb and "static let band: CGFloat = 28" in amb, "画面边缘有约 28pt 的羽化带")
check("DYAmbientFeather(link: ambientLink)" in player and "!showsVideoAboveComments, ambientShown, videoScale == 1" in player, "羽化层盖在画面上，缩放 / 评论上移时不画")
check("ambientLink?.place(windowRect: window == nil || edges.isEmpty ? nil : convert(v, to: nil), edges: edges)" in amb and "if shown { ambientLink?.show(image) }" in amb,
      "羽化层和镜像同一张图、同一个位置")
check("private var commentsHideAmbient: Bool { showsVideoAboveComments || restrictsPlaybackToPane }" in player
      and "active: isActive && !commentsHideAmbient" in player and ".opacity(ambientShown ? 1 : 0)" in player
      and ".onChange(of: commentsHideAmbient, initial: true) { _, hidden in syncAmbient(hidden: hidden) }" in player
      and "try? await Task.sleep(for: .milliseconds(450))" in player,
      "评论区打开时环境光立刻藏起、停止取帧；关评论等画面落定再淡入，不销毁这层")
stage = (R / "DYCommentStage.swift").read_text()
# 只有右侧作者栏（默认模式左滑，authorPaneSlides）从右滑入；评论这一支仍是 identity / opacity
check(".transition(showsAuthorPane && authorPaneSlides ? .move(edge: .trailing)\n                            : layout.sideBySide ? .identity : .opacity)" in stage
      and stage.count(".move(edge: .trailing)") == 1,
      "侧栏评论直接出现/消失：不淡入（会透出底下视频），也不滑入（窗口级关闭按钮会留在屏幕外）")
sys.exit(1 if fails else 0)
