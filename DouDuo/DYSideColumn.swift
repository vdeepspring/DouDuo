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

    /// 模糊底压暗的程度
    nonisolated static let backdropDim: Double = 0.38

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
        .background(alignment: .topLeading) {
            LinearGradient(colors: [.black.opacity(0.45), .clear], startPoint: .top, endPoint: .bottom)
                .frame(width: 1400, height: 130)
                .offset(x: -200, y: -40)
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
