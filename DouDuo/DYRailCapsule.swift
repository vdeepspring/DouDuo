import SwiftUI

struct DYRailSlot {
    enum Glyph { case symbol(String), fit(inward: Bool) }
    let id: String
    let glyph: Glyph
    var text: String = ""
    let tint: Color
    var label: String? = nil
    var reservesText = false
    var iconScale: CGFloat = 1
    let action: () -> Void
    /// 有它时这一格点开是菜单（自改：原来单独的「更多」圆钮收进胶囊，作为其中一格）
    var menu: (() -> AnyView)? = nil

    init(id: String, icon: String, text: String = "", tint: Color, label: String? = nil, reservesText: Bool = false,
         iconScale: CGFloat = 1, action: @escaping () -> Void) {
        self.id = id; glyph = .symbol(icon); self.text = text; self.tint = tint; self.label = label
        self.reservesText = reservesText; self.iconScale = iconScale; self.action = action
    }
    init(id: String, glyph: Glyph, text: String = "", tint: Color, label: String? = nil, action: @escaping () -> Void) {
        self.id = id; self.glyph = glyph; self.text = text; self.tint = tint; self.label = label; self.action = action
    }

    static func menu(id: String, icon: String, tint: Color, label: String, @ViewBuilder content: @escaping () -> some View) -> DYRailSlot {
        var slot = DYRailSlot(id: id, icon: icon, tint: tint, label: label, action: {})
        slot.menu = { AnyView(content()) }
        return slot
    }

    static func fit(fill: Bool, tint: Color, id: String = "douyin.fit", action: @escaping () -> Void) -> DYRailSlot {
        DYRailSlot(id: id, glyph: .fit(inward: !fill), tint: tint, label: fill ? "还原画面" : "铺满全屏", action: action)
    }
}

/// 自改：「信息」和「我的」从顶栏挪到右侧竖栏，单独一颗小胶囊放在点赞那颗上面
struct DYRailAccount {
    var avatar: URL?
    var unread: Bool
    var openMessages: () -> Void
    var openMine: () -> Void
}

extension EnvironmentValues {
    @Entry var dyRailAccount: DYRailAccount? = nil
}

struct DYRailAccountCapsule: View {
    let account: DYRailAccount
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize

    var body: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        let w = DYRailCapsule.width(hSize)
        VStack(spacing: vSize == .compact ? 4 : 8) {
            // 头像在上、信息在下（自改，按用户要求调换）
            Button(action: account.openMine) {
                CachedAsyncImage(url: account.avatar) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: theme.media.actionGlyphSize, weight: .regular))
                        .foregroundStyle(fg)
                }
                .frame(width: 30, height: 30)
                .clipShape(Circle())
                .frame(width: w, height: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("我的")
            .accessibilityIdentifier("douyin.mine.rail")
            Button(action: account.openMessages) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: theme.media.actionGlyphSize * 0.82, weight: .regular, design: .rounded))
                    .foregroundStyle(fg)
                    .frame(width: 34, height: 34)
                    .overlay(alignment: .topTrailing) {
                        if account.unread {
                            Circle().fill(theme.status.danger.color(for: scheme))
                                .frame(width: 8, height: 8)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(width: w, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(account.unread ? "信息，有未读" : "信息")
            .accessibilityIdentifier("douyin.messages.rail")
        }
        .padding(.vertical, vSize == .compact ? 4 : 6)
        .frame(width: w)
        .ddMediaGlassCapsule()
        .frame(width: DYRailCapsule.columnWidth)
    }
}

struct DYRailCapsule: View {
    let slots: [DYRailSlot]
    var blocksTap: () -> Bool = { false }
    var boost: DYBoostControl? = nil
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    /// 胶囊宽度跟系统侧栏状态区（显示时间 / Wi-Fi 那颗）一样宽（自改，见 DYSystemCapsule）；量不到时 44pt
    static let defaultWidth: CGFloat = 44
    static var width: CGFloat { DYSystemCapsule.current ?? defaultWidth }
    static func width(_ hSize: UserInterfaceSizeClass?) -> CGFloat {
        DYSystemCapsule.width(regular: hSize == .regular) ?? defaultWidth
    }
    /// 外面这一列至少比胶囊宽 10pt（原来 44 → 54）
    static var columnWidth: CGFloat { max(54, width + 10) }

    private var railWidth: CGFloat { Self.width(hSize) }
    /// 横屏矮屏（外屏横放等）：收紧行距和带数字的行高，整列不顶出屏幕上沿
    private var short: Bool { vSize == .compact }

    var body: some View {
        VStack(spacing: short ? 4 : theme.media.actionItemSpacing) {
            ForEach(slots.indices, id: \.self) { i in item(slots[i]) }
        }
        .padding(.vertical, short ? 6 : 8)
        .frame(width: railWidth)
        .ddMediaGlassCapsule()
        .frame(width: Self.columnWidth)
    }

    @ViewBuilder
    private func item(_ slot: DYRailSlot) -> some View {
        if let menu = slot.menu {
            Menu { menu() } label: { face(slot) }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .accessibilityIdentifier(slot.id)
                .modifier(DYRailSlotLabel(label: slot.label))
        } else {
            tappable(slot)
        }
    }

    private func face(_ slot: DYRailSlot) -> some View {
            VStack(spacing: 2) {
                Group {
                    switch slot.glyph {
                    case .fit(let inward):
                        DYFitCornerGlyph(inward: inward)
                            .stroke(slot.tint, style: StrokeStyle(lineWidth: theme.media.actionGlyphStroke, lineCap: .round, lineJoin: .round))
                            .frame(width: theme.media.actionGlyphSize, height: theme.media.actionGlyphSize)
                    case .symbol(let name):
                        Image(systemName: name)
                            .font(.system(size: theme.media.actionGlyphSize * slot.iconScale, weight: .regular, design: .rounded))
                            .foregroundStyle(slot.tint)
                    }
                }
                .frame(width: 34, height: 34)
                if !slot.text.isEmpty {
                    Text(slot.text).font(.caption2.weight(.medium)).monospacedDigit()
                        .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .frame(width: railWidth, height: slot.text.isEmpty && !slot.reservesText ? 36 : (short ? 46 : 50), alignment: .top)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func tappable(_ slot: DYRailSlot) -> some View {
        let button = Button(action: { if !blocksTap() { slot.action() } }) { face(slot) }
        .buttonStyle(.plain)
        .accessibilityIdentifier(slot.id)
        if let boost {
            button.modifier(DYHoldBoost(control: boost)).modifier(DYRailSlotLabel(label: slot.label))
        } else {
            button.modifier(DYRailSlotLabel(label: slot.label))
        }
    }
}

private struct DYRailSlotLabel: ViewModifier {
    let label: String?
    func body(content: Content) -> some View {
        if let label { content.accessibilityLabel(label) } else { content }
    }
}

struct DYRailMoreLabel: View {
    let tint: Color
    @Environment(\.appTheme) private var theme
    @Environment(\.horizontalSizeClass) private var hSize
    var body: some View {
        let d = DYRailCapsule.width(hSize)
        Image(systemName: "ellipsis")
            .font(.system(size: theme.media.moreGlyphSize, weight: .regular, design: .rounded))
            .foregroundStyle(tint)
            .frame(width: d, height: d)
            .contentShape(Circle())
            .ddMediaGlassCircle()
            .frame(width: DYRailCapsule.columnWidth)
    }
}

struct DYRailColumn<MoreMenu: View>: View {
    let slots: [DYRailSlot]
    let tint: Color
    let moreID: String
    @ViewBuilder let more: () -> MoreMenu
    @Environment(\.appTheme) private var theme
    var body: some View {
        VStack(spacing: theme.media.actionGroupSpacing) {
            DYRailCapsule(slots: slots)
            Menu { more() } label: { DYRailMoreLabel(tint: tint) }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .accessibilityIdentifier(moreID)
        }
        .themeShadow(.mediaLabel)
    }
}
