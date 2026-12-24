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

/// 分享卡片用系统 sheet：竖着拿从底部弹出，内屏横着拿停在右边不挡画面。高度跟着内容走，下滑或点外面关。
struct DYShareCardPresentation<Card: View>: ViewModifier {
    @Binding var isPresented: Bool
    @ViewBuilder let card: () -> Card

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) { DYShareCardShell(card: card) }
    }
}

/// 停在右边时只让宽度按内容收窄；高度不能也跟内容，否则系统会当成悬浮窗摆到右侧中间，不贴右下角（两种系统尺寸类型不同，不能直接用三元写）
private struct DYShareCardSizing: PresentationSizing {
    let fitted: Bool
    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        fitted ? AutomaticPresentationSizing.automatic.fitted(horizontal: true, vertical: false).proposedSize(for: root, context: context)
               : AutomaticPresentationSizing.automatic.proposedSize(for: root, context: context)
    }
}

/// 卡片开着时，高度、宽度、停靠位置变了直接告诉系统。只写 presentationDetents / presentationSizing 不够：从视频页弹出时，
/// SwiftUI 只在弹出那一刻传一次，选人后「确认发送」会留在屏幕外，转屏后卡片还是上一个方向的宽度和位置
/// （离线测试页里正常，要在真实视频页上验证）
private struct DYShareCardSync: UIViewRepresentable {
    let height: CGFloat
    let onSide: Bool
    final class Coordinator { var height: CGFloat = 0; var onSide: Bool? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        let height = height, onSide = onSide, state = context.coordinator
        guard state.height != height || state.onSide != onSide else { return }
        Task { @MainActor [weak view] in
            var next: UIResponder? = view
            while let current = next, !(current is UIViewController) { next = current.next }
            guard let sheet = (next as? UIViewController)?.sheetPresentationController else { return }
            // 刚弹出时系统已经按当前方向摆好，只记下来
            let turned = state.onSide != nil && state.onSide != onSide
            state.height = height
            state.onSide = onSide
            sheet.animateChanges {
                sheet.detents = [.custom { _ in height }]
                guard turned else { return }
                sheet.preferredPlacement = onSide ? .trailing : .center
                // 不停在右边时要整宽：给屏幕长边，系统会收到屏幕宽度以内
                let screen = sheet.containerView?.bounds.size ?? .zero, long = max(screen.width, screen.height)
                sheet.presentedViewController.preferredContentSize = CGSize(width: onSide ? DYShareCardMetrics.sideWidth : long, height: long)
            }
        }
    }
}

private enum DYShareCardMetrics {
    /// 停在右边时的宽度，正好露全六个操作
    static let sideWidth: CGFloat = 460
}

/// 高度状态要放在卡片里面：放在外层修饰器上，选人后内容变高时卡片不会跟着长
private struct DYShareCardShell<Card: View>: View {
    @ViewBuilder let card: () -> Card
    @State private var height: CGFloat = 276

    /// 内屏横着拿：系统标签栏在侧边
    private var onSide: Bool {
        let column = DYSideColumn.shared
        return DYDuoMetrics.isDuoHardware && !column.closed && !column.barAtBottom && !column.narrow
    }

    var body: some View {
        ScrollView {
            card().onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if $0 > 1 { height = $0 } }
        }
        .scrollBounceBehavior(.basedOnSize)
        // 卡片不挨着状态列，不用给它让位：放开右侧安全区再定宽，外层靠左对齐，否则右边空一条或左边被切
        // 只放开右侧：外屏横放、摄像头在左上时，选人后卡片会长到摄像头那儿，左边必须让开
        .ignoresSafeArea(.container, edges: .trailing)
        .frame(width: onSide ? DYShareCardMetrics.sideWidth : nil)
        // minWidth 必须写 0：不写的话这层会被里面撑宽、改成居中，左边就被切掉
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .presentationSizing(DYShareCardSizing(fitted: onSide))
        .background(DYShareCardSync(height: height, onSide: onSide))
        .presentationDetents([.height(height)])
        .presentationPlacement(onSide ? .trailing : .automatic)
        // 系统默认是玻璃底，压在视频上会被染得发灰，换实底
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
    }
}

/// 分享卡片的内容：标题、好友一排、操作一排（选中好友后换成捎话和发送）
struct DYNativeForwardPanel: View {
    var title = "分享至"
    var contacts: [DYForwardContact] = []
    var loading = false
    var status = ""
    let actions: [DYForwardPanelAction]
    var onContact: (DYForwardContact) -> Void = { _ in }
    let onAction: (String) -> Void
    let onClose: () -> Void
    var selectedID: String? = nil
    var composer: AnyView? = nil
    /// 朋友横排滑到最后的「更多」：打开搜索全部朋友（官方同款）
    var onMore: (() -> Void)? = nil
    /// 没登录：好友那排换成一个登录按钮
    var onLogin: (() -> Void)? = nil
    /// 直播间没有好友这一排
    var showsContacts = true

    @ScaledMetric(relativeTo: .caption) private var itemWidth: CGFloat = 72
    private let circle: CGFloat = 52
    private let inset = WuWeiDesign.Spacing.lg

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if showsContacts {
                people
                Divider().padding(.vertical, inset)
            }
            if let composer {
                composer.padding(.horizontal, inset)
            } else {
                actionRow
            }
        }
        .padding(.bottom, inset + WuWeiDesign.Spacing.sm)
        .foregroundStyle(.themeTextPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.panel")
    }

    private var header: some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, minHeight: 44)
            .overlay(alignment: .leading) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.medium))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("关闭")
                .accessibilityIdentifier("douyin.forward.close")
            }
            .padding(.horizontal, inset)
            .padding(.top, inset)
            .padding(.bottom, WuWeiDesign.Spacing.md)
    }

    @ViewBuilder private var people: some View {
        if let onLogin {
            Button("登录抖音", action: onLogin)
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(Color(red: 1, green: 0.17, blue: 0.33))
                .frame(maxWidth: .infinity, minHeight: circle + inset * 2)
                .accessibilityHint("登录后可以直接发给抖音好友")
                .accessibilityIdentifier("douyin.forward.action.login")
        } else if contacts.isEmpty {
            contactStatus
                .frame(maxWidth: .infinity, minHeight: circle + inset * 2)
                .padding(.horizontal, inset)
        } else {
            contactRow
            if loading || !trimmedStatus.isEmpty {
                contactStatus
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, inset)
                    .padding(.top, WuWeiDesign.Spacing.sm)
            }
        }
    }

    /// 从「更多」里选了排不进前 10 的人：挨着「更多」补上他，能看到打勾，也能再点一次取消
    private var shownContacts: [DYForwardContact] {
        let recent = Array(contacts.prefix(10))
        guard let selectedID, !recent.contains(where: { $0.id == selectedID }),
              let picked = contacts.first(where: { $0.id == selectedID }) else { return recent }
        return recent + [picked]
    }

    private var contactRow: some View {
        row {
            // 只排最近联系的 10 个，其余从末尾「更多」里搜
            ForEach(shownContacts) { contact in
                Button { onContact(contact) } label: {
                    tile(contact.name, lines: 2) {
                        CachedAsyncImage(url: contact.avatar.flatMap(URL.init(string:))) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            symbol(contact.kind == 2 ? "person.2.fill" : "person.fill").foregroundStyle(.themeTextSecondary)
                        }
                        .frame(width: circle, height: circle)
                        .clipShape(Circle())
                        .overlay(alignment: .bottomTrailing) {
                            if selectedID == contact.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color(red: 1, green: 0.17, blue: 0.33))
                                    .font(.title3.weight(.semibold))
                                    .offset(x: 2, y: 2)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(contact.name)
                .accessibilityAddTraits(selectedID == contact.id ? .isSelected : [])
                .accessibilityHint(contact.kind == 2 ? "选择群聊，确认后发送" : "选择联系人，确认后发送")
                .accessibilityIdentifier("douyin.forward.contact.\(contact.id)")
            }
            if let onMore {
                Button(action: onMore) { tile("更多", lines: 1) { symbol("magnifyingglass") } }
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多朋友，搜索")
                    .accessibilityIdentifier("douyin.forward.more")
            }
        }
    }

    private var actionRow: some View {
        row {
            ForEach(actions) { action in
                Button { onAction(action.id) } label: { tile(action.title, lines: 2) { symbol(action.symbol) } }
                    .buttonStyle(.plain)
                    .accessibilityLabel(action.title)
                    .accessibilityIdentifier("douyin.forward.action.\(action.id)")
            }
        }
    }

    /// 两排同一套尺寸，上下对齐，放不下就横着滑
    private func row<Items: View>(@ViewBuilder _ items: () -> Items) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 0, content: items)
                // 圆比格子窄，减掉两边的空才跟标题栏的关闭键左边对齐
                .padding(.horizontal, max(0, inset - (itemWidth - circle) / 2))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func tile<Icon: View>(_ title: String, lines: Int, @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: WuWeiDesign.Spacing.sm) {
            icon().accessibilityHidden(true)
            Text(title)
                .font(.caption)
                .lineLimit(lines)
                .multilineTextAlignment(.center)
                .foregroundStyle(.themeTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        .frame(width: itemWidth)
        .contentShape(Rectangle())
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.title3)
            .frame(width: circle, height: circle)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle())
    }

    private var contactStatus: some View {
        HStack(spacing: WuWeiDesign.Spacing.sm) {
            if loading {
                ProgressView()
                    .accessibilityLabel("正在加载分享联系人")
            }
            Text(statusText)
                .font(.footnote)
                .foregroundStyle(.themeTextSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var trimmedStatus: String { status.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var statusText: String {
        if !trimmedStatus.isEmpty { return status }
        return loading ? "正在加载分享联系人…" : "暂无可分享的联系人"
    }
}
