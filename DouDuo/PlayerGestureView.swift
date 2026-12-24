import SwiftUI
import UIKit

// MARK: - UIKit 手势宿主：Pan 起手定方向（短视频横向导航/影库横向快进，竖向漏给 ScrollView）+ 单击/双击/长按
// 纯 SwiftUI 的 .gesture/.simultaneousGesture 会吞掉整段手势序列导致竖滑分页失效；
// 下沉 UIKit 用一个 UIPanGestureRecognizer，在 shouldBegin 里按起手速度方向仲裁：
//   · 横向主导 → 本次手势归导航或 seek（由调用方选择）
//   · 纵向主导 → return false，手势漏给外层 ScrollView 分页切视频
// 起手那一帧定轴，整段锁死，中途不改（=你说的"一发力就定方向"）。
struct PlayerGestureView: UIViewRepresentable {
    var onSingleTap: () -> Void
    var onDoubleTap: (CGFloat, CGFloat) -> Void          // (触点x, 宽度)
    var onLongPress: (Bool) -> Void                       // pressing
    /// 小红书同款：长按 2 倍速后手指下滑一段 → 锁定 2 倍速（松手也不恢复）
    var onLongPressLock: () -> Void = {}
    /// 长按后手指上滑一段 → 取消锁定、恢复 1 倍
    var onLongPressUnlock: () -> Void = {}
    /// 长按画面中间（左右各 30% 之外）弹的系统菜单
    var contextMenu: (() -> [DYMoreAction])? = nil
    var onSeekBegan: () -> Void
    var onSeekChanged: (CGFloat, CGFloat) -> Void         // (横向位移, 宽度)
    var onSeekEnded: () -> Void
    var onEdgeChanged: (CGFloat) -> Void = { _ in }        // 左缘右滑过程中：位移跟手
    var onEdgeEnded: (CGFloat, CGFloat, CGFloat) -> Void = { _, _, _ in }  // 松手：(位移, 横向速度, 屏宽)
    /// 竖向优先（抖音短视频：上下滑切视频是主操作，只有明显横向才接管导航）；影库保持横向偏置
    var verticalFirst = false
    /// When provided, a horizontal gesture navigates once on release and never seeks.
    var onHorizontalSwipe: ((Bool) -> Void)? = nil // true = left
    /// 经典频道跟手。有它时横滑按位移上报，不再在松手时发一次性的 onHorizontalSwipe。
    var onHorizontalDrag: ((CGFloat, CGFloat) -> Void)? = nil
    /// 松手：(位移, 预测落点, 宽度, 是否取消)
    var onHorizontalDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil

    var onPinchBegan: () -> Void = {}
    var onPinchChanged: (CGFloat) -> Void = { _ in }
    /// 正常松手：参数是识别器的最终 scale，不读可能还没刷新的 SwiftUI state。
    var onPinchEnded: (CGFloat) -> Void = { _ in }
    /// 取消或失败只收回临时缩放，不改铺满偏好。
    var onPinchCancelled: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        v.accessibilityIdentifier = "douyin.video.gestures"
        v.isUserInteractionEnabled = true
        let c = context.coordinator
        c.view = v

        let single = UITapGestureRecognizer(target: c, action: #selector(Coordinator.handleSingle(_:)))
        single.numberOfTapsRequired = 1
        single.delegate = c
        c.single = single

        let double = UITapGestureRecognizer(target: c, action: #selector(Coordinator.handleDouble(_:)))
        double.numberOfTapsRequired = 2
        double.delegate = c
        single.require(toFail: double)

        let long = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.handleLong(_:)))
        long.minimumPressDuration = DYBoostTiming.holdSeconds
        // Before recognition this is a stationary press. A drag must fail it,
        // even if the finger stops moving and stays down on the next video.
        long.allowableMovement = 12
        long.delegate = c
        c.long = long

        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = c
        pan.maximumNumberOfTouches = 1
        c.pan = pan

        // 屏幕左缘右滑退出（系统级边缘手势，只在最左 ~20pt 触发，不抢中间区域）
        let edge = UIScreenEdgePanGestureRecognizer(target: c, action: #selector(Coordinator.handleEdge(_:)))
        edge.edges = .left
        edge.delegate = c
        c.edge = edge
        pan.require(toFail: edge)

        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.handlePinch(_:)))
        pinch.delegate = c
        c.pinch = pinch
        v.addGestureRecognizer(pinch)
        v.addGestureRecognizer(single)
        v.addGestureRecognizer(double)
        v.addGestureRecognizer(long)
        v.addGestureRecognizer(pan)
        v.addGestureRecognizer(edge)
        v.addInteraction(UIContextMenuInteraction(delegate: c))
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self   // 刷新闭包，回调读到最新 @State
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate {
        var parent: PlayerGestureView
        weak var view: UIView?
        weak var pan: UIPanGestureRecognizer?
        weak var edge: UIScreenEdgePanGestureRecognizer?
        weak var long: UILongPressGestureRecognizer?
        weak var pinch: UIPinchGestureRecognizer?
        weak var single: UITapGestureRecognizer?
        /// 按下时页面还在滑：不当成点视频，免得刚划到的这条被暂停
        private var tappedWhilePaging = false
        /// 视频上按着的手指，只用来认出第二根
        private let fingers = NSHashTable<UITouch>.weakObjects()
        private var pressStartY: CGFloat = 0
        /// 手指按下时的 x：pan 的 translation 从「识别成立」才开始算，起步那 10～20pt 被吃掉，
        /// 横滑导航按手指真实走过的距离判
        private var touchDownX: CGFloat?
        private var pressLocked = false
        private var pressOpensMenu = false
        private var menuPoint: CGPoint = .zero
        private var lastLongEnd = Date.distantPast
        private var longActive = false
        private weak var frozenScroll: UIScrollView?
        /// 捏合画面跟手的闸门：两指先得「真在捏」（间距变化够大、整体没怎么平移）才缩放画面。
        /// 双指上下左右滑时两指间距也会抖一点，不设闸画面会跟着缩一下再弹回（闪一下）。
        private var pinchStart: CGPoint = .zero
        private var pinchLive = false
        private var pinchSwipeLike = false
        init(_ p: PlayerGestureView) { parent = p }

        @objc func handleSingle(_ g: UITapGestureRecognizer) {
            // UIKit may deliver a tap when a recognized hold ends.
            if longActive || tappedWhilePaging || Date().timeIntervalSince(lastLongEnd) < 0.8 { return }
            parent.onSingleTap()
        }

        @objc func handleDouble(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            parent.onDoubleTap(g.location(in: v).x, v.bounds.width)
        }

        @objc func handleLong(_ g: UILongPressGestureRecognizer) {
            switch g.state {
            case .began:
                // Only a recognized hold may turn into the lock/unlock drag.
                longActive = true
                g.allowableMovement = .greatestFiniteMagnitude
                pressStartY = g.location(in: view).y; pressLocked = false
                // 中间留给系统菜单，这里只记着别再当成单击
                pressOpensMenu = opensMenu(at: g.location(in: view))
                guard !pressOpensMenu else { return }
                // 长按期间下滑不能触发外层切视频：先把外层 ScrollView 的滑动关掉，松手再恢复
                var p = view?.superview
                while let x = p, !(x is UIScrollView) { p = x.superview }
                if let sv = p as? UIScrollView { sv.panGestureRecognizer.isEnabled = false; frozenScroll = sv }
                #if DEBUG
                DYGestureDiagnostics.shared.boostStarts += 1
                #endif
                parent.onLongPress(true)
            case .changed:
                guard !pressOpensMenu else { return }
                let dy = g.location(in: view).y - pressStartY
                if !pressLocked, abs(dy) > 50 {
                    pressLocked = true
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    if dy > 0 { parent.onLongPressLock() } else { parent.onLongPressUnlock() }
                }
            case .ended, .cancelled, .failed:
                g.allowableMovement = 12
                frozenScroll?.panGestureRecognizer.isEnabled = true; frozenScroll = nil
                pressLocked = false
                if longActive { lastLongEnd = Date() }
                longActive = false
                if !pressOpensMenu { parent.onLongPress(false) }
                pressOpensMenu = false
            default: break
            }
        }

        /// The system status column is part of the screen. Its width must
        /// not shift the 30% / 70% boundaries of the video gestures.
        private func opensMenu(at point: CGPoint) -> Bool {
            guard parent.contextMenu != nil, let view else { return false }
            let x = view.convert(point, to: nil).x / max(view.window?.bounds.width ?? view.bounds.width, 1)
            return (0.3...0.7).contains(x)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            guard let items = parent.contextMenu, opensMenu(at: location) else { return nil }
            menuPoint = location
            return UIContextMenuConfiguration(actionProvider: { _ in DYMoreMenu.uiMenu(items()) })
        }

        /// 默认会把整块视频抬起来当预览；这里只要菜单，从手指的位置弹出
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                    highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? { menuAnchor() }
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                    dismissalPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? { menuAnchor() }

        private func menuAnchor() -> UITargetedPreview? {
            DYMoreMenu.anchor(in: view, at: menuPoint)
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                // A second finger cancels any single-finger boost/navigation.
                long?.isEnabled = false
                pan?.isEnabled = false
                var ancestor = view?.superview
                while let current = ancestor, !(current is UIScrollView) { ancestor = current.superview }
                if let scroll = ancestor as? UIScrollView {
                    scroll.panGestureRecognizer.isEnabled = false
                    frozenScroll = scroll
                }
                pinchStart = gesture.location(in: view)
                pinchLive = false; pinchSwipeLike = false
                parent.onPinchBegan()
            case .changed:
                guard !pinchSwipeLike else { return }
                if !pinchLive {
                    let c = gesture.location(in: view)
                    let moved = hypot(c.x - pinchStart.x, c.y - pinchStart.y)
                    let squeeze = abs(gesture.scale - 1)
                    // 整体平移比间距变化明显 → 是双指滑，不是捏合：这次手势画面一直不动
                    if moved >= 18, squeeze < 0.12 { pinchSwipeLike = true; return }
                    guard squeeze >= 0.06 else { return }
                    pinchLive = true
                }
                parent.onPinchChanged(gesture.scale)
            case .ended:
                if pinchLive { parent.onPinchEnded(gesture.scale) } else { parent.onPinchCancelled() }
                restoreAfterPinch()
            case .cancelled, .failed:
                parent.onPinchCancelled()
                restoreAfterPinch()
            default: break
            }
        }

        private func restoreAfterPinch() {
            long?.isEnabled = true
            pan?.isEnabled = true
            frozenScroll?.panGestureRecognizer.isEnabled = true
            frozenScroll = nil
        }

        @objc func handleEdge(_ g: UIScreenEdgePanGestureRecognizer) {
            guard let v = view else { return }
            let dx = g.translation(in: v).x
            switch g.state {
            case .began:
                parent.onEdgeChanged(0)
            case .changed:
                parent.onEdgeChanged(max(0, dx))      // 跟手位移上报给容器，画面 1:1 右移
            case .ended, .cancelled, .failed:
                parent.onEdgeEnded(max(0, dx), g.velocity(in: v).x, v.bounds.width)
            default: break
            }
        }

        /// 视频上横滑松手：算不算一次导航（左滑进作者页 / 经典右滑进关注）。
        /// dx = 横向位移（左负右正），velocity = 松手横向速度 pt/s，width = 视频区宽度。
        /// 以前：距离 ≥ min(max(40, 宽×12%), 56)，或 距离 > 20 且速度 > 650 —— 真机反馈要滑很远才出来。
        /// 现在：内外屏同一个绝对值——滑够 32pt，或 12pt 以上快甩（> 400pt/s）。起手方向已在 shouldBegin 里按横向主导过滤。
        static func navigates(dx: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
            abs(dx) >= 32 || (abs(dx) > 12 && abs(velocity) > 400)
        }

        @objc func handlePan(_ g: UIPanGestureRecognizer) {
            guard let v = view else { return }
            if parent.onHorizontalDrag != nil || parent.onHorizontalDragEnd != nil {
                let dx = g.translation(in: v).x
                let width = max(v.bounds.width, 1)
                switch g.state {
                case .began, .changed:
                    parent.onHorizontalDrag?(dx, width)
                case .ended:
                    let predicted = dx + g.velocity(in: v).x * 0.2
                    parent.onHorizontalDragEnd?(dx, predicted, width, false)
                case .cancelled, .failed:
                    parent.onHorizontalDragEnd?(0, 0, width, true)
                default: break
                }
                return
            }
            if let navigate = parent.onHorizontalSwipe {
                guard g.state == .ended else { return }
                let dx = touchDownX.map { g.location(in: v).x - $0 } ?? g.translation(in: v).x
                let velocity = g.velocity(in: v).x
                let go = Self.navigates(dx: dx, velocity: velocity, width: v.bounds.width)
                // 正式包也写：真机调门槛靠它（横滑没触发时看差在距离还是速度）
                DYLiveModel.log("DDSWIPEH dx=\(Int(dx)) vx=\(Int(velocity)) w=\(Int(v.bounds.width)) go=\(go)")
                guard go else { return }
                navigate(dx < 0)
                return
            }
            switch g.state {
            case .began: parent.onSeekBegan()
            case .changed: parent.onSeekChanged(g.translation(in: v).x, v.bounds.width)
            case .ended, .cancelled, .failed: parent.onSeekEnded()
            default: break
            }
        }

        // 方向仲裁：Pan 起手定轴。横向偏置——除非竖向明显主导才让给 ScrollView 切视频，
        // 否则都判为快进，避免快进时带点下滑分量被误识别成切视频。

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if g === pan, let v = view { touchDownX = touch.location(in: v).x }
            if g === single { tappedWhilePaging = DYRailSlide.shared.isPaging }
            if g === pinch {
                if fingers.allObjects.contains(where: { $0 !== touch && $0.phase != .ended && $0.phase != .cancelled }) {
                    // 等这根手指也派发给别的识别器之后再取消，两根一起丢掉
                    DispatchQueue.main.async { [weak self] in self?.dropSingleFingerDrags() }
                }
                fingers.add(touch)
            }
            return true
        }

        /// 第二根手指落下：单指翻页和横滑立即作废，只留捏合。关一次 isEnabled 就会丢掉正在跟的触摸。
        private func dropSingleFingerDrags() {
            var ancestor = view?.superview
            while let current = ancestor, !(current is UIScrollView) { ancestor = current.superview }
            for g in [pan, (ancestor as? UIScrollView)?.panGestureRecognizer] {
                guard let g, g.isEnabled else { continue }
                g.isEnabled = false
                g.isEnabled = true
            }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            if g is UIPinchGestureRecognizer { return true }
            if let pinch, pinch.state == .began || pinch.state == .changed { return false }
            if g === long {
                if let pan, pan.state == .began || pan.state == .changed { return false }
                var ancestor = view?.superview
                while let current = ancestor {
                    if let scroll = current as? UIScrollView,
                       scroll.isDragging || scroll.panGestureRecognizer.state == .began || scroll.panGestureRecognizer.state == .changed {
                        return false
                    }
                    ancestor = current.superview
                }
            }
            if g is UIScreenEdgePanGestureRecognizer {
                return parent.onHorizontalSwipe == nil && parent.onHorizontalDrag == nil
            }
            guard let pg = g as? UIPanGestureRecognizer, let v = view else { return true }
            // 长按（2 倍速）期间不触发快进
            if let l = long, l.state == .began || l.state == .changed { return false }
            let vel = pg.velocity(in: v)
            // 底部 ~64pt 留给底部进度条手势，避免与全屏横滑重复触发
            let start = pg.location(in: v)
            if start.y > v.bounds.height - 64 { return false }
            // 起手那一帧速度可能是 0（0 >= 0 会被误判成快进，竖滑切不了视频）→ 退回用位移判方向；都为 0 让给分页
            var d = vel
            if abs(d.x) < 1, abs(d.y) < 1 { d = pg.translation(in: v) }
            if abs(d.x) < 0.5, abs(d.y) < 0.5 { return false }
            if parent.verticalFirst {
                // 横向要比竖向大 20% 才接管，其余一律交给分页切视频
                return abs(d.x) > abs(d.y) * 1.2
            }
            // 竖向速度要比横向大 50% 以上才算"切视频"，否则一律快进（横向偏置，抗误判）
            return abs(d.x) * 1.5 >= abs(d.y)
        }

        // 手势互斥：Pan 已激活（横向快进）→ 独占，不允许 ScrollView 同时响应
        // Pan 被拒绝（竖向）→ 返回 true 让 ScrollView 接管分页
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            if g is UIPinchGestureRecognizer || other is UIPinchGestureRecognizer { return false }
            if let pg = pan, pg.state == .began || pg.state == .changed {
                return false   // 横向导航/拖进度，独占
            }
            return true        // Pan 还没开始或已结束，让 ScrollView 自由分页
        }
    }
}

#if DEBUG
/// UI regression evidence for a hold that might start and end within one drag.
/// Excluded from the installable Release app.
@Observable final class DYGestureDiagnostics {
    static let shared = DYGestureDiagnostics()
    var boostStarts = 0
}
#endif
