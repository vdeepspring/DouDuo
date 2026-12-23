import SwiftUI

/// 概念模式的「单列侧栏」（自改）：外屏竖拿时，9:16 画面左边放满高度后右边正好剩一条，
/// 系统时间 / 信号、互动按钮、导航胶囊全部收进这一条，画面上不再压任何一列控件。
/// 展开后控件仍在最右一列，开合不用重新找按钮。
/// 用 @Observable：body 里读到的地方会跟着设置、开合、摄像头换边自动重画。
@MainActor @Observable
final class DYSideColumn {
    static let shared = DYSideColumn()
    static let key = "douyin_concept_side_column_v1"
    static let hintKey = "douyin_concept_side_column_hint_v1"
    static let hint = "长按视频中间打开更多，左滑看作者"

    /// 设置「单列侧栏」，默认开
    var enabled: Bool = UserDefaults.standard.object(forKey: DYSideColumn.key) as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.key) }
    }
    /// 合上用外屏（由根视图 DYHingeStateRoot 写入）
    var closed = false
    /// 系统竖栏（摄像头 / 时间那一侧）在左边：外屏横放时可能出现，由根视图写入
    var systemEdgeLeft = false
    /// 系统把标签栏横放在底部（内屏竖着拿），由根视图写入
    var barAtBottom = false
    /// 标签栏在底部时，文案和进度条往上让这么多，不被栏压住
    nonisolated static var bottomLift: CGFloat { MainActor.assumeIsolated { isOn && shared.barAtBottom ? 32 : 0 } }
    /// 直播卡没有进度条，文案本来就更低，多抬一点
    nonisolated static var liveLift: CGFloat { bottomLift > 0 ? bottomLift + 12 : 0 }
    /// 标签栏在底部时，按钮列落到右下角：底边跟标签栏底边齐平（系统标签栏离屏幕底 20）
    nonisolated static func railBottom(_ normal: CGFloat) -> CGFloat {
        MainActor.assumeIsolated { isOn && shared.barAtBottom ? min(normal, 20) : normal }
    }
    /// 内屏竖着拿：频道跟右上角的时间同一行。分屏窄窗放不下，照旧排在时间下面
    static func tabsBesideClock(width: CGFloat) -> Bool { isOn && shared.barAtBottom && !shared.closed && width >= 560 }
    /// 外屏横放时导航胶囊整根收起（由首页写入），「更多」面板没处挂：长按中间也回到 2 倍速
    var navHidden = false
    /// 长按视频中间 → 打开「更多」面板（面板挂在导航胶囊上，用计数通知它）
    private(set) var moreTick = 0
    func openMore() { moreTick += 1 }

    /// 只在 Duo 的「概念」模式生效；TikTok 概念版和其它模式不动
    nonisolated static var isOn: Bool {
        MainActor.assumeIsolated {
            shared.enabled && DYDuoMetrics.isDuoHardware
                && UserDefaults.standard.string(forKey: DDChromeMode.key) == DDChromeMode.conceptRail.rawValue
        }
    }
    nonisolated static var isClosed: Bool { MainActor.assumeIsolated { shared.closed } }
    /// 控件跟着系统那一侧走：系统竖栏在左，控件也放左
    nonisolated static var followsLeft: Bool { MainActor.assumeIsolated { isOn && shared.systemEdgeLeft } }

    /// 控件放不放左边：单列侧栏只跟系统标签栏同侧，设置「胶囊靠左」不参与
    nonisolated static func onLeft(setting: Bool) -> Bool { isOn ? followsLeft : setting }

    /// 侧栏宽度：系统竖栏的宽度；量不到时按胶囊宽度留
    static var width: CGFloat { max(DYDuoMetrics.windowRightInset, DYConceptMetrics.trailingReserve) }

    /// 单列侧栏用自己画的一套图标（Assets/ColumnIcons，名字以 dy. 开头）：平时描边，选中实心。
    /// 其它模式照旧用系统图标，全实心
    nonisolated static func icon(_ system: String, _ own: String, on: Bool = false) -> String {
        isOn ? (on ? "dy.\(own).fill" : "dy.\(own)") : system + ".fill"
    }

    /// 系统标签栏固定三格：首页 / 信息 / 我的
    nonisolated static let navItems = 3

    /// 外屏竖拿：画面完整放进侧栏左边。9:16 正好放满高度；更宽的画面等比缩到不进侧栏。
    /// 返回相对「整页居中完整画面」的缩放和水平位移。
    nonisolated static func placement(viewport: CGSize, videoAspect: Double, column: CGFloat) -> (scale: CGFloat, x: CGFloat) {
        guard viewport.height > viewport.width, viewport.width > column, videoAspect > 0 else { return (1, 0) }
        let fitted = min(viewport.width, viewport.height * videoAspect)
        let room = viewport.width - column
        // 9:16 按满高算会比剩下的宽度多出一两个点，这点差距不缩，免得上下露缝
        let scale = fitted <= room + 6 ? 1 : room / fitted
        return (scale, (fitted * scale - viewport.width) / 2)
    }
}

/// 顶部频道：关注 / 推荐 / 直播 / 搜索，放在画面左上角，不进侧栏
struct DYSideColumnTabs: View {
    let tab: DYTab
    let onTab: (DYTab) -> Void
    let onSearch: () -> Void
    /// 直播频道没有视频可以长按，搜索旁边放「更多」
    var onMore: (() -> Void)? = nil
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        HStack(spacing: 0) {
            ForEach(DYTab.allCases, id: \.self) { t in
                Button { onTab(t) } label: {
                    VStack(spacing: 3) {
                        Text(t.title)
                            .font(.headline.weight(tab == t ? .bold : .medium))
                            .foregroundStyle(fg.opacity(tab == t ? 1 : 0.7))
                            .lineLimit(1).fixedSize()
                        Capsule().fill(fg).frame(width: 16, height: 3).opacity(tab == t ? 1 : 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tab == t ? .isSelected : [])
                .accessibilityIdentifier("douyin.channel.\(t == .follow ? "follow" : t == .recommend ? "recommend" : "live")")
            }
            Button(action: onSearch) {
                Image(systemName: "magnifyingglass")
                    .font(.headline)
                    .foregroundStyle(fg.opacity(0.85))
                    .padding(.bottom, 6)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索")
            .accessibilityIdentifier("douyin.search.top")
            if let onMore {
                Button(action: onMore) {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .foregroundStyle(fg.opacity(0.85))
                        .padding(.bottom, 6)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("更多")
                .accessibilityIdentifier("douyin.more")
            }
        }
        .themeShadow(.mediaLabel)
        .fixedSize()
        // 画面偏白时也看得清：顶上垫一层往下淡出的暗色，铺满整屏宽，不接触摸
        .background(alignment: .top) {
            // 往上多铺一截：内屏竖拿时频道离屏幕顶更远，不够高会露出一条切边
            LinearGradient(stops: [.init(color: .black.opacity(0.45), location: 0), .init(color: .black.opacity(0.45), location: 0.45),
                                   .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                .frame(width: 1400, height: 210)
                .offset(y: -120)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.sideColumn.tabs")
    }
}

/// 信息 / 我的页顶上右侧的「更多」：这两页没有视频可以长按
struct DYSideColumnMoreButton: View {
    var onLeft = false
    var body: some View {
        Button { DYSideColumn.shared.openMore() } label: {
            Image(systemName: "ellipsis")
                .font(.headline)
                .foregroundStyle(Color.primary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多")
        .accessibilityIdentifier("douyin.more")
        // 内屏竖拿：右上角是时间，按钮放到下面标题那一行
        .padding(onLeft ? .leading : .trailing, DYSideColumn.shared.barAtBottom ? 8 : DYSideColumn.width)
        .padding(.top, DYSideColumn.shared.barAtBottom ? 90 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: onLeft ? .topLeading : .topTrailing)
    }
}

/// 根视图读一次系统竖栏在哪侧，写给 DYSideColumn
@available(iOS 27.1, *)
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

/// 按钮列的底：跟系统标签栏同一种标准玻璃，明暗由系统按背后画面调，两根看起来才是一套
struct DYSideColumnGlass: ViewModifier {
    func body(content: Content) -> some View {
        content
            .glassEffect(.regular.interactive(), in: .capsule)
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
        return CGRect(x: size.width / 2 + place.x - s.width / 2, y: (size.height - s.height) / 2, width: s.width, height: s.height)
    }
}
