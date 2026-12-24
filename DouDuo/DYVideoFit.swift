import CoreGraphics
import Foundation

/// 铺满宽度。默认仍然打开：视频和屏幕同向时 Aspect Fill，异向时保持 Aspect Fit。
/// 播放容器始终铺满屏幕；关掉铺满后，内容缩小，四周露出已有的环境光。
enum DYVideoFit {
    static let preferenceKey = "douyin_autofit_v1"
    static let title = "铺满宽度"
    static let moreIdentifier = "douyin.quick.fit"
    /// 与原来的 @AppStorage 默认值一致。本热修不改默认缩放策略。
    static let defaultFillWidth = true
    /// 松手后临时捏合缩放必须回到 1，模式只由 fillWidth 决定。
    static let releasedScale: CGFloat = 1
    static let pinchFitBelow: CGFloat = 0.94
    static let pinchFillAbove: CGFloat = 1.06

    enum Presentation: Equatable {
        case aspectFill
        case aspectFit
    }

    static func storedFillWidth(in defaults: UserDefaults) -> Bool {
        guard defaults.object(forKey: preferenceKey) != nil else { return defaultFillWidth }
        return defaults.bool(forKey: preferenceKey)
    }

    static func setFillWidth(_ fill: Bool, in defaults: UserDefaults) {
        defaults.set(fill, forKey: preferenceKey)
    }

    /// 捏合收拢提交完整画面，捏开展开提交铺满。死区内返回 nil，不改偏好。
    static func pinchCommit(magnitude: CGFloat) -> Bool? {
        if magnitude < pinchFitBelow { return false }
        if magnitude > pinchFillAbove { return true }
        return nil
    }

    /// 只有正常结束的捏合才通知页面。取消或失败不写偏好。
    static func applyPinchEnd(magnitude: CGFloat, endedNormally: Bool, notify: ((Bool) -> Void)?) {
        guard endedNormally, let fill = pinchCommit(magnitude: magnitude) else { return }
        notify?(fill)
    }

    static func sameOrientation(videoAspect: Double, screenAspect: Double) -> Bool {
        (videoAspect < 1) == (screenAspect < 1)
    }

    static func presentation(fillWidth: Bool, videoAspect: Double, screenAspect: Double) -> Presentation {
        (fillWidth && sameOrientation(videoAspect: videoAspect, screenAspect: screenAspect)) ? .aspectFill : .aspectFit
    }

    /// 全屏容器不变。Fit 时返回居中内容尺寸，短边留给环境光。
    static func contentSize(container: CGSize, videoAspect: Double, fillWidth: Bool) -> CGSize {
        guard container.width > 1, container.height > 1 else { return container }
        let screenAspect = container.width / container.height
        let aspect = videoAspect > 0 ? videoAspect : screenAspect
        guard presentation(fillWidth: fillWidth, videoAspect: aspect, screenAspect: screenAspect) == .aspectFit else {
            return container
        }
        if aspect > screenAspect {
            return CGSize(width: container.width, height: container.width / aspect)
        }
        return CGSize(width: container.height * aspect, height: container.height)
    }

    /// Keep the pager and player at their original size while moving the rendered image.
    static func commentPlacement(viewport: CGRect, fitted: CGSize, target: CGRect?) -> (scale: CGFloat, offset: CGSize) {
        guard let target, fitted.width > 0, fitted.height > 0 else { return (1, .zero) }
        let scale = min(1, target.width / fitted.width, target.height / fitted.height)
        let centerY = target.minY + fitted.height * scale / 2
        return (scale, CGSize(width: target.midX - viewport.midX, height: centerY - viewport.midY))
    }

    /// 打开评论时画面从原位（rest，铺满时就是整页）连续缩到评论上方。progress 0 是原位，1 是到位。
    /// 返回值相对「整页居中的完整画面」，铺满裁切的画面从放大状态开始缩，不会先跳一下
    static func commentLift(viewport: CGRect, fitted: CGSize, rest: CGRect, target: CGRect?, progress: CGFloat) -> (scale: CGFloat, offset: CGSize) {
        guard let target, fitted.width > 0, fitted.height > 0 else { return (1, .zero) }
        let end = commentPlacement(viewport: viewport, fitted: fitted, target: target)
        let start = max(rest.width / fitted.width, rest.height / fitted.height)
        let from = CGSize(width: rest.midX - viewport.width / 2, height: rest.midY - viewport.height / 2)
        return (start + (end.scale - start) * progress,
                CGSize(width: from.width + (end.offset.width - from.width) * progress,
                       height: from.height + (end.offset.height - from.height) * progress))
    }

    /// 侧栏评论开合时画面宽度在变，中途会从「完整显示」换成铺满。系统那段过渡要等宽度停下才开始，
    /// 看着是先平移、停一下、再放大。所以移动期间一律按完整画面画，用这个倍数连续缩放，到位再换成铺满。
    /// rest / pane 是关着、开着评论时的宽度；这一帧实际多宽按 progress 推（布局里读到的是终点宽度）。
    /// progress 0 是关着，1 是开着
    static func paneScale(height: CGFloat, rest: CGFloat, pane: CGFloat, videoAspect: Double,
                          fillWidth: Bool, progress: CGFloat) -> CGFloat {
        guard videoAspect > 0, height > 1, rest > 1, pane > 1 else { return 1 }
        func shownHeight(_ width: CGFloat, fill: Bool) -> CGFloat {
            let size = CGSize(width: width, height: height)
            let fitted = contentSize(container: size, videoAspect: videoAspect, fillWidth: false)
            let fills = presentation(fillWidth: fill, videoAspect: videoAspect, screenAspect: size.width / size.height) == .aspectFill
            return fitted.height * (fills ? max(size.width / fitted.width, size.height / fitted.height) : 1)
        }
        let from = shownHeight(rest, fill: fillWidth), to = shownHeight(pane, fill: fillWidth)
        return (from + (to - from) * progress) / shownHeight(rest + (pane - rest) * progress, fill: false)
    }

    /// VLC 先按等比 fit 画，再只在需要铺满时放大。Fit 的倍数是 1。
    static func vlcScale(fillWidth: Bool, videoAspect: Double, screenAspect: Double) -> CGFloat {
        guard videoAspect > 0, screenAspect > 0 else { return 1 }
        guard presentation(fillWidth: fillWidth, videoAspect: videoAspect, screenAspect: screenAspect) == .aspectFill else { return 1 }
        return CGFloat(max(screenAspect / videoAspect, videoAspect / screenAspect))
    }

    /// 推荐流按横屏还是竖屏选片：半折叠时横竖反过来。
    /// 竖拿半折（视频在上半块，是横的）→ 横屏；横拿半折（视频在左半块，是竖的）→ 竖屏；没半折看窗口宽高。
    static func feedPlaysLandscape(window: CGSize, halfFolded: Bool) -> Bool {
        let landscapeWindow = window.width > window.height
        return halfFolded ? !landscapeWindow : landscapeWindow
    }
}
