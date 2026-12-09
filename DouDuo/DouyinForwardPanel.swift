import SwiftUI

struct DYForwardContact: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let avatar: String?
    /// 1：个人；2：群聊。
    let kind: Int
    var secUid: String? = nil
}

struct DYForwardPanelAction: Identifiable {
    let id: String
    let title: String
    let symbol: String
}

/// 仅负责原生面板内容。父视图控制视频上方的位置、可用宽度、遮罩和发送确认。
/// 联系人与可用操作均由父视图传入；不在这里读取网页或发送消息。
struct DYClassicNativeForwardPanel: View {
    let contacts: [DYForwardContact]
    let loading: Bool
    let status: String
    let actions: [DYForwardPanelAction]
    let onContact: (DYForwardContact) -> Void
    let onAction: (String) -> Void
    let onClose: () -> Void
    var selectedID: String? = nil
    var composer: AnyView? = nil
    /// 朋友横排滑到最后的「更多」：打开搜索全部朋友（官方同款）
    var onMore: (() -> Void)? = nil
    var contactOverride: AnyView? = nil

    @ScaledMetric(relativeTo: .subheadline) private var itemWidth: CGFloat = 84
    private let avatarSize: CGFloat = 54
    private let inset = WuWeiDesign.Spacing.lg

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if let contactOverride {
                contactOverride
            } else if contacts.isEmpty {
                contactStatus
                    .frame(maxWidth: .infinity, minHeight: avatarSize + inset * 2)
                    .padding(.horizontal, inset)
            } else {
                contactRow
                if loading || (!status.isEmpty && (selectedID != nil || status.contains("已复制") || status.contains("失败") || status.contains("未发送") || status.contains("合成") || status.contains("保存") || status.contains("未确认") || status.contains("未接受"))) {
                    contactStatus
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, inset)
                        .padding(.top, WuWeiDesign.Spacing.md)
                }
            }

            Divider().padding(.top, 14)
            if let composer {
                composer.padding(.horizontal, inset).padding(.top, 16).padding(.bottom, 20)
            } else {
                actionRow(actions)
                    .padding(.top, 14)
                    .padding(.bottom, max(20, DYDuoMetrics.windowBottomInset + 4))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: DYBottomPanelContentHeightKey.self, value: geo.size.height)
            }
        }
        .foregroundStyle(.themeTextPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.panel")
    }

    private var header: some View {
        ZStack {
            Text("分享至").font(.headline).accessibilityAddTraits(.isHeader)
            HStack {
                Button(action: onClose) {
                    Image(systemName: "xmark").font(.title3.weight(.medium))
                        .frame(width: 44, height: 44)
                        .ddGlassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭分享")
                .accessibilityIdentifier("douyin.forward.close")
                Spacer()
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 16)
    }

    private var contactRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: WuWeiDesign.Spacing.sm) {
                // 只排最近联系的 10 个，其余从末尾「更多」里搜
                ForEach(Array(contacts.prefix(10))) { contact in
                    Button { onContact(contact) } label: {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            CachedAsyncImage(url: contact.avatar.flatMap(URL.init(string:))) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Circle()
                                    .fill(Color(uiColor: .tertiarySystemFill))
                                    .overlay {
                                        Image(systemName: contact.kind == 2 ? "person.2.fill" : "person.fill")
                                            .font(.title2)
                                            .foregroundStyle(.themeTextSecondary)
                                    }
                            }
                            .frame(width: avatarSize, height: avatarSize)
                            .clipShape(Circle())
                            .overlay(alignment: .bottomTrailing) {
                                if selectedID == contact.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color(red: 1, green: 0.17, blue: 0.33))
                                        .font(.system(size: 22, weight: .semibold))
                                        .background(.black, in: .circle).offset(x: 2, y: 2)
                                }
                            }
                            .accessibilityHidden(true)

                            Text(contact.name)
                                .font(.subheadline)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .truncationMode(.tail)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(contact.name)
                    .accessibilityAddTraits(selectedID == contact.id ? .isSelected : [])
                    .accessibilityHint(contact.kind == 2 ? "选择群聊，确认后发送" : "选择联系人，确认后发送")
                    .accessibilityIdentifier("douyin.forward.contact.\(contact.id)")
                }
                if let onMore {
                    Button(action: onMore) {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            Circle()
                                .fill(Color(uiColor: .tertiarySystemFill))
                                .overlay {
                                    Image(systemName: "ellipsis")
                                        .font(.title2.weight(.semibold))
                                        .foregroundStyle(.themeTextSecondary)
                                }
                                .frame(width: avatarSize, height: avatarSize)
                            Text("更多")
                                .font(.subheadline)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多朋友，搜索")
                    .accessibilityIdentifier("douyin.forward.more")
                }
            }
            .padding(.horizontal, inset)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var contactStatus: some View {
        HStack(spacing: WuWeiDesign.Spacing.sm) {
            if loading {
                ProgressView()
                    .accessibilityLabel("正在加载分享联系人")
            }
            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.themeTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, WuWeiDesign.Spacing.sm)
    }

    private var statusText: String {
        if !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return status }
        return loading ? "正在加载分享联系人…" : "暂无可分享的联系人"
    }

    private func actionRow(_ row: [DYForwardPanelAction]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: WuWeiDesign.Spacing.sm) {
                ForEach(row) { action in
                    Button { onAction(action.id) } label: {
                        VStack(spacing: WuWeiDesign.Spacing.md) {
                            Image(systemName: action.symbol)
                                .font(.title2.weight(.semibold))
                                .frame(width: avatarSize, height: avatarSize)
                                .foregroundStyle(.white)
                                .background(actionColor(action.id), in: Circle())
                                .accessibilityHidden(true)
                            Text(action.title)
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(action.title)
                    .accessibilityIdentifier("douyin.forward.action.\(action.id)")
                }
            }
            .padding(.horizontal, inset)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("douyin.forward.actions")
    }

    private func actionColor(_ id: String) -> Color {
        switch id {
        case "private": Color(red: 0.94, green: 0.12, blue: 0.30)
        case "copy": Color(red: 0.15, green: 0.42, blue: 0.88)
        case "download": Color(red: 0.08, green: 0.50, blue: 0.31)
        case "other": Color(red: 0.52, green: 0.29, blue: 0.78)
        case "groups": Color(red: 0.86, green: 0.35, blue: 0.12)
        case "login": Color(red: 0.05, green: 0.47, blue: 0.56)
        default: Color(red: 0.32, green: 0.35, blue: 0.40)
        }
    }
}

struct DYUpstreamNativeForwardPanel: View {
    let contacts: [DYForwardContact]
    let loading: Bool
    let status: String
    let actions: [DYForwardPanelAction]
    let onContact: (DYForwardContact) -> Void
    let onAction: (String) -> Void
    let onClose: () -> Void
    var selectedID: String? = nil
    var composer: AnyView? = nil
    /// 朋友横排滑到最后的「更多」：打开搜索全部朋友（官方同款）
    var onMore: (() -> Void)? = nil
    var contactOverride: AnyView? = nil

    @ScaledMetric(relativeTo: .subheadline) private var itemWidth: CGFloat = 84
    private let avatarSize: CGFloat = 60
    private let inset = WuWeiDesign.Spacing.lg

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if let contactOverride {
                contactOverride
            } else if contacts.isEmpty {
                contactStatus
                    .frame(maxWidth: .infinity, minHeight: avatarSize + inset * 2)
                    .padding(.horizontal, inset)
            } else {
                contactRow
                if loading || !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    contactStatus
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, inset)
                        .padding(.top, WuWeiDesign.Spacing.md)
                }
            }

            if let composer {
                Divider().padding(.vertical, 16)
                composer.padding(.horizontal, inset)
            } else if !actions.isEmpty {
                // 自改（小红书式）：朋友一行、操作一行，中间细分隔线
                Divider().padding(.top, inset)
                actionRow
                    .padding(.top, inset)
            }
        }
        .padding(.bottom, inset * 2)
        .foregroundStyle(.themeTextPrimary)
        // 自改（小红书式）：面板贴着屏幕底边，底下两个角各自跟屏幕那个角同心（屏幕圆角 − 8pt 边距）。
        // Duo 外屏四个角不一样：靠铰链的左边两个角只有 8pt，右边 59pt（模拟器设备描述 cornerRadiusLL/LR）。
        // 所以左下几乎是直角（最少给 12pt），右下是大圆角；上面两个角离屏幕角远，固定 32
        .background(
            Color(uiColor: .secondarySystemBackground),
            in: ConcentricRectangle(uniformTopCorners: .fixed(inset * 2),
                                    bottomLeadingCorner: .concentric(minimum: .fixed(12)),
                                    bottomTrailingCorner: .concentric(minimum: .fixed(12)))
        )
        .themeShadow(.floatingPanel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.panel")
    }

    /// 自改（小红书式）：关闭在左、「分享至」居中
    private var header: some View {
        ZStack {
            Text("分享至")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity)
            HStack { closeButton; Spacer(minLength: 0) }
        }
        .padding(.horizontal, WuWeiDesign.Spacing.sm)
        .padding(.top, WuWeiDesign.Spacing.sm)
        .padding(.bottom, inset)
    }

    private var closeButton: some View {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: inset * 2, height: inset * 2)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭转发面板")
            .accessibilityIdentifier("douyin.forward.close")
    }

    private var contactRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: WuWeiDesign.Spacing.sm) {
                // 只排最近联系的 10 个，其余从末尾「更多」里搜
                ForEach(Array(contacts.prefix(10))) { contact in
                    Button { onContact(contact) } label: {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            CachedAsyncImage(url: contact.avatar.flatMap(URL.init(string:))) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Circle()
                                    .fill(Color(uiColor: .tertiarySystemFill))
                                    .overlay {
                                        Image(systemName: contact.kind == 2 ? "person.2.fill" : "person.fill")
                                            .font(.title2)
                                            .foregroundStyle(.themeTextSecondary)
                                    }
                            }
                            .frame(width: avatarSize, height: avatarSize)
                            .clipShape(Circle())
                            .overlay(alignment: .bottomTrailing) {
                                if selectedID == contact.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color(red: 1, green: 0.17, blue: 0.33))
                                        .font(.system(size: 22, weight: .semibold))
                                        .background(.black, in: .circle).offset(x: 2, y: 2)
                                }
                            }
                            .accessibilityHidden(true)

                            Text(contact.name)
                                .font(.subheadline)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .truncationMode(.tail)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(contact.name)
                    .accessibilityAddTraits(selectedID == contact.id ? .isSelected : [])
                    .accessibilityHint(contact.kind == 2 ? "选择群聊，确认后发送" : "选择联系人，确认后发送")
                    .accessibilityIdentifier("douyin.forward.contact.\(contact.id)")
                }
                if let onMore {
                    Button(action: onMore) {
                        VStack(spacing: WuWeiDesign.Spacing.sm) {
                            Circle()
                                .fill(Color(uiColor: .tertiarySystemFill))
                                .overlay {
                                    Image(systemName: "ellipsis")
                                        .font(.title2.weight(.semibold))
                                        .foregroundStyle(.themeTextSecondary)
                                }
                                .frame(width: avatarSize, height: avatarSize)
                            Text("更多")
                                .font(.subheadline)
                                .frame(maxWidth: .infinity)
                        }
                        .frame(width: itemWidth)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多朋友，搜索")
                    .accessibilityIdentifier("douyin.forward.more")
                }
            }
            .padding(.horizontal, inset)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var contactStatus: some View {
        HStack(spacing: WuWeiDesign.Spacing.sm) {
            if loading {
                ProgressView()
                    .accessibilityLabel("正在加载分享联系人")
            }
            Text(statusText)
                .font(.subheadline)
                .foregroundStyle(.themeTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, WuWeiDesign.Spacing.sm)
    }

    private var statusText: String {
        if !status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return status }
        return loading ? "正在加载分享联系人…" : "暂无可分享的联系人"
    }

    /// 自改（小红书式）：操作按钮小一号（52pt），不超过 5 个时整行均分、不用横滑也不会切掉最后一个
    private let actionSize: CGFloat = 52

    @ViewBuilder
    private var actionRow: some View {
        if actions.count <= 5 {
            HStack(alignment: .top, spacing: 0) {
                ForEach(actions) { action in
                    actionButton(action).frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, WuWeiDesign.Spacing.sm)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: WuWeiDesign.Spacing.sm) {
                    ForEach(actions) { action in actionButton(action).frame(width: itemWidth) }
                }
                .padding(.horizontal, inset)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func actionButton(_ action: DYForwardPanelAction) -> some View {
        Button { onAction(action.id) } label: {
            VStack(spacing: WuWeiDesign.Spacing.sm) {
                Image(systemName: action.symbol)
                    .font(.title3.weight(.regular))
                    .frame(width: actionSize, height: actionSize)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    .accessibilityHidden(true)
                Text(action.title)
                    .font(.footnote)
                    .foregroundStyle(.themeTextSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action.title)
        .accessibilityIdentifier("douyin.forward.action.\(action.id)")
    }
}


struct DYNativeForwardPanel: View {
    let contacts: [DYForwardContact]
    let loading: Bool
    let status: String
    let actions: [DYForwardPanelAction]
    let onContact: (DYForwardContact) -> Void
    let onAction: (String) -> Void
    let onClose: () -> Void
    var selectedID: String? = nil
    var composer: AnyView? = nil
    /// 朋友横排滑到最后的「更多」：打开搜索全部朋友（官方同款）
    var onMore: (() -> Void)? = nil
    var contactOverride: AnyView? = nil
    @AppStorage(DDChromeMode.key) private var mode = DDChromeMode.classic.rawValue
    var body: some View {
        if #available(iOS 27.1, *), mode == DDChromeMode.duoClassic.rawValue {
            DYClassicNativeForwardPanel(contacts: contacts, loading: loading, status: status, actions: actions,
                                       onContact: onContact, onAction: onAction, onClose: onClose, selectedID: selectedID, composer: composer, onMore: onMore, contactOverride: contactOverride)
        } else {
            DYUpstreamNativeForwardPanel(contacts: contacts, loading: loading, status: status, actions: actions,
                                        onContact: onContact, onAction: onAction, onClose: onClose, selectedID: selectedID, composer: composer, onMore: onMore, contactOverride: contactOverride)
        }
    }
}
