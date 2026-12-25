// 转发给朋友的界面（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

// MARK: - 当前作品转发给抖音朋友

/// 原生转发浮层；官网仅作后台数据与发送桥，登录时才显式进入官网。
struct DYForwardScreen: View {
    let item: DYAweme
    var fromOfflineLibrary = false
    var onlineActionsAllowed = true
    var onWatchLater: (() -> Void)? = nil
    var onDislike: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @StateObject private var model = DYForwardWebModel.cachedNative
    @State private var accountPrepared = false
    @State private var selected: DYForwardContact?
    @State private var shareNote = ""
    @State private var panelVisible = false
    @State private var showContacts = false
    @State private var groupsOnly = false
    @State private var query = ""
    @State private var showLogin = false
    @State private var showOtherApps = false
    @State private var shortLinking = false

    private var actions: [DYForwardPanelAction] {
        var result: [DYForwardPanelAction] = [.init(id: "copy", title: "复制链接", symbol: "link")]
        if onlineActionsAllowed, DouyinBridge.primary != nil {
            result.append(.init(id: "shortlink", title: shortLinking ? "生成中…" : "复制短链", symbol: "link.badge.plus"))
        }
        result.append(.init(id: "download", title: "下载", symbol: "arrow.down.to.line"))
        if onlineActionsAllowed {
            if onWatchLater != nil { result.append(.init(id: "watchlater", title: "稍后再看", symbol: "clock")) }
            if onDislike != nil { result.append(.init(id: "dislike", title: "不感兴趣", symbol: "hand.thumbsdown")) }
        }
        result.append(.init(id: "other", title: "更多分享", symbol: "square.and.arrow.up"))
        if onlineActionsAllowed, !model.loginRequired, !model.loading, model.contacts.isEmpty {
            result.append(.init(id: "retry", title: "重新加载", symbol: "arrow.clockwise"))
        }
        return result
    }
    private var visibleContacts: [DYForwardContact] {
        model.contacts.filter { (!groupsOnly || $0.kind == 2) && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }
    private var panel: some View {
        DYNativeForwardPanel(contacts: accountPrepared && onlineActionsAllowed ? model.contacts : [],
                             loading: onlineActionsAllowed && (!accountPrepared || model.loading),
                             status: panelStatus,
                             actions: actions,
                             onContact: selectRecipient,
                             onAction: perform, onClose: { dismiss() },
                             selectedID: selected?.id, composer: onlineActionsAllowed ? shareComposer : nil,
                             onMore: onlineActionsAllowed && !model.contacts.isEmpty ? { groupsOnly = false; query = ""; showContacts = true } : nil,
                             onLogin: onlineActionsAllowed && accountPrepared && model.loginRequired ? { showLogin = true } : nil)
    }
    /// 好友排得出来就不说话；只有加载、出错、发送时才在下面说一句
    private var panelStatus: String {
        guard onlineActionsAllowed else { return "联网后可私信分享" }
        guard accountPrepared else { return "正在恢复朋友缓存…" }
        if model.contacts.isEmpty { return model.message }
        return model.loading ? "正在更新朋友列表…" : ""
    }
    var body: some View {
        panel
        .sheet(isPresented: $showContacts) {
            NavigationStack {
                VStack(spacing: 0) {
                // 自己画的搜索框（不用 .searchable）：转发面板是全屏层里再弹的表单，后面还挂着隐藏网页，
                // 系统搜索栏在这里点了不出键盘。整条可点，点了直接给输入框焦点。
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.themeTextSecondary)
                    // UIKit 输入框：打开就自己要焦点弹键盘（SwiftUI TextField 在这层叠的弹窗里点了没反应，
                    DYForwardSearchField(text: $query, autoFocus: true)
                        .frame(maxWidth: .infinity)
                        .fixedSize(horizontal: false, vertical: true)   // 不加会被撑满半屏
                        .accessibilityIdentifier("douyin.forward.search.field")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.themeTextSecondary) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12).frame(minHeight: 40)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .onAppear { DYLiveModel.log("DDFWDSEARCH sheet-appear contacts=\(model.contacts.count)") }
                .padding(.horizontal, 16).padding(.vertical, 8)
                List {
                    // 官方同款：搜索框下先给「我的群聊」入口（全部朋友视图、没在搜索时）
                    if !groupsOnly, query.isEmpty, model.contacts.contains(where: { $0.kind == 2 }) {
                        Button { groupsOnly = true } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "person.2.fill").font(.body)
                                    .frame(width: 44, height: 44)
                                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
                                Text("我的群聊").foregroundStyle(.themeTextPrimary)
                                Spacer()
                                Text("\(model.contacts.filter { $0.kind == 2 }.count)").foregroundStyle(.themeTextSecondary)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.themeTextSecondary)
                            }
                        }
                        .accessibilityIdentifier("douyin.forward.groups")
                    }
                    ForEach(visibleContacts) { contact in
                        HStack(spacing: 12) {
                            CachedAsyncImage(url: contact.avatar.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() }
                                placeholder: { Image(systemName: contact.kind == 2 ? "person.2.circle" : "person.circle") }
                                .frame(width: 44, height: 44).clipShape(Circle())
                            Text(contact.name).foregroundStyle(.themeTextPrimary).lineLimit(1)
                            Spacer(minLength: 8)
                            // 只是选中这个人、回到分享卡片；真正发送要在卡片里点
                            Button("选择") {
                                showContacts = false
                                if selected?.id != contact.id { selectRecipient(contact) }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.status.danger.color(for: scheme))
                            .accessibilityIdentifier("douyin.forward.search.send.\(contact.id)")
                        }
                    }
                    if visibleContacts.isEmpty, !query.isEmpty {
                        Text("已加载的朋友里没有「\(query)」").font(.footnote).foregroundStyle(.themeTextSecondary)
                    }
                }
                .listStyle(.plain)
                }
                .navigationTitle(groupsOnly ? "选择群聊" : "选择朋友")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { showContacts = false } } }
            }
        }
        .sheet(isPresented: $showLogin, onDismiss: { Task { await restorePeople() } }) { DYForwardOfficialScreen(item: item) }
        .sheet(isPresented: $showOtherApps) { DYForwardSystemShare(url: item.webURL) }
        .task(id: onlineActionsAllowed) { if onlineActionsAllowed { await restorePeople() } }
        .onChange(of: shareNote) { _, note in model.updateNote(note) }
        .onAppear {
            panelVisible = true
            model.presented = true
            if shareNote.isEmpty, let kept = model.takeKeptNote(item) { shareNote = kept }
            model.onTapped = { if panelVisible { dismiss() } }
        }
        .onDisappear {
            panelVisible = false
            model.closePanel()
        }
    }
    private var shareComposer: AnyView? {
        guard let selected else { return nil }
        return AnyView(DYForwardCompose(contact: selected, item: item, note: $shareNote, state: composeState(selected),
                                        surface: model.surfaceVisible ? AnyView(DYForwardTapSurface(model: model)) : nil,
                                        onRetry: { model.retry(item) }))
    }
    private func composeState(_ contact: DYForwardContact) -> DYForwardCompose.SendState {
        if model.pick != nil { return .blocked("上一条还在发送，稍等一下") }
        if model.requiresVerification(contact, itemURL: item.webURL) { return .blocked("上次的结果没确认，请先到消息中核对") }
        switch model.aim {
        case .ready: return .ready
        case .missing:
            return .blocked(contact.kind == 2 ? "这个群暂时只能在抖音 App 里转发" : "抖音网页的名单里没有这位朋友，可在抖音 App 里转发")
        case .failed(let why): return .failed(why)
        case .idle, .preparing: return .preparing
        }
    }
    private func selectRecipient(_ contact: DYForwardContact) {
        selected = selected?.id == contact.id ? nil : contact
        model.select(selected, item: item, note: shareNote)
    }
    private func restorePeople() async {
        if model.layoutFixture { accountPrepared = true; model.prepareShare(item); return }
        accountPrepared = false
        await DYMessageCache.shared.prepare()
        model.restorePeople(scope: DYMessageCache.shared.accountScope)
        accountPrepared = true
        model.prepareShare(item)
    }
    private func perform(_ action: String) {
        switch action {
        case "private", "groups": groupsOnly = action == "groups"; query = ""; showContacts = true
        // 点完就收卡片，结果用提示浮层说（浮层在单独的窗口里，不跟着卡片消失）
        case "copy":
            DYCopyVideoLink.copy(item)
            DYActionHUD.show("链接已复制", icon: "link")
            dismiss()
        case "shortlink":
            // 抖音短链（v.douyin.com/xxx/）：接口要页面签名，走主签名页；生成失败就退回长链接
            guard !shortLinking, let bridge = DouyinBridge.primary else { return }
            shortLinking = true
            Task {
                defer { shortLinking = false }
                if let s = try? await bridge.shortLink(for: item.webURL) {
                    UIPasteboard.general.string = DYShareLink.shareText(for: item).replacingOccurrences(of: item.webURL.absoluteString, with: s)
                    DYActionHUD.show("短链已复制", icon: "link")
                } else {
                    DYCopyVideoLink.copy(item)
                    DYActionHUD.show("短链没生成，已复制长链接", icon: "link")
                }
                if panelVisible { dismiss() }
            }
        case "download":
            let item = item, offline = fromOfflineLibrary
            DYActionHUD.show("正在保存…", icon: "arrow.down.circle")
            Task {
                do {
                    try await DYSaver.save(item, fromOfflineLibrary: offline)
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    DYActionHUD.show(item.images.isEmpty ? "视频已保存到相册" : "图集已保存到相册", icon: "arrow.down.circle.fill", haptic: false)
                } catch {
                    DYActionHUD.show("保存失败：\(error.localizedDescription)", icon: "exclamationmark.circle.fill", duration: 3)
                }
            }
            dismiss()
        case "watchlater": onWatchLater?(); dismiss()
        case "dislike": dismiss(); onDislike?()
        case "other": showOtherApps = true
        case "retry": model.retry(item)
        default: break
        }
    }
}

struct DYForwardSystemShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in
            if completed { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct DYForwardOfficialScreen: View {
    let item: DYAweme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = DYForwardWebModel()
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    if model.loading { ProgressView() }
                    Text(model.message).font(.footnote).foregroundStyle(.themeTextSecondary)
                    Spacer(minLength: 0)
                }
                .padding()
                .accessibilityIdentifier("douyin.forward.status")
                DYForwardWebContainer(model: model, url: item.webURL)
                    .accessibilityIdentifier("douyin.forward.web")
            }
            .background(GlassBackground())
            .navigationTitle("转发给抖音朋友")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("douyin.forward.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(model.fullPage ? "返回分享" : "完整官网") { model.toggleFullPage() }
                }
            }
        }
        .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        .onDisappear {
            model.stop()
            DDPlayback.shared.releaseCover()
        }
    }
}
