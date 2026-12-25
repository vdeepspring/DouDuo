// 从网格点进来的列表播放器（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 列表播放器（从网格点进来，上下滑接着看）

/// Lives with the presentation request so a window transfer can remount the
/// player without restoring the original grid selection or losing progress.
@Observable @MainActor
final class DYListPlayback {
    var items: [DYAweme]
    var currentID: String?
    var resume: [String: Double] = [:]
    var liked: Set<String>
    var collected: Set<String>
    var loadingMore = false
    var loadingOlder = false
    @ObservationIgnored private var offlineCheckpoint: DYOfflineVideoStore.PlaybackCheckpoint?

    init(items: [DYAweme], start: Int) {
        self.items = items
        currentID = items.indices.contains(start) ? items[start].id : items.first?.id
        var initialLiked = Set(items.filter { $0.userDigged == 1 }.map(\.id))
        for (id, value) in DYLikeSyncCenter.shared.overrides {
            if value { initialLiked.insert(id) } else { initialLiked.remove(id) }
        }
        liked = initialLiked
        collected = Set(items.filter { $0.isCollect == 1 }.map(\.id))
    }

    func mergeIncoming(_ incoming: [DYAweme], prepend: Bool) {
        let seen = Set(items.map(\.id))
        let fresh = incoming.filter { !seen.contains($0.id) }
        guard !fresh.isEmpty else { return }
        for item in fresh {
            if DYLikeSyncCenter.shared.overrides[item.id] ?? (item.userDigged == 1) {
                liked.insert(item.id)
            }
            if item.isCollect == 1 { collected.insert(item.id) }
        }
        if prepend {
            items.insert(contentsOf: fresh, at: 0)
        } else {
            items.append(contentsOf: fresh)
        }
    }

    func applyExternalLikeChange(_ change: DYLikeChange?) {
        guard let change else { return }
        if change.liked { liked.insert(change.id) } else { liked.remove(change.id) }
        if let index = items.firstIndex(where: { $0.id == change.id }) {
            items[index].userDigged = change.liked ? 1 : 0
        }
    }

    func restoreOfflineCheckpoint(_ checkpoint: DYOfflineVideoStore.PlaybackCheckpoint) {
        offlineCheckpoint = checkpoint
        resume[checkpoint.id] = checkpoint.seconds
    }

    func updateOfflineItems(_ saved: [DYAweme]) {
        let oldIDs = Set(items.map(\.id))
        let oldIndex = items.firstIndex { $0.id == currentID } ?? 0
        let newItems = saved.filter { !oldIDs.contains($0.id) }
        liked.formUnion(newItems.filter { $0.userDigged == 1 }.map(\.id))
        collected.formUnion(newItems.filter { $0.isCollect == 1 }.map(\.id))
        items = saved
        if !saved.contains(where: { $0.id == currentID }) {
            currentID = saved.isEmpty ? nil : saved[min(oldIndex, saved.count - 1)].id
        }
    }

    func saveOfflineCheckpoint(_ id: String, seconds: Double, periodic: Bool = false) {
        guard id == currentID, seconds.isFinite, seconds >= 0 else { return }
        let checkpoint = DYOfflineVideoStore.PlaybackCheckpoint(id: id, seconds: seconds)
        if let previous = offlineCheckpoint, previous.id == id,
           abs(previous.seconds - seconds) < (periodic ? 5 : 0.10) { return }
        if DYOfflineVideoStore.saveCheckpoint(checkpoint) { offlineCheckpoint = checkpoint }
    }
}

struct DYListPlayer: View {
    @State private var searchSession: DYSearchSession?
    @State private var searchIsSplit = false
    let bridge: DouyinBridge
    let title: String
    @State private var playback: DYListPlayback
    /// 滚动位置单独一个状态：直接绑 currentID 的话，SwiftUI 在下一条滑过中线时就把它设成当前条并开播，
    /// 画面还在往上走就已经出声了。当前条只在收尾动画停住时（DYPagingSpeedBridge.didSettle）才切。
    @State private var scrollPos: String?
    let loadMore: (() async -> [DYAweme])?
    let loadOlder: (() async -> [DYAweme])?
    let onAuthor: (DYAweme) -> Void
    /// 不是系统全屏弹出的（dySlideCover）由外面给关闭动作
    let onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var preloader = DYPreloader()
    @State private var showComments = false
    @State private var toast: String?
    @State private var showSettings = false
    @State private var web: DYWebTarget?
    /// 从消息点评论进来：自动开评论区并定位那条评论
    let commentFocus: DYCommentFocus?
    /// 信息里点开的分享视频：关掉时彻底收掉声音（播放器、音频引擎、音频会话）
    let hardStopOnDismiss: Bool
    /// 打开时外面已经盖了几层遮罩（信息页 / 我的）：这个播放器就在那一层之上，可以照常播
    @State private var coverLevel = DDPlayback.shared.coverDepth
    /// 点头像时作者页由播放器自己弹在上面。播放器是全屏页：交给底下的页面弹，会被播放器盖住，
    /// 要返回关掉播放器后才看到
    let presentsAuthor: Bool
    @State private var authorSheet: DYAweme.Author?
    let offlineLibrary: Bool
    @State private var networkIsOffline = false
    @State private var failedOfflineVideos: Set<String> = []
    @State private var userScrolling = false
    @State private var scrollEndTask: Task<Void, Never>?
    @State private var toastTask: Task<Void, Never>?

    init(bridge: DouyinBridge, title: String, items: [DYAweme], start: Int,
         loadMore: (() async -> [DYAweme])? = nil, onAuthor: @escaping (DYAweme) -> Void,
         commentFocus: DYCommentFocus? = nil, hardStopOnDismiss: Bool = false, presentsAuthor: Bool = false) {
        self.init(bridge: bridge, title: title, playback: DYListPlayback(items: items, start: start),
                  loadMore: loadMore, onAuthor: onAuthor, commentFocus: commentFocus,
                  hardStopOnDismiss: hardStopOnDismiss, presentsAuthor: presentsAuthor)
    }

    init(bridge: DouyinBridge, title: String, playback: DYListPlayback,
         loadMore: (() async -> [DYAweme])? = nil, loadOlder: (() async -> [DYAweme])? = nil,
         onAuthor: @escaping (DYAweme) -> Void,
         commentFocus: DYCommentFocus? = nil, hardStopOnDismiss: Bool = false, presentsAuthor: Bool = false,
         offlineLibrary: Bool = false, onClose: (() -> Void)? = nil) {
        self.bridge = bridge; self.title = title
        self.presentsAuthor = presentsAuthor
        self.commentFocus = commentFocus
        self.offlineLibrary = offlineLibrary
        _networkIsOffline = State(initialValue: offlineLibrary && DYOfflineDownloads.shared.isOffline)
        self.hardStopOnDismiss = hardStopOnDismiss
        _showComments = State(initialValue: commentFocus != nil)
        _playback = State(initialValue: playback)
        self.loadMore = loadMore
        self.loadOlder = loadOlder
        self.onAuthor = onAuthor
        self.onClose = onClose
    }

    private func close() { if let onClose { onClose() } else { dismiss() } }
    private var current: DYAweme? { playback.items.first { $0.id == playback.currentID } }
    private var allowsOnlineActions: Bool { !offlineLibrary || !networkIsOffline }

    var body: some View {
        DYCommentPlayerLayout(bridge: bridge, aweme: current, showComments: $showComments, focus: commentFocus,
                              onBack: { close() }, backIdentifier: offlineLibrary ? "offline.library.close" : "douyin.list.back",
                              allowsComments: allowsOnlineActions, allowsResidentComments: !offlineLibrary) { insets in
            ZStack(alignment: .topLeading) {
                Color.ddBackground.ignoresSafeArea()
                pager(insets)
                if let t = toast {
                    Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Capsule().fill(.black.opacity(0.62)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                }
            }
        }
        // 左缘右滑返回上一层（博主主页 / 我的 / 搜索结果 / 消息里点开的视频）
        .dyEdgeBack(enabled: onClose == nil && searchSession == nil) { close() }
        // 从右边滑入的（作者页里点开的作品）由外层接边缘返回，开着搜索时让给搜索
        .preference(key: DYSlideBackBlockedKey.self, value: searchSession != nil)
        .onAppear {
            DYImmersiveState.shared.listOn = false
        }
        .onDisappear {
            DYImmersiveState.shared.listOn = false
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(offlineLibrary ? "offline.library.content" : "douyin.list.player")
        .accessibilityValue(playback.currentID ?? "")
        .accessibilityAction(.escape) { close() }
        #if DEBUG
        .overlay(alignment: .topLeading) {
            Text(playback.currentID ?? "-")
                .font(.caption2).opacity(0.01)
                .accessibilityIdentifier(offlineLibrary ? "offline.library.currentID" : "douyin.list.currentID")
                .allowsHitTesting(false)
        }
        #endif
        .modifier(DYSearchPresentation(bridge: bridge, session: $searchSession, isSplit: $searchIsSplit,
                                      onOpen: { showComments = false }))
        .onChange(of: showComments) { _, shown in if shown { searchSession = nil } }
        // Full-screen works own their chrome; do not inherit the author split
        // pane's hidden rail or the home page's pinned header.
        .environment(\.duoSystemBars, true)
        .environment(\.duoCleanScreen, false)
        .environment(\.duoInlineVideoNavigation, false)
        .environment(\.ddCoverLevel, offlineLibrary ? 0 : coverLevel)
        .onReceive(DYOfflineDownloads.shared.$isOffline.removeDuplicates()) { offline in
            guard offlineLibrary else { return }
            networkIsOffline = offline
            if offline { showComments = false }
        }
        .onChange(of: playback.currentID) { old, new in
            if new == nil, let old, playback.items.contains(where: { $0.id == old }) {
                playback.currentID = old
                return
            }
            guard let i = playback.items.firstIndex(where: { $0.id == new }) else { return }
            if offlineLibrary {
                let id = playback.items[i].id
                scrollPos = id
                playback.saveOfflineCheckpoint(id, seconds: playback.resume[id] ?? 0)
                return
            }
            preloader.update(playback.items, current: i)
            noteItemsWatched(playback.items)
            // 不再预解首帧：界面已不用首帧图顶替，省 CPU 和解码
            loadOlderIfNeeded(around: i)
            if i >= playback.items.count - 4, let loadMore, !playback.loadingMore {
                playback.loadingMore = true
                Task {
                    let more = await loadMore()
                    playback.mergeIncoming(more, prepend: false)
                    noteItemsWatched(more)
                    playback.loadingMore = false
                }
            }
        }
        .onAppear {
            if !offlineLibrary, let i = playback.items.firstIndex(where: { $0.id == playback.currentID }) {
                preloader.update(playback.items, current: i)
                noteItemsWatched(playback.items)
                loadOlderIfNeeded(around: i)
            }
        }
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { change in
            playback.applyExternalLikeChange(change)
        }
        .onDisappear {
            scrollEndTask?.cancel()
            preloader.clear()
            if hardStopOnDismiss {
                // 关掉分享视频：播放器拆掉的同时，把音频引擎和会话一并停掉，
                // 否则无缝音频引擎还在出声（以前返回后声音继续响）
                DDAudioEngineHub.shared.pauseAll()
                DYLiveModel.log("DDSHAREPLAY close hard-stop")
            }
        }
        .environment(\.dyOpenSettings, DYOpenSettingsAction { if !offlineLibrary { showSettings = true } })
        // 评论区点头像 / 昵称：先收评论（底部弹层是全屏覆盖），等它退场再开作者主页，否则主页弹不出来
        .environment(\.dyOpenCommentAuthor, { a in
            guard requireConnection() else { return }
            let wasShowing = showComments
            showComments = false
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasShowing ? 0.35 : 0)) { openAuthor(a) }
        })
        .sheet(isPresented: $showSettings, onDismiss: { DDPlayback.shared.releaseCover() }) {
            DYSettingsScreen()
                .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }   // 设置页也停掉视频
        }
        .fullScreenCover(item: $web) { t in DouyinWebScreen(start: t.url) }
        .modifier(DYCollectPromptHost(owner: .list))
        .dySlideCover(item: $authorSheet, onDismiss: { if !offlineLibrary { DDPlayback.shared.releaseCover() } }) { a, close in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: a, onClose: close)
            }
            .onAppear { if !offlineLibrary { DDPlayback.shared.pauseAll(reason: .cover) } }
        }
    }

    @ViewBuilder private func pager(_ insets: EdgeInsets) -> some View {
        @Bindable var playback = playback
        if offlineLibrary {
            DYFeedPager(items: playback.items, currentID: $playback.currentID, scrollID: $scrollPos,
                        userScrolling: $userScrolling, scrollEndTask: $scrollEndTask) { item, _ in
                page(item, insets: insets)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("offline.library.player")
        } else {
            ScrollView(.vertical) {
                DYPagerStack(items: playback.items, currentID: playback.currentID, page: { item in
                    page(item, insets: insets)
                })
                .scrollTargetLayout()
                .background(DYPagingSpeedBridge(ids: playback.items.map(\.id), currentID: $playback.currentID))
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $scrollPos, anchor: .center)
            .onAppear { scrollPos = playback.currentID }
            .onChange(of: playback.currentID) { _, new in if scrollPos != new { scrollPos = new } }
            .scrollIndicators(.hidden)
            .ignoresSafeArea()
        }
    }

    @ViewBuilder private func page(_ item: DYAweme, insets: EdgeInsets) -> some View {
        let video = DYVideoPage(
            item: item, isCurrent: item.id == playback.currentID && (!offlineLibrary || (authorSheet == nil && web == nil)),
            insets: insets, resume: playback.resume[item.id],
            liked: playback.liked.contains(item.id), collected: playback.collected.contains(item.id),
            onLike: { toggleLike(item.id, force: nil) }, onCollect: { toggleCollect(item.id) },
            onDoubleTap: { toggleLike(item.id, force: true) },
            onComments: { if requireConnection() { showComments.toggle() } },
            onSearch: { if requireConnection() {
                DYSearchSession.transition { showComments = false; searchSession = DYSearchSession(context: item) }
            } },
            onAuthor: { if requireConnection() {
                if presentsAuthor { openAuthor(item.author) } else { onAuthor(item) }
            } },
            onSavePosition: {
                guard $0.isFinite, $0 >= 0 else { return }
                playback.resume[item.id] = $0
                if offlineLibrary { playback.saveOfflineCheckpoint(item.id, seconds: $0) }
            },
            preloader: preloader, bridge: allowsOnlineActions ? bridge : nil, onToast: { show($0) },
            onEnded: { playNext(after: item.id) }
        )
        if offlineLibrary {
            video.environment(\.dyOfflineVideoPlayback,
                DYOfflinePlaybackContext(id: item.id, localOnly: true,
                    position: playback.items.firstIndex { $0.id == item.id }.map { $0 + 1 },
                    total: playback.items.count, onFailure: { skipFailedOfflineVideo(item.id) }, inLibrary: true,
                    onPositionUpdate: { playback.saveOfflineCheckpoint(item.id, seconds: $0, periodic: true) },
                    onlineActionsAllowed: allowsOnlineActions))
        } else {
            video
        }
    }

    private func requireConnection() -> Bool {
        guard allowsOnlineActions else { show("联网后可用"); return false }
        return true
    }

    private func skipFailedOfflineVideo(_ id: String) {
        guard playback.currentID == id else { return }
        failedOfflineVideos.insert(id)
        let playable = nextOfflineVideo(after: id)
        if let playable { advance(from: id, to: playable.id) }
        else { show("这个离线视频无法播放") }
    }

    private func nextOfflineVideo(after id: String) -> DYAweme? {
        guard let i = playback.items.firstIndex(where: { $0.id == id }) else { return nil }
        return playback.items.dropFirst(i + 1).first {
            !failedOfflineVideos.contains($0.id) && DYOfflineVideoStore.localURL($0.id) != nil
        }
    }

    /// 「自动连播」打开时播完切下一条；到尾部先拉下一页
    /// 自动连播翻页带滑动动画；分页代理没接上时退回直接切
    private func advance(from: String, to: String) {
        if !DYPagerAdvance.request(from: from, to: to) { withAnimation { playback.currentID = to } }
    }

    /// 这个播放器里的视频（搜索结果、作者作品等）不是推荐流的「待看」：缓存入库时就记成已看，
    /// 下次启动不会被当成秒开池塞回推荐。
    private func noteItemsWatched(_ list: [DYAweme]) {
        guard !offlineLibrary else { return }
        let ids = list.map(\.id)
        Task { await DYVideoCache.shared.markListWatched(ids) }
    }

    @MainActor private func loadOlderIfNeeded(around i: Int) {
        guard !offlineLibrary, i <= 3, let loadOlder, !playback.loadingOlder else { return }
        playback.loadingOlder = true
        Task {
            let older = await loadOlder()
            playback.mergeIncoming(older, prepend: true)
            playback.loadingOlder = false
        }
    }

    private func playNext(after id: String) {
        if offlineLibrary {
            guard playback.currentID == id else { return }
            if let next = nextOfflineVideo(after: id) { advance(from: id, to: next.id) }
            return
        }
        guard let i = playback.items.firstIndex(where: { $0.id == id }) else { return }
        if i + 1 < playback.items.count { advance(from: id, to: playback.items[i + 1].id); return }
        // 后面没有了（或下一页还在拉）：从头再放一遍，别定在最后一帧
        guard let loadMore, !playback.loadingMore else { replay(id); return }
        playback.loadingMore = true
        Task {
            let more = await loadMore()
            playback.mergeIncoming(more, prepend: false)
            playback.loadingMore = false
            // 等的时候已经划走，就不再动
            guard playback.currentID == id else { return }
            if let j = playback.items.firstIndex(where: { $0.id == id }), j + 1 < playback.items.count {
                advance(from: id, to: playback.items[j + 1].id)
            } else {
                replay(id)
            }
        }
    }

    private func replay(_ id: String) {
        NotificationCenter.default.post(name: .dyReplayVideo, object: id)
    }

    /// 作品被作者隐藏时没有完整作者资料：有 sec_uid 直接开，只有 uid 的先补 sec_uid，补不到才提示
    private func openAuthor(_ author: DYAweme.Author) {
        if author.secUid?.isEmpty == false { authorSheet = author; return }
        Task { @MainActor in
            if let resolved = await bridge.resolveAuthorSec(author) {
                DYLiveModel.log("DDAUTHOR resolved sec by uid")
                authorSheet = resolved
            } else {
                DYLiveModel.log("DDAUTHOR resolve sec failed uid=\(author.uid?.isEmpty == false) name=\(!author.name.isEmpty)")
                show("暂时无法获取作者信息")
            }
        }
    }

    private func show(_ s: String) {
        toast = s
        // 每次重新计时：连着出两条一样的提示时，上一条的计时会把这一条提前收掉
        toastTask?.cancel()
        toastTask = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            toast = nil
        }
    }

    private func toggleLike(_ id: String, force: Bool?) {
        guard requireConnection() else { return }
        let has = playback.liked.contains(id), want = force ?? !has
        guard want != has else { return }
        let index = playback.items.firstIndex(where: { $0.id == id })
        let item = index.map { playback.items[$0] }
        let previousDigged = item?.userDigged
        if want { playback.liked.insert(id) } else { playback.liked.remove(id) }
        if let index { playback.items[index].userDigged = want ? 1 : 0 }
        func revert(_ message: String) {
            if want { playback.liked.remove(id) } else { playback.liked.insert(id) }
            if let i = playback.items.firstIndex(where: { $0.id == id }) { playback.items[i].userDigged = previousDigged }
            show(message)
        }
        Task {
            if let problem = await bridge.diggProblem(id, like: want, itemType: item?.diggItemType ?? 0) { return revert(problem) }
            let latest = playback.items.first(where: { $0.id == id }) ?? item
            DYLikeSyncCenter.shared.record(id: id, item: latest, liked: want)
        }
    }

    private func toggleCollect(_ id: String) {
        guard requireConnection() else { return }
        let want = !playback.collected.contains(id)
        if want { playback.collected.insert(id) } else { playback.collected.remove(id) }
        Task {
            let r = try? await bridge.favorite(id, add: want)
            if case .ok = r {
                if want { DYCollectPrompt.shared.show(id, owner: .list) } else { show("已取消收藏") }
                return
            }
            if want { playback.collected.remove(id) } else { playback.collected.insert(id) }
            show("收藏失败")
        }
    }
}
