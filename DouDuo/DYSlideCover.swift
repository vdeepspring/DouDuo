import SwiftUI
import UIKit

/// 整页从右边滑入、关掉时向右滑出，左边缘右滑返回跟手。用来代替 fullScreenCover（系统的只能从下往上）。
/// 作者主页、作者页里点开的作品都走这里；首页点头像走 DYPagePush（系统导航，方向一样）
extension View {
    /// 页面里要关掉自己时调用给进去的 close，不要用环境里的 dismiss：环境值是从外面整份带进来的，会关错页
    /// slidesFirst：搭起来要一百多毫秒的重页面（视频播放页）给一个底色，先让这张底滑起来再装内容，
    /// 不然点下去要等整页搭完才动
    func dySlideCover<Item: Identifiable, Page: View>(
        item: Binding<Item?>, slidesFirst: UIColor? = nil, onDismiss: (() -> Void)? = nil,
        @ViewBuilder page: @escaping (Item, _ close: @escaping () -> Void) -> Page
    ) -> some View {
        background(DYSlidePresenter(item: item, slidesFirst: slidesFirst, onDismiss: onDismiss, page: page).allowsHitTesting(false).accessibilityHidden(true))
    }
}

/// 页面里自己要接左边缘手势时（作品页开着搜索）写 true，整页返回先让开
struct DYSlideBackBlockedKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct DYSlidePresenter<Item: Identifiable, Page: View>: UIViewControllerRepresentable {
    @Binding var item: Item?
    let slidesFirst: UIColor?
    let onDismiss: (() -> Void)?
    let page: (Item, @escaping () -> Void) -> Page

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let anchor = UIViewController()
        anchor.view.backgroundColor = .clear
        anchor.view.isUserInteractionEnabled = false
        context.coordinator.anchor = anchor
        return anchor
    }

    func updateUIViewController(_ anchor: UIViewController, context: Context) {
        let c = context.coordinator
        let env = context.environment
        c.wanted = item.map { target in
            (AnyHashable(target.id), { close in
                AnyView(page(target, close).modifier(DYSlideEnvironment(outer: env)))
            })
        }
        c.slidesFirst = slidesFirst
        c.onGone = { id in
            if let now = item, AnyHashable(now.id) == id { item = nil }
            onDismiss?()
        }
        c.sync()
    }

    static func dismantleUIViewController(_ anchor: UIViewController, coordinator: Coordinator) {
        coordinator.wanted = nil
        coordinator.anchor = nil
        coordinator.shown?.close()
    }

    @MainActor final class Coordinator {
        weak var anchor: UIViewController?
        var wanted: (id: AnyHashable, make: (@escaping () -> Void) -> AnyView)?
        var onGone: (AnyHashable) -> Void = { _ in }
        var slidesFirst: UIColor?
        private(set) var shown: DYSlideHost?
        private var shownID: AnyHashable?
        private var retrying = false

        func sync() {
            if let shown {
                if wanted?.id != shownID { shown.close() }   // 关完在 gone 里再看要不要开下一页
                else if let wanted { shown.show(wanted.make { [weak shown] in shown?.close() }) }
                return
            }
            guard let wanted, let anchor else { return }
            // 上一层弹窗还没收完（如先收名单再开主页）时系统会丢掉这次弹出，等它收完
            guard anchor.viewIfLoaded?.window != nil, anchor.presentedViewController == nil,
                  anchor.transitionCoordinator == nil else { return retry() }
            let host = DYSlideHost(page: AnyView(EmptyView()))
            if let slidesFirst { host.holdContent(over: slidesFirst) }
            host.show(wanted.make { [weak host] in host?.close() })
            host.onGone = { [weak self] in self?.gone() }
            shown = host
            shownID = wanted.id
            anchor.present(host, animated: true)
        }

        private func gone() {
            guard let id = shownID else { return }
            shown = nil
            shownID = nil
            if wanted?.id == id { wanted = nil }
            onGone(id)
            sync()
        }

        private func retry() {
            guard !retrying else { return }
            retrying = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.retrying = false
                self?.sync()
            }
        }
    }
}

/// 外面的环境值整份带进来；跟窗口尺寸、前后台有关的用这一页自己的（折叠、旋转后外面那份可能是旧的）
private struct DYSlideEnvironment: ViewModifier {
    let outer: EnvironmentValues

    func body(content: Content) -> some View {
        content
            .modifier(DYHingeStateRoot())
            .transformEnvironment(\.self) { inner in
                var merged = outer
                merged.horizontalSizeClass = inner.horizontalSizeClass
                merged.verticalSizeClass = inner.verticalSizeClass
                merged.displayScale = inner.displayScale
                merged.dynamicTypeSize = inner.dynamicTypeSize
                merged.scenePhase = inner.scenePhase
                inner = merged
            }
    }
}

/// 从右边滑进来的一整页
final class DYSlideHost: UIHostingController<AnyView>, UIViewControllerTransitioningDelegate {
    var onGone: (() -> Void)?
    private var backBlocked = false
    private var closing = false
    private var edge: DYEdgeBackDrag?
    /// 等滑入开始才装的内容；holding 为真时 show 只记下最新的一份
    private var held: AnyView?
    private var holding = false

    init(page: AnyView) {
        super.init(rootView: AnyView(EmptyView()))
        show(page)
        modalPresentationStyle = .fullScreen
        transitioningDelegate = self
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// 先只有一张底色，滑入动画交出去之后再装内容
    func holdContent(over color: UIColor) {
        holding = true
        view.backgroundColor = color
        // 系统万一没走滑入（没调动画），也不能一直空着
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.releaseContent() }
    }

    private func releaseContent() {
        guard holding else { return }
        holding = false
        if let held { show(held) }
        held = nil
    }

    func show(_ page: AnyView) {
        guard !holding else { held = page; return }
        rootView = AnyView(page.onPreferenceChange(DYSlideBackBlockedKey.self) { [weak self] blocked in
            MainActor.assumeIsolated { self?.backBlocked = blocked }
        })
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        edge = DYEdgeBackDrag(on: view, allowed: { [weak self] in
            guard let self else { return false }
            return !backBlocked && !closing && !isBeingPresented && !isBeingDismissed && presentedViewController == nil
        }, begin: { [weak self] in
            self?.closing = true
            self?.dismiss(animated: true)
        }, onEnd: { [weak self] done in
            if !done { self?.closing = false }
        })
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // 上面又盖了一页时也会走到这里，那时还没关
        guard isBeingDismissed || presentingViewController == nil else { return }
        let gone = onGone
        onGone = nil
        gone?()
    }

    func close() {
        guard !closing, presentingViewController != nil else { return }
        // 滑入还没走完就点返回：等它走完再退，否则这次点击会被系统丢掉
        if isBeingPresented {
            transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in
                DispatchQueue.main.async { self?.close() }
            }
            return
        }
        closing = true
        // 自己上面还盖着别的页时，从底下那层一起收
        (presentedViewController == nil ? self : presentingViewController ?? self).dismiss(animated: true)
    }

    // MARK: 转场

    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        let t = DYSlideTransition(presenting: true)
        t.onStart = { [weak self] in
            // 先把动画提交给系统，再占主线程搭页面：滑动由系统播，不受影响
            DispatchQueue.main.async {
                CATransaction.flush()
                DYOpenProbe.slide()
                self?.releaseContent()
            }
        }
        return t
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        edge?.transition ?? DYSlideTransition(presenting: false)
    }

    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        edge?.transition
    }
}

/// 左边缘右滑返回，页面跟着手指走；整页弹出（DYSlideHost）和首页的导航推入（DYPagePush）共用
@MainActor final class DYEdgeBackDrag: NSObject, UIGestureRecognizerDelegate {
    /// 正在跟手的那次返回；点返回键时是空的
    private(set) var transition: DYSlideTransition?
    private weak var view: UIView?
    private let allowed: () -> Bool
    private let begin: () -> Void
    private let onEnd: (Bool) -> Void

    /// begin 里发起系统的关闭 / 返回，转场对象从 transition 拿
    init(on view: UIView, allowed: @escaping () -> Bool, begin: @escaping () -> Void, onEnd: @escaping (Bool) -> Void = { _ in }) {
        self.view = view
        self.allowed = allowed
        self.begin = begin
        self.onEnd = onEnd
        super.init()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        transition == nil && touch.location(in: view).x < DYEdgeBackStrip.stripWidth && allowed()
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer, transition == nil, allowed() else { return false }
        let v = pan.velocity(in: view)
        return v.x > 0 && v.x > abs(v.y) * 1.2
    }

    /// 从边缘起手的滑动先给返回，视频页的横滑、列表滚动等它认输
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { true }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        let x = pan.translation(in: nil).x
        switch pan.state {
        case .began:
            let t = DYSlideTransition(presenting: false)
            t.onEnd = { [weak self] done in
                self?.transition = nil
                self?.onEnd(done)
            }
            transition = t
            begin()
        case .changed:
            transition?.move(to: x)
        case .ended:
            let v = pan.velocity(in: nil).x
            transition?.finish(goBack: v > -100 && x + v * 0.2 > min(140, (view?.bounds.width ?? 400) * 0.35), velocity: v)
        case .cancelled, .failed:
            transition?.finish(goBack: false, velocity: 0)
        default: break
        }
    }
}

/// 上面一页横着走满整屏，底下一页跟着错开三成，跟系统导航的推入一致。
/// 只动 transform：改 frame 会让安全区跟着变，页面边滑边重新排版
@MainActor final class DYSlideTransition: NSObject, UIViewControllerAnimatedTransitioning, UIViewControllerInteractiveTransitioning {
    private static let seconds = 0.38
    private static let corner: CGFloat = 48
    private let presenting: Bool
    private let shade = UIView()
    private var context: UIViewControllerContextTransitioning?
    private var top: UIView?
    private var under: UIView?
    private var width: CGFloat = 1
    var onEnd: ((Bool) -> Void)?
    var onStart: (() -> Void)?

    init(presenting: Bool) { self.presenting = presenting }

    func transitionDuration(using context: UIViewControllerContextTransitioning?) -> TimeInterval { Self.seconds }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        setUp(context)
        place(presenting ? width : 0)
        run(to: presenting ? 0 : width, velocity: 0, done: true)
        onStart?()
    }

    func startInteractiveTransition(_ context: UIViewControllerContextTransitioning) {
        setUp(context)
        place(0)
    }

    func move(to x: CGFloat) {
        guard let context else { return }
        let x = min(max(x, 0), width)
        place(x)
        context.updateInteractiveTransition(x / width)
    }

    func finish(goBack: Bool, velocity: CGFloat) {
        // 手指抬得太快，转场还没开始就松手了：等它开始再收尾
        guard let context else {
            DispatchQueue.main.async { [self] in
                if self.context != nil { finish(goBack: goBack, velocity: velocity) } else { onEnd?(false) }
            }
            return
        }
        if goBack { context.finishInteractiveTransition() } else { context.cancelInteractiveTransition() }
        run(to: goBack ? width : 0, velocity: velocity, done: goBack)
    }

    private func setUp(_ context: UIViewControllerContextTransitioning) {
        self.context = context
        let box = context.containerView
        width = max(box.bounds.width, 1)
        if let to = context.view(forKey: .to) {
            if let vc = context.viewController(forKey: .to) { to.frame = context.finalFrame(for: vc) }
            if presenting { box.addSubview(to) } else { box.insertSubview(to, at: 0) }
        }
        top = context.view(forKey: presenting ? .to : .from)
        under = context.view(forKey: presenting ? .from : .to)
        shade.frame = box.bounds
        shade.backgroundColor = .black
        shade.isUserInteractionEnabled = false
        if let top {
            box.insertSubview(shade, belowSubview: top)
            top.layer.cornerRadius = Self.corner
            top.layer.cornerCurve = .continuous
            top.layer.masksToBounds = true
        }
    }

    private func place(_ x: CGFloat) {
        top?.transform = CGAffineTransform(translationX: x, y: 0)
        under?.transform = CGAffineTransform(translationX: (x - width) * 0.3, y: 0)
        shade.alpha = 0.15 * (1 - x / width)
    }

    private func run(to x: CGFloat, velocity: CGFloat, done: Bool) {
        // 固定时长收尾。弹簧看着停了，其实还要拖三四百毫秒才算完，这段时间系统不收点按，紧接着点返回会没反应
        let left = abs(x - (top?.transform.tx ?? 0))
        let quick = velocity > 0 ? min(max(left / velocity * 2, 0.2), Self.seconds) : Self.seconds
        let animator = UIViewPropertyAnimator(duration: quick, controlPoint1: CGPoint(x: 0.32, y: 0.72), controlPoint2: CGPoint(x: 0, y: 1))
        animator.addAnimations { self.place(x) }
        animator.addCompletion { _ in self.end(done) }
        animator.startAnimation()
    }

    private func end(_ done: Bool) {
        shade.removeFromSuperview()
        for v in [top, under] { v?.transform = .identity }
        top?.layer.cornerRadius = 0
        top?.layer.masksToBounds = false
        if presenting { DYOpenProbe.slid() }
        onEnd?(done)
        context?.completeTransition(done)
        context = nil
    }
}
