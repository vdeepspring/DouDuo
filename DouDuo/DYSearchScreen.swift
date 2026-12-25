// 搜索页（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 搜索

struct DYSearchScreen: View {
    let bridge: DouyinBridge
    let onAuthor: (DYAweme) -> Void
    private let onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var state: DYSearchSession
    @State private var open: DYListTarget?

    init(bridge: DouyinBridge, onAuthor: @escaping (DYAweme) -> Void, initialQuery: String = "",
         session: DYSearchSession? = nil, onClose: (() -> Void)? = nil) {
        self.bridge = bridge
        self.onAuthor = onAuthor
        self.onClose = onClose
        _state = State(initialValue: session ?? DYSearchSession(query: initialQuery))
    }

    @FocusState private var focused: Bool
    @Environment(\.dySearchInSplitPane) private var edgeIsSplitDivider
    @Environment(\.dyOpenLiveRoom) private var openLiveRoom
    @AppStorage("douyin_search_history_v1") private var historyRaw = ""

    private var history: [String] { historyRaw.split(separator: "\n").map(String.init) }
    /// 搜索历史默认只露 6 条，多了点「展开」
    @State private var historyExpanded = false
    private static let historyFold = 6

    var body: some View {
        NavigationStack {
            searchContent
                .modifier(DYSearchBackToolbar(onBack: { if let onClose { onClose() } else { dismiss() } }))
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        }
        // 左缘右滑返回；Duo 内屏左右分栏时搜索在右半屏，左缘是分界线，不挂
        .dyEdgeBack(enabled: !edgeIsSplitDivider) { if let onClose { onClose() } else { dismiss() } }
    }

    private var searchContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color.primary.opacity(0.6))
                        .fixedSize().accessibilityHidden(true)
                    TextField("", text: $state.keyword, prompt: Text(state.hint ?? "搜索视频").foregroundStyle(Color.primary.opacity(0.45)))
                        .foregroundStyle(Color.primary)
                        .focused($focused)
                        .submitLabel(.search)
                        .onSubmit { submit() }
                        .accessibilityIdentifier("douyin.search.field")
                    if !state.keyword.isEmpty {
                        Button { state.keyword = ""; state.lastRun = ""; state.model = nil; focused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Color.primary.opacity(0.5))
                        }
                        .accessibilityLabel("清空搜索")
                        .accessibilityIdentifier("douyin.search.clear")
                        .fixedSize()
                    }
                }
                .padding(.horizontal, 12).frame(height: 38)
                .background(Capsule().fill(Color.primary.opacity(0.12)))
                Button("搜索") { submit() }.foregroundStyle(Color.primary).font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("douyin.search.submit")
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16).padding(.bottom, 12)

            if state.model != nil {
                resultsSection
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !state.suggestions.isEmpty && !state.keyword.isEmpty {
                            ForEach(state.suggestions) { s in
                                Button { state.keyword = s.word; run(s.word) } label: {
                                    HStack {
                                        Image(systemName: "magnifyingglass").foregroundStyle(Color.primary.opacity(0.45))
                                        Text(s.word).foregroundStyle(Color.primary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 16).padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        } else if !history.isEmpty {
                            HStack {
                                Text("搜索历史").font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                                Spacer()
                                if history.count > Self.historyFold {
                                    Button {
                                        withAnimation(.snappy(duration: 0.2)) { historyExpanded.toggle() }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(historyExpanded ? "收起" : "展开")
                                            Image(systemName: historyExpanded ? "chevron.up" : "chevron.down")
                                                .imageScale(.small)
                                        }
                                    }
                                    .font(.caption).foregroundStyle(Color.primary.opacity(0.6))
                                    .accessibilityIdentifier("douyin.search.history.expand")
                                    Text("·").font(.caption).foregroundStyle(Color.primary.opacity(0.3))
                                }
                                Button("清空") { historyRaw = ""; historyExpanded = false }.font(.caption).foregroundStyle(Color.primary.opacity(0.6))
                            }
                            .padding(16)
                            FlowTags(tags: historyExpanded ? history : Array(history.prefix(Self.historyFold))) { w in state.keyword = w; run(w) }
                                .padding(.horizontal, 16)
                        }
                        if !state.hot.isEmpty && (state.suggestions.isEmpty || state.keyword.isEmpty) {
                            hotSection
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(Color.ddBackground.ignoresSafeArea())
        .task {
            // 按点搜索时那条视频猜要搜的词（抖音给这条视频的相关搜索第一个），只放进搜索框当暗字
            guard state.hint == nil, state.initialQuery.isEmpty, let item = state.context else { return }
            let words = await bridge.relatedSearch(for: item)
            guard !Task.isCancelled, let first = words.first else { return }
            state.hint = first
            DYLiveModel.log("DDSEARCHHINT \(item.id.suffix(6)) n=\(words.count)")
        }
        .task {
            guard state.hot.isEmpty else { return }
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_SEARCH_FIXTURE"] == "1" {
                state.hot = [DYHot(word: "开放之门：深圳", hot: 0, pos: nil),
                             DYHot(word: "手工敲虾到底有多好吃", hot: 11_103_000, pos: 1),
                             DYHot(word: "课本里的逍遥游有画面了", hot: 10_098_000, pos: 2),
                             DYHot(word: "解锁 APEC 限定寻宝路线", hot: 9_440_000, pos: 3),
                             DYHot(word: "油价下调 加满一箱油少花约26元", hot: 9_293_000, pos: 4)]
                return
            }
            #endif
            let result = await bridge.hotSearch()
            guard !Task.isCancelled else { return }
            state.hot = result
        }
        .onAppear {
            guard !state.initialized else { return }
            state.initialized = true
            if !state.initialQuery.isEmpty {
                run(state.initialQuery)
            } else { focused = true }
            #if DEBUG
            if let w = ProcessInfo.processInfo.environment["DOUDUO_SEARCHKW"] { run(w) }
            else if ProcessInfo.processInfo.environment["DOUDUO_SEARCHCAT"] == "1" { run("猫") }
            #endif
        }
        .task(id: state.keyword) {
            let value = state.keyword
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // 一步删空和点 × 一样：结果收掉，回到搜索历史和热搜
                state.suggestions = []; state.model = nil; state.lastRun = ""; return
            }
            guard value != state.lastRun || state.model == nil else { return }
            state.model = nil
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_SEARCH_FIXTURE"] == "1" { return }
            #endif
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            let result = await bridge.suggest(value)
            guard !Task.isCancelled else { return }
            state.suggestions = result
        }
        .fullScreenCover(item: $open, onDismiss: { state.presentsVideo = false }) { t in
            DYListPlayer(bridge: bridge, title: t.title, playback: t.playback,
                         loadMore: t.model.map { m in { await m.loadMore() } }, onAuthor: onAuthor, presentsAuthor: true)
        }
    }

    private var tabs: [DYSearchTab] {
        openLiveRoom == nil ? [.general, .video, .user] : DYSearchTab.allCases
    }

    /// 搜索结果：分类标签 + 细分词 + 当前分类的列表（官方同款排布）
    @ViewBuilder private var resultsSection: some View {
        VStack(spacing: 8) {
            DYSearchTabBar(tabs: tabs, selected: Binding(get: { state.tab }, set: { selectTab($0) }))
            if !state.guide.isEmpty, state.tab == .general || state.tab == .video {
                DYSearchChips(words: state.guide, selected: Binding(get: { state.chip }, set: { selectChip($0) }))
            }
        }
        .padding(.bottom, 4)
        switch state.tab {
        case .general:
            if let model = state.model {
                generalResults(model)
            }
        case .video:
            if let model = state.videos {
                DYSearchResults(model: model, onOpen: { i in openVideo(model, i) })
            }
        case .user:
            if let pager = state.users {
                DYSearchUserList(pager: pager) { u in onAuthor(DYSearchAuthorStub.aweme(u.author)) }
            }
        case .live:
            if let pager = state.lives {
                DYSearchLiveList(pager: pager) { room in
                    DYLiveModel.log("DDSEARCH open-live room=\(room.id)")
                    openLiveRoom?(room)
                }
            }
        }
    }

    /// 综合：用户卡在最上（同官方「用户」块），下面是视频网格
    @ViewBuilder private func generalResults(_ model: DYPagedModel) -> some View {
        VStack(spacing: 0) {
            if let u = state.generalUsers.first {
                Button { onAuthor(DYSearchAuthorStub.aweme(u.author)) } label: { DYSearchUserRow(user: u) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("douyin.search.general.user")
                Divider().opacity(0.3)
            }
            DYSearchResults(model: model, onOpen: { i in openVideo(model, i) })
        }
    }

    private func openVideo(_ model: DYPagedModel, _ i: Int) {
        state.presentsVideo = true
        open = DYListTarget(title: "搜索：\(state.keyword)", items: model.items, start: i, model: model)
    }

    /// 实际发给抖音的关键词：选了细分词就是「关键词 细分词」（官方点胶囊也是这样拼）
    private var effectiveKeyword: String {
        guard let c = state.chip, !c.isEmpty else { return state.lastRun }
        return state.lastRun + " " + c
    }

    private func selectTab(_ t: DYSearchTab) {
        guard t != state.tab else { return }
        state.tab = t
        DYLiveModel.log("DDSEARCH tab-select \(t)")
        prepareTab(t)
    }

    private func selectChip(_ c: String?) {
        guard c != state.chip else { return }
        state.chip = c
        // 细分词只影响综合 / 视频；用户、直播按原关键词
        state.videos = nil
        startGeneral(keepGuide: true)
        if state.tab == .video { prepareTab(.video) }
    }

    private func prepareTab(_ t: DYSearchTab) {
        let w = effectiveKeyword
        switch t {
        case .general: if state.model == nil { startGeneral(keepGuide: true) }
        case .video:
            if state.videos == nil {
                let m = DYPagedModel { [bridge] cur in try await bridge.search(w, offset: cur) }
                state.videos = m
                Task { await m.loadMore() }
            }
        case .user:
            if state.users == nil {
                let kw = state.lastRun
                let pager = DYSearchPager { [bridge] cur in try await bridge.searchUsers(kw, offset: cur) }
                state.users = pager
                // 同一个词再搜一次时列表还挂着，它自己的首次加载不会重跑
                Task { await pager.loadMore() }
            }
        case .live:
            if state.lives == nil {
                let kw = state.lastRun
                let pager = DYSearchPager { [bridge] cur in try await bridge.searchLive(kw, offset: cur) }
                state.lives = pager
                Task { await pager.loadMore() }
            }
        }
    }

    /// 综合第一页顺带拿用户卡和细分词；之后翻页只追加视频
    private func startGeneral(keepGuide: Bool) {
        let w = effectiveKeyword
        let session = state
        session.generalRun += 1
        let run = session.generalRun
        let m = DYPagedModel { [bridge] cur in
            let r = try await bridge.searchGeneral(w, offset: cur)
            if cur == "0" {
                await MainActor.run {
                    // 上一个词回来得晚：别把它的用户卡和细分词塞进这个词的结果
                    guard session.generalRun == run else { return }
                    session.generalUsers = r.users
                    if !keepGuide || session.guide.isEmpty { session.guide = r.guide }
                }
            }
            return (r.items, r.cursor, r.hasMore)
        }
        state.model = m
        Task { await m.loadMore() }
    }

    private var hotSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("抖音热搜").font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                .padding(.top, 16)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .leading)],
                      alignment: .leading, spacing: 8) {
                ForEach(state.hot) { item in
                    Button { run(item.word) } label: { DYHotSearchRow(item: item) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("douyin.search.hot.\(item.pos ?? 0)")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }

    /// 搜索框空着时，键盘「搜索」和右边「搜索」按钮都搜暗字（按当前视频猜的词）
    private func submit() {
        let typed = state.keyword.trimmingCharacters(in: .whitespaces)
        run(typed.isEmpty ? (state.hint ?? "") : typed)
    }

    private func run(_ word: String) {
        let w = word.trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty else { return }
        focused = false
        state.suggestions = []
        state.lastRun = w
        state.keyword = w
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_SEARCH_FIXTURE"] == "1" {
            let items = ProcessInfo.processInfo.environment["DOUDUO_PLAYBACK_FIXTURE"] == "1" || ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1"
                ? Array(DYFeedModel.hashtagFixtures.dropFirst()) : []
            let model = DYPagedModel { _ in (items: items, cursor: "0", hasMore: false) }
            state.model = model
            Task { await model.loadMore() }
            return
        }
        #endif
        var h = history.filter { $0 != w }
        h.insert(w, at: 0)
        historyRaw = h.prefix(15).joined(separator: "\n")
        state.chip = nil
        state.guide = []
        state.generalUsers = []
        state.videos = nil
        state.users = nil
        state.lives = nil
        if !tabs.contains(state.tab) { state.tab = .general }
        startGeneral(keepGuide: false)
        if state.tab != .general { prepareTab(state.tab) }
    }
}

/// 用户结果转成作者页入口（作者页只用 author 字段）
enum DYSearchAuthorStub {
    static func aweme(_ a: DYAweme.Author) -> DYAweme {
        DYAweme(id: "search-user-" + (a.secUid ?? a.name), desc: "", width: 0, height: 0, duration: 0, play: nil,
                cover: nil, images: [], author: a, stats: .init(digg: 0, comment: 0, collect: 0, share: 0),
                music: "", userDigged: nil, isCollect: nil)
    }
}

private struct DYSearchResults: View {
    @ObservedObject var model: DYPagedModel
    let onOpen: (Int) -> Void
    var body: some View {
        DYGrid(items: model.items, hasMore: model.hasMore, loading: model.loading, error: model.error,
               onLoadMore: { Task { await model.loadMore() } }, onOpen: onOpen, loadOnlyOnUserScroll: true)
    }
}

/// 标签流式排版（搜索历史）
struct FlowTags: View {
    let tags: [String]
    let onTap: (String) -> Void
    var body: some View {
        FlowLayout(spacing: 8) {
            ForEach(tags, id: \.self) { t in
                Button { onTap(t) } label: {
                    Text(t).font(.subheadline).foregroundStyle(Color.primary)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Capsule().fill(Color.primary.opacity(0.12)))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 360
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: min(s.sizeThatFits(.unspecified).width, w), height: nil))
            if x + sz.width > w, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += sz.width + spacing; row = max(row, sz.height)
        }
        return CGSize(width: w, height: y + row)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, row: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(ProposedViewSize(width: min(s.sizeThatFits(.unspecified).width, bounds.width), height: nil))
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; row = max(row, sz.height)
        }
    }
}
