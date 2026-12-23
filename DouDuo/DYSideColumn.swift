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

    /// 侧栏宽度：系统竖栏的宽度；量不到时按胶囊宽度留
    static var width: CGFloat { max(DYDuoMetrics.windowRightInset, DYConceptMetrics.trailingReserve) }

    /// 当前画面右侧的亮度 0…1，由正在播的那一页写入；没有模糊底（黑边）时为 0
    var edgeLuma: Double = 0
    /// 玻璃胶囊背后垫的暗色：画面暗就不垫，越亮垫得越多，最多 35%（苹果给高透明玻璃的建议值）
    nonisolated static func dim(luma: Double) -> Double { 0.35 * min(1, max(0, (luma - 0.2) / 0.35)) }

    /// 单列侧栏统一用描边图标；点赞 / 收藏过才实心。其它模式照旧全实心
    nonisolated static func icon(_ outline: String, on: Bool = false) -> String { isOn && !on ? outline : outline + ".fill" }

    /// 导航胶囊格数：看视频时 首页 / 信息 / 我的；直播频道、信息页没有视频可以长按，多留一格「更多」
    nonisolated static func navItems(videoVisible: Bool) -> Int { videoVisible ? 3 : 4 }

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
        }
        .themeShadow(.mediaLabel)
        .fixedSize()
        // 画面偏白时也看得清：顶上垫一层往下淡出的暗色，铺满整屏宽，不接触摸
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom)
                .frame(width: 1400, height: 130)
                .offset(y: -40)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.sideColumn.tabs")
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
            DYWindowInsets.shared.refresh()
        }
    }
}

/// 两根胶囊共用的底：同一种高透明玻璃，背后按画面亮度局部垫暗
struct DYSideColumnGlass: ViewModifier {
    func body(content: Content) -> some View {
        let dim = DYSideColumn.dim(luma: DYSideColumn.shared.edgeLuma)
        content
            .glassEffect(.clear.interactive(), in: .capsule)
            .background(Capsule().fill(Color.black.opacity(dim)))
            .environment(\.colorScheme, .dark)
            .animation(.easeOut(duration: 0.25), value: dim)
    }
}

/// 单列侧栏的画面底和软边。竖视频：封面模糊图跟画面同位置同大小，两侧接镜像，接缝处颜色连续；
/// 再在画面边缘叠一条渐隐，看不出一刀切的硬边。横视频上下留边：封面模糊铺满。
/// 封面只处理一次（DYCoverArt 缓存），播放中不取帧。
struct DYSideColumnBackdrop: View {
    let url: URL?
    let videoAspect: Double
    /// true = 只画盖在画面边缘的渐隐；false = 画面下面的底
    var seam = false
    @Environment(\.dyHingeClosed) private var closed
    @State private var art: DYCoverArt?
    static let seamWidth: CGFloat = 26

    init(url: URL?, videoAspect: Double, seam: Bool = false) {
        self.url = url; self.videoAspect = videoAspect; self.seam = seam
        _art = State(initialValue: DYCoverArt.cached(url))
    }

    var body: some View {
        GeometryReader { g in
            if let cg = art?.bright {
                let rect = Self.videoRect(g.size, aspect: videoAspect, closed: closed)
                let tall = videoAspect > 0 && rect.height >= g.size.height - 1 && rect.width < g.size.width - 1
                if tall {
                    if seam {
                        tile(cg, rect.size).mask {
                            HStack(spacing: 0) {
                                if rect.minX > 1 { fade(.trailing) }
                                Spacer(minLength: 0)
                                if rect.maxX < g.size.width - 1 { fade(.leading) }
                            }
                        }
                        .position(x: rect.midX, y: g.size.height / 2)
                    } else {
                        ZStack {
                            tile(cg, rect.size).position(x: rect.midX, y: rect.midY)
                            tile(cg, rect.size).scaleEffect(x: -1).position(x: rect.midX + rect.width, y: rect.midY)
                            tile(cg, rect.size).scaleEffect(x: -1).position(x: rect.midX - rect.width, y: rect.midY)
                        }
                        .frame(width: g.size.width, height: g.size.height).clipped()
                    }
                } else if !seam {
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

    /// 渐隐条：clearSide 那一头完全透明（朝画面里面），另一头完全盖住
    private func fade(_ clearSide: HorizontalEdge) -> some View {
        LinearGradient(colors: [.clear, .black], startPoint: clearSide == .leading ? .leading : .trailing,
                       endPoint: clearSide == .leading ? .trailing : .leading)
            .frame(width: Self.seamWidth)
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

/// 正在播的那一页把画面亮度报给侧栏
struct DYSideColumnLuma: ViewModifier {
    let url: URL?
    let active: Bool
    let blurOn: Bool
    func body(content: Content) -> some View {
        content.task(id: "\(url?.absoluteString ?? "")|\(active)|\(blurOn)|\(DYSideColumn.isOn)") {
            guard active, DYSideColumn.isOn else { return }
            let luma = blurOn ? await DYCoverArt.load(url)?.edgeLuma ?? 0 : 0
            if !Task.isCancelled { DYSideColumn.shared.edgeLuma = luma }
        }
    }
}
