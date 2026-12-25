// 推荐流的点赞、收藏、换批等操作（原来在 DouyinFeedView.swift 里）
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

#if DEBUG
extension DYFeedModel {
    static var hashtagFixtures: [DYAweme] {
        if let stream = ProcessInfo.processInfo.environment["DOUDUO_STREAM_FIXTURE_URL"] {
            let duration = ProcessInfo.processInfo.environment["DOUDUO_STREAM_FIXTURE_DURATION"].flatMap(Double.init) ?? 600
            var item = DYAweme(id: "7000000000000000001", desc: "边下边播测试", width: 540, height: 960, duration: duration,
                               play: stream, cover: nil, images: [], author: .init(name: "本地测试", avatar: nil, secUid: nil),
                               stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil)
            item.gears = [.init(res: 1080, url: stream), .init(res: 720, url: stream + "?g=720"), .init(res: 540, url: stream + "?g=540")]
            if let u = URL(string: stream) { DYStreamStore.shared.register(item, remote: u) }
            return [item]
        }
        return hashtagFixtureItems
    }
    private static var hashtagFixtureItems: [DYAweme] {
        let grid = ProcessInfo.processInfo.environment["DOUDUO_GRID_FIXTURE"] == "1"
        let offlineFixture = ProcessInfo.processInfo.environment["DOUDUO_OFFLINE_FIXTURE_URL"]
        let playable = ProcessInfo.processInfo.environment["DOUDUO_PLAYBACK_FIXTURE"] == "1" || offlineFixture != nil
        let regionFixture = ProcessInfo.processInfo.environment["DOUDUO_REGION_FIXTURE"] == "1"
        let gallery = ProcessInfo.processInfo.environment["DOUDUO_GALLERY_IMAGE"]
        let blank = "data:image/svg+xml,%3Csvg xmlns=%27http://www.w3.org/2000/svg%27 width=%271%27 height=%271%27/%3E"
        let images: [String] = gallery.map { photo in (0..<6).map { "\(photo)?p=\($0)" } } ?? (grid ? [blank] : [])
        let video = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("search-playback-fixture.mp4")
        return [("hashtag-cat", "日常 #猫咪 #旅行\n" + String(repeating: "这段简介用于检查展开后的标签点击与换行。", count: 8) + " #摄影"),
         ("hashtag-travel", "周末记录 #旅行"),
         ("hashtag-plain", "这是一段没有标签的普通简介，提到猫咪也不会被屏蔽。")].map { id, text in
            let portrait = offlineFixture != nil && id == "hashtag-travel"
            var item = DYAweme(id: regionFixture && id == "hashtag-travel" ? "7707976793810111778" : id,
                    desc: text, width: playable ? (portrait ? 360 : 640) : 1080,
                    height: playable ? (portrait ? 640 : 360) : 1920, duration: playable ? 60 : 0,
                    play: offlineFixture ?? (playable ? video.absoluteString : nil),
                    cover: nil, images: images, author: .init(name: "标签功能测试", avatar: nil, secUid: nil),
                    stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "",
                    userDigged: nil, isCollect: nil, publishedAt: 1,
                    hashtagNames: id == "hashtag-cat" ? ["猫咪", "旅行", "摄影", "美食", "科技", "自然", "城市漫步", "运动"] : nil)
            // 图集翻页 / 单击暂停测试：几张图（同一个地址重复）加一段音乐
            if gallery != nil {
                item.musicURL = ProcessInfo.processInfo.environment["DOUDUO_GALLERY_MUSIC"]
                if let alt = ProcessInfo.processInfo.environment["DOUDUO_GALLERY_MUSIC_ALT"] { item.playAlt = alt }
            }
            if regionFixture {
                item.publicationCityCode = id == "hashtag-cat" ? "440300" : id == "hashtag-plain" ? "2197820" : nil
                item.publicationCountry = id == "hashtag-cat" ? "CN" : id == "hashtag-plain" ? "FJ" : nil
                item.aiDeclaration = "作者声明：内容由 AI 生成"
            }
            return item
        }
    }
}
#endif

// MARK: - 推荐流共用操作（默认/简洁/极简 与 经典 两套根视图共用，别再各写一份）

@MainActor
extension DYFeedModel {
    /// Prepare separately so an empty, failed or cancelled request cannot erase playback.
    /// Callers hold their refresh guard while waiting for existing prefetch work.
    func prepareRefresh(_ bridge: DouyinBridge, excludingCurrentItems: Bool = true) async throws -> DYFeedModel {
        let epoch = offlineEpoch
        while excludingCurrentItems, loading { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        guard epoch == offlineEpoch else { throw CancellationError() }
        let previous = Set(items.map(\.id))
        let replacement = DYFeedModel(defaults: defaults)
        replacement.screenWide = screenWide
        await replacement.loadMore(bridge, excluding: excludingCurrentItems ? previous : [], refresh: true)
        try Task.checkCancellation()
        guard epoch == offlineEpoch else { throw CancellationError() }
        return replacement
    }

    func replaceRecommendations(with replacement: DYFeedModel) {
        guard !replacement.items.isEmpty else { return }
        reset()
        items = replacement.items
        pool = replacement.pool
        liked.formUnion(replacement.liked)
        collected.formUnion(replacement.collected)
    }

    func recoverOnline(with replacement: DYFeedModel, keeping local: DYAweme?, excluding consumed: Set<String>) -> DYAweme? {
        var seen = consumed
        let fresh = replacement.items.filter { !failedRecommendationIDs.contains($0.id) && seen.insert($0.id).inserted }
        guard let first = local ?? fresh.first, !fresh.isEmpty else { return nil }
        // Keep the mounted page and its AVPlayer when the current offline video is still playing.
        items = (local.map { [$0] } ?? []) + fresh
        pool = replacement.pool.filter { !failedRecommendationIDs.contains($0.id) && seen.insert($0.id).inserted }
        liked.formUnion(replacement.liked)
        collected.formUnion(replacement.collected)
        resetTopUp()
        error = nil
        offlinePlayback = false
        return first
    }

    func toggleLike(_ id: String, force: Bool?, bridge: DouyinBridge) {
        let has = self.liked.contains(id)
        let want = force ?? !has
        guard want != has else { return }
        let item = self.items.first(where: { $0.id == id })
        let previousDigged = item?.userDigged
        if want { self.liked.insert(id) } else { self.liked.remove(id) }
        if let index = self.items.firstIndex(where: { $0.id == id }) {
            self.items[index].userDigged = want ? 1 : 0
        }
        let itemType = item?.diggItemType ?? 0
        func rollback(_ message: String) {
            if want { self.liked.remove(id) } else { self.liked.insert(id) }
            if let index = self.items.firstIndex(where: { $0.id == id }) {
                self.items[index].userDigged = previousDigged
            }
            self.showToast(message)
        }
        Task {
            do {
                switch try await bridge.digg(id, like: want, itemType: itemType) {
                case .ok:
                    let latest = self.items.first(where: { $0.id == id }) ?? item
                    DYLikeSyncCenter.shared.record(id: id, item: latest, liked: want)
                case .notLoggedIn:
                    rollback("抖音未登录：菜单 → 网页版 / 登录")
                case .failed(let why):
                    rollback("点赞失败：\(why)")
                }
            } catch {
                #if DEBUG
                ddWrite("DDACT digg ERROR \(error)")
                #endif
                rollback("点赞失败：\(error.localizedDescription)")
            }
        }
    }

    func applyExternalLikeChange(_ change: DYLikeChange?) {
        guard let change else { return }
        if change.liked { liked.insert(change.id) } else { liked.remove(change.id) }
        if let index = items.firstIndex(where: { $0.id == change.id }) {
            items[index].userDigged = change.liked ? 1 : 0
        }
    }

    func syncLikedOverrides() {
        let overrides = DYLikeSyncCenter.shared.overrides
        guard !overrides.isEmpty else { return }
        for (id, want) in overrides {
            if want { liked.insert(id) } else { liked.remove(id) }
        }
        for index in items.indices {
            if let want = overrides[items[index].id] {
                items[index].userDigged = want ? 1 : 0
            }
        }
    }
    func toggleCollect(_ id: String, bridge: DouyinBridge) {
        let has = self.collected.contains(id)
        let want = !has
        if want { self.collected.insert(id) } else { self.collected.remove(id) }
        Task {
            do {
                switch try await bridge.favorite(id, add: want) {
                case .ok:
                    await MainActor.run {
                        if want { DYCollectPrompt.shared.show(id, owner: .feed) } else { self.showToast("已取消收藏") }
                    }
                case .notLoggedIn:
                    await MainActor.run {
                        if want { self.collected.remove(id) } else { self.collected.insert(id) }
                        self.showToast("抖音未登录：菜单 → 网页版 / 登录")
                    }
                case .failed(let why):
                    await MainActor.run {
                        if want { self.collected.remove(id) } else { self.collected.insert(id) }
                        self.showToast("收藏失败：\(why)")
                    }
                }
            } catch {
                #if DEBUG
                ddWrite("DDACT fav ERROR \(error)")
                #endif
                await MainActor.run {
                    if want { self.collected.remove(id) } else { self.collected.insert(id) }
                    self.showToast("收藏失败：\(error.localizedDescription)")
                }
            }
        }
    }
    /// 两套根视图的 saveSession 都会调：记下当前条与各条进度，供切换界面模式后的另一套根视图接手。
    func noteCurrent(_ id: String, positions: [String: Double]) {
        handoffCurrentID = id
        handoffPositions = positions
    }

    /// 新根视图初始化时取：当前条还在列表里才算数；正在播的那条用播放器的实时进度（比 5 秒一次的存档新）。
    func handoff() -> (currentID: String, positions: [String: Double])? {
        guard let id = handoffCurrentID, items.contains(where: { $0.id == id }) else { return nil }
        var positions = handoffPositions
        if DDNowPlaying.id == id, DDNowPlaying.time.isFinite { positions[id] = max(0, DDNowPlaying.time) }
        return (id, positions)
    }

    /// 启动秒开：先恢复上次会话；没有会话就从本地已缓存未看的视频按竖横比例挑 6 条。
    /// 返回要定位的当前条和各条进度；都没有返回 nil。
    func restoreForLaunch() -> (currentID: String?, positions: [String: Double])? {
        // 启动先清掉上次看过的缓存，避免重启后又被当成「待看」塞回推荐里
        Task { await DYVideoCache.shared.purgeWatched() }
        DispatchQueue.global(qos: .utility).async { DYStreamStore.shared.trim() }
        var result: (currentID: String?, positions: [String: Double])?
        // 启动不再恢复上次会话的条目：抖音播放地址带签名，过一段时间就 403，
        // 拿旧条目起播会一直等到超时（实测有条等了 56.93 秒）。
        // 启动先用「已缓存、还没看过」的本地视频秒开，随后由 loadMore 拉新推荐。
        // 冷启动只读一次缓存目录：原来下面又读一遍，启动主线程上白做一次文件扫描。
        let cached = DYVideoCache.pendingSnapshot()
        if items.isEmpty, !cached.isEmpty {
            seedPool(cached)
            fill(6)
            markAccountState(cached)
            result = (items.first?.id, [:])
            DYLiveModel.log("DDCACHE 启动从缓存起播 n=\(items.count)/\(cached.count)")
        }
        seedPool(cached)
        return result
    }

    private func markAccountState(_ list: [DYAweme]) {
        for a in list {
            if a.userDigged == 1 { liked.insert(a.id) }
            if a.isCollect == 1 { collected.insert(a.id) }
        }
    }

    func showToast(_ s: String) {
        self.toast = s
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self else { return }
            if self.toast == s { self.toast = nil }
        }
    }

    static let refreshingToast = "正在刷新视频…"
    /// 刷新推荐期间常亮的提示：不自动消失，由刷新结果（已刷新 / 没有新推荐 / 失败）替换，或刷新结束时收起。
    func showRefreshingToast() {
        if toast != Self.refreshingToast { toast = Self.refreshingToast }
    }
    /// 刷新结束还停在「正在刷新」（被取消、请求出错）时收起；已换成结果提示的不动。
    func endRefreshingToast() {
        if toast == Self.refreshingToast { toast = nil }
    }
}
