import SwiftUI

/// 概念模式的「单列侧栏」（自改）：外屏竖拿时，9:16 画面左边放满高度后右边正好剩一条，
/// 系统时间 / 信号、互动按钮、导航胶囊全部收进这一条，画面上不再压任何一列控件。
/// 展开后控件仍在最右一列，开合不用重新找按钮。
/// 用 @Observable：body 里读到的地方会跟着设置、开合、摄像头换边自动重画。
@MainActor @Observable
final class DYSideColumn {
    static let shared = DYSideColumn()
    static let hintKey = "douyin_concept_side_column_hint_v1"
    static let hint = "长按视频中间打开更多，左滑看作者"

    /// 合上用外屏（由根视图 DYHingeStateRoot 写入）。系统启动后约一秒才报开合，
    /// 这之前先按上次的来，不然频道栏先按内屏摆、再跳到外屏的位置
    var closed = DYDuoMetrics.isDuoHardware && UserDefaults.standard.bool(forKey: DYSideColumn.lastClosedKey)
    nonisolated static let lastClosedKey = "douyin_duo_last_closed_v1"
    /// 系统竖栏（摄像头 / 时间那一侧）在左边：外屏横放时可能出现，由根视图写入
    var systemEdgeLeft = false
    /// 系统把标签栏横放在底部（内屏竖着拿），由根视图写入
    var barAtBottom = false
    /// 窗口窄（直板 iPhone、分屏的窄窗），由根视图写入：标签栏几乎占满底边，右下角没地方再放按钮列
    var narrow = false
    /// 窗口是横的（内屏横着拿），由根视图写入。开侧栏评论时标签栏也会被挪到底部，光看它会当成竖着拿
    var wide = false
    /// 内屏竖拿：竖视频默认铺满，双指捏拢看完整画面（同时收起界面），不写进「铺满」偏好
    static var fillsByDefault: Bool { shared.barAtBottom && !shared.wide && !shared.closed && !shared.narrow }
    /// 系统竖栏里状态栏下面能放按钮的起点（离窗口顶）；没有竖栏时为 0。由根视图写入
    private(set) var barTop: CGFloat = 0
    func setBarTop(_ top: CGFloat) {
        var top = top
        #if DEBUG
        // 模拟器显示不出静音图标：手动加长状态栏
        if top > 0, let extra = ProcessInfo.processInfo.environment["DOUDUO_BAR_EXTRA"].flatMap(Double.init) { top += extra }
        #endif
        guard abs(top - barTop) > 0.5 else { return }
        DYLiveModel.log("DDCOLUMN barTop=\(Int(top)) was=\(Int(barTop))")
        barTop = top
    }

    /// 系统的 bar 区域在外屏横放时不算摄像头，这里再让开同一列上半截的遮挡区（系统给的框已含留白）
    nonisolated static func clearTop(bar: CGRect, blocked: [CGRect]) -> CGFloat {
        blocked.filter { $0.maxX > bar.minX && $0.minX < bar.maxX && $0.midY < bar.midY && $0.maxY > bar.minY }
            .reduce(max(0, bar.minY)) { max($0, $1.maxY) }
    }

    /// 单独打开的视频：点赞列上面还有返回键，整组顶部要停在状态栏下面。
    /// 先保持原来的位置，会碰到状态栏才往下让；让到底边留白还不够，再把点赞列收小。
    nonisolated static func belowStatus(height h: CGFloat, barTop: CGFloat, above: CGFloat, bottom: CGFloat,
                                        layout: DYConceptRailLayout) -> (layout: DYConceptRailLayout, bottom: CGFloat) {
        guard barTop > 0 else { return (layout, bottom) }
        let floor = min(bottom, DYConceptMetrics.bottom)
        let room = h - barTop - above
        let fitted = layout.height <= room - floor ? layout : DYConceptRailLayout.fitting(room - floor, avatar: layout.showsAvatar)
        return (fitted, max(floor, min(bottom, room - fitted.height)))
    }

    /// 标签栏在底部时，文案和进度条往上让这么多，不被栏压住
    nonisolated static var bottomLift: CGFloat { MainActor.assumeIsolated { shared.barAtBottom ? 32 : 0 } }
    /// 操作结果提示（「链接已复制」等）离屏幕底多远：外屏窄，停在左下角作者和文案上面；
    /// 内屏靠底，标签栏在底部时停在它上面
    static var noticeBottom: CGFloat { shared.closed ? 144 : shared.barAtBottom ? 100 : 36 }
    /// 直播卡的文案在底部标签栏上面多抬一点
    nonisolated static var liveLift: CGFloat { bottomLift > 0 ? bottomLift + 40 : 0 }
    /// 标签栏在底部时，按钮列在标签栏上面，底边跟进度条的线齐平，和左边的作者、文案成一组。
    /// 线离屏幕底 = 安全区 - 18 + bottomLift + 8（见 mediaBottomPadding）。窄窗固定放到标签栏上面
    nonisolated static func railBottom(_ normal: CGFloat, bottomInset: CGFloat) -> CGFloat {
        MainActor.assumeIsolated {
            guard shared.barAtBottom else { return normal }
            return min(normal, shared.narrow ? 90 : max(bottomInset, DYDuoMetrics.windowBottomInset) - 10 + bottomLift)
        }
    }
    /// 内屏竖拿：按钮列从屏幕边往里挪，中心对准右上角的电量圈（圈中心离屏幕边 48）
    static var statusRingShift: CGFloat {
        guard shared.barAtBottom else { return 0 }
        return shared.narrow ? 4 : 48 - DYConceptMetrics.edge - DYConceptMetrics.width / 2
    }
    /// 内屏竖着拿：频道跟右上角的时间同一行。分屏窄窗放不下，照旧排在时间下面
    static func tabsBesideClock(width: CGFloat) -> Bool { shared.barAtBottom && !shared.closed && width >= 560 }
    nonisolated static var isClosed: Bool { MainActor.assumeIsolated { shared.closed } }
    /// 控件跟着系统那一侧走：系统竖栏在左，控件也放左
    nonisolated static var followsLeft: Bool { MainActor.assumeIsolated { shared.systemEdgeLeft } }

    /// 侧栏宽度：系统竖栏的宽度；量不到时按胶囊宽度留
    static var width: CGFloat { max(DYDuoMetrics.windowRightInset, DYConceptMetrics.trailingReserve + statusRingShift) }

    /// 单列侧栏用自己画的一套图标（Assets/ColumnIcons，名字以 dy. 开头）：平时描边，选中实心。
    /// 其它模式照旧用系统图标，全实心
    nonisolated static func icon(_ system: String, _ own: String, on: Bool = false) -> String {
        (on ? "dy.\(own).fill" : "dy.\(own)")
    }

    /// 系统标签栏固定三格：首页 / 信息 / 我的
    nonisolated static let navItems = 3

    /// 外屏竖拿：竖视频完整放进侧栏左边，9:16 正好放满高度，稍宽的（如 3:4）等比缩到不进侧栏。
    /// 横视频和横屏直播铺满屏宽、上下居中：按钮列和标签栏是玻璃，浮在画面上。
    /// 返回相对「整页居中完整画面」的缩放和水平位移。
    nonisolated static func placement(viewport: CGSize, videoAspect: Double, column: CGFloat) -> (scale: CGFloat, x: CGFloat) {
        guard viewport.height > viewport.width, viewport.width > column, videoAspect > 0, videoAspect < 1 else { return (1, 0) }
        let fitted = min(viewport.width, viewport.height * videoAspect)
        let room = viewport.width - column
        // 9:16 按满高算会比剩下的宽度多出一两个点，这点差距不缩，免得上下露缝
        let scale = fitted <= room + 6 ? 1 : room / fitted
        return (scale, (fitted * scale - viewport.width) / 2)
    }

    /// 内屏竖拿：画面让开右下角的按钮列。竖视频往左挪、横视频往上挪，刚好让开就停，大小不变。
    /// 挪了也让不开的（3:4 这类几乎占满屏的）保持居中。railWidth / railTop：按钮列占到离右边、离底边多远
    nonisolated static func clearing(viewport v: CGSize, videoAspect: Double, railWidth: CGFloat, railTop: CGFloat, topLimit: CGFloat) -> CGSize {
        guard v.height > v.width, videoAspect > 0 else { return .zero }
        let w = min(v.width, v.height * videoAspect), h = w / videoAspect
        if videoAspect < 1 {
            let side = (v.width - w) / 2, need = railWidth - side
            return need > 0 && need <= side ? CGSize(width: -need, height: 0) : .zero
        }
        let margin = (v.height - h) / 2, need = railTop - margin
        return need > 0 && need <= margin - topLimit ? CGSize(width: 0, height: -need) : .zero
    }
    /// 上面那个按现在的按钮列算好的位移；不是内屏竖拿整页时为 0。
    /// 底边用固定值（标签栏安全区 83 时按钮列离底 105），不读实时安全区：键盘弹出时画面不会跟着跳
    /// fillWidth 是「铺满」开关：只有画面真的铺满整页才不挪，横画面在竖屏上铺不满，照样挪
    static func openShift(viewport: CGSize, videoAspect: Double, fillWidth: Bool) -> CGSize {
        guard shared.barAtBottom, !shared.closed, !shared.narrow, viewport.width >= 560 else { return .zero }
        guard !fillWidth || DYVideoFit.contentSize(container: viewport, videoAspect: videoAspect, fillWidth: true) != viewport else { return .zero }
        let gap: CGFloat = 8
        return clearing(viewport: viewport, videoAspect: videoAspect,
                        railWidth: 48 + DYConceptMetrics.width / 2 + gap,
                        railTop: 105 + DYConceptRailLayout.at(0, avatar: false).height + gap, topLimit: 64)
    }
}

extension EnvironmentValues {
    /// 内屏竖拿捏拢后的完整画面：居中、黑底，只留进度条和退出键
    @Entry var dyFullPicture = false
}

/// 顶部频道：关注 / 推荐 / 直播 / 搜索，放在画面左上角，不进侧栏
struct DYSideColumnTabs: View {
    let tab: DYTab
    let onTab: (DYTab) -> Void
    let onSearch: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    /// 频道栏和搜索圆钮的高度
    static let height: CGFloat = 36
    /// 外屏摄像头中心离顶边 48，频道栏跟它平齐
    static let cameraTop: CGFloat = 48 - height / 2

    var body: some View {
        // 频道对准画面正中，搜索挂在右边；放不下时两块一起居中
        ViewThatFits(in: .horizontal) {
            row(balanced: true)
            row(balanced: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.sideColumn.tabs")
    }

    /// 频道一块玻璃，搜索是单独一颗圆的：它是按钮，不是第四个频道。玻璃跟右侧按钮列同一种
    private func row(balanced: Bool) -> some View {
        HStack(spacing: 8) {
            if balanced { Color.clear.frame(width: Self.height, height: Self.height).allowsHitTesting(false).accessibilityHidden(true) }
            DYChannelPicker(tab: tab, onTab: onTab)
                .fixedSize()
                .padding(2)
                .modifier(DYSideColumnGlass(shadesContent: false))
            Button(action: onSearch) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .dyMediaTypeLimit()   // 圆圈大小固定，图标不能撑满
                    .foregroundStyle(theme.media.onMedia.color(for: scheme))
                    .frame(width: Self.height, height: Self.height)
                    .contentShape(Circle().inset(by: -4))   // 画小了，能点的范围仍是 44
            }
            .buttonStyle(.plain)
            .modifier(DYSideColumnGlass())
            .accessibilityLabel("搜索")
            .accessibilityIdentifier("douyin.search.top")
        }
        .fixedSize()
    }
}

/// 频道切换用系统分段控件：选中是会滑动的胶囊，按住可以拖着切
private struct DYChannelPicker: UIViewRepresentable {
    let tab: DYTab
    let onTab: (DYTab) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> Control {
        let view = Control(items: DYTab.allCases.map(\.title))
        view.overrideUserInterfaceStyle = .dark
        view.backgroundColor = .clear
        // 选中是压暗的一块，跟底部标签栏一样；系统默认的浅灰在亮画面上看不清白字
        view.selectedSegmentTintColor = .black.withAlphaComponent(0.4)
        // 每段宽度固定，系统字再大也封顶在 xxLarge，不然标题会变成「…」
        let size = min(UITraitCollection.current.preferredContentSizeCategory, .extraExtraLarge)
        let body = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: size))
        let shade = NSShadow()
        shade.shadowColor = UIColor.black.withAlphaComponent(DYSideColumnGlass.shade.opacity)
        shade.shadowBlurRadius = DYSideColumnGlass.shade.radius
        shade.shadowOffset = CGSize(width: 0, height: DYSideColumnGlass.shade.y)
        view.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: body.pointSize, weight: .medium), .foregroundColor: UIColor.white, .shadow: shade], for: .normal)
        view.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: body.pointSize, weight: .bold), .foregroundColor: UIColor.white, .shadow: shade], for: .selected)
        view.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        view.onReselect = { [weak coordinator = context.coordinator] in coordinator?.changed($0) }
        view.accessibilityIdentifier = "douyin.channel"
        return view
    }
    func updateUIView(_ view: Control, context: Context) {
        context.coordinator.parent = self
        let index = DYTab.allCases.firstIndex(of: tab) ?? 0
        if view.selectedSegmentIndex != index { view.selectedSegmentIndex = index }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Control, context: Context) -> CGSize? {
        CGSize(width: CGFloat(DYTab.allCases.count) * 54, height: DYSideColumnTabs.height - 4)
    }

    @MainActor final class Coordinator: NSObject {
        var parent: DYChannelPicker
        init(_ parent: DYChannelPicker) { self.parent = parent }
        @objc func changed(_ view: UISegmentedControl) {
            guard DYTab.allCases.indices.contains(view.selectedSegmentIndex) else { return }
            parent.onTab(DYTab.allCases[view.selectedSegmentIndex])
        }
    }

    /// 系统控件点当前项不回调；这里补上，重复点频道照旧能用
    final class Control: UISegmentedControl {
        var onReselect: ((UISegmentedControl) -> Void)?
        private var startIndex: Int?
        /// 系统给整条画的灰底去掉：外面已经有一层玻璃，叠着像两个框
        override func layoutSubviews() {
            super.layoutSubviews()
            for v in subviews where v is UIImageView { v.isHidden = true }
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            startIndex = selectedSegmentIndex
            super.touchesBegan(touches, with: event)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            let x = touches.first?.location(in: self).x ?? -1
            super.touchesEnded(touches, with: event)
            let hit = Int(x / max(bounds.width / CGFloat(max(numberOfSegments, 1)), 1))
            if x >= 0, hit == startIndex, selectedSegmentIndex == startIndex { onReselect?(self) }
            startIndex = nil
        }
    }
}

/// 根视图读一次系统竖栏在哪侧，写给 DYSideColumn
struct DYSystemEdgeProbe: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var edge
    @State private var blocked: [CGRect] = []
    func body(content: Content) -> some View {
        content.onChange(of: edge, initial: true) { _, e in
            DYLiveModel.log("DDCOLUMN systemEdge=\(e.map { "\($0)" } ?? "nil")")
            DYSideColumn.shared.systemEdgeLeft = e == .leading
            DYSideColumn.shared.barAtBottom = e == nil
            DYWindowInsets.shared.refresh()
        }
        .background {
            DYBarTopProbe(edge: edge, blocked: blocked)
                // 遮挡区比布局晚一拍才报上来，几何变化里读会自动重算
                .onGeometryChange(for: [CGRect].self) { g in
                    let o = g.frame(in: .global).origin
                    return g.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed).filter(\.isActive).map { $0.frame.offsetBy(dx: o.x, dy: o.y) }
                } action: { blocked = $0 }
                .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

/// 系统竖栏里，状态栏（时间、信号、静音等图标）下面从哪开始能放自己的按钮。
/// 用系统的 bar 布局区域量，图标增减、灵动岛变长时自动更新。放在根视图：视频页会上下滑，在页里量会跟着跳。
private struct DYBarTopProbe: UIViewRepresentable {
    let edge: HorizontalEdge?
    let blocked: [CGRect]

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.pin(edge); view.block(blocked) }

    final class Probe: UIView {
        private let marker = Marker()
        private var edge: HorizontalEdge?
        private var pins: [NSLayoutConstraint] = []

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            marker.translatesAutoresizingMaskIntoConstraints = false
            addSubview(marker)
        }
        required init?(coder: NSCoder) { fatalError() }

        func block(_ rects: [CGRect]) {
            guard rects != marker.blocked else { return }
            marker.blocked = rects
            marker.setNeedsLayout()
        }
        func pin(_ edge: HorizontalEdge?) {
            guard edge != self.edge || pins.isEmpty else { return }
            self.edge = edge
            NSLayoutConstraint.deactivate(pins)
            marker.active = edge != nil
            let guide = layoutGuide(for: .bar(onEdge: edge == .leading ? NSDirectionalRectEdge.leading : .trailing, extent: DYConceptMetrics.width))
            pins = [marker.topAnchor.constraint(equalTo: guide.topAnchor), marker.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
                    marker.leadingAnchor.constraint(equalTo: guide.leadingAnchor), marker.trailingAnchor.constraint(equalTo: guide.trailingAnchor)]
            NSLayoutConstraint.activate(pins)
            marker.setNeedsLayout()
        }
    }

    final class Marker: UIView {
        var active = false
        var blocked: [CGRect] = []
        override var frame: CGRect { didSet { if frame != oldValue { setNeedsLayout() } } }
        override var center: CGPoint { didSet { if center != oldValue { setNeedsLayout() } } }
        override func layoutSubviews() {
            super.layoutSubviews()
            DispatchQueue.main.async { [weak self] in self?.report() }
        }
        private func report() {
            guard let window else { return }
            guard active else { return DYSideColumn.shared.setBarTop(0) }
            let bar = convert(bounds, to: window)
            DYSideColumn.shared.setBarTop(DYSideColumn.clearTop(bar: bar, blocked: blocked))
        }
    }
}

/// 按钮列和顶部频道的底：高透玻璃（系统给照片 / 视频上控件用的那种），背后的画面基本看得清。
/// 下面不垫黑：垫了整根发灰，画面透不过来。亮画面上靠图标和数字自己的淡阴影看清
struct DYSideColumnGlass: ViewModifier {
    nonisolated static let shade = (opacity: 0.4, radius: 3.0, y: 0.5)
    /// 频道是系统分段控件，阴影写在它的字上；整个加会连选中那块一起描边
    var shadesContent = true
    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(shadesContent ? Self.shade.opacity : 0), radius: Self.shade.radius, y: Self.shade.y)
            .glassEffect(.clear.interactive(), in: .capsule)
            .environment(\.colorScheme, .dark)
    }
}
