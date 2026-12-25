// 通知页：互动、粉丝、系统（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

// MARK: - 通知（互动 / 粉丝 / 系统）

struct DYNoticeCenterScreen: View {
    let bridge: DouyinBridge
    let counts: [Int: Int]
    let onWeb: (URL) -> Void
    let onViewedGroup: (Int) -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var route: DYMsgRoute = .interactive
    @State private var landed = false

    private func unread(_ r: DYMsgRoute) -> Int { r.readGroups.reduce(0) { $0 + (counts[$1] ?? 0) } }

    var body: some View {
        DYNoticeListScreen(bridge: bridge, route: route, onWeb: onWeb, onViewedGroup: onViewedGroup)
            .id(route)
            .safeAreaBar(edge: .top) {
                Picker("通知类型", selection: $route) {
                    ForEach(DYMsgRoute.allCases, id: \.self) { r in
                        Text(unread(r) > 0 ? "\(r.title) \(unread(r))" : r.title).tag(r)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16).padding(.bottom, 8)
                .accessibilityIdentifier("douyin.notice.segments")
                // 首页把标签栏定成深色，去过首页再回来，这条栏里的内容会一直留在深色：白字叠在浅底上看不清
                .environment(\.colorScheme, scheme)
            }
            .navigationTitle("通知")
            .navigationBarTitleDisplayMode(.inline)
            // 互动没有未读、别的有：直接停在有未读的那一段。只在刚进来时挑，切走标签再回来不改用户选的
            .onAppear {
                guard !landed else { return }
                landed = true
                if unread(route) == 0, let r = DYMsgRoute.allCases.first(where: { unread($0) > 0 }) { route = r }
            }
    }
}

struct DYNoticeListScreen: View {
    let bridge: DouyinBridge
    let route: DYMsgRoute
    let onWeb: (URL) -> Void
    let onViewedGroup: (Int) -> Void
    let isActive: Bool
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var emojiStore = DYEmojiStore.shared

    @State private var group: DYNoticeGroup
    @State private var items: [DYNotice] = []
    @State private var maxTime = 0
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var author: DYAweme.Author?
    @State private var player: DYMessagePlay?
    @State private var opening = false
    @State private var loadGen = 0
    /// 刷新完成的次数：刷新后条数没变，底部转圈也要能再触发一次
    @State private var refreshes = 0
    @State private var moreFailed = false
    @State private var loadedGroup: DYNoticeGroup?
    @State private var activationGeneration = 0
    /// 长评论展开
    @State private var expanded: Set<String> = []
    @State private var truncated: Set<String> = []
    /// 直接回复评论
    @State private var replying: DYNotice?
    @State private var replyDraft = ""
    @State private var replySending = false
    @State private var replyErr: String?
    @State private var showRelogin = false
    @State private var replied: Set<String> = []
    /// 点赞名单（赞通知「等 N 人」）
    @State private var diggList: String?
    @State private var approved: Set<String> = []
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?
    @FocusState private var replyFocused: Bool
    init(bridge: DouyinBridge, route: DYMsgRoute, onWeb: @escaping (URL) -> Void, onViewedGroup: @escaping (Int) -> Void,
         isActive: Bool = true) {
        self.bridge = bridge
        self.route = route
        self.onWeb = onWeb
        self.onViewedGroup = onViewedGroup
        self.isActive = isActive
        let group = route.filters.first ?? .all
        _group = State(initialValue: group)
        let cached = DYMessageCache.shared.page(group.requestGroup)
        _items = State(initialValue: cached?.items ?? [])
        _maxTime = State(initialValue: cached?.maxTime ?? 0)
        _hasMore = State(initialValue: cached?.hasMore ?? true)
    }

    var body: some View {
        list.frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            if route.filters.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("筛选", systemImage: "line.3.horizontal.decrease") {
                        Picker("筛选", selection: $group) {
                            ForEach(route.filters) { g in
                                Text(route.filterTitle(g)).tag(g)
                                    .accessibilityIdentifier("douyin.notice.filter.\(g.rawValue)")
                            }
                        }
                    }
                    .accessibilityIdentifier("douyin.notice.filter")
                }
            }
        }
        .overlay { if opening { ProgressView() } }
        .dyReloginSheet(isPresented: $showRelogin, bridge: bridge) { ok in
            replyErr = ok ? "已核验账号资料；评论权限未确认，草稿已保留，请勿连续重发" : "未完成账号核验；原登录和草稿未自动清理"
        }

        .foregroundStyle(Color.primary)
        .task(id: "\(group.rawValue):\(isActive)") {
            guard isActive else { return }
            // 进哪个分类就记下它对应的服务端分组，退出时一起标已读（评论+赞同属互动）
            (route.readGroups + group.extraReadGroups).forEach { onViewedGroup($0) }
            if loadedGroup != group {
                let requested = group
                await reload(reset: true)
                if !Task.isCancelled { loadedGroup = requested }
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_READ_AUDIT"] == "1", let values = try? await bridge.noticeCounts() {
                DYLiveModel.log("DDREADAUDIT inside-category " + values.map { "\($0.group)=\($0.count)" }.joined(separator: ","))
            }
            #endif
        }
        .task(id: isActive) { if isActive { await emojiStore.load(bridge: bridge) } }
        .onChange(of: isActive) { _, active in
            activationGeneration += 1
            if !active { replyFocused = false }
        }
        .fullScreenCover(item: $author) { a in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: a)
            }
            .presentationBackground(Color.ddBackground)
        }
        .sheet(item: Binding(get: { diggList.map { DYMoveRequest(ids: [$0]) } }, set: { diggList = $0?.ids.first })) { r in
            DYDiggUsersScreen(bridge: bridge, awemeID: r.ids[0]) { a in diggList = nil; author = a }
        }
        .fullScreenCover(item: $player) { p in
            DYListPlayer(bridge: bridge, title: p.item.desc.isEmpty ? "视频" : p.item.desc, items: [p.item], start: 0,
                         onAuthor: { author = $0.author }, commentFocus: p.focus, hardStopOnDismiss: true)
        }
        .safeAreaInset(edge: .bottom) { if replying != nil { replyBar } }
        .overlay(alignment: .bottom) {
            if let t = toast {
                Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.7)))
                    .padding(.bottom, replying == nil ? 40 : 120)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: 直接回复评论

    private var replyBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let n = replying {
                HStack(spacing: 8) {
                    Text("回复 @\(n.name.isEmpty ? "抖音用户" : n.name)").font(.caption).foregroundStyle(Color.primary.opacity(0.6)).lineLimit(1)
                    Spacer()
                    Button { closeReply() } label: { Image(systemName: "xmark.circle.fill").font(.caption) }
                        .buttonStyle(.plain).foregroundStyle(Color.primary.opacity(0.6))
                        .accessibilityIdentifier("douyin.notice.reply.cancel")
                }
            }
            if replyErr == DYCommentPanel.waitSignText {
                DYSignWaitHint(bridge: bridge, color: .red).accessibilityIdentifier("douyin.notice.reply.err")
                    .onReceive(bridge.$signReady) { ok in
                        guard ok else { return }
                        replyErr = DYCommentPanel.signDoneText
                        Task { @MainActor in try? await Task.sleep(for: .seconds(3)); if replyErr == DYCommentPanel.signDoneText { replyErr = nil } }
                    }
            } else if let e = replyErr {
                Text(e).font(.dyNote).foregroundStyle(e == DYCommentPanel.signDoneText ? .green : .red).accessibilityIdentifier("douyin.notice.reply.err")
            }
            HStack(spacing: 8) {
                TextField("回复评论…", text: $replyDraft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($replyFocused)
                    .onChange(of: replyFocused) { _, on in if on { DYCommentTiming.composeBegan() } }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Capsule().fill(Color.primary.opacity(0.1)))
                    .accessibilityIdentifier("douyin.notice.reply.input")
                if replyFocused {
                    Button { replyFocused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").font(.body)
                    }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.7))
                    .accessibilityLabel("收起键盘")
                }
                let empty = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button { Task { await sendReply() } } label: {
                    if replySending { ProgressView().controlSize(.small).tint(.primary) }
                    else { Image(systemName: "paperplane.fill").font(.headline) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(empty ? Color.primary.opacity(0.35) : Color.primary)
                .disabled(empty || replySending)
                .accessibilityIdentifier("douyin.notice.reply.send")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.ultraThinMaterial)

    }

    private func startReply(_ n: DYNotice) {
        // 有视频和评论 id 的，一律打开那条视频的评论区并进入「回复 @它」，用评论区同一套发送。
        if n.commentFocus != nil {
            DYLiveModel.log("DDNOTICEREPLY via=comment-panel")
            Task { await open(n, reply: true) }
            return
        }
        if replying?.id != n.id { replyDraft = "" }
        replying = n; replyErr = nil
        replyFocused = true
    }

    private func closeReply() {
        replying = nil; replyDraft = ""; replyErr = nil; replyFocused = false
    }

    private func sendReply() async {
        guard let n = replying, let aweme = n.awemeID, let cid = n.cid else { return }
        let text = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !replySending else { return }
        guard bridge.signReady else {
            replyErr = DYCommentPanel.waitSignText
            DYLiveModel.log("DDSIGN reply-blocked waiting")
            Task { await bridge.prepareSigning() }
            return
        }
        replySending = true
        defer { replySending = false }
        do {
            // 一级评论：reply_id = 它；楼中楼：reply_id = 一级评论、reply_to_reply_id = 这条（网页同款）
            let thread = n.threadParent ?? cid
            let sent = try await bridge.publishComment(aweme, text: text, replyID: thread,
                                                       replyToReplyID: n.threadParent == nil ? nil : cid)
            replied.insert(n.id)
            closeReply()
            showToast("已发出，正在核对评论区…")
            // 抖音回了成功也可能看不到（挂错楼 / 被折叠）：回头真去那条评论的回复里找，找不到就照实说
            let visible = await bridge.replyIsVisible(aweme, thread: thread, id: sent.id)
            DYLiveModel.log("DDNOTICEREPLY visible=\(visible.map { $0 ? "yes" : "no" } ?? "unknown") thread=\(thread) id=\(sent.id)")
            switch visible {
            case true?: showToast("已回复，评论区可见")
            case false?:
                replied.remove(n.id)
                replyErr = "抖音收下了，但这条回复在评论区里找不到（可能被折叠或仅自己可见）。可以点视频进评论区核对。"
                replying = n
            case nil: showToast("已发出，评论区暂时核对不了")
            }
        } catch is DYLoginExpired {
            // 回复框和草稿留着：重新登录后再点一次发送
            replyErr = "抖音拦下了这次回复（需要验证或暂时受限）；登录和草稿已保留，请选择恢复方式"
            replyFocused = false
            DYRelogin.start { showRelogin = true }
        } catch let e as DYCommentUnconfirmed {
            replyErr = e.message + "，草稿已保留，勿连续重发"
        } catch {
            replyErr = "发送失败：\(error.localizedDescription)"
        }
    }

    private func showToast(_ s: String) {
        toast = s
        toastTask?.cancel()
        toastTask = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            toast = nil
        }
    }

    /// 互动「全部」走 700 分组，要剔掉关注和系统类；推荐没拿到分组号时同样借 700，只留推荐类
    private var visibleItems: [DYNotice] {
        if group.filtersLocally { return items.filter { DYNoticeKind.recommend.contains($0.type) } }
        guard route == .interactive, group == .all else { return items }
        return items.filter(DYNoticeKind.isInteractive)
    }

    @ViewBuilder
    private var list: some View {
        if let error, items.isEmpty {
            ContentUnavailableView {
                Label("通知加载失败", systemImage: "exclamationmark.triangle")
            } description: { Text(error) } actions: {
                Button("重试") { Task { await reload(reset: true) } }
            }
        } else if items.isEmpty && loading {
            ProgressView()
        } else if visibleItems.isEmpty && !hasMore {
            ContentUnavailableView("暂无通知", systemImage: "bell.slash")
        } else {
            List {
                ForEach(visibleItems) { n in
                    VStack(alignment: .leading, spacing: 0) {
                        Button { Task { await open(n) } } label: { row(n) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier(n.isComment ? "douyin.notice.comment" : (n.awemeID == nil ? "douyin.notice.author" : "douyin.notice.video"))
                            .accessibilityValue(n.hasRead ? "已读" : "未读")
                        if n.isComment { commentActions(n) }
                        if n.isFollowRequest { followRequestActions(n) }
                        if (n.diggCount ?? 0) > 1, let aid = n.awemeID, !aid.isEmpty {
                            Button { diggList = aid } label: {
                                Label("查看全部 \(n.diggCount ?? 0) 个赞", systemImage: "person.2")
                                    .font(.caption).padding(.leading, 56).padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("douyin.notice.digglist")
                        }
                    }
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 54 }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("删除", systemImage: "trash") { Task { await deleteNotice(n) } }.tint(.red)
                            .accessibilityIdentifier("douyin.notice.delete")
                    }
                    .contextMenu {
                        Button("删除这条通知", systemImage: "trash", role: .destructive) { Task { await deleteNotice(n) } }
                    }
                }
                if hasMore {
                    // id 跟条数走：加载完一页后转圈仍在屏幕上也会重新触发下一页
                    if moreFailed {
                        Button("没加载出来，点此重试") { Task { await reload(reset: false) } }
                            .font(.footnote)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .listRowSeparator(.hidden)
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .listRowSeparator(.hidden)
                            .id("\(items.count)-\(refreshes)")
                            .onAppear { Task { await reload(reset: false) } }
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { await reload(reset: true) }
        }
    }

    /// 互动消息里这个人和我的关系：通知自带 from_user 的 follow/follower_status；没有时退回私信查过的缓存
    private func noticeRelation(_ n: DYNotice) -> (followsMe: Bool, label: DYRelationLabel?) {
        let sec = n.author?.secUid ?? ""
        let f = n.author?.follow ?? (sec.isEmpty ? nil : DYMessageCache.shared.follow[sec])
        let fr = n.author?.follower ?? (sec.isEmpty ? nil : DYMessageCache.shared.follower[sec])
        let label = DYRelationLabel.from(follow: f, follower: fr)
        return ((fr ?? 0) > 0 || f == 2, label == .mutual ? label : nil)
    }

    private func row(_ n: DYNotice) -> some View {
        let rel = noticeRelation(n)
        return HStack(alignment: .top, spacing: 12) {
            ZStack(alignment: .topTrailing) {
                CachedAsyncImage(url: n.avatar.flatMap(URL.init(string:))) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Color.primary.opacity(0.08)
                }
                .frame(width: 44, height: 44)
                .clipShape(Circle())
                .overlay(alignment: .bottomTrailing) { if rel.followsMe { DYFollowingHeart().offset(x: 3, y: 3) } }
                if !n.hasRead {
                    Circle().fill(Color.red).frame(width: 8, height: 8).offset(x: 2, y: -2)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(n.name.isEmpty ? "抖音用户" : n.name)
                        .font(.dyListName).lineLimit(1)
                    if let label = rel.label { DYRelationTag(label: label) }
                }
                if n.isComment || n.isMention {
                    Text(n.action).font(.dyNote).foregroundStyle(Color.primary.opacity(0.5))
                    commentText(n)
                    if let q = n.quote, !q.isEmpty {
                        HStack(spacing: 8) {
                            Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 2)
                            emojiStore.rich(q).font(.dyNote).foregroundStyle(Color.primary.opacity(0.5)).lineLimit(2)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    emojiStore.rich(n.detail.isEmpty ? n.action : "\(n.action) · \(n.detail)")
                        .font(.footnote).foregroundStyle(Color.primary.opacity(0.75)).lineLimit(2)
                }
                // 评论配图：最多显示 3 张缩略图
                if let imgs = n.images, !imgs.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(imgs.prefix(3)), id: \.self) { s in
                            CachedAsyncImage(url: URL(string: s)) { img in img.resizable().scaledToFill() } placeholder: { Color.primary.opacity(0.06) }
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    .padding(.top, 2)
                    .accessibilityIdentifier("douyin.notice.commentImages")
                }
                Text(DYFormat.time(n.time)).font(.dyMeta).foregroundStyle(Color.primary.opacity(0.45))
            }
            Spacer(minLength: 8)
            if let c = n.cover, let u = URL(string: c) {
                CachedAsyncImage(url: u) { img in img.resizable().scaledToFill() } placeholder: { Color.primary.opacity(0.06) }
                    .frame(width: 44, height: 58)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    /// 评论正文：默认 3 行，超出才出「展开」
    private func commentText(_ n: DYNotice) -> some View {
        let open = expanded.contains(n.id)
        var detail = n.detail
        #if DEBUG
        // 验收用：把评论正文拉长，检查「展开」只在超过 3 行时出现
        if ProcessInfo.processInfo.environment["DOUDUO_LONGNOTICE"] == "1" { detail = String(repeating: detail + "。", count: 5) }
        #endif
        let text = emojiStore.rich(detail).font(.subheadline)
        return text
            .foregroundStyle(Color.primary.opacity(0.92))
            .lineLimit(open ? nil : 3)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                // 量完整高度和 3 行高度，比较是否被截断
                ZStack {
                    text.fixedSize(horizontal: false, vertical: true).hidden()
                        .background(GeometryReader { full in
                            text.lineLimit(3).fixedSize(horizontal: false, vertical: true).hidden()
                                .background(GeometryReader { cut in
                                    Color.clear.onAppear { markTruncated(n.id, full.size.height > cut.size.height + 1) }
                                        .onChange(of: full.size.height) { _, h in markTruncated(n.id, h > cut.size.height + 1) }
                                })
                        })
                }
                .hidden()
            }
    }

    private func markTruncated(_ id: String, _ isCut: Bool) {
        if isCut { if !truncated.contains(id) { truncated.insert(id) } }
        else if truncated.contains(id) { truncated.remove(id) }
    }

    /// 删除一条通知：抖音确认了才从列表和缓存里拿掉
    private func deleteNotice(_ n: DYNotice) async {
        do {
            switch try await bridge.deleteNotice(n.id) {
            case .ok:
                items.removeAll { $0.id == n.id }
                let g = group.requestGroup
                if var page = DYMessageCache.shared.page(g) { page.items.removeAll { $0.id == n.id }; DYMessageCache.shared.store(page, group: g) }
                showToast("已删除")
            case .notLoggedIn: showToast("抖音未登录")
            case .failed(let why): showToast("没删掉：" + why)
            }
        } catch { showToast("没删掉：" + error.localizedDescription) }
    }

    /// 关注请求（私密账号）：通过 / 拒绝（拒绝 = notice/del action_type 1）
    private func followRequestActions(_ n: DYNotice) -> some View {
        HStack(spacing: 12) {
            if approved.contains(n.id) {
                Text("已通过").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("通过") {
                    Task {
                        guard let uid = n.author?.uid, !uid.isEmpty else { showToast("拿不到对方 id"); return }
                        do {
                            switch try await bridge.approveFollowRequest(uid: uid) {
                            case .ok: approved.insert(n.id); showToast("已通过关注请求")
                            case .notLoggedIn: showToast("抖音未登录")
                            case .failed(let why): showToast("没通过：" + why)
                            }
                        } catch { showToast("没通过：" + error.localizedDescription) }
                    }
                }
                .buttonStyle(.borderedProminent).tint(.pink)
                .accessibilityIdentifier("douyin.notice.approve")
                Button("拒绝") {
                    Task {
                        do {
                            switch try await bridge.deleteNotice(n.id, rejectFollowRequest: true) {
                            case .ok: items.removeAll { $0.id == n.id }; showToast("已拒绝")
                            case .notLoggedIn: showToast("抖音未登录")
                            case .failed(let why): showToast("没拒绝：" + why)
                            }
                        } catch { showToast("没拒绝：" + error.localizedDescription) }
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("douyin.notice.reject")
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.leading, 56).padding(.bottom, 8)
    }

    /// 评论下方：展开/收起 + 回复
    private func commentActions(_ n: DYNotice) -> some View {
        HStack(spacing: 16) {
            if truncated.contains(n.id) {
                let open = expanded.contains(n.id)
                Button {
                    withAnimation(.snappy) { if open { expanded.remove(n.id) } else { expanded.insert(n.id) } }
                } label: {
                    Label(open ? "收起" : "展开", systemImage: open ? "chevron.up" : "chevron.down")
                        .labelStyle(.titleAndIcon)
                        .padding(.vertical, 8).padding(.trailing, 8)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("douyin.notice.expand")
            }
            Button { startReply(n) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrowshape.turn.up.left")
                    Text(replied.contains(n.id) ? "已回复" : "回复")
                }
                    .padding(.vertical, 8).padding(.trailing, 8)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("douyin.notice.reply")
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.medium))
        .foregroundStyle(Color.primary.opacity(0.7))
        .padding(.leading, 56)
        // 按钮自己带了上下 10pt 点按区，外边距相应收一点，整行视觉间距比原来宽松但不至于空
        .padding(.top, 0)
        .padding(.bottom, 4)
    }

    private func reload(reset: Bool) async {
        guard isActive else { return }
        if !reset && (!hasMore || loading) { return }
        loadGen += 1
        let gen = loadGen
        let requestedGroup = group.requestGroup
        let cache = DYMessageCache.shared
        loading = true
        moreFailed = false
        defer {
            if gen == loadGen {
                loading = false
                if reset { refreshes += 1 }
            }
        }
        if reset {
            let cached = cache.page(requestedGroup)
            items = cached?.items ?? []
            maxTime = cached?.maxTime ?? 0
            hasMore = cached?.hasMore ?? true
            error = nil
        }
        do {
            let page: DYCachedNoticePage
            if reset {
                page = try await cache.refresh(requestedGroup, bridge: bridge)
            } else {
                // 游标落在已加载区间里时（旧缓存 / 首拉多页），整页都是重复的：继续往后翻，直到拿到新条目
                let seen = Set(items.map(\.id))
                var cursor = maxTime
                var added: [DYNotice] = []
                var more = true
                for _ in 0..<8 {
                    let next = try await bridge.notices(group: requestedGroup, maxTime: cursor)
                    added += next.items.filter { !seen.contains($0.id) && !added.map(\.id).contains($0.id) }
                    more = next.hasMore && !next.items.isEmpty && next.maxTime != cursor
                    cursor = next.maxTime
                    if !added.isEmpty || !more { break }
                }
                page = DYCachedNoticePage(items: items + added, maxTime: cursor, hasMore: more)
                cache.store(page, group: requestedGroup)
                DYLiveModel.log("DDNOTICE more group=\(requestedGroup) added=\(added.count) more=\(more)")
            }
            guard gen == loadGen, !Task.isCancelled else { return }
            // 翻了好几页都没有新的，别一直自动翻，留给用户点
            if !reset, page.hasMore, page.items.count == items.count { moreFailed = true }
            items = page.items
            maxTime = page.maxTime
            hasMore = page.hasMore
            error = nil
            DYLiveModel.log("DDNOTICE group=\(requestedGroup) n=\(items.count) read=deferred-until-exit")
        } catch {
            guard gen == loadGen, !Task.isCancelled else { return }
            if items.isEmpty { self.error = error.localizedDescription }
            else if !reset { moreFailed = true }
            DYLiveModel.log("DDNOTICE error \(error.localizedDescription)")
        }
    }

    private func open(_ n: DYNotice, reply: Bool = false) async {
        guard isActive else { return }
        let generation = activationGeneration
        if n.type == 33, let a = n.author {
            author = a
            return
        }
        guard let id = n.awemeID, !id.isEmpty, id != "0" else {
            if let a = n.author { author = a }
            return
        }
        guard !opening else { return }
        opening = true
        defer { opening = false }
        do {
            let item = try await bridge.awemeDetail(id)
            guard generation == activationGeneration else { return }
            // 评论通知：进视频直接打开评论区并定位到这条评论
            var focus = n.commentFocus
            focus?.startReply = reply
            player = DYMessagePlay(item: item, focus: focus)
        } catch {
            DYLiveModel.log("DDNOTICE open fail \(id): \(error.localizedDescription)")
            if generation == activationGeneration { showToast("视频打不开，可能已删除") }
        }
    }
}
