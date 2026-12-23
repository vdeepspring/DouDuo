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
    /// 不画自己的圆角底和阴影（外面套概念简洁的玻璃对话框）
    var bare = false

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
                actionRow
                    .padding(.top, inset * 2)
            }
        }
        .padding(.bottom, inset * 2)
        .foregroundStyle(.themeTextPrimary)
        .modifier(DYForwardPanelChrome(bare: bare, radius: inset * 2))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.panel")
    }

    private var header: some View {
        HStack(spacing: WuWeiDesign.Spacing.md) {
            Text("分享给")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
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
        .padding(.leading, inset)
        .padding(.trailing, WuWeiDesign.Spacing.sm)
        .padding(.top, WuWeiDesign.Spacing.sm)
        .padding(.bottom, inset)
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

    /// 概念版对话框（bare）挨着分享键往左长，底部横排时分享键在第 4 格，框比较窄：
    /// 原样排得下就原样；排不下先缩小一档让 4 个都露全，实在不行再横向滑（原来「其他」被切一半）
    @ViewBuilder private var actionRow: some View {
        if bare {
            ViewThatFits(in: .horizontal) {
                actionItems(compact: false).padding(.horizontal, inset)
                actionItems(compact: true).padding(.horizontal, WuWeiDesign.Spacing.sm)
                ScrollView(.horizontal, showsIndicators: false) {
                    actionItems(compact: true).padding(.horizontal, WuWeiDesign.Spacing.sm)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                actionItems(compact: false).padding(.horizontal, inset)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func actionItems(compact: Bool) -> some View {
        HStack(alignment: .top, spacing: compact ? 2 : WuWeiDesign.Spacing.sm) {
            ForEach(actions) { action in
                Button { onAction(action.id) } label: {
                    VStack(spacing: compact ? WuWeiDesign.Spacing.sm : WuWeiDesign.Spacing.md) {
                        Image(systemName: action.symbol)
                            .font(compact ? .title3.weight(.semibold) : .title2.weight(.semibold))
                            .frame(width: compact ? 44 : avatarSize, height: compact ? 44 : avatarSize)
                            .background(Color(uiColor: .systemBackground), in: Circle())
                            .accessibilityHidden(true)
                        Text(action.title)
                            .font(compact ? .footnote : .subheadline)
                            .lineLimit(compact ? 1 : nil)
                            .minimumScaleFactor(compact ? 0.8 : 1)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(width: compact ? 52 : itemWidth)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(action.title)
                .accessibilityIdentifier("douyin.forward.action.\(action.id)")
            }
        }
    }
}


/// 转发卡片的底：默认圆角卡 + 浮起阴影；bare 时什么都不画（由外面的对话框负责）
private struct DYForwardPanelChrome: ViewModifier {
    let bare: Bool
    let radius: CGFloat
    func body(content: Content) -> some View {
        if bare {
            content
        } else {
            content
                .background(Color(uiColor: .secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: radius, style: .continuous))
                .themeShadow(.floatingPanel)
        }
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
    var bare = false
    var body: some View {
        DYUpstreamNativeForwardPanel(contacts: contacts, loading: loading, status: status, actions: actions,
                                    onContact: onContact, onAction: onAction, onClose: onClose, selectedID: selectedID, composer: composer, onMore: onMore, contactOverride: contactOverride,
                                    bare: bare)
    }
}
