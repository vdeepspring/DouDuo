// 关注流（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 关注流

extension Notification.Name {
    /// 已在关注页时再次点顶部「关注」：不新增刷新按钮，直接重拉第一页。
    static let dyRefreshFollowFeed = Notification.Name("dyRefreshFollowFeed")
}

struct DYFollowFeed: View {
    @ObservedObject var bridge: DouyinBridge
    let insets: EdgeInsets
    let active: Bool
    /// 跟推荐流共用预热池：从推荐切到关注时，后面 5 条已经建好，不用重新预热。
    var sharedPreloader: DYPreloader? = nil
    let onAuthor: (DYAweme) -> Void
    /// 视频上左滑进作者主页（全屏）；没给就跟点头像一样
    var onAuthorFull: ((DYAweme) -> Void)? = nil
    let onLogin: () -> Void
    let onToast: (String) -> Void
    let onComments: (DYAweme) -> Void
    /// 经典模式把列表模型留在不会随频道切换销毁的屏幕上，避免每次进入都重新请求。
    var retainedList: DYPagedModelHolder? = nil
    /// 经典模式把当前作品 ID 留在屏幕上。视图被拆掉后再进来，按这个 ID 恢复，而不是第一条。
    var preservedSelection: Binding<String?>? = nil
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @StateObject private var ownedList = DYPagedModelHolder()
    private var list: DYPagedModelHolder { retainedList ?? ownedList }
    @State private var ownedID: String?
    private var currentID: Binding<String?> { preservedSelection ?? $ownedID }
    /// 同上：滚动位置与「当前条」分开，停住才切当前条
    @State private var scrollPos: String?
    @State private var ownedPreloader = DYPreloader()
    private var preloader: DYPreloader { sharedPreloader ?? ownedPreloader }
    @State private var resume: [String: Double] = [:]
    @State private var likedState: [String: Bool] = [:]
    /// 这一页里点过的收藏结果；没点过的看服务器给的 isCollect
    @State private var collectState: [String: Bool] = [:]

    private func isLiked(_ item: DYAweme) -> Bool {
        if let local = likedState[item.id] { return local }
        if let synced = DYLikeSyncCenter.shared.overrides[item.id] { return synced }
        return item.userDigged == 1
    }

    var body: some View {
        let m = list.model(bridge)
        ZStack {
            if m.items.isEmpty {
                VStack(spacing: 12) {
                    if let e = m.error {
                        Text(e).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        HStack {
                            Button("重试") {
                                m.reset(); currentID.wrappedValue = nil
                                Task {
                                    await m.loadMore()
                                    currentID.wrappedValue = DYFollowFeedSelection.restored(preserved: nil, ids: m.items.map(\.id))
                                }
                            }
                                .buttonStyle(.borderedProminent)
                                .tint(.pink)   // 首页的强调色是白的，不指定就成了白底白字
                            Button("登录") { onLogin() }.buttonStyle(.bordered)
                        }
                    } else if m.loading || m.hasMore {
                        ProgressView().tint(.primary)
                        Text("加载关注…").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Text("关注的人还没有新作品").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.colorScheme, .dark)
            } else {
                ScrollView(.vertical) {
                    DYPagerStack(items: m.items, currentID: currentID.wrappedValue, page: { item in
                            DYVideoPage(item: item, isCurrent: active && item.id == currentID.wrappedValue, insets: insets,
                                        resume: resume[item.id], liked: isLiked(item),
                                        collected: isCollected(item),
                                        onLike: { like(item.id, force: nil) }, onCollect: { collect(item) },
                                        onDoubleTap: { like(item.id, force: true) }, onComments: { onComments(item) },
                                        onAuthor: { onAuthor(item) }, onSavePosition: { resume[item.id] = $0 },
                                        preloader: preloader, bridge: bridge, onToast: onToast,
                                        onNavigateLeft: onAuthorFull.map { full in { full(item) } })
                    })
                    .scrollTargetLayout()
                    .background(DYPagingSpeedBridge(ids: m.items.map(\.id), currentID: currentID))
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $scrollPos, anchor: .center)
                .onAppear { scrollPos = currentID.wrappedValue }
                .onChange(of: currentID.wrappedValue) { _, new in if scrollPos != new { scrollPos = new } }
                // 兜底：分页代理偶尔没回调 didSettle，滚动已经停在新一页但 currentID 还是旧的，
                // 那一页就永远 active=false（黑屏、拖进度条不播）。以 scrollPos 为准补一次。
                .onChange(of: scrollPos) { _, new in
                    guard let new, m.items.contains(where: { $0.id == new }),
                          currentID.wrappedValue != new else { return }
                    currentID.wrappedValue = new
                }
                .scrollIndicators(.hidden)
                .ignoresSafeArea()
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.follow.feed")
        // 不做任何事，但会参与和视频横滑、分页的手势竞争；拿掉前要在真机上比过手感
        .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in }.onEnded { _ in })
        // 登录回来会换一个空的列表模型，这一页还挂着：跟着换代重新拉，不然一直转圈
        .task(id: list.generation) {
            // 进关注页先收掉可能残留的沉浸/清屏状态，保证顶部页签和右侧按钮都在。
            DYImmersiveState.shared.on = false
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_FOLLOW_FIXTURE"] == "1" {
                m.items = DYFeedModel.hashtagFixtures
                m.hasMore = false
                currentID.wrappedValue = m.items.first?.id
                return
            }
            // Exercise the real following player without requiring an account.
            if ProcessInfo.processInfo.environment["DOUDUO_COMMENT_ENTRY"] == "follow",
               let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id) {
                m.items = [item]; m.hasMore = false; currentID.wrappedValue = item.id
                return
            }
            #endif
            if m.items.isEmpty { await m.loadMore() }
            // 看列表换没换代，不看任务取消没取消：加载中切走再切回，这次加载回来仍要由这里定当前条
            guard m === list.model(bridge) else { return }
            // 进关注就把第二页也拉回来：原来要划到第 5 条才补，前几条滑动时常常还没下一条可播。
            if m.hasMore, !m.items.isEmpty { Task { await m.loadMore() } }
            let restored = DYFollowFeedSelection.restored(preserved: currentID.wrappedValue, ids: m.items.map(\.id))
            if currentID.wrappedValue != restored { currentID.wrappedValue = restored }
        }
        .onChange(of: currentID.wrappedValue) { old, new in
            if new == nil, let old, m.items.contains(where: { $0.id == old }) { currentID.wrappedValue = old; return }
            guard let i = m.items.firstIndex(where: { $0.id == new }) else { return }
            preloader.update(m.items, current: i)
            // 跟推荐流一样更新本地缓存的聚焦：后面几条按设置整条/开头预下，
            // 关注流以前漏了这一步，划到下一条只能现下，所以比推荐流卡。
            let current = m.items[i]
            let ahead = Array(m.items.dropFirst(i + 1))
            Task {
                await DYVideoCache.shared.markWatched(current.id)
                await DYVideoCache.shared.focus(current: current, ahead: ahead)
            }
            // 当前条没有可播地址（接口偶尔只给封面）：补拉详情换上新地址，否则这条永远转圈。
            if current.play == nil, current.images.isEmpty {
                Task {
                    guard let fresh = try? await bridge.awemeDetail(current.id), fresh.play != nil,
                          let j = m.items.firstIndex(where: { $0.id == current.id }) else { return }
                    m.items[j] = fresh
                }
            }
            // 跟推荐流同一阈值：后面不足 6 条就补，快划时不会等到只剩 4 条才拉。
            if i >= m.items.count - 6 { Task { await m.loadMore() } }
        }
        // 划到最后一条、下一页又没拉到：说一声，不然像是划不动
        .onChange(of: m.error) { _, error in
            guard error != nil, active, let last = m.items.last?.id, last == currentID.wrappedValue else { return }
            onToast("下一页没加载出来，往回划一条会再试")
        }
        // 再次点顶部「关注」= 手动刷新；不需要额外按钮。
        .onReceive(NotificationCenter.default.publisher(for: .dyRefreshFollowFeed)) { _ in
            Task { await refreshFollow() }
        }
        // 用户在看得见但不是当前条的页面上拖了进度条：把它切成当前条，松手才会真的播。
        .onReceive(NotificationCenter.default.publisher(for: .dyRequestActivateVideo)) { note in
            guard let id = note.object as? String, m.items.contains(where: { $0.id == id }),
                  currentID.wrappedValue != id else { return }
            currentID.wrappedValue = id
        }
        // 关注页只放关注作品。关注主播开播统一走直播页的「我的关注」。
        .onChange(of: active) { _, a in if !a, sharedPreloader == nil { ownedPreloader.clear() } }
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { change in
            if let change {
                likedState[change.id] = change.liked
                if let i = m.items.firstIndex(where: { $0.id == change.id }) {
                    m.items[i].userDigged = change.liked ? 1 : 0
                }
            } else {
                likedState.removeAll()
            }
        }
        .onDisappear { if sharedPreloader == nil { ownedPreloader.clear() } }
    }

    /// 重拉关注第一页：旧列表先留着，拉到了再替换；失败的提示由模型自己留存。
    private func refreshFollow() async {
        let m = list.model(bridge)
        guard !m.loading else { return }
        onToast("正在刷新关注…")
        let ok = await m.refresh(explicit: true)
        guard !Task.isCancelled, !m.items.isEmpty else { return }
        guard ok else { onToast("没刷新成功，稍后再试"); return }
        if let id = currentID.wrappedValue, m.items.contains(where: { $0.id == id }) {
            // 还在列表里就停在原视频，不打断播放
        } else {
            currentID.wrappedValue = m.items.first?.id
        }
        onToast("关注已刷新")
    }

    private func like(_ id: String, force: Bool?) {
        let m = list.model(bridge)
        let index = m.items.firstIndex(where: { $0.id == id })
        let item = index.map { m.items[$0] }
        let has = item.map(isLiked) ?? (likedState[id] ?? DYLikeSyncCenter.shared.overrides[id] ?? false)
        let want = force ?? !has
        guard want != has else { return }
        let previousLocal = likedState[id]
        let previousDigged = item?.userDigged
        likedState[id] = want
        if let index { m.items[index].userDigged = want ? 1 : 0 }
        func revert() {
            likedState[id] = previousLocal
            if let i = m.items.firstIndex(where: { $0.id == id }) { m.items[i].userDigged = previousDigged }
        }
        Task {
            do {
                switch try await bridge.digg(id, like: want, itemType: item?.diggItemType ?? 0) {
                case .ok:
                    let latest = m.items.first(where: { $0.id == id }) ?? item
                    DYLikeSyncCenter.shared.record(id: id, item: latest, liked: want)
                case .notLoggedIn:
                    revert()
                    onToast("抖音未登录：菜单 → 网页版 / 登录")
                case .failed(let why):
                    revert()
                    onToast("点赞失败：\(why)")
                }
            } catch {
                revert()
                onToast("点赞失败：\(error.localizedDescription)")
            }
        }
    }

    private func isCollected(_ item: DYAweme) -> Bool { collectState[item.id] ?? (item.isCollect == 1) }

    private func collect(_ item: DYAweme) {
        let id = item.id
        let want = !isCollected(item)
        let previous = collectState[id]
        collectState[id] = want
        Task {
            let r = try? await bridge.favorite(id, add: want)
            if case .ok = r {
                if want { DYCollectPrompt.shared.show(id, owner: .feed) } else { onToast("已取消收藏") }
                return
            }
            collectState[id] = previous
            onToast("收藏失败")
        }
    }
}

/// DYPagedModel 需要 bridge 才能建，StateObject 包一层延迟创建
@MainActor
final class DYPagedModelHolder: ObservableObject {
    private var m: DYPagedModel?
    private var sub: Any?
    /// 换过几次模型。页面据此知道该重新拉第一页
    private(set) var generation = 0
    func model(_ b: DouyinBridge) -> DYPagedModel {
        if let m { return m }
        let n = DYPagedModel { cur in try await b.followFeed(cursor: cur) }
        sub = n.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        m = n
        return n
    }

    func resetModel() {
        sub = nil
        m = nil
        generation += 1
        objectWillChange.send()
    }
}

extension ToolbarContent {
    @ToolbarContentBuilder func dyVerticalPreferred() -> some ToolbarContent {
        self.axisBehavior(.verticalPreferred)
    }
}

#if DEBUG
private struct DYSelfProfileBackdropPreview: View {
    let cover: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DYUserHeader(user: DYUser(
                name: "预览", avatar: nil, signature: "封面预览",
                secUid: "preview", uid: "0", followers: 12, following: 3,
                likes: 40, works: 5, ip: nil, cover: cover))
                .padding(16)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .top) { DYSelfProfileBackdrop(cover: cover, scroll: DYMineScroll()) }
        .background(Color.ddBackground)
    }
}

#Preview("无封面") {
    DYSelfProfileBackdropPreview(cover: nil)

}

#Preview("无效地址") {
    DYSelfProfileBackdropPreview(cover: "not a url")

}
#endif
