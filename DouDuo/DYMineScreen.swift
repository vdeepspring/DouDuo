// 我的（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 我的

struct DYMineScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dyMineVisible) private var mineVisible
    let bridge: DouyinBridge
    let onLogin: () -> Void
    let onAuthor: (DYAweme) -> Void
    /// 嵌在信息页里（跟信息共用右侧栏）：不画自己的返回键、不做左缘返回
    var embedded = false
    /// 底部 Tab 里的「我的」：右上角的设置
    var onSettings: (() -> Void)?
    /// 内存缓存：「我的」被重建（切 Tab / 经典模式底栏切换）时直接用上次的资料和列表，先出画面再后台刷新。
    /// 换账号时清空（accountChanged）。
    @MainActor static var cachedUser: DYUser?
    @MainActor static var cachedModels: [DYListKind: DYPagedModel] = [:]
    @MainActor static var cachedKind: DYListKind = .post
    @State private var user: DYUser? = DYMineScreen.cachedUser
    @State private var userErr: String?
    @State private var kind: DYListKind = DYMineScreen.cachedKind
    @State private var models: [DYListKind: DYPagedModel] = DYMineScreen.cachedModels
    @State private var likeResyncTask: Task<Void, Never>?
    @State private var open: DYListTarget?
    @State private var relations: DYRelationsTarget?
    @State private var manageMsg: String?
    @State private var confirmClearHistory = false
    @State private var clearingHistory = false
    /// App 内登录页（DYAppLoginScreen）：只在点「去登录」或添加账号时打开，不自动弹
    @State private var showLogin = false
    @State private var showAccounts = false
    @ObservedObject private var accountStore = DYAccountStore.shared
    /// 发布作品：开抖音创作者中心的上传页（DYUploadScreen），关掉后刷新作品列表
    @State private var showUpload = false
    /// 批量管理（作品 / 喜欢 / 收藏）：多选后删除、改可见范围、取消喜欢 / 收藏、放进收藏夹
    @State private var managing = false
    @State private var picked: Set<String> = []
    @State private var batchBusy = false
    @State private var confirmBatch: DYMineBatch?
    @State private var moveTarget: [String]?
    /// 「收藏」下的分类（网页版同款：收藏夹 / 视频 / 音乐 / 合集 / 短剧）
    @State private var collectSub: DYCollectSub = .video
    /// 下拉刷新时通知收藏夹 / 音乐 / 合集 / 短剧重拉
    @State private var libraryReload = 0
    @State private var scroll = DYMineScroll()
    @State private var position = ScrollPosition()
    /// 滚动页可见高度，系统给的值已经去掉标题和底栏
    @State private var viewport: CGFloat = 0

    var body: some View {
        NavigationStack {
            content
                // 左缘右滑返回（和左上「返回」同条件：经典模式下「我的」是底部 Tab，没有上一层）
                .dyEdgeBack(enabled: !embedded) { dismiss() }
                .navigationTitle(embedded ? "我的" : user?.name ?? "我的")
                // 跟信息页一样：大标题和设置按钮同一行；外屏按钮由系统放进右侧栏
                .toolbarTitleDisplayMode(embedded ? .inlineLarge : .inline)
                // 收起的小标题固定靠左：默认是放得下就居中，按钮一增减标题就左右跳
                .toolbarRole(embedded ? .editor : .automatic)
                .toolbar {
                    if !embedded {
                        ToolbarItem(placement: .navigation) { Button("返回", systemImage: "chevron.backward") { dismiss() } }
                    }
                    listAction
                    if user != nil {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("发布作品", systemImage: "plus") { showUpload = true }
                                .accessibilityIdentifier("douyin.mine.upload")
                        }
                    }
                    if let onSettings {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("设置", systemImage: "gearshape", action: onSettings)
                                .accessibilityIdentifier("douyin.settings")
                        }
                    }
                    // 嵌在信息页（简洁 / 极简）时「账号」在右侧栏，顶栏不放，免得跟返回键挤在一起
                    if !embedded {
                        ToolbarItem(placement: .primaryAction) {
                            Button("账号", systemImage: "person.2.circle") { showAccounts = true }
                                .accessibilityIdentifier("douyin.mine.accounts.toolbar")
                        }
                    }
                }
        }
        .onReceive(NotificationCenter.default.publisher(for: .dyOpenAccounts)) { _ in if embedded { showAccounts = true } }
        .sheet(isPresented: $showAccounts) {
            DYAccountsScreen(onChanged: { Task { await accountChanged() } },
                             onAddAccount: {
                                 // 添加账号：先把当前账号存好并退出本机登录态，再弹登录页
                                 Task {
                                     await DYAccountStore.shared.signOut()
                                     await accountChanged(showLoginAfter: true)
                                 }
                             })
        }

    }

    /// 切换 / 退出 / 添加账号后：签名页重载，清空当前页面数据，重新读资料
    private func accountChanged(showLoginAfter: Bool = false) async {
        cancelLikeResync()
        DYLikeSyncCenter.shared.reset(reason: "accountChanged")
        user = nil; userErr = nil; models = [:]
        managing = false; picked = []; manageMsg = nil
        Self.cachedUser = nil; Self.cachedModels = [:]
        bridge.reload()
        onLogin()   // 外层刷新推荐流
        try? await Task.sleep(for: .seconds(2))
        await loadSelf()
        if showLoginAfter { try? await Task.sleep(for: .milliseconds(400)); showLogin = true }
    }

    private func loadSelf() async {
        #if DEBUG
        // UI 测试：假的已登录资料，用来检查「我的」页头布局（不读真账号）
        if ProcessInfo.processInfo.environment["DOUDUO_SELF_FIXTURE"] == "1" {
            user = DYUser(name: "测试账号", avatar: nil, signature: "这是一段测试用的个人简介，用来检查页头布局。",
                          secUid: "fixture", uid: "1", followers: 1280, following: 96, likes: 35600, works: 42,
                          ip: "IP属地：广东", cover: ProcessInfo.processInfo.environment["DOUDUO_SELF_COVER"])
            userErr = nil
            if user != nil { models = [:]; ensure(kind) }
            return
        }
        #endif
        let previous = user
        let session = await DYLoginState.sessionValue()
        do {
            let u = try await bridge.selfProfile()
            // 读资料期间换了账号：这份是上一个人的，不能显示也不能存，accountChanged 会重新读
            guard await DYLoginState.sessionValue() == session else { return }
            user = u; userErr = nil
            Self.cachedUser = u
            // 作品 / 喜欢列表按 sec_uid 拉：以刚读到的当前账号为准
            bridge.selfSecCache = u.secUid
            await DYAccountStore.shared.remember(u, session: session)   // 登录过的账号存起来，之后可直接切换
        } catch {
            // 有缓存资料时网络抖一下不顶掉页面
            if user == nil { userErr = error.localizedDescription }
            DYLiveModel.log("DDMINE self err " + error.localizedDescription)
        }
        // 同一账号再进来：列表沿用缓存（不清空、不重拉），只有换了账号才重建
        if let u = user, previous?.secUid != u.secUid {
            cancelLikeResync()
            // 首次读到资料（previous 为空）不算换号：此前在推荐流点的赞还等着同步，不能清
            if previous != nil { DYLikeSyncCenter.shared.reset(reason: "secUidChanged") }
            models = [:]; Self.cachedModels = [:]; ensure(kind)
        } else if user != nil, models.isEmpty {
            models = [:]; Self.cachedModels = [:]; ensure(kind)
        }
    }

    /// 当前这一栏能做的事：批量管理 / 清空历史，没有可做的就不出现。
    @ToolbarContentBuilder private var listAction: some ToolbarContent {
        if batchable || (user != nil && kind == .history) {
            ToolbarItem(placement: .topBarTrailing) {
                Button(kind == .history ? "清空历史" : managing ? "完成" : "管理",
                       systemImage: kind == .history ? "trash" : managing ? "checkmark" : "checklist") {
                    if kind == .history { confirmClearHistory = true; return }
                    if !managing { manageMsg = nil }
                    managing.toggle(); picked = []
                }
                .disabled(kind == .history && clearingHistory)
                .accessibilityIdentifier(kind == .history ? "douyin.mine.history.clear" : managing ? "douyin.mine.batch.done" : "douyin.mine.batch")
            }
        }
    }

    /// 作品 / 私密作品 / 喜欢 / 收藏的视频可以多选
    private var batchable: Bool { user != nil && kind.supportsBatch && !(kind == .collect && collectSub != .video) }

    private var kindTabs: some View {
        HStack(spacing: 16) {
            ForEach(DYListKind.allCases) { k in
                Button { kind = k } label: {
                    VStack(spacing: 4) {
                        Text(k.title).font(.subheadline.weight(kind == k ? .semibold : .regular))
                            .foregroundStyle(Color.primary.opacity(kind == k ? 1 : 0.6))
                            .fixedSize()
                        Capsule().fill(Color.primary).frame(width: 18, height: 2.5).opacity(kind == k ? 1 : 0)
                    }
                    .padding(.vertical, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.mine.\(k.rawValue)")
            }
        }
        .padding(.vertical, -8)   // 点按区加高，不撑高这一行
    }

    /// 系统大标题的左边距：页面内容跟「我的」标题左边对齐，跟信息页一致
    static let titleInset: CGFloat = 20

    /// 资料、标签、作品一起滚；标签栏滚到顶停住
    private var content: some View {
        ScrollView {
            LazyVStack(spacing: 0, pinnedViews: .sectionHeaders) {
                header
                    .padding(.horizontal, Self.titleInset).padding(.vertical, 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scroll.headerHeight = $0 }
                Section { list } header: { listHeader }
            }
            // 列表再短也够标签栏停在顶上，换栏时不会弹回半截
            .frame(minHeight: user == nil ? nil : viewport + scroll.headerHeight, alignment: .top)
        }
        .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, h in viewport = h }
        .scrollPosition($position)
        .modifier(DYMineTopEdge(scroll: scroll))
        .swipeActionsContainer()
        .refreshable { await pullRefresh() }
        .onScrollGeometryChange(for: [CGFloat].self) { [$0.contentOffset.y, $0.contentInsets.top] } action: { _, v in
            scroll.topInset = v[1]
            scroll.offset = v[0] + v[1]
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if managing, batchable, let m = models[kind] { batchBar(m) }
        }
        .background(alignment: .top) { DYSelfProfileBackdrop(cover: user?.cover, scroll: scroll) }
        .background(Color.ddBackground.ignoresSafeArea())
        .task {
            #if DEBUG
            // UI-only entry fixture: a real public work, never a fake account list.
            if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_ENTRY"] == "mine",
               let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id) {
                open = DYListTarget(title: "评论布局回归", items: [item], start: 0, model: nil)
                return
            }
            #endif
            #if DEBUG
            accountStore.seedFakeAccountsIfNeeded()
            #endif
            DYLiveModel.log("DDMINE appear cachedUser=\(user != nil) lists=\(models.count)")
            await loadSelf()
        }
        .sheet(isPresented: $showLogin, onDismiss: {
            // 网页登录组件把登录态写进共享 cookie：签名页重载后再读一次资料
            bridge.reload()
            Task { try? await Task.sleep(for: .seconds(2)); await loadSelf() }
            onLogin()
        }) {
            DYAppLoginScreen()
        }
        .onAppear {
            ensure(kind)
            reconcileLikesIfVisible()
        }
        .onDisappear { cancelLikeResync() }
        .onChange(of: mineVisible) { _, visible in
            if visible { reconcileLikesIfVisible() } else { cancelLikeResync() }
        }
        .onChange(of: kind) { _, k in
            manageMsg = nil; managing = false; picked = []; Self.cachedKind = k; ensure(k)
            // 标签栏停在顶上时换栏：新的一栏从头看，标签栏不动
            if scroll.pinned { position.scrollTo(y: scroll.headerHeight) }
            reconcileLikesIfVisible()
        }
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { _ in reconcileLikesIfVisible() }
        .onChange(of: open?.id) { _, opened in
            if opened == nil { reconcileLikesIfVisible() }
        }
        .confirmationDialog(confirmBatch?.title ?? "", isPresented: Binding(get: { confirmBatch != nil }, set: { if !$0 { confirmBatch = nil } }),
                            titleVisibility: .visible) {
            if let b = confirmBatch {
                Button(b.button, role: b.destructive ? .destructive : nil) { Task { await runBatch(b) } }
                    .accessibilityIdentifier("douyin.mine.batch.confirm")
            }
            Button("取消", role: .cancel) {}
        } message: { Text(confirmBatch?.message ?? "") }
        .sheet(item: Binding(get: { moveTarget.map { DYMoveRequest(ids: $0) } }, set: { moveTarget = $0?.ids })) { req in
            DYCollectsFolderPicker(bridge: bridge, ids: req.ids) { msg in
                manageMsg = msg; managing = false; picked = []
            }
        }

        .alert("清空观看历史？", isPresented: $confirmClearHistory) {
            Button("清空", role: .destructive) { Task { await clearHistory() } }
            Button("取消", role: .cancel) {}
        } message: { Text("清空后找不回来。") }
        .fullScreenCover(item: $open) { t in
            DYListPlayer(bridge: bridge, title: t.title, playback: t.playback,
                         loadMore: t.model.map { m in { await m.loadMore() } }, onAuthor: onAuthor, presentsAuthor: true)
        }
        .fullScreenCover(item: $relations) { t in
            DYRelationsScreen(bridge: bridge, kind: t.kind, uid: t.user.uid, secUid: t.user.secUid, manageFollowers: true)
        }
        .fullScreenCover(isPresented: $showUpload, onDismiss: {
            // 发完回来：作品数和「作品」栏重拉（抖音转码审核要一会儿，刚发的可能稍后才出现）
            Task {
                await refreshProfile()
                models[.post] = nil; Self.cachedModels[.post] = nil
                if kind == .post { ensure(.post) }
            }
        }) {
            DYUploadScreen()
        }
    }

    private var listHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 放不下（窄栏、系统字调大）就横向滑，不挤出左右边距
            ViewThatFits(in: .horizontal) {
                kindTabs.padding(.horizontal, Self.titleInset)
                ScrollView(.horizontal, showsIndicators: false) { kindTabs.padding(.horizontal, Self.titleInset) }
            }
            .padding(.vertical, 8)
            if kind == .collect && !managing {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(DYCollectSub.allCases) { c in
                            Button { collectSub = c } label: {
                                Text(c.title).font(.caption.weight(collectSub == c ? .semibold : .regular))
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    .background(Capsule().fill(Color.primary.opacity(collectSub == c ? 0.16 : 0.06)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("douyin.mine.collect.\(c.rawValue)")
                        }
                    }
                    .padding(.horizontal, Self.titleInset)
                }
                .padding(.bottom, 8)
            }
            if let manageMsg {
                Text(manageMsg).font(.dyNote).foregroundStyle(.orange).lineLimit(2)
                    .padding(.horizontal, Self.titleInset).padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { DYMinePinnedBackground(scroll: scroll) }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { scroll.tabsY = $0 }
    }

    @ViewBuilder private var list: some View {
        if kind == .collect && collectSub != .video {
            Group {
                switch collectSub {
                case .folders: DYCollectsFoldersScreen(bridge: bridge, reload: libraryReload, onAuthor: onAuthor)
                case .music: DYCollectedMusicScreen(bridge: bridge, reload: libraryReload)
                case .mix: DYCollectedMixesScreen(bridge: bridge, reload: libraryReload, onAuthor: onAuthor)
                case .series: DYCollectedMixesScreen(bridge: bridge, reload: libraryReload, onAuthor: onAuthor, series: true)
                case .video: EmptyView()
                }
            }
            .id(collectSub)
        } else if let m = models[kind] {
            DYMineList(model: m, showsPlayCount: kind.isWorks,
                       removeTitle: kind == .later ? "移出稍后再看" : nil,
                       onRemove: kind == .later ? { a in Task { await removeLater(a, from: m) } } : nil,
                       selection: managing && kind.supportsBatch ? $picked : nil) { i in
                open = DYListTarget(title: kind.title, items: m.items, start: i, model: m)
            }
            .id(kind)
        }
    }

    /// 下拉刷新：资料（粉丝 / 获赞 / 作品数）和当前这一栏一起重拉
    /// 其它栏的缓存作废，切过去时再拉新的。拉不到就保留原内容。
    private func pullRefresh() async {
        guard user != nil, let m = models[kind] else { await loadSelf(); return }
        libraryReload += 1
        DYLiveModel.log("DDMINE pull-refresh kind=\(kind.rawValue)")
        if kind == .like { cancelLikeResync() }
        async let profile: Void = refreshProfile()
        await m.refresh(explicit: true)
        // 换回第一页后，不在列表里的勾选一起去掉
        picked.formIntersection(m.items.map(\.id))
        await profile
        let current = kind
        for k in models.keys where k != current { models[k] = nil }
        Self.cachedModels = models
    }

    private func cancelLikeResync() {
        likeResyncTask?.cancel()
        likeResyncTask = nil
    }

    private func applyLikeProjection() {
        guard let m = models[.like], m.hasLoadedFirstPage else { return }
        let projected = DYLikeSyncCenter.shared.project(items: m.items)
        let sameIDs = m.items.count == projected.count && zip(m.items, projected).allSatisfy {
            $0.id == $1.id && $0.userDigged == $1.userDigged
        }
        if !sameIDs { m.items = projected }
    }

    private func reconcileLikesIfVisible() {
        guard let m = models[.like] else { return }
        applyLikeProjection()
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1" { return }
        #endif
        guard mineVisible, kind == .like, open == nil, m.hasLoadedFirstPage, !m.loading else { return }
        let sync = DYLikeSyncCenter.shared
        let stale = sync.lastSyncedAt.map { Date().timeIntervalSince($0) > 15 } ?? true
        guard sync.state.needsLikePageSync || sync.hasPendingAdds || stale else { return }
        startLikesPageSync(m, delayFirst: false)
    }

    private func startLikesPageSync(_ m: DYPagedModel, delayFirst: Bool) {
        cancelLikeResync()
        likeResyncTask = Task {
            if delayFirst {
                try? await Task.sleep(for: .seconds(2.5))
            } else {
                await m.refresh(explicit: false)
                guard !Task.isCancelled, mineVisible, kind == .like, open == nil, DYLikeSyncCenter.shared.hasPendingAdds else { return }
                try? await Task.sleep(for: .seconds(2.5))
            }
            guard !Task.isCancelled, mineVisible, kind == .like, open == nil,
                  DYLikeSyncCenter.shared.hasPendingAdds, !m.loading else { return }
            await m.refresh(explicit: false)
        }
    }

    private func refreshProfile() async {
        if let u = try? await bridge.selfProfile() {
            user = u; userErr = nil
            Self.cachedUser = u
        }
    }

    /// 移出稍后再看。抖音确认了才从列表里拿掉。
    private func removeLater(_ a: DYAweme, from m: DYPagedModel) async {
        do {
            switch try await bridge.removeWatchLater(a.id) {
            case .ok: m.items.removeAll { $0.id == a.id }; manageMsg = nil
            case .notLoggedIn: manageMsg = "抖音未登录"
            case .failed(let why): manageMsg = "没移出去：" + why
            }
        } catch { manageMsg = "没移出去：" + error.localizedDescription }
    }

    /// 清空观看历史。成功后重新拉一遍，以抖音那边为准。
    private func clearHistory() async {
        guard !clearingHistory else { return }
        clearingHistory = true
        defer { clearingHistory = false }
        do {
            switch try await bridge.clearHistory() {
            case .ok:
                manageMsg = nil
                if let m = models[.history] { m.reset(); await m.loadMore() }
            case .notLoggedIn: manageMsg = "抖音未登录"
            case .failed(let why): manageMsg = "没清掉：" + why
            }
        } catch { manageMsg = "没清掉：" + error.localizedDescription }
    }

    /// 批量管理底栏：按当前栏给能做的操作
    private func batchBar(_ m: DYPagedModel) -> some View {
        let ids = m.items.filter { picked.contains($0.id) }.map(\.id)
        return HStack(spacing: 12) {
            Text("已选 \(ids.count)").font(.footnote).foregroundStyle(.secondary).fixedSize()
            Button("全选") { picked = Set(m.items.map(\.id)) }
                .buttonStyle(.plain).disabled(batchBusy)
                .accessibilityIdentifier("douyin.mine.batch.all")
            Spacer(minLength: 0)
            Group {
            switch kind {
            case .post, .secret:
                Menu {
                    ForEach([DYWorkAction.makePublic, .friendsOnly, .makePrivate], id: \.rawValue) { a in
                        Button(a.title) { confirmBatch = .works(a, ids) }
                    }
                } label: { Label("可见范围", systemImage: "eye") }
                    .accessibilityIdentifier("douyin.mine.batch.visibility")
                Button("删除", systemImage: "trash", role: .destructive) { confirmBatch = .works(.delete, ids) }
                    .accessibilityIdentifier("douyin.mine.batch.delete")
            case .like:
                Button("取消喜欢", systemImage: "heart.slash", role: .destructive) { confirmBatch = .unlike(ids) }
                    .accessibilityIdentifier("douyin.mine.batch.unlike")
            case .collect:
                Button("放进收藏夹", systemImage: "folder.badge.plus") { moveTarget = ids }
                    .accessibilityIdentifier("douyin.mine.batch.move")
                Button("取消收藏", systemImage: "star.slash", role: .destructive) { confirmBatch = .uncollect(ids) }
                    .accessibilityIdentifier("douyin.mine.batch.uncollect")
            default: EmptyView()
            }
            }
            .buttonStyle(.bordered)
            .disabled(ids.isEmpty || batchBusy)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, Self.titleInset)
        .overlay { if batchBusy { ProgressView() } }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(.bar)
    }

    /// 执行批量操作：抖音确认了才从列表里拿掉；部分失败的留着并说明
    private func runBatch(_ b: DYMineBatch) async {
        guard !batchBusy, let m = models[kind] else { return }
        // 等结果时可能已经切到别的栏：提示和勾选只写回发起的那一栏
        let started = kind
        batchBusy = true
        defer { batchBusy = false }
        let chosen = m.items.filter { b.ids.contains($0.id) }
        do {
            let r: DYBatchResult
            switch b {
            case .works(let a, let ids): r = try await bridge.manageMyWorks(ids, action: a)
            case .unlike: r = try await bridge.cancelLikes(chosen)
            case .uncollect: r = try await bridge.cancelCollects(chosen)
            }
            switch r.result {
            case .ok:
                let done = Set(b.ids).subtracting(r.failedIDs)
                if b.removesFromList { m.items.removeAll { done.contains($0.id) } }
                if case .unlike = b {
                    for id in done { DYLikeSyncCenter.shared.record(id: id, item: nil, liked: false) }
                }
                if kind == started {
                    manageMsg = r.failedIDs.isEmpty ? "\(b.button)完成（\(done.count) 条）" : "\(done.count) 条成功，\(r.failedIDs.count) 条没处理掉"
                    picked = Set(r.failedIDs)
                    if r.failedIDs.isEmpty { managing = false }
                }
                if case .works(let a, _) = b {
                    await refreshProfile()
                    // 改了可见范围：作品 ⇄ 私密作品 两栏都可能变，另一栏下次进来重拉
                    if a != .delete {
                        m.items.removeAll { done.contains($0.id) && ((started == .secret) != (a == .makePrivate)) }
                        for other in [DYListKind.post, .secret] where other != started { models[other] = nil; Self.cachedModels[other] = nil }
                        ensure(kind)
                    }
                }
            case .notLoggedIn: if kind == started { manageMsg = "抖音未登录" }
            case .failed(let why): if kind == started { manageMsg = "\(b.button)失败：" + why }
            }
        } catch { if kind == started { manageMsg = "\(b.button)失败：" + error.localizedDescription } }
    }

    private func ensure(_ k: DYListKind) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_ENTRY"] == "mine" { return }
        if ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1" {
            guard models[k] == nil else { return }
            // 夹具：每拉一次第一页记一笔，UI 测试据此确认下拉刷新真的重拉了
            let model = DYPagedModel { cur in
                DYLiveModel.log("DDMINE fixture fetch cursor=\(cur)")
                // DOUDUO_GRID_PAGES=N：分 N 页、每页一份，用来看整页滚动、翻页和标签栏停顶
                let pages = Int(ProcessInfo.processInfo.environment["DOUDUO_GRID_PAGES"] ?? "") ?? 1
                let page = Int(cur) ?? 0
                let items = DYFeedModel.hashtagFixtures.map { a -> DYAweme in
                    guard page > 0, let data = try? JSONEncoder().encode(a),
                          var o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return a }
                    o["id"] = a.id + "-\(page)"
                    return (try? JSONSerialization.data(withJSONObject: o)).flatMap { try? JSONDecoder().decode(DYAweme.self, from: $0) } ?? a
                }
                return (items: items, cursor: String(page + 1), hasMore: page + 1 < pages)
            }
            models[k] = model
            Task { await model.loadMore() }
            return
        }
        #endif
        guard models[k] == nil else { return }
        let reconcileLike: ((_ reqCursor: String, _ server: DYPagedModel.PagePayload, _ existing: DYPagedModel.PagePayload, _ explicit: Bool) -> DYPagedModel.PagePayload)? = k == .like ? { reqCursor, server, existing, explicit in
            if reqCursor == "0" {
                return DYLikeSyncCenter.shared.reconcileFirstPage(server: server, existing: existing, explicit: explicit)
            }
            return (DYLikeSyncCenter.shared.filterPageItems(server.items), server.cursor, server.hasMore)
        } : nil
        let m = DYPagedModel(fetch: { [bridge] cur in
            let r = try await bridge.myList(k, cursor: cur)
            // 诊断：「我的」作品封面不显示——看接口给没给封面地址、是什么样的地址
            let noCover = r.items.filter { ($0.cover ?? "").isEmpty }.count
            let sample = r.items.first?.cover ?? "-"
            DYLiveModel.log("DDMINE list=\(k.rawValue) n=\(r.items.count) noCover=\(noCover) sample=\(sample)")
            return r
        }, reconcile: reconcileLike)
        models[k] = m
        Self.cachedModels[k] = m
        Task {
            await m.loadMore()
            if k == .like, mineVisible, kind == .like, open == nil, DYLikeSyncCenter.shared.hasPendingAdds {
                startLikesPageSync(m, delayFirst: true)
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        if let u = user {
            DYUserHeader(user: u,
                         onFollowing: { relations = DYRelationsTarget(kind: .following, user: u) },
                         onFollowers: { relations = DYRelationsTarget(kind: .followers, user: u) },
                         onAccounts: { showAccounts = true })
        } else if let e = userErr {
            VStack(spacing: 12) {
                Text(e.contains("未登录") ? "还没登录抖音" : e).foregroundStyle(Color.primary.opacity(0.8)).font(.subheadline)
                Button("去登录") { showLogin = true }.buttonStyle(.borderedProminent).tint(.pink)
                    .accessibilityIdentifier("douyin.mine.login")
                // 切到的账号登录已失效时，名字旁的切换入口不在，没有这个就切不回别的账号
                if !accountStore.accounts.isEmpty {
                    Button("切换账号") { showAccounts = true }.font(.subheadline)
                        .accessibilityIdentifier("douyin.mine.accounts")
                }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else {
            ProgressView().tint(.primary).frame(height: 80)
        }
    }
}

private struct DYMineList: View {
    @ObservedObject var model: DYPagedModel
    var showsPlayCount = false
    var removeTitle: String? = nil
    var onRemove: ((DYAweme) -> Void)? = nil
    var selection: Binding<Set<String>>? = nil
    let onOpen: (Int) -> Void
    var body: some View {
        DYGrid(items: model.items, hasMore: model.hasMore, loading: model.loading, error: model.error,
               onLoadMore: { Task { await model.loadMore() } }, onOpen: onOpen, showsPlayCount: showsPlayCount,
               removeTitle: removeTitle, onRemove: onRemove, selection: selection, inline: true)
    }
}

/// 「我的」页滚动状态。单独放一个对象：滚动时只重画封面和标签栏底色，不重算整页
@Observable @MainActor
final class DYMineScroll {
    @ObservationIgnored var headerHeight: CGFloat = 0
    /// 标签栏此刻离屏幕顶的距离
    @ObservationIgnored var tabsY: CGFloat = 0 { didSet { update() } }
    /// 顶部安全区：标题滚走后会变小，停顶位置跟着它变
    @ObservationIgnored var topInset: CGFloat = 0 { didSet { update() } }
    /// 从静止位置算起滚了多少，下拉为负
    var offset: CGFloat = 0
    /// 标签栏已经停在顶上
    private(set) var pinned = false
    private func update() {
        let now = headerHeight > 0 && tabsY <= topInset + 1
        if now != pinned { pinned = now }
    }
}

/// 标签栏停在顶上时垫页面底色，连标题那一条一起垫住，作品从下面过不会透出来
private struct DYMinePinnedBackground: View {
    let scroll: DYMineScroll
    var body: some View {
        if scroll.pinned { Color.ddBackground.padding(.top, -200) }
    }
}

/// 没停顶时资料从标题下面过，用系统的渐隐；停顶后底色由标签栏垫，关掉系统那层，中间不留分割线
private struct DYMineTopEdge: ViewModifier {
    let scroll: DYMineScroll
    func body(content: Content) -> some View {
        content
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollEdgeEffectHidden(scroll.pinned, for: .top)
    }
}

/// 「我的」页顶部封面。没有 URL、URL 无效或图片失败时不画这层，页面仍是原来的黑底。
struct DYSelfProfileBackdrop: View {
    let cover: String?
    let scroll: DYMineScroll
    private static let height: CGFloat = 260

    private var url: URL? {
        guard let cover, !cover.isEmpty, let url = URL(string: cover),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
        return url
    }

    var body: some View {
        if let url {
            // 铺满整块屏幕，伸到右侧系统栏底下；跟着页面往上走，下拉时放大补住顶上。
            // 宽度写死为容器宽度：scaledToFill 会按图片比例撑开，clipped 只裁到撑开后的框
            GeometryReader { geo in
                let pull = max(0, -scroll.offset)
                CachedAsyncImage(url: url, thumbnailMaxPixel: 1600) { image in
                    image.resizable().scaledToFill()
                        .frame(width: geo.size.width, height: Self.height + pull)
                        .clipped()
                        .overlay {
                            LinearGradient(
                                colors: [.ddBackground.opacity(0.88), .ddBackground.opacity(0.72), .ddBackground],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                } placeholder: {
                    Color.clear
                }
                // 标签栏停住前淡完：停顶后标签栏只垫到右侧栏左边，封面还在的话会露出一条硬边
                .opacity(scroll.pinned ? 0 : 1 - min(1, max(0, scroll.offset) / max(1, scroll.headerHeight)))
                .frame(width: geo.size.width, height: Self.height + pull)
                .offset(y: -max(0, scroll.offset))
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

struct DYUserHeader: View {
    let user: DYUser
    /// 「关注 / 粉丝」数字可点（传了回调才显示为按钮）；不传保持纯展示，作者页不受影响
    var onFollowing: (() -> Void)? = nil
    var onFollowers: (() -> Void)? = nil
    /// 自己的主页：名字旁加下箭头，点开账号管理（同官方 App）
    var onAccounts: (() -> Void)? = nil
    /// 资料还没拉回来：头像、名字用手上已有的，统计和简介画成骨架（占位尺寸同真实资料，回来时不跳）
    var pending = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                CachedAsyncImage(url: user.avatar.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                    placeholder: { Color.primary.opacity(0.1) }
                    .frame(width: 72, height: 72).clipShape(Circle())
                VStack(alignment: .leading, spacing: 4) {
                    if let onAccounts {
                        Button(action: onAccounts) {
                            HStack(spacing: 8) {
                                Text(user.name).font(.title3.weight(.semibold)).foregroundStyle(Color.primary)
                                Image(systemName: "chevron.down")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Color.primary.opacity(0.6))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(user.name)，切换账号")
                        .accessibilityIdentifier("douyin.mine.accounts")
                    } else {
                        Text(user.name).font(.title3.weight(.semibold)).foregroundStyle(Color.primary)
                    }
                    if let ip = user.ip, !ip.isEmpty {
                        Text(ip).font(.caption).foregroundStyle(Color.primary.opacity(0.55))
                    }
                }
            }
            // 窄栏（内屏右侧 1/3 作者栏）放不下一行时先收间距，再拆两行；数字和字不许断行
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { likesFollowing; followersWorks }
                HStack(spacing: 12) { likesFollowing; followersWorks }
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) { likesFollowing }
                    HStack(spacing: 12) { followersWorks }
                }
            }
            .redacted(reason: pending ? .placeholder : [])
            if !user.signature.isEmpty {
                Text(user.signature).font(.footnote).foregroundStyle(Color.primary.opacity(0.75)).lineLimit(3)
                    .redacted(reason: pending ? .placeholder : [])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 资料没回来前的占位：名字 / 头像是真的，数字和一行简介只用来撑出骨架尺寸
    static func placeholder(for author: DYAweme.Author) -> DYUser {
        DYUser(name: author.name, avatar: author.avatar, signature: "简介加载中，占一行的位置",
               secUid: author.secUid ?? "", uid: author.uid ?? "",
               followers: 8888, following: 88, likes: 8888, works: 88, ip: nil, cover: nil)
    }
    @ViewBuilder private var likesFollowing: some View {
        stat(user.likes, "获赞")
        statTap(user.following, "关注", onFollowing, "douyin.header.following")
    }
    @ViewBuilder private var followersWorks: some View {
        statTap(user.followers, "粉丝", onFollowers, "douyin.header.followers")
        stat(user.works, "作品")
    }
    private func stat(_ n: Int, _ t: String) -> some View {
        HStack(spacing: 4) {
            Text(DYFormat.count(n)).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
            Text(t).font(.caption).foregroundStyle(Color.primary.opacity(0.6))
        }
        .fixedSize()
    }
    @ViewBuilder
    private func statTap(_ n: Int, _ t: String, _ act: (() -> Void)?, _ id: String) -> some View {
        if let act {
            Button(action: act) {
                stat(n, t).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(id)
        } else {
            // Read-only author statistics use the same colors as interactive
            // account statistics; a disabled Button would dim only these two.
            stat(n, t).accessibilityIdentifier(id)
        }
    }
}
