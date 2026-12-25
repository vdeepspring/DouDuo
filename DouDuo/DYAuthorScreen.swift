// 作者主页（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 作者主页（资料卡 + 原生作品网格；网页版只作兜底）

struct DYAuthorScreen: View {
    let bridge: DouyinBridge
    let author: DYAweme.Author
    var onClose: (() -> Void)? = nil
    var onWorkPresentationChange: ((Bool) -> Void)? = nil
    /// 内屏右侧作者栏：不用系统导航栏（Duo 上它被摆进状态栏那一列，跟栏脱节），关注 / ✕ 放进栏顶一行
    var inlineChrome = false
    /// 侧栏顶部「进入主页」：全屏打开这个作者页（nil = 不显示）
    var onExpand: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var recentID: String?
    @State private var user: DYUser?
    @State private var err: String?
    @State private var posts: [DYAweme] = []
    @State private var cursor = "0"
    @State private var hasMore = true
    @State private var loading = false
    /// 第一页作品已经有结果（成功或失败）。作品要等资料拉完才开始拉，这之前 posts 空、loading 也是 false，
    /// 网格会把它当成「没有作品」先闪一下「这里还没有内容」
    @State private var postsSettled = false
    @State private var postErr: String?
    @State private var followed = false
    @State private var followUID: String?
    @State private var followBusy = false
    @State private var followMsg: String?
    @State private var blocked = false
    /// 我自己的 sec_uid；没认出我是谁之前不给拉黑入口
    @State private var selfSec: String?
    @State private var blockBusy = false
    @State private var confirmBlock = false
    @State private var player: DYAuthorPlay?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if inlineChrome {
                HStack(spacing: 12) {
                    if let onExpand {
                        Button(action: onExpand) {
                            Label("进入主页", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("douyin.author.expand")
                    }
                    Spacer(minLength: 0)
                    followButton
                        .labelStyle(.titleOnly)
                        .buttonStyle(.borderedProminent)
                        .tint(followed ? Color.primary.opacity(0.18) : Color.pink)
                        .controlSize(.small)
                    if canBlock { blockMenu }
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(Color.primary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭")
                    .accessibilityIdentifier("douyin.author.back")
                }
                // 内容铺进了右侧状态栏那一列（见下面 ignoresSafeArea），只有这一行要躲开右上角的时间 / 信号
                .padding(.trailing, DYDuoMetrics.windowRightInset)
            }
            if user == nil, let err {
                Text(err).foregroundStyle(Color.primary.opacity(0.7)).font(.footnote)
            } else {
                // 资料头部整块让开右侧状态栏列（真机那一列有头像胶囊 + 时间 + 信号，一直到统计行的高度）；
                // 只有下面的作品网格铺进去。
                // 资料没回来前不放转圈：转圈只有 72pt 高，资料回来整块插进来把下面顶下去，打开时看着闪一下
                DYUserHeader(user: user ?? DYUserHeader.placeholder(for: author), pending: user == nil)
                    .padding(.trailing, inlineChrome ? DYDuoMetrics.windowRightInset : 0)
            }
            if let followMsg {
                Text(followMsg).font(.dyNote).foregroundStyle(.orange)
            }
            DYGrid(items: posts, hasMore: hasMore, loading: loading || !postsSettled, error: postErr, onLoadMore: { requestMore() }, onOpen: { i in
                onWorkPresentationChange?(true)
                player = DYAuthorPlay(playback: DYListPlayback(items: posts, start: i))
            }, focusID: recentID)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("douyin.author.works")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        // 内屏右侧作者栏：Duo 右侧状态栏那一列是窗口安全区，NavigationStack 会整列让出来，留下一条空竖带。
        // 时间 / 信号只占顶上一小块，内容（资料、作品网格）直接铺到屏幕右边
        .ignoresSafeArea(.container, edges: inlineChrome ? .trailing : [])
        .background(Color.ddBackground)
        .dyEdgeBack(enabled: edgeBackEnabled) { close() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.author.panel")
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .tabBar)
        .toolbar(inlineChrome ? .hidden : .visible, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("返回", systemImage: "chevron.backward", action: close)
                    .accessibilityIdentifier("douyin.author.back")
            }
            .dyVerticalPreferred()
            ToolbarItem(placement: .primaryAction) { followButton }
                .dyVerticalPreferred()
            if canBlock {
                ToolbarItem(placement: .primaryAction) { blockMenu }
                    .dyVerticalPreferred()
            }
        }
        .alert(blocked ? "解除拉黑？" : "拉黑这个人？", isPresented: $confirmBlock) {
            Button(blocked ? "解除拉黑" : "拉黑", role: blocked ? nil : .destructive) { Task { await toggleBlock() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(blocked ? "解除拉黑后，对方可以搜索到你，可以给你发私信" : "拉黑后，对方将无法搜索到你，也不能给你发私信")
        }
        .dySlideCover(item: $player, onDismiss: {
            onWorkPresentationChange?(false)
            // 从主页点开作品看完回来：「刚刚看过」换成最后停留的那条
            let last = DDNowPlaying.id
            if !last.isEmpty, posts.contains(where: { $0.id == last }) { recentID = last }
        }) { p, closePlayer in
            DYListPlayer(bridge: bridge, title: author.name.isEmpty ? "作品" : author.name, playback: p.playback,
                         // 本来就是从这个人的主页点进来的：点头像、左滑就是回到主页
                         loadMore: { await loadPosts() }, onAuthor: { _ in closePlayer() }, onClose: closePlayer)
        }
        .task {
            guard let s = author.secUid else { err = "没有作者信息"; hasMore = false; postsSettled = true; return }
            async let profile: Void = loadProfile(s)
            async let state: Void = loadFollow(s)
            _ = await (profile, state)
            #if DEBUG
            // Exercise the real author -> work navigation when a logged-out
            // posts request returns an empty list. Only a matching public work
            // is seeded; the release build never includes this test route.
            if ProcessInfo.processInfo.environment["DOUDUO_AUTHOR_WORK_FIXTURE"] == "1",
               let id = ProcessInfo.processInfo.environment["DOUDUO_VIDEO_ID"],
               let item = try? await bridge.awemeDetail(id), item.author.secUid == s {
                posts = [item]
                hasMore = false
                postsSettled = true
                return
            }
            #endif
            _ = await loadPosts()
            await locateRecent(s)
        }
    }

    /// 同抖音：刚刚看过的作品不在第一页时继续往下翻，直到翻到它（先核实它确实是这个作者的，别白翻）
    private func locateRecent(_ sec: String) async {
        let id = DDNowPlaying.id
        guard !id.isEmpty else { return }
        if posts.contains(where: { $0.id == id }) { recentID = id; DYLiveModel.log("DDAUTHOR recent found page=1 id=\(id)"); return }
        guard hasMore, let item = try? await bridge.awemeDetail(id), item.author.secUid == sec else { return }
        for page in 2...30 {
            guard hasMore, !Task.isCancelled else { break }
            while loading { try? await Task.sleep(for: .milliseconds(120)) }
            _ = await loadPosts()
            if postErr != nil { break }
            if posts.contains(where: { $0.id == id }) {
                recentID = id
                DYLiveModel.log("DDAUTHOR recent found page=\(page) id=\(id)")
                return
            }
        }
        DYLiveModel.log("DDAUTHOR recent not found id=\(id) n=\(posts.count)")
    }

    private func close() { if let onClose { onClose() } else { dismiss() } }
    /// 关闭由宿主给的不挂：右侧作者栏左缘是分界线，整页的由 DYSlideCover / DYPagePush 做跟手返回
    private var edgeBackEnabled: Bool { onClose == nil }

    /// 自己的主页不给拉黑入口；没登录（认不出我是谁）时也不给
    private var canBlock: Bool {
        guard let sec = author.secUid, !sec.isEmpty, let me = selfSec, !me.isEmpty else { return false }
        return sec != me
    }

    private var blockMenu: some View {
        Menu {
            Button(blocked ? "解除拉黑" : "拉黑", systemImage: blocked ? "hand.raised.slash" : "hand.raised") { confirmBlock = true }
                .disabled(blockBusy)
                .accessibilityIdentifier("douyin.author.block")
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("更多")
        .accessibilityIdentifier("douyin.author.more")
    }

    private func toggleBlock() async {
        guard !blockBusy else { return }
        guard let sec = author.secUid, !sec.isEmpty, let uid = followUID ?? author.uid, !uid.isEmpty else {
            followMsg = "还没拿到对方的账号信息，稍后再试"
            return
        }
        blockBusy = true
        defer { blockBusy = false }
        let want = !blocked
        do {
            switch try await bridge.blockUser(uid: uid, secUid: sec, block: want) {
            case .ok:
                // 关注关系以抖音那边为准重读一遍；拉黑状态用这次写入的回执（回执里的 block_status 已核对过）
                await loadFollow(sec)
                blocked = want
                followMsg = want ? "已拉黑" : "已解除拉黑"
            case .notLoggedIn:
                followMsg = "抖音未登录"
            case .failed(let why):
                followMsg = (want ? "没拉黑：" : "没解除：") + why
            }
        } catch {
            followMsg = (want ? "没拉黑：" : "没解除：") + error.localizedDescription
        }
    }

    @ViewBuilder
    private var followButton: some View {
        let uid = followUID ?? author.uid
        Button(followBusy ? "处理中" : (followed ? "已关注" : "关注"),
               systemImage: followed ? "person.badge.minus" : "person.badge.plus") {
            Task { await toggleFollow() }
        }
        .disabled(followBusy || uid == nil || uid?.isEmpty == true)
        .accessibilityIdentifier("douyin.author.follow")
    }

    private func loadProfile(_ sec: String) async {
        do { user = try await bridge.userProfile(sec) } catch { err = error.localizedDescription }
    }

    private func loadFollow(_ sec: String) async {
        if let s = try? await bridge.followState(sec: sec) {
            followed = s.followed
            blocked = s.blocked
            if selfSec == nil { selfSec = try? await bridge.selfSecUid() }
            bridge.rememberFollow(author, followed: s.followed)
            if let uid = s.uid, !uid.isEmpty { followUID = uid }
        }
    }

    private func requestMore() {
        guard !loading, hasMore, author.secUid != nil else { return }
        loading = true
        Task { _ = await loadPosts(alreadyLocked: true) }
    }

    private func loadPosts(alreadyLocked: Bool = false) async -> [DYAweme] {
        guard hasMore, let sec = author.secUid else { return [] }
        if !alreadyLocked {
            guard !loading else { return [] }
            loading = true
        }
        postErr = nil
        defer { loading = false; postsSettled = true }
        do {
            let r = try await bridge.userPosts(sec, cursor: cursor)
            let seen = Set(posts.map(\.id))
            let fresh = r.items.filter { !seen.contains($0.id) }
            posts.append(contentsOf: fresh)
            hasMore = r.hasMore && !r.items.isEmpty && r.cursor != cursor
            cursor = r.cursor
            postErr = nil
            DYLiveModel.log("DDPOST sec=\(sec.prefix(8)) n=\(fresh.count) more=\(hasMore)")
            return fresh
        } catch {
            postErr = error.localizedDescription
            DYLiveModel.log("DDPOST error \(error.localizedDescription)")
            return []
        }
    }

    /// 只在按钮点击时发关注。不要在测试里点。
    private func toggleFollow() async {
        guard let uid = followUID ?? author.uid, !uid.isEmpty, !followBusy else { return }
        followBusy = true
        defer { followBusy = false }
        let want = !followed
        do {
            switch try await bridge.followUser(uid, follow: want) {
            case .ok:
                followed = want
                bridge.rememberFollow(author, followed: want)
                followMsg = nil
            case .notLoggedIn:
                followMsg = "抖音未登录"
            case .failed(let why):
                followMsg = why
            }
        } catch {
            followMsg = error.localizedDescription
        }
    }
}

private struct DYAuthorPlay: Identifiable {
    let id = UUID()
    let playback: DYListPlayback
}
