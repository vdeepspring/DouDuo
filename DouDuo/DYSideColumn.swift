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

    /// 合上用外屏（由根视图 DYHingeStateRoot 写入）
    var closed = false
    /// 系统竖栏（摄像头 / 时间那一侧）在左边：外屏横放时可能出现，由根视图写入
    var systemEdgeLeft = false
    /// 系统把标签栏横放在底部（内屏竖着拿），由根视图写入
    var barAtBottom = false
    /// 窗口窄（直板 iPhone、分屏的窄窗），由根视图写入：标签栏几乎占满底边，右下角没地方再放按钮列
    var narrow = false
    /// 内屏竖拿：竖视频默认铺满，双指捏拢看完整画面（同时收起界面），不写进「铺满」偏好
    static var fillsByDefault: Bool { shared.barAtBottom && !shared.closed && !shared.narrow }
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
            if balanced { Color.clear.frame(width: 44, height: 44).allowsHitTesting(false).accessibilityHidden(true) }
            DYChannelPicker(tab: tab, onTab: onTab)
                .fixedSize()
                .padding(2)
                .modifier(DYSideColumnGlass())
            Button(action: onSearch) {
                Image(systemName: "magnifyingglass")
                    .font(.headline)
                    .foregroundStyle(theme.media.onMedia.color(for: scheme))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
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
        let body = UIFont.preferredFont(forTextStyle: .headline)
        view.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: body.pointSize, weight: .medium), .foregroundColor: UIColor.white], for: .normal)
        view.setTitleTextAttributes([.font: UIFont.systemFont(ofSize: body.pointSize, weight: .bold), .foregroundColor: UIColor.white], for: .selected)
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
        CGSize(width: CGFloat(DYTab.allCases.count) * 64, height: 40)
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

/// 我的页右上角的设置
struct DYSideColumnSettingsButton: View {
    var onLeft = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "gearshape")
                .font(.headline)
                .foregroundStyle(Color.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("设置")
        .accessibilityIdentifier("douyin.settings")
        // 内屏竖拿：右上角是时间，按钮放到下面标题那一行
        .padding(onLeft ? .leading : .trailing, DYSideColumn.shared.barAtBottom ? 8 : DYSideColumn.width)
        .padding(.top, DYSideColumn.shared.barAtBottom ? 90 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: onLeft ? .topLeading : .topTrailing)
    }
}

/// 根视图读一次系统竖栏在哪侧，写给 DYSideColumn
struct DYSystemEdgeProbe: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var edge
    func body(content: Content) -> some View {
        content.onChange(of: edge, initial: true) { _, e in
            DYLiveModel.log("DDCOLUMN systemEdge=\(e.map { "\($0)" } ?? "nil")")
            DYSideColumn.shared.systemEdgeLeft = e == .leading
            DYSideColumn.shared.barAtBottom = e == nil
            DYWindowInsets.shared.refresh()
        }
    }
}

/// 按钮列和顶部频道的底：高透玻璃（系统给照片 / 视频上控件用的那种），背后的画面基本看得清。
/// 高透玻璃自己不压暗，按规范在下面垫一层 35% 的黑，亮画面上白图标才看得清
struct DYSideColumnGlass: ViewModifier {
    func body(content: Content) -> some View {
        content
            .glassEffect(.clear.interactive(), in: .capsule)
            .background(.black.opacity(0.35), in: .capsule)
            .environment(\.colorScheme, .dark)
    }
}

/// 单列侧栏的画面底。竖视频：封面模糊图跟画面同位置同大小，两侧接镜像，从画面边缘往外颜色连续；
/// 只画在画面外面，不盖视频。横视频上下留边：封面模糊铺满。
/// 封面只处理一次（DYCoverArt 缓存），播放中不取帧。
struct DYSideColumnBackdrop: View {
    let url: URL?
    let videoAspect: Double
    @Environment(\.dyHingeClosed) private var closed
    @State private var art: DYCoverArt?

    init(url: URL?, videoAspect: Double) {
        self.url = url; self.videoAspect = videoAspect
        _art = State(initialValue: DYCoverArt.cached(url))
    }

    var body: some View {
        GeometryReader { g in
            if let cg = art?.bright {
                let rect = Self.videoRect(g.size, aspect: videoAspect, closed: closed)
                let tall = videoAspect > 0 && rect.height >= g.size.height - 1 && rect.width < g.size.width - 1
                if tall {
                    ZStack {
                        tile(cg, rect.size).position(x: rect.midX, y: rect.midY)
                        tile(cg, rect.size).scaleEffect(x: -1).position(x: rect.midX + rect.width, y: rect.midY)
                        tile(cg, rect.size).scaleEffect(x: -1).position(x: rect.midX - rect.width, y: rect.midY)
                    }
                    .frame(width: g.size.width, height: g.size.height).clipped()
                } else {
                    tile(cg, g.size)
                }
            }
        }
        .allowsHitTesting(false)
        .task(id: url) {
            if let hit = DYCoverArt.cached(url) { if hit !== art { art = hit }; return }
            art = nil
            art = await DYCoverArt.load(url)
        }
    }

    private func tile(_ cg: CGImage, _ size: CGSize) -> some View {
        Image(decorative: cg, scale: 1).resizable().interpolation(.high).scaledToFill()
            .frame(width: size.width, height: size.height).clipped()
    }

    /// 画面在整页里的位置（跟 DYClosedPortraitAlignment 同一套几何）
    static func videoRect(_ size: CGSize, aspect: Double, closed: Bool) -> CGRect {
        guard aspect > 0, size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: size) }
        let w = min(size.width, size.height * aspect), h = w / aspect
        let place = closed ? DYSideColumn.placement(viewport: size, videoAspect: aspect, column: DYSideColumn.width) : (scale: 1, x: 0)
        let s = CGSize(width: w * place.scale, height: h * place.scale)
        let shift = closed ? .zero : DYSideColumn.openShift(viewport: size, videoAspect: aspect, fillWidth: false)
        return CGRect(x: size.width / 2 + place.x + shift.width - s.width / 2, y: (size.height - s.height) / 2 + shift.height, width: s.width, height: s.height)
    }
}
