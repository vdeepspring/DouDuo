// 消息中心（对齐抖音消息页）：顶部朋友头像 → 互动/粉丝/系统/私信入口 → 点进分类二级页。
// 全部内容在同一个 ScrollView 里滚动，分类入口不固定在顶部。
// Duo：根页通过 Dock 切换栏目；详情返回走系统 toolbar 或左缘手势。
import SwiftUI
import WebKit
import CryptoKit

// MARK: - 根页

/// 顶部安全区：标题后面只剩背景，内容在标题下沿淡出，不会从标题后面透出来
private struct DYMessageTopFade: View {
    let color: Color
    let height: CGFloat
    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 1).background(color, ignoresSafeAreaEdges: [.top, .horizontal])
            LinearGradient(colors: [color, color.opacity(0)], startPoint: .top, endPoint: .bottom).frame(height: height)
        }
        .allowsHitTesting(false)
    }
}

/// 两栏时左栏的底色：浅色下系统侧边栏也是白的，跟聊天分不开，统一垫系统次级底色
private struct DYMessageSidebarBackground: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content.scrollContentBackground(on ? .hidden : .automatic)
            .background(on ? Color(.secondarySystemBackground) : .clear)
    }
}

/// 两栏时左栏用系统侧边栏样式（选中是圆角）；单栏时是普通列表
private struct DYMessageListStyle: ViewModifier {
    let sidebar: Bool
    func body(content: Content) -> some View {
        if sidebar { content.listStyle(.sidebar) } else { content.listStyle(.plain) }
    }
}

struct DYMessagesScreen: View {
    let bridge: DouyinBridge
    /// 从转发成功页打开时是整页弹出，要有关闭键；放在标签栏里时没有
    var onClose: (() -> Void)? = nil
    /// 标签栏角标：停在信息页时用手上最新的列表实时算
    var onUnread: (Int) -> Void = { _ in }
    /// 在这页登录完，外层刷新推荐流；没给就不显示登录入口
    var onLogin: (() -> Void)? = nil
    let onWeb: (URL) -> Void
    var forwardedShare: DYForwardReceipt? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    /// 宽度够不够放两栏。内屏竖放（669）不够：名字都被截断，一次只看一栏；横放（951）才分左右
    @State private var fitsTwoColumns = true
    private var singleColumn: Bool { sizeClass == .compact || !fitsTwoColumns }
    /// 两栏收成一栏、又正开着聊天：先让分栏回到列表再推进聊天，见 refoldChat
    @State private var refoldingChat = false
    @State private var navigation = DYMessageNavigation()
    @State private var openingChat: String?
    /// 网页 DOM 真的切到这条会话了没有：没切之前用原生遮罩盖住，避免闪一下会话列表
    @State private var chatDOMReady = true
    /// 上次离开这条会话时截的聊天画面：网页切会话期间先铺这张，像微信一样点进去立刻有内容
    @State private var chatPlaceholder: UIImage?
    /// 最近一次打开会话有没有用上快照（给 UI 测试读；转场很快，测试抓不到那一下的遮罩）
    @State private var lastOpenUsedSnapshot = false
    @State private var chatSurfaceActive = false
    @State private var query = ""
    @StateObject private var composer = DYChatComposerModel()
    /// 原生聊天记录（DYNativeChat.enabled 时代替网页显示）
    @StateObject private var nativeChat = DYNativeChatModel()
    /// 原生聊天：后台接输入框的任务（离开会话即取消，不挡界面）
    @State private var composerAttach: Task<Void, Never>?
    /// 后台私信网页没接上输入框（会话 id）：显示「重试」而不是一直转圈
    @State private var composerAttachFailed: String?
    @State private var chatAuthor: DYAweme.Author?
    @State private var showChatOptions = false
    @State private var changingConversation: String?
    @State private var deletingConversation: DYConversationRow?
    /// 长按聊天里某条消息后，网页脚本给它打的记号
    @State private var deletingMessageToken: String?
    @State private var actionError: String?
    @State private var shareOpenFailed = false
    @State private var shareOpenAttempt = 0
    @State private var handledShareRequest = ""
    @Environment(\.colorScheme) private var scheme
    @StateObject private var chatModel = DYMessageCache.shared.chatModel
    /// 这次进「通知」看过的服务端分组，退出时一起标已读
    @State private var viewedGroups: Set<Int> = []
    @State private var conversations: [DYConversationRow] = []
    @ObservedObject private var cache = DYMessageCache.shared
    private var selectedChat: DYConversationRow? { cache.selectedChat }
    @State private var chatStatus = "正在加载私信…"
    /// 聊天里点朋友分享的视频 → 原生播放器（网页 ddMsg 通道触发）
    @State private var videoPlay: DYMessagePlay?
    /// 点分享视频打不开时的短提示
    @State private var videoTip: String?
    @State private var openingVideo: String?
    @State private var openVideoTask: Task<Void, Never>?
    @State private var openVideoTurn = 0
    /// 私信里点开的图片（原生看大图）
    @State private var photo: DYPhotoViewerTarget?
    /// 朋友（互相关注），来自 familiar/atlist，不是粉丝；搜索时用
    @State private var friends: [DYFriend] = []
    @State private var counts: [Int: Int] = [:]
    @State private var recent: [DYNotice] = []
    @State private var loading = false
    @State private var error: String?
    /// App 内登录页：只在点「去登录」时打开
    @State private var showLogin = false

    var body: some View {
        let _ = DYMessageOpenProbe.built()
        connected
        .sheet(isPresented: $showLogin, onDismiss: {
            // 跟「我的」同一套：签名页重载后再重新读一次列表
            bridge.reload()
            Task { try? await Task.sleep(for: .seconds(2)); await loadRoot() }
            onLogin?()
        }) { DYAppLoginScreen() }
        .dyPhotoViewer($photo)
        .fullScreenCover(item: $videoPlay) { p in
            // 信息里点开的分享视频：一关掉就把它的声音彻底收掉（见 DYListPlayer.hardStopOnDismiss）
            if p.items.isEmpty {
                DYListPlayer(bridge: bridge, title: p.item.desc.isEmpty ? "视频" : p.item.desc,
                             items: [p.item], start: 0, onAuthor: { _ in }, hardStopOnDismiss: true,
                             presentsAuthor: true)
            } else {
                DYChatWorkPlayer(bridge: bridge, play: p, chat: nativeChat)
            }
        }
        .dySlideCover(item: $chatAuthor) { author, close in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: author, onClose: close)
            }
        }
        .task {
            while !Task.isCancelled {
                if openingChat == nil && changingConversation == nil { await readConversations() }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onChange(of: liveEntryBadge) { _, value in onUnread(value) }
        .onChange(of: navigation.path) { old, current in
            // 只有真正退出「通知」才标已读；打开视频 / 作者弹层不算
            guard old.contains(.notices), !current.contains(.notices) else { return }
            let seen = viewedGroups
            viewedGroups = []
            // 返回时角标立即清零，不等网络
            DYMessageCache.shared.clearCountsLocally(seen)
            counts = DYMessageCache.shared.snapshot.counts
            Task {
                await DYMessageCache.shared.markReadAfterExit(seen, bridge: bridge)
                counts = DYMessageCache.shared.snapshot.counts
                recent = DYMessageCache.shared.page(700)?.items ?? recent
            }
        }
        .onAppear { chatSurfaceActive = true }
        .onDisappear {
            chatSurfaceActive = false
            // 聊天网页关掉后还常驻（下次秒开）：里面正在放的视频/语音必须停，否则退出信息页还在出声
            DYChatMedia.silence(chatModel.web, reason: "messages-close")
            DYMessageCache.shared.retainChat()
        }
    }

    /// 分栏 + 弹窗
    private var surface: some View {
        splitView
        // 发消息靠这张网页：一直挂在分栏后面，切页、折叠都不拆
        .background {
            if !showsWebChat {
                DYChatWebSurface(model: chatModel, active: chatSurfaceActive)
                    .ignoresSafeArea()
                    .opacity(0.001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay {
            if openingChat == "forwarded-share", let forwardedShare {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在打开“\(forwardedShare.contact.name)”")
                }
                .padding(24).glassEffect(.regular, in: .rect(cornerRadius: 20))
            }
        }
        .alert("暂未打开会话", isPresented: $shareOpenFailed) {
            Button("重试") { shareOpenAttempt += 1 }
            Button("返回", role: .cancel) { onClose?() }
        } message: { Text("会话可能还在同步，请稍后重试。重试只打开聊天，不会再次发送。") }
        .task(id: "\(forwardedShare?.id.uuidString ?? "")-\(shareOpenAttempt)") {
            guard let forwardedShare else { return }
            let request = "\(forwardedShare.id.uuidString)-\(shareOpenAttempt)"
            guard handledShareRequest != request else { return }
            await openSharedConversation(forwardedShare)
            if !Task.isCancelled { handledShareRequest = request }
        }
        .alert("操作未完成", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("好", role: .cancel) { actionError = nil }
        } message: { Text(actionError ?? "请稍后重试") }
        .alert("删除这条会话？", isPresented: Binding(get: { deletingConversation != nil }, set: { if !$0 { deletingConversation = nil } })) {
            Button("删除", role: .destructive) {
                if let row = deletingConversation { Task { await changeConversation(row, action: .delete) } }
                deletingConversation = nil
            }
            Button("取消", role: .cancel) { deletingConversation = nil }
        } message: { Text("会话将从消息列表移除。") }
        .alert("删除这条消息？", isPresented: Binding(get: { deletingMessageToken != nil }, set: { if !$0 { deletingMessageToken = nil } })) {
            Button("删除", role: .destructive) {
                if let token = deletingMessageToken { Task { await deleteChatMessage(token) } }
                deletingMessageToken = nil
            }
            Button("取消", role: .cancel) { deletingMessageToken = nil }
        }
    }

    /// 输入框和当前会话的状态同步
    private var tracked: some View {
        surface
        .task(id: navigation.chatID) {
            guard let id = navigation.chatID else { return }
            while !Task.isCancelled, navigation.chatID == id {
                if let web = chatModel.web, let snapshot = await DYChatWebBridge.snapshot(web, headerInset: 0),
                   !Task.isCancelled, snapshot.id == id, navigation.chatID == id {
                    composer.setAccountScope(cache.accountScope)
                    await composer.refresh(web: web, id: id)
                    if !DYNativeChat.enabled { await DYChatWebBridge.keepBottomAnchored(web) }
                    if var row = cache.selectedChat, row.id == id, row.streak != snapshot.streak {
                        row.streak = snapshot.streak
                        cache.selectedChat = row
                        // 只改火花：整行写回会把打开前的未读数也带回来
                        if var current = conversations.first(where: { $0.id == id }) {
                            current.streak = snapshot.streak
                            updateConversation(current)
                        }
                    }
                }
                do { try await Task.sleep(for: .seconds(composer.isEditing ? 2 : 1)) } catch { return }
            }
        }
        .onChange(of: navigation.chatID) { _, id in
            openVideoTask?.cancel(); openingVideo = nil
            if id == nil {
                if !nativeChat.conversationID.isEmpty { markChatRead("conversation:" + nativeChat.conversationID, fallbackLast: nil) }
                composer.disconnect(); nativeChat.close(); composerAttach?.cancel(); composerAttach = nil; composerAttachFailed = nil
            }
        }
        .onAppear {
            composer.onSent = { [weak nativeChat] text in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.appendLocal(text)
                nativeChat.bumpPolling()
                Task { try? await Task.sleep(for: .milliseconds(600)); await nativeChat.refreshLatest() }
            }
            composer.onSendStart = { [weak nativeChat] text, clientID in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.appendLocal(text, clientID: clientID)
            }
            composer.onSendResult = { [weak nativeChat] conv, clientID, outcome in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.markLocal(clientID, conversation: conv, outcome: outcome)
                if outcome == .sent {
                    nativeChat.bumpPolling()
                    Task { try? await Task.sleep(for: .milliseconds(600)); await nativeChat.refreshLatest() }
                }
            }
            composer.detachedSend = Self.detachedChatSend
            composer.onImageSent = { [weak nativeChat] in
                guard DYNativeChat.enabled, let nativeChat else { return }
                nativeChat.bumpPolling()
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    await nativeChat.refreshLatest()
                    try? await Task.sleep(for: .seconds(2))
                    await nativeChat.refreshLatest()
                }
            }
        }
        .onChange(of: cache.accountScope) { _, scope in
            composer.setAccountScope(scope)
            // 重新登录会清掉当前会话，不退回列表的话会停在一个空壳聊天页
            if cache.selectedChat == nil, navigation.isChat { navigation.closeChat() }
        }
        .onAppear {
            guard let row = selectedChat else { navigation.closeChat(); return }
            navigation.openChat(row.id)
            // 当前会话是全局共用的：在转发弹出的聊天里换过人，这边的消息还停在上一个人，按现在这个重新打开
            if forwardedShare == nil, cache.directRouteID == nil, DYNativeChat.enabled, row.id.hasPrefix("conversation:"),
               "conversation:" + nativeChat.conversationID != row.id {
                Task { await openConversation(row) }
            }
        }
        .onChange(of: cache.directRouteID) { _, id in
            if let id {
                navigation.openChat(id)
            } else if cache.selectedChat == nil {
                navigation.closeChat()
            }
        }
    }

    /// 网页聊天页 → App 的回调
    private var connected: some View {
        tracked
        .onAppear { DYMessageOpenProbe.appeared() }
        .task { await loadRoot() }
        .task {
            // 网页聊天页 → App：点分享视频卡片跳原生播放（DouyinWebView 的 ddMsg 通道）
            DYLiveModel.log("DDMSG layout=resizable")
            // 聊天里点对方头像/昵称：网页会整页跳 /user/<sec>（网页版主页）→ 拦下改开原生作者主页
            chatModel.onUserLink = { sec in
                Task { @MainActor in self.openUser(sec: sec) }
            }
            chatModel.onAppMessage = { json in
                guard let data = json.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
                switch obj["type"] as? String {
                case "user":
                    guard let sec = obj["sec"] as? String, !sec.isEmpty else { return }
                    DYLiveModel.log("DDMSGUSER intercept click sec=\(sec.prefix(12))")
                    Task { @MainActor in self.openUser(sec: sec) }
                case "photo":
                    // 网络原图优先；拿不到原图时网页给的是内嵌 base64 缩略图（data:），也照样能看
                    let urls = ((obj["urls"] as? [String]) ?? []).compactMap(URL.init(string:))
                        .filter { ["https", "http", "data"].contains($0.scheme ?? "") }
                    let i = (obj["index"] as? NSNumber)?.intValue ?? 0
                    let shown: [Data?] = ((obj["shown"] as? [Any]) ?? []).map { v in
                        guard let s = v as? String, let comma = s.firstIndex(of: ",") else { return nil }
                        return Data(base64Encoded: String(s[s.index(after: comma)...]), options: .ignoreUnknownCharacters)
                    }
                    DYLiveModel.log("DDPHOTO open n=\(urls.count) i=\(i) src=\(obj["src"] as? String ?? "-") shown=\(shown.compactMap { $0?.count }.map(String.init).joined(separator: ",")) sizes=\(obj["sizes"] as? String ?? "-")")
                    guard !urls.isEmpty || shown.contains(where: { $0 != nil }) else { return }
                    let pics = urls.isEmpty ? shown.map { _ in URL(string: "data:,")! } : urls
                    Task { @MainActor in self.photo = DYPhotoViewerTarget(urls: pics, start: i, fallbacks: shown) }
                case "photo-miss":
                    DYLiveModel.log("DDPHOTO miss cls=\(obj["cls"] as? String ?? "-") box=\(obj["box"] as? String ?? "-")")
                case "preview-open", "preview-close":
                    DYLiveModel.log("DDCHATPREVIEW \(obj["type"] as? String ?? "-") why=\(obj["why"] as? String ?? "-") closed=\(obj["closed"] as? Bool ?? false)")
                case "msg-menu":
                    guard let token = obj["token"] as? String, !token.isEmpty else { return }
                    Task { @MainActor in self.deletingMessageToken = token }
                case "video":
                    guard let id = obj["id"] as? String, !id.isEmpty else { return }
                    Task { @MainActor in
                        do {
                            let item = try await self.bridge.awemeDetail(id)
                            self.videoPlay = DYMessagePlay(item: item)
                            DYLiveModel.log("DDMSGVIDEO jump \(id) kind=\(item.images.isEmpty ? "video" : "gallery\(item.images.count)")")
                        } catch {
                            DYLiveModel.log("DDMSGVIDEO detail fail \(id): \(error.localizedDescription)")
                        }
                    }
                case "video-miss":
                    // 抽不到 aweme_id 时回传卡片线索（类名 / 图片数 / 链接 / payload 类型 / HTML 片段），用来迭代选择器
                    let cls = obj["classes"] as? String ?? "-"
                    let imgs = (obj["images"] as? NSNumber)?.intValue ?? -1
                    let hrefs = (obj["hrefs"] as? [String])?.joined(separator: " ") ?? "-"
                    let awe = obj["aweType"] as? String ?? "-"
                    let keys = obj["keys"] as? String ?? "-"
                    let iid = obj["itemId"] as? String ?? "-"
                    DYLiveModel.log("DDVIDEOTAP miss cls=\(cls) img=\(imgs) awe=\(awe) id=\(iid) hrefs=\(hrefs) keys=\(keys)")
                    let chain = obj["chain"] as? String ?? "-"
                    let err = obj["err"] as? String ?? "-"
                    DYLiveModel.log("DDVIDEOTAP chain=\(chain) err=\(err)")
                    DYLiveModel.log("DDVIDEOTAP html " + String((obj["html"] as? String ?? "").prefix(400)))
                case "video-probe":
                    let classes = (obj["classes"] as? [String]) ?? []
                    DYLiveModel.log("DDVIDEOPROBE " + classes.joined(separator: " | "))
                default:
                    break
                }
            }
        }
    }

    // MARK: 布局

    /// 系统分栏：外屏收成一栏，内屏左列表右聊天，半折叠时系统按折痕对半分
    private var splitView: some View {
        NavigationSplitView(columnVisibility: .constant(.all), preferredCompactColumn: compactColumn) {
            NavigationStack(path: $navigation.path) {
                conversationList
                    .navigationDestination(for: DYMessagePage.self) { page in
                        Group {
                        switch page {
                        case .notices:
                            DYNoticeCenterScreen(bridge: bridge, counts: counts, onWeb: onWeb,
                                                 onViewedGroup: { viewedGroups.insert($0) })
                        case .strangers:
                            DYStrangerListScreen(
                                onOpen: { row in
                                    // 我没关注的普通单聊：和主列表同一条路，输入框也接上
                                    if !row.stranger, row.id.hasPrefix("conversation:") {
                                        Task { await openConversation(row) }
                                        return
                                    }
                                    navigation.openChat(row.id)
                                    if row.id.hasPrefix("conversation:") {
                                        Task {
                                            await nativeChat.open(row.id)
                                            markChatRead(row.id, fallbackLast: row.lastMessageID)
                                        }
                                    } else {
                                        cache.markConversationReadLocally(row.id, lastMessageID: row.lastMessageID)
                                    }
                                },
                                onOpeningChanged: { openingChat = $0 ? "stranger" : nil })
                        }
                        }
                        .modifier(DYMessageSidebarBackground(on: !singleColumn))
                        .toolbar(removing: .sidebarToggle)
                    }
            }
            .toolbar(removing: .sidebarToggle)
        } detail: {
            NavigationStack { detail }
        }
        .navigationSplitViewStyle(.balanced)
        // 只告诉分栏「按窄屏排」，由系统收成一栏；同一个分栏，转屏时聊天和输入框都不重建
        .environment(\.horizontalSizeClass, singleColumn ? .compact : .regular)
        .onGeometryChange(for: Bool.self) { $0.size.width >= 700 } action: { fitsTwoColumns = $0 }
        .onChange(of: singleColumn) { _, single in if single { refoldChat() } }
        // 单栏时进了聊天就收起标签栏，返回再出来；内屏列表还在旁边，标签栏留着
        .toolbarVisibility(singleColumn && navigation.isChat ? .hidden : .automatic, for: .tabBar)
    }

    /// 单栏时显示哪一栏：开着聊天就是聊天。系统返回键和右滑返回会把它写回列表
    private var compactColumn: Binding<NavigationSplitViewColumn> {
        Binding(get: { navigation.isChat && !refoldingChat ? .detail : .sidebar },
                set: { if $0 != .detail, !refoldingChat { leaveChat() } })
    }

    /// 两栏时开着聊天再合上：系统直接把右栏铺满，聊天不是从列表推进来的，没有返回键也不能右滑返回。
    /// 先收到列表再推一次聊天，返回就恢复正常
    private func refoldChat() {
        guard navigation.isChat else { return }
        refoldingChat = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            refoldingChat = false
        }
    }

    @ViewBuilder private var detail: some View {
        if navigation.isChat {
            chatPane
        } else {
            ContentUnavailableView("选择一条消息", systemImage: "bubble.left.and.bubble.right",
                                   description: Text("在左侧选择会话，继续聊天。"))
        }
    }

    /// 「通知」入口的未读：互动 + 粉丝 + 系统
    private var noticeBadge: Int {
        [DYNoticeGroup.comment, .digg, .fans, .system].reduce(0) { $0 + (counts[$1.rawValue] ?? 0) }
    }

    /// 标签栏「信息」角标：免打扰、隐藏、陌生人、我没关注的都不算
    private var liveEntryBadge: Int {
        func n(_ r: DYConversationRow) -> Int { Int(r.badge) ?? (r.badge.isEmpty ? 0 : 1) }
        let chats = conversations
            .filter { cache.hiddenConversations[$0.id] == nil && $0.muted != true && !$0.stranger && !cache.isUnfollowed($0) }
            .reduce(0) { $0 + n($1) }
        return noticeBadge + chats
    }

    private var strangerBadge: Int {
        let panel = cache.strangerUnread ?? strangerConversations.reduce(0) { $0 + (Int($1.badge) ?? 0) }
        return panel + unfollowedConversations.reduce(0) { $0 + (Int($1.badge) ?? ($1.badge.isEmpty ? 0 : 1)) }
    }
    private var friendConversations: [DYConversationRow] { conversations.filter { !$0.stranger && !cache.isUnfollowed($0) && cache.hiddenConversations[$0.id] == nil } }
    private var unfollowedConversations: [DYConversationRow] { conversations.filter { cache.isUnfollowed($0) } }
    private var strangerConversations: [DYConversationRow] { conversations.filter(\.stranger) }

    // MARK: 会话列表

    private enum ListItem: Identifiable {
        case chat(DYConversationRow)
        case strangers(DYConversationRow?)
        var id: String {
            switch self {
            case .chat(let row): row.id
            case .strangers: "strangers"
            }
        }
    }

    /// 会话按置顶、时间排；「陌生人消息」收成一行，按里面最新一条的时间插进去
    private var listItems: [ListItem] {
        var items = friendConversations.map(ListItem.chat)
        let latest = (cache.strangerRows + unfollowedConversations + strangerConversations).max { $0.sortTime < $1.sortTime }
        // 还没查过：排在置顶下面，入口别丢；查过确实没有：沉到最后
        let time = latest?.sortTime ?? (cache.strangerUnread == nil ? .infinity : -1)
        let at = friendConversations.firstIndex { $0.isPinned != true && $0.sortTime < time } ?? items.count
        items.insert(.strangers(latest), at: at)
        return items
    }

    /// 通知接口和私信接口各报各的未登录，先到哪个都算
    private var needsLogin: Bool { error?.contains("未登录") == true || chatStatus.hasPrefix("私信需要登录") }
    private var matchedConversations: [DYConversationRow] {
        friendConversations.filter { $0.name.localizedStandardContains(trimmedQuery) || $0.preview.localizedStandardContains(trimmedQuery) }
    }
    private var matchedFriends: [DYFriend] { friends.filter { $0.name.localizedStandardContains(trimmedQuery) } }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 选中 = 打开这条聊天；内屏由系统画选中底色
    private var selection: Binding<String?> {
        Binding(get: { navigation.chatID }, set: { id in
            guard let id, id != navigation.chatID, let row = conversations.first(where: { $0.id == id }) else { return }
            Task { await openConversation(row) }
        })
    }

    private var conversationList: some View {
        List(selection: selection) {
            if trimmedQuery.isEmpty {
                ForEach(listItems) { item in
                    switch item {
                    case .chat(let row): conversationRow(row)
                    case .strangers(let latest): strangersRow(latest)
                    }
                }
                .listSectionSeparator(.hidden, edges: .top)
            } else {
                if !matchedConversations.isEmpty {
                    Section("会话") { ForEach(matchedConversations) { conversationRow($0) } }
                }
                if !matchedFriends.isEmpty {
                    Section("朋友") {
                        ForEach(matchedFriends) { friend in
                            Button { openFriend(friend) } label: { DYConversationFriendLabel(friend: friend) }
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
        }
        .modifier(DYMessageListStyle(sidebar: !singleColumn))
        .modifier(DYMessageSidebarBackground(on: !singleColumn))
        .scrollEdgeEffectStyle(.soft, for: .vertical)
        .overlay(alignment: .top) {
            DYMessageTopFade(color: singleColumn ? Color(.systemBackground) : Color(.secondarySystemBackground), height: 12)
        }
        .overlay {
            if !trimmedQuery.isEmpty {
                if matchedConversations.isEmpty && matchedFriends.isEmpty { ContentUnavailableView.search(text: trimmedQuery) }
            } else if conversations.isEmpty {
                if needsLogin, onLogin != nil {
                    ContentUnavailableView {
                        Label("还没登录抖音", systemImage: "person.crop.circle.badge.questionmark")
                    } description: { Text("登录后可以查看私信和通知") } actions: {
                        Button("去登录") { showLogin = true }.buttonStyle(.borderedProminent).tint(.pink)
                            .accessibilityIdentifier("douyin.messages.login")
                    }
                } else if let error {
                    ContentUnavailableView {
                        Label("消息加载失败", systemImage: "exclamationmark.bubble")
                    } description: { Text(error) } actions: {
                        Button("重试") { Task { await loadRoot() } }
                    }
                } else {
                    ContentUnavailableView(chatStatus, systemImage: "bubble.left.and.bubble.right")
                }
            }
        }
        .accessibilityIdentifier("douyin.messages.list")
        .refreshable { await loadRoot() }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "搜索")
        .navigationTitle("信息")
        // 大标题跟通知按钮同一行，按钮不单独悬在标题上面
        .toolbarTitleDisplayMode(.inlineLarge)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { onClose() }
                        .accessibilityIdentifier("douyin.messages.close")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("通知", systemImage: "bell") { navigation.show(.notices) }
                    .accessibilityValue(noticeBadge > 0 ? "\(noticeBadge) 条未读" : "")
                    .badge(noticeBadge)
                    .accessibilityIdentifier("douyin.messages.notices")
            }
        }
    }

    private func conversationRow(_ row: DYConversationRow) -> some View {
        DYConversationCell(row: row)
            .tag(row.id)
            .accessibilityIdentifier("douyin.conversation.row")
            .accessibilityValue(row.isPinned == true ? "已置顶" : "")
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                // 不标 destructive：系统会当场把这一行收掉，可这时还没确认，取消了又弹回来
                Button("删除", systemImage: "trash") { deletingConversation = row }.tint(.red)
                pinButton(row).tint(.orange)
                hideButton(row).tint(.gray)
            }
            .contextMenu {
                pinButton(row)
                hideButton(row)
                Button("删除", systemImage: "trash", role: .destructive) { deletingConversation = row }
            }
    }

    private func pinButton(_ row: DYConversationRow) -> some View {
        let pinned = row.isPinned == true
        return Button(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin") {
            Task { await changeConversation(row, action: pinned ? .unpin : .pin) }
        }
    }

    private func hideButton(_ row: DYConversationRow) -> some View {
        Button("不显示", systemImage: "eye.slash") { Task { await hideConversation(row) } }
            .accessibilityHint("仅从此账号的本机列表隐藏，收到新消息时恢复，聊天记录保留")
    }

    private func strangersRow(_ latest: DYConversationRow?) -> some View {
        NavigationLink(value: DYMessagePage.strangers) {
            DYConversationStrangersLabel(latest: latest, unread: strangerBadge)
        }
        .accessibilityIdentifier("douyin.messages.strangers")
    }

    private func hideConversation(_ row: DYConversationRow) async {
        guard changingConversation == nil, openingChat == nil else { return }
        let account = cache.accountScope
        changingConversation = row.id
        defer { changingConversation = nil }
        if navigation.chatID == row.id {
            guard !composer.working else { return }
            guard cache.accountScope == account else { return }
            navigation.closeChat()
            restoreConversationList()
        }
        cache.hide(row)
    }

    private func updateConversation(_ row: DYConversationRow) {
        if let index = conversations.firstIndex(where: { $0.id == row.id }) { conversations[index] = row }
        conversations.sort(by: DYConversationRow.byTimeDesc)
        cache.snapshot.conversations = conversations
        cache.save()
    }

    /// 原生气泡长按删除：只从自己这边删（同官方「删除」），服务端确认才从界面移除
    private func deleteNativeMessage(_ m: DYIMMessage) async {
        let id = nativeChat.conversationID
        guard !id.isEmpty, m.serverID > 0 else { return }
        do {
            try await DYNativeIM.shared.deleteMessage(id, serverID: m.serverID)
            nativeChat.removeLocal(m.id)
        } catch {
            DYLiveModel.log("DDNATIVECHAT delete-msg fail \(error)")
            actionError = "删除没有完成，请稍后重试"
        }
    }

    /// 删除聊天里的一条消息：交给抖音网页自己的「删除」，没确认删掉就报出来。
    private func deleteChatMessage(_ token: String) async {
        guard let web = chatModel.web else { actionError = "聊天页还没准备好"; return }
        let result = await DYChatWebBridge.deleteMessage(token: token, web: web)
        if let failure = result?.failure ?? (result == nil ? "删除没有完成，请稍后重试" : nil) { actionError = failure }
    }

    private func changeConversation(_ row: DYConversationRow, action: DYChatWebBridge.Action) async {
        guard changingConversation == nil, openingChat == nil, let web = chatModel.web else {
            DYLiveModel.log("DDCHGACT skip action=\(action.rawValue) id=\(row.id.suffix(6)) busy=\(changingConversation != nil || openingChat != nil) web=\(chatModel.web != nil)")
            return
        }
        DYLiveModel.log("DDCHGACT begin action=\(action.rawValue) id=\(row.id.suffix(6)) native=\(DYNativeChat.enabled)")
        changingConversation = row.id
        let scope = cache.accountScope
        defer { changingConversation = nil }
        do {
            // 删除会话优先走原生接口；原生没成功（或是陌生人面板里的行）再退回网页菜单
            var done = false
            if action == .delete, DYNativeChat.enabled, !row.stranger, row.id.hasPrefix("conversation:") {
                do {
                    try await DYNativeIM.shared.deleteConversation(String(row.id.dropFirst("conversation:".count)))
                    done = true
                } catch {
                    DYLiveModel.log("DDCHGACT native-delete fail \(error) id=\(row.id.suffix(6)) fallback=web")
                }
            }
            if action != .delete, DYNativeSwitch.conversationSetting.on, !row.stranger, row.id.hasPrefix("conversation:") {
                do {
                    try await DYNativeIM.shared.setConversationSetting(String(row.id.dropFirst("conversation:".count)), pin: action == .pin)
                    done = true
                } catch {
                    DYLiveModel.log("DDCHGACT native-pin fail \(error) id=\(row.id.suffix(6)) fallback=web")
                }
            }
            if !done { try await DYChatOpener.change(row, action: action, web: web) }
            guard cache.accountScope == scope else { return }
            DYLiveModel.log("DDCHGACT ok action=\(action.rawValue) id=\(row.id.suffix(6))")
            if action == .delete {
                cache.unhide(row.id)
                cache.markDeleted(row.id)
                conversations.removeAll { $0.id == row.id }
                cache.snapshot.conversations = conversations
                cache.save()
                if navigation.chatID == row.id { leaveChat() }
            } else {
                var updated = row
                updated.isPinned = action == .pin
                updateConversation(updated)
                if cache.selectedChat?.id == row.id { cache.selectedChat = updated }
            }
            await readConversations()
        } catch {
            guard cache.accountScope == scope else { return }
            DYLiveModel.log("DDCHGACT fail action=\(action.rawValue) id=\(row.id.suffix(6))")
            actionError = "操作未完成，请刷新会话后重试。"
        }
    }


    private func readConversations() async {
        let account = DYMessageCache.shared.accountScope
        guard !account.isEmpty else { return }
        let outcome: DYConversationSync.Outcome
        if DYNativeChat.enabled {
            // 原生：imapi 直接拉全部会话 + 头像昵称，不等私信网页、不用往下翻
            // 一次完整同步 1~2 秒（会话多时要翻 4 页），列表页 15 秒刷一次足够；新消息由聊天页自己 2~5 秒轮询
            outcome = await DYNativeConversationSync.read(account: account, bridge: bridge, minInterval: 15)
        } else {
            guard let web = chatModel.web else { return }
            // 读取与合并都交给 DYConversationSync：后台预热和消息页用的是同一套逻辑
            outcome = await DYConversationSync.read(web: web, account: account)
        }
        guard DYMessageCache.shared.accountScope == account else { return }
        if let status = outcome.status { chatStatus = status }
        if !outcome.rows.isEmpty {
            if conversations != outcome.rows { conversations = outcome.rows }
            if let selected = cache.selectedChat,
               let row = outcome.rows.first(where: { $0.id == selected.id }), row != selected {
                cache.selectedChat = row
            }
            chatStatus = ""
            let unfollowed = unfollowedConversations
            if unfollowed != cache.unfollowedRows { cache.unfollowedRows = unfollowed }
        }
        // 列表先出来，火花随后补上，不让网页拖慢列表
        if DYNativeChat.enabled, let web = chatModel.web,
           await DYConversationSync.readStreaks(web: web, account: account),
           DYMessageCache.shared.accountScope == account {
            conversations = cache.snapshot.conversations
        }
    }

    #if DEBUG
    private static var debugSent = false
    #endif

    /// 聊天里点分享的视频 → 原生播放器
    private func openSharedVideo(_ id: String) {
        // 正在打开这条就别再开一遍；换点另一条，以后点的为准
        guard openingVideo != id else { return }
        openVideoTask?.cancel()
        openingVideo = id
        openVideoTurn += 1
        let chatID = navigation.chatID, turn = openVideoTurn
        openVideoTask = Task { @MainActor in
            // 按第几次点来认：失败后马上再点同一条，上一次收尾不能把这一次的转圈关掉
            defer { if openVideoTurn == turn { openingVideo = nil } }
            do {
                let item = try await bridge.awemeDetail(id)
                // 等的时候已经离开这条聊天，就不再弹出来
                guard !Task.isCancelled, navigation.chatID == chatID else { return }
                var items = nativeChat.sharedWorkCards
                if let i = items.firstIndex(where: { $0.id == id }) {
                    items[i] = item
                    videoPlay = DYMessagePlay(item: item, items: items, start: i)
                } else {
                    videoPlay = DYMessagePlay(item: item)
                }
                DYLiveModel.log("DDMSGVIDEO jump \(id) via=native kind=\(item.images.isEmpty ? "video" : "gallery\(item.images.count)") list=\(items.count)")
            } catch {
                DYLiveModel.log("DDMSGVIDEO detail fail \(id): \(error.localizedDescription)")
                guard !Task.isCancelled, navigation.chatID == chatID else { return }
                openingVideo = nil
                let tip = "视频暂时打不开，请稍后再试"
                videoTip = tip
                try? await Task.sleep(for: .seconds(2))
                if videoTip == tip { videoTip = nil }
            }
        }
    }

    /// 原生聊天：点下立刻进聊天、先铺本地缓存的消息再拉最新。
    /// 私信网页在后台切到这条会话（只为接上输入框发送），完全不挡界面：返回、切分类随时可点，离开就取消。
    private func openConversationNative(_ row: DYConversationRow) async {
        composerAttach?.cancel()
        cache.selectedChat = row
        chatDOMReady = true
        chatPlaceholder = nil
        navigation.openChat(row.id)
        composerAttachFailed = nil
        composer.setAccountScope(cache.accountScope)
        if !row.stranger { composer.attachNative(id: row.id) }
        composerAttach = Task { await attachComposer(row) }
        await nativeChat.open(row.id)
        markChatRead(row.id, fallbackLast: row.lastMessageID)
    }

    /// 看过的会话：先在本机清掉未读，再请官方私信模块上报已读（失败也不影响本机显示）
    private func markChatRead(_ rowID: String, fallbackLast: String?) {
        guard DYNativeChat.enabled, rowID.hasPrefix("conversation:") else { return }
        let seen = nativeChat.conversationID == String(rowID.dropFirst("conversation:".count))
            ? nativeChat.messages.last(where: { $0.serverID > 0 })?.id : nil
        let last = [seen, fallbackLast].compactMap { $0 }.max { (UInt64($0) ?? 0) < (UInt64($1) ?? 0) }
        let rows = cache.markConversationReadLocally(rowID, lastMessageID: last)
        if conversations != rows { conversations = rows }
        if DYNativeSwitch.markRead.on {
            let convID = String(rowID.dropFirst("conversation:".count))
            let lastSeen = nativeChat.conversationID == convID ? nativeChat.messages.last(where: { $0.serverID > 0 }) : nil
            let web = chatModel.web
            Task {
                do { try await DYNativeIM.shared.markRead(convID, last: lastSeen) }
                catch {
                    DYLiveModel.log("DDNATIVECHAT mark-read native fail \(error) fallback=web")
                    if let web { await DYChatOpener.reportRead(rowID, web: web) }
                }
            }
            return
        }
        guard let web = chatModel.web else { return }
        Task { await DYChatOpener.reportRead(rowID, web: web) }
    }

    /// 主私信网页一直没连上：另开一张后台私信网页代发，网页还活着时回查送达再拆
    static func detachedChatSend(_ convID: String, _ text: String) async -> DYChatSendOutcome {
        let c = try? await DYNativeIM.shared.conversation(convID)
        var recent: [DYIMMessage] = []
        if let c { recent = (try? await DYNativeIM.shared.recentMessages(c, limit: 30)) ?? [] }
        let baseline = DYIMMessageBaseline(serverIDs: Set(recent.map(\.serverID)),
                                           clientIDs: Set(recent.map(\.clientID).filter { !$0.isEmpty }))
        let since = UInt64(Date().timeIntervalSince1970 * 1000)
        var state: DYIMDelivery = .missing
        let (outcome, _) = await DYChatWebSender.send(text, conversationID: convID) {
            if let c {
                state = await DYNativeIM.shared.deliveryState(c, clientID: "", text: text, since: since,
                                                              baseline: baseline, attempts: 12)
            } else {
                try? await Task.sleep(for: .seconds(4))
            }
            return state == .delivered
        }
        switch outcome {
        case .notSent: return .failed
        case .submitted: return state == .delivered || c == nil ? .sent : .unconfirmed
        case .unconfirmed: return state == .delivered ? .sent : .unconfirmed
        }
    }

    /// 后台把私信网页切到这条会话并接上原生输入框；页面没准备好就重载一次私信页再试
    private func attachComposer(_ row: DYConversationRow) async {
        guard let web = chatModel.web, !row.stranger else { return }
        let started = Date()
        var result = await DYChatOpener.open(row, web: web)
        if case .notReady = result, !Task.isCancelled, navigation.chatID == row.id {
            let diag = (try? await web.evaluateJavaScript(#"location.pathname + ' items=' + document.querySelectorAll('[data-e2e="conversation-item"]').length + ' store=' + (window.conversationStore ? (window.conversationStore.conversationMap?.size ?? -1) : 'none') + ' ready=' + document.readyState + ' title=' + document.title.slice(0,20) + ' txt=' + (document.body?.innerText || '').length + ' scripts=' + document.scripts.length + ' vmok=' + !!window.__VMOK__ + ' pcim=' + Object.keys(window).some(k => k.startsWith('@pc-im')) + ' frozen=' + !!window.__ddFrozen + ' w=' + innerWidth + 'x' + innerHeight"#)) as? String ?? "-"
            // 私信程序为什么没起来：只记资源加载结果（地址路径、状态、大小）、cookie 名字（不含值）、页面报错
            let res = (try? await web.evaluateJavaScript(#"""
            JSON.stringify({
              res: performance.getEntriesByType('resource').filter(e => /pcim|vmok|imapi|im\/|social/.test(e.name)).slice(-25).map(e => {
                const u = new URL(e.name); return u.host.split('.')[0] + u.pathname.slice(-48) + ' s=' + (e.responseStatus ?? '?') + ' b=' + e.transferSize + ' ms=' + Math.round(e.duration);
              }),
              ck: document.cookie.split(';').map(c => c.split('=')[0].trim()).filter(Boolean).sort().join(','),
              err: (window.__ddErrs || []).slice(-8),
              ls: Object.keys(localStorage).filter(k => /im|chat|login|user/i.test(k)).slice(0, 20).join(',')
            })
            """#)) as? String ?? "-"
            DYLiveModel.log("DDNATIVECHAT webdiag \(res)")
            #if DEBUG
            // 后台私信网页长什么样：截一张存到本机 Documents。画面可能有聊天内容，只在调试包里截
            if let img = try? await web.takeSnapshot(configuration: nil), let png = img.pngData() {
                try? png.write(to: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddchatweb.png"))
            }
            #endif
            DYLiveModel.log("DDNATIVECHAT attach notReady \(diag) → reload chat page")
            web.load(URLRequest(url: URL(string: "https://www.douyin.com/chat")!))
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, navigation.chatID == row.id else { return }
            result = await DYChatOpener.open(row, web: web)
        }
        guard !Task.isCancelled, navigation.chatID == row.id else { return }
        if case .opened = result {
            composer.setAccountScope(cache.accountScope)
            await composer.refresh(web: web, id: row.id)
            #if DEBUG
            // 回归：DOUDUO_CHATSEND=<文字> → 进会话后填进原生输入框并走正常发送（同手点「发送」）
            if let t = ProcessInfo.processInfo.environment["DOUDUO_CHATSEND"], !t.isEmpty, !Self.debugSent {
                Self.debugSent = true
                try? await Task.sleep(for: .seconds(2))
                composer.edit(text: t, selection: NSRange(location: (t as NSString).length, length: 0))
                try? await Task.sleep(for: .milliseconds(300))
                await composer.perform(.send)
                DYLiveModel.log("DDNATIVECHAT debug-send done err=\(composer.error ?? "-")")
            }
            #endif
        }
        if !composer.isConnected(to: row.id) { composerAttachFailed = row.id }
        DYLiveModel.log("DDNATIVECHAT attach composer=\(composer.isConnected(to: row.id)) web=\(result) ms=\(Int(Date().timeIntervalSince(started) * 1000))")
    }

    private func openConversation(_ row: DYConversationRow) async {
        if DYNativeChat.enabled, row.id.hasPrefix("conversation:") {
            guard openingChat == nil, changingConversation == nil, !composer.working else { return }
            await openConversationNative(row)
            return
        }
        guard openingChat == nil, changingConversation == nil else {
            DYLiveModel.log("DDCHAT open skip busy opening=\(openingChat ?? "-") changing=\(changingConversation ?? "-")"); return
        }
        let started = Date()
        openingChat = row.id
        defer { openingChat = nil }
        guard !composer.working else { DYLiveModel.log("DDCHAT open skip composer-working"); return }
        guard let web = chatModel.web else {
            chatStatus = "私信页面还没准备好，请稍后再试"
            DYLiveModel.log("DDCHAT open miss no-web")
            return
        }
        // 乐观跳转：点下就进聊天界面（原生表头 + 转圈），DOM 切换在后台完成。
        chatDOMReady = false
        chatPlaceholder = snapshotKey(for: row.id, web: web).flatMap { DYChatSnapshotCache.shared.image(for: $0) }
        lastOpenUsedSnapshot = chatPlaceholder != nil
        DYLiveModel.log("DDCHAT_SNAP open id=\(row.id.suffix(6)) hit=\(chatPlaceholder != nil)")
        cache.selectedChat = row
        navigation.openChat(row.id)
        var result = await DYChatOpener.open(row, web: web)
        if case .notReady = result {
            try? await Task.sleep(for: .milliseconds(1200))
            result = await DYChatOpener.open(row, web: web)
        }
        switch result {
        case .opened:
            // 揭开前把所有「之后才会定」的布局一次定好（仍在黑底转圈后面做）：
            //   ① 原生输入框接管：隐藏网页输入框、定高度和底部留白（以前要等 1s 轮询才做 → 输入框跳）
            //   ② 顶部留白（原生表头高度）（以前默认 72，轮询后改成真实值 → 消息整体下移）
            //   ③ 等列表和输入框位置不再变
            let t1 = Date()
            composer.setAccountScope(cache.accountScope)
            await composer.refresh(web: web, id: row.id)
            _ = await DYChatWebBridge.snapshot(web, headerInset: 0)
            let settled = await DYChatOpener.settle(web)
            guard navigation.chatID == row.id else { return }
            chatDOMReady = true
            chatPlaceholder = nil
            // 第一次进这条会话（没有快照）：停稳一会儿（等头像/图片加载）就截一张，下次进来直接有画面
            Task { [weak web] in
                try? await Task.sleep(for: .milliseconds(900))
                guard let web, navigation.chatID == row.id, chatDOMReady else { return }
                await captureChatSnapshot(row.id, web: web)
            }
            DYLiveModel.log("DDCHAT open stranger=\(row.stranger) ms=\(Int(Date().timeIntervalSince(started) * 1000)) prep_ms=\(Int(Date().timeIntervalSince(t1) * 1000)) settle=\(settled.frames)f/\(settled.ms)ms composer=\(composer.isConnected(to: row.id))")
            Task { [weak web] in
                guard let web else { return }
                let shifts = await DYChatOpener.measureShifts(web)
                DYLiveModel.log("DDCHAT_SHIFT id=\(row.id.suffix(6)) after_reveal=\(shifts)")
            }
        case .notReady:
            chatStatus = "私信页面还没加载好，请稍后重试"
            DYLiveModel.log("DDCHAT open miss dom-not-ready")
            rollbackOpen()
        case .notFound:
            chatStatus = "会话位置已变化，正在刷新，请再点一次"
            DYLiveModel.log("DDCHAT open miss not-found")
            rollbackOpen()
            await readConversations()
        }
    }

    /// 打开失败退回列表（乐观跳转的反向操作），别把人留在空白的聊天页
    private func rollbackOpen() {
        chatDOMReady = true
        chatPlaceholder = nil
        navigation.closeChat()
        cache.selectedChat = nil
        restoreConversationList()
    }

    private func openSharedConversation(_ receipt: DYForwardReceipt) async {
        guard openingChat == nil else { return }
        openingChat = "forwarded-share"
        defer { openingChat = nil }
        await cache.prepare()
        guard cache.accountScope == receipt.accountScope else {
            actionError = "登录账号已变化，请在消息列表中重新选择会话。"
            return
        }
        guard !composer.working else { return }
        navigation = DYMessageNavigation()
        cache.selectedChat = nil
        for _ in 0..<80 {
            guard !Task.isCancelled, cache.accountScope == receipt.accountScope else { return }
            if let web = chatModel.web, !web.isLoading {
                await DYChatOpener.restoreList(web)
                if let row = await DYChatOpener.openForwarded(receipt.contact, web: web),
                   cache.accountScope == receipt.accountScope {
                    cache.unhide(row.id)
                    cache.selectedChat = row
                    updateConversation(row)
                    navigation.openChat(row.id)
                    // 原生聊天要主动加载消息，否则分享后进来是上一次的旧内容或空白，退出重进才有
                    if DYNativeChat.enabled, row.id.hasPrefix("conversation:") {
                        Task {
                            await nativeChat.open(row.id)
                            if navigation.chatID != row.id { nativeChat.close() }
                        }
                    }
                    return
                }
                break
            }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        }
        shareOpenFailed = true
    }

    /// 关掉聊天回列表（系统返回键、右滑返回、删除当前会话）
    private func leaveChat() {
        guard navigation.isChat else { return }
        DYLiveModel.log("DDCHAT back opening=\(openingChat ?? "-") working=\(composer.working)")
        navigation.closeChat()
        restoreConversationList()
    }

    private func restoreConversationList() {
        // Native cached rows are available immediately; web cleanup is serialized below.
        let leaving = chatDOMReady ? cache.selectedChat?.id : nil
        chatDOMReady = true
        chatPlaceholder = nil
        let wasStranger = cache.selectedChat?.stranger == true
        cache.selectedChat = nil
        chatModel.web?.endEditing(true)
        DYChatMedia.silence(chatModel.web, reason: "chat-back")
        Task {
            if let web = chatModel.web {
                // 网页切回列表之前，把刚看的聊天画面（含最新消息）截下来，下次进这条会话直接铺
                if let leaving { await captureChatSnapshot(leaving, web: web) }
                await DYChatOpener.restoreList(web, collapseStrangerPanel: wasStranger)
            }
            await readConversations()
        }
    }

    private func snapshotKey(for chatID: String, web: WKWebView) -> DYChatSnapshotCache.Key? {
        DYChatSnapshotCache.shared.key(scope: cache.accountScope, chatID: chatID, size: web.bounds.size, dark: scheme == .dark)
    }

    private func captureChatSnapshot(_ chatID: String, web: WKWebView) async {
        guard let key = snapshotKey(for: chatID, web: web) else { return }
        await DYChatSnapshotCache.shared.capture(web, key: key)
    }

    // MARK: 聊天

    /// 会话没有原生会话 id（网页陌生人面板里的行）时，才把网页聊天直接露出来
    private var showsWebChat: Bool {
        guard navigation.isChat, let row = selectedChat else { return false }
        return !row.id.hasPrefix("conversation:")
    }

    private var chatPane: some View {
        ZStack {
            Color.ddMessageChatBackground.ignoresSafeArea()
            if showsWebChat {
                DYChatWebSurface(model: chatModel, active: chatSurfaceActive)
                    .opacity(chatDOMReady ? 1 : 0)
                    .accessibilityIdentifier("douyin.messages.chat.detail")
                    .accessibilityValue(lastOpenUsedSnapshot ? "snapshot" : "fresh")
                if !chatDOMReady {
                    if let chatPlaceholder {
                        Image(uiImage: chatPlaceholder)
                            .resizable()
                            .frame(width: chatPlaceholder.size.width, height: chatPlaceholder.size.height)
                            .accessibilityIdentifier("douyin.messages.chat.snapshot")
                    } else {
                        ProgressView()
                    }
                }
            } else if let row = selectedChat {
                DYNativeChatView(model: nativeChat, row: row, topInset: 24, bottomInset: 12,
                    onVideo: { id in openSharedVideo(id) },
                    onPhoto: { urls, i in photo = DYPhotoViewerTarget(urls: urls, start: i) },
                    onPhotoData: { img in
                        if let d = img.jpegData(compressionQuality: 0.95) {
                            photo = DYPhotoViewerTarget(urls: [URL(string: "about:blank")!], start: 0, fallbacks: [d])
                        }
                    },
                    onProfile: chatProfile(row), openingVideo: openingVideo,
                    onDelete: DYNativeSwitch.deleteMessage.on ? { m in Task { await deleteNativeMessage(m) } } : nil)
                    .task { await DYEmojiStore.shared.load(bridge: bridge) }
                    // 标题后面只剩背景，消息在标题下沿淡出，头像不会叠在一起
                    .overlay(alignment: .top) { DYMessageTopFade(color: .ddMessageChatBackground, height: 24) }
            }
        }
        .safeAreaBar(edge: .bottom) { composerBar }
        .overlay(alignment: .center) {
            if let tip = videoTip {
                Text(tip).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.7)))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(selectedChat?.name ?? "")
        // 外屏的返回键在右侧栏，标题居中会悬在半空：靠左，跟「信息」标题对齐
        .toolbarRole(.editor)
        .navigationBarTitleDisplayMode(.inline)
        // 图片正在发：先别让人退出去，退出会断开输入框
        .navigationBarBackButtonHidden(composer.working)
        .toolbar {
            if let row = selectedChat {
                ToolbarItem(placement: .principal) { DYChatHeader(row: row, onProfile: chatProfile(row)) }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("聊天设置", systemImage: "ellipsis") { showChatOptions = true }
                        .accessibilityIdentifier("douyin.messages.more")
                        .popover(isPresented: $showChatOptions) {
                            if let web = chatModel.web, let id = navigation.chatID {
                                DYChatOptionsPopover(web: web, conversationID: id) { Task { await readConversations() } }
                                    .presentationCompactAdaptation(.popover)
                            }
                        }
                }
            }
        }
    }

    private func chatProfile(_ row: DYConversationRow) -> (() -> Void)? {
        guard row.kind == 1, let sec = row.sec, !sec.isEmpty else { return nil }
        return { chatAuthor = .init(name: row.name, avatar: row.avatar, secUid: sec) }
    }

    @ViewBuilder private var composerBar: some View {
        Group {
            if composer.isConnected(to: navigation.chatID) {
                DYChatComposer(model: composer, active: navigation.isChat && openingChat == nil, bridge: bridge)
            } else if let id = navigation.chatID, composerAttachFailed == id, let row = cache.selectedChat, row.id == id {
                Button("输入框没连上，点此重试", systemImage: "arrow.clockwise") {
                    composerAttachFailed = nil
                    composerAttach?.cancel()
                    composerAttach = Task { await attachComposer(row) }
                }
                .font(.footnote).buttonStyle(.glass)
                .accessibilityIdentifier("douyin.messages.composer.retry")
            } else if selectedChat?.stranger == true, !showsWebChat {
                Text("陌生人消息暂时不能在这里回复").font(.footnote).foregroundStyle(.secondary)
            } else if !showsWebChat {
                HStack(spacing: 8) { ProgressView(); Text("输入框连接中…").font(.footnote).foregroundStyle(.secondary) }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityIdentifier("douyin.messages.composer.connecting")
            }
        }
        .padding(.leading, 20).padding(.trailing, 12).padding(.bottom, 8)   // 两边跟头像对齐
        // 消息在输入框上沿淡出，到胶囊中段收完；再往下只剩背景，不透出内容
        .background {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color.ddMessageChatBackground.opacity(0), .ddMessageChatBackground], startPoint: .top, endPoint: .bottom)
                    .frame(height: 36)
                Color.ddMessageChatBackground
            }
            .padding(.top, -10)
            .ignoresSafeArea(edges: [.bottom, .horizontal])
            .allowsHitTesting(false)
        }
    }

    /// 陌生人聚合项展开后，进第一屏里第一个真实会话（没有则停在陌生人列表，也能返回）
    /// 主列表：普通会话 + 陌生人聚合项。陌生人二级面板（StrangerConversationList）里的行不算主列表
    static let conversationsJS = #"""
    (() => {
      const accountScope = window.__ddAccountScope || '';
      const inStranger = e => !!e.closest('[class*="StrangerConversationList"]');
      const badgeOf = e => {
        const b = e.querySelector('[class*="UnReadCount"].semi-badge, [class*="digitsNumber"], [class*="badge-count"]');
        if (b && b.textContent.trim()) return b.textContent.trim();
        return e.querySelector('[class*="UnReadCount"], [class*="badge-dot"]') ? '•' : '';
      };
      const convOf = e => {
        const k = Object.keys(e).find(k => k.startsWith('__reactFiber'));
        let f = k ? e[k] : null;
        for (let i = 0; f && i < 6; i++, f = f.return) if (f.memoizedProps?.conversation) return f.memoizedProps.conversation;
        return null;
      };
      const normal = [...document.querySelectorAll('[data-e2e="conversation-item"]')].filter(e => !inStranger(e));
      const box = document.querySelector('[class*="conversationStrangerBoxwrapper"]');
      const rows = normal.map((e, i) => [e, i, false]).concat(box ? [[box, 0, true]] : []);
      const extracted = rows.map(([e, idx, stranger]) => {
        const txt = s => e.querySelector(s)?.textContent?.trim() || '';
        const name = stranger
          ? (txt('[class*="StrangerBoxtitle"]') || '陌生人消息')
          : (txt('[class="conversationConversationItemtitle"]') || e.innerText.split('\n')[0].trim());
        const avatar = e.querySelector('img')?.src || null;
        const preview = txt('[class*="HinttextBox"]') || txt('[class*="StrangerBoxdesc"]') || txt('[class*="ConversationItemDescleft"]');
        const time = txt('[class*="timeStr"]') || txt('[class*="TimeStr"]');
        const c = stranger ? null : convOf(e);
        const lastMessage = c?.lastVisibleMessage || c?.lastMessage;
        const created = Number(c?.lastVisibleMessage?.createdAt || c?.lastMessage?.createdAt);
        const messageID = lastMessage?.serverId || lastMessage?.clientId || lastMessage?.id;
        const lastMessageID = messageID == null ? null : String(messageID);
        const lastMessageTime = Number.isFinite(created) && created > 0 ? (created > 1e11 ? created / 1000 : created) : null;
        const id = stranger ? 'stranger-aggregate' : typeof c?.id === 'string' && c.id ? 'conversation:' + c.id : name + '|' + (avatar || '') + '|' + stranger;
        const flame = e.querySelector('[class*="commonStreakstreakContainer"]');
        const streak = flame ? {text:flame.textContent.trim(),icon:flame.querySelector('img')?.src || null} : null;
        return { id, name, avatar, preview, time, badge: badgeOf(e), index: String(idx), stranger, streak, lastMessageTime, lastMessageID,
                 isPinned: String(e.className || '').includes('isStickOnTop'),
                 kind: c ? Number(c.type) : null, sec: c?.toParticipantSecUserId || null };
      }).filter(x => x.name);
      let state = window.__ddConversationDelta;
      if (!state || state.scope !== accountScope) state = window.__ddConversationDelta = {
        scope: accountScope, baseline: new Map(), sequence: 0, nonce: Date.now() + '-' + Math.random(), pending: null
      };
      const pending = new Map(state.baseline), changed = [];
      for (const row of extracted) {
        const fingerprint = JSON.stringify(row);
        if (state.baseline.get(row.id) !== fingerprint) changed.push(row);
        pending.set(row.id, fingerprint);
      }
      const revision = state.nonce + ':' + (++state.sequence);
      state.pending = {revision, rows: pending};
      return JSON.stringify({items: changed, revision, visible: extracted.length});
    })()
    """#

    /// 只有原生层成功合并后才推进差异基线；异常、换账号、乱序ACK不能吞掉更新。
    static let conversationsAckJS = #"""
    const state = window.__ddConversationDelta;
    if (!state?.pending || state.pending.revision !== revision) return false;
    state.baseline = state.pending.rows; state.pending = null;
    return true;
    """#

    struct ConversationDelta: Decodable {
        let items: [DYConversationRow]
        let revision: String
        let visible: Int
    }

    private static var contactFriends: [DYFriend] {
        DYPeopleCache.shared.contacts
            .filter { $0.kind == 1 && !($0.secUid ?? "").isEmpty }
            .prefix(20)
            .map { DYFriend(name: $0.name, avatar: $0.avatar, secUid: $0.secUid ?? "") }
    }

    private func loadRoot() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let t0 = Date()
        let cache = DYMessageCache.shared
        await cache.prepare()
        let tPrep = Int(Date().timeIntervalSince(t0) * 1000)
        // 先还原本地数据，不清空列表、不挡着等网络；随后只合并增量。
        counts = cache.snapshot.counts
        friends = DYPeopleCache.shared.hasFriendsSnapshot ? DYPeopleCache.shared.friends : cache.snapshot.friends
        // 没有朋友快照时先拿最近联系人顶上：晚到再插进来，整张列表会往下跳一截
        if friends.isEmpty { friends = Self.contactFriends }
        if conversations != cache.snapshot.conversations {
            conversations = cache.snapshot.conversations.sorted(by: DYConversationRow.byTimeDesc)
        }
        recent = cache.page(700)?.items ?? []
        // 进信息页的首屏成本：缓存直出花多久
        DYLiveModel.log("DDMSGROOT cached_ms=\(Int(Date().timeIntervalSince(t0) * 1000)) prepare_ms=\(tPrep) chats=\(conversations.count) recent=\(recent.count)")
        #if DEBUG
        if DYMessageFixture.enabled { return }
        #endif
        DYLiveModel.log("DDMSGCACHE restore root=\(recent.count) chats=\(conversations.count) friends=\(friends.count)")
        if let groups = try? await bridge.noticeCounts() {
            counts = cache.applyReadMask(Dictionary(groups.map { ($0.group, $0.count) }, uniquingKeysWith: { a, _ in a }))
            cache.snapshot.counts = counts
        }
        do {
            recent = try await cache.refresh(700, bridge: bridge).items
            error = nil
        } catch {
            if recent.isEmpty { self.error = error.localizedDescription }
        }
        if !DYPeopleCache.shared.hasFriendsSnapshot {
            // 朋友没有增量游标：整份只取一次并落盘，之后进消息页不再重拉。
            let fetched = (try? await bridge.followingUsers().items) ?? []
            if !fetched.isEmpty {
                DYPeopleCache.shared.mergeFriends(fetched, scope: cache.accountScope, complete: true)
                friends = DYPeopleCache.shared.friends
                cache.snapshot.friends = friends
            }
        } else if friends != DYPeopleCache.shared.friends {
            friends = DYPeopleCache.shared.friends
        }
        if friends.isEmpty {
            // familiar/atlist 有时整份空返回（换号后实测一直 0）：先用分享面板的最近联系人顶上，不落盘成朋友快照
            friends = Self.contactFriends
            DYLiveModel.log("DDMSGFRIENDS atlist=empty fallbackContacts=\(friends.count)")
        }
        cache.save()
    }

    /// Use the same native author screen as the recommendation feed.
    private func openFriend(_ f: DYFriend) {
        guard !f.secUid.isEmpty else { return }
        chatAuthor = .init(name: f.name, avatar: f.avatar, secUid: f.secUid)
    }

    /// 聊天网页里点了某人的头像/昵称（sec_uid）：用已知的会话/朋友资料补名字和头像，打开原生作者主页
    private func openUser(sec: String) {
        guard !sec.isEmpty, chatAuthor?.secUid != sec else { return }
        let row = (conversations + cache.strangerRows + cache.unfollowedRows).first { $0.sec == sec }
        let friend = friends.first { $0.secUid == sec }
        chatAuthor = .init(name: row?.name ?? friend?.name ?? "", avatar: row?.avatar ?? friend?.avatar, secUid: sec)
        DYLiveModel.log("DDMSGUSER open native author sec=\(sec.prefix(12)) known=\(row != nil || friend != nil)")
    }
}
