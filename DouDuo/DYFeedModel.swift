// 推荐流的数据（原来在 DouyinFeedView.swift 里）
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

// MARK: - 推荐流

@MainActor
final class DYFeedModel: ObservableObject {
    @Published var items: [DYAweme] = []
    @Published var error: String?
    @Published var loading = false
    @Published var offlinePlayback = false
    @Published var savedOfflineIDs: [String] = []
    @Published var automaticOfflineIDs: [String] = []
    var failedRecommendationIDs: Set<String> = []
    var finishedOfflineID: String?
    var onlineContinuationID: String?
    var onlineRecoveryTask: Task<Void, Never>?
    var recoveringOnlineEpoch: Int?
    var offlineEpoch = 0
    var pathIsOffline = false
    /// 空推荐重试进行中，避免前台恢复和路径回调叠在一起再锁回离线
    var recoveringEmpty = false
    @Published var liked: Set<String> = []
    @Published var collected: Set<String> = []
    @Published var toast: String?
    /// 是否已登录抖音（登录后推荐流才按账号个性化，点赞/收藏才能进账号）
    @Published var isLoggedIn = false
    let defaults: UserDefaults
    /// 切换界面模式会换一套根视图：当前条和各条进度记在模型上，
    /// 新根视图接着播同一条，不重新拉推荐（见 handoff()）。
    var handoffCurrentID: String?
    var handoffPositions: [String: Double] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func allowedRecommendations(_ candidates: [DYAweme]) -> [DYAweme] {
        let filter = DYHashtagFilter(rawValue: defaults.string(forKey: DYHashtagFilter.storageKey) ?? "")
        return withoutDisabledLive(candidates.filter { !filter.blocks(description: $0.desc, knownNames: $0.hashtagNames ?? []) })
    }

    /// 看过的不再推荐（开关「不再推荐看过的视频」，App 启动时注入 DYSeenHistory；脚本测试里默认什么都没看过）
    nonisolated(unsafe) static var isSeen: (String) -> Bool = { _ in false }
    /// 新拉到的推荐：去掉看过的（只用于刚从接口拿回来的，不动已经排进列表 / 正在播的）
    func unseen(_ fresh: [DYAweme]) -> [DYAweme] {
        let kept = fresh.filter { !Self.isSeen($0.id) }
        if kept.count < fresh.count { DYLiveModel.log("DDSEEN skip=\(fresh.count - kept.count)/\(fresh.count)") }
        return kept
    }

    /// 设置里关了「推荐里插入直播间」/「推荐里显示广告」（默认都开）就把对应条目拿掉，与标签过滤同一入口生效
    func withoutDisabledLive(_ items: [DYAweme]) -> [DYAweme] {
        // 键名写死成字面量：标签过滤脚本测试单独编译这段，拿不到 DYFeedExtras
        let live = defaults.object(forKey: "douyin_feed_live_v1") as? Bool ?? true
        let ads = defaults.object(forKey: "douyin_feed_ads_v1") as? Bool ?? true
        // 「只刷短视频」（同 DYFeedExtras.shortOnlyKey）：0 = 关；否则只留时长不超过这么多秒的视频
        let shortMax = defaults.integer(forKey: "douyin_short_only_v1")
        return items.filter { (live || $0.live == nil) && (ads || $0.isAd != true) && (shortMax <= 0 || Self.isShortVideo($0, maxSeconds: shortMax)) }
    }
    /// 图文、直播间没有时长，照常保留
    static func isShortVideo(_ a: DYAweme, maxSeconds: Int) -> Bool {
        a.live != nil || !a.images.isEmpty || a.duration <= Double(maxSeconds)
    }

    /// Keep the active video when possible; otherwise prefer the next surviving recommendation.
    @discardableResult
    func applyHashtagFilter(currentID: String?) -> String? {
        let previous = items
        let index = currentID.flatMap { id in previous.firstIndex { $0.id == id } } ?? 0
        items = allowedRecommendations(items)
        pool = allowedRecommendations(pool)
        if let currentID, items.contains(where: { $0.id == currentID }) { return currentID }
        let survivingIDs = Set(items.map(\.id))
        let next = previous.dropFirst(index).first { survivingIDs.contains($0.id) }?.id
        if items.isEmpty { fill(6); return items.first?.id }
        return currentID == nil ? items.first?.id : (next ?? items.last?.id)
    }

    /// 视频比屏幕窄（左右黑边）时自动放大铺满宽度；菜单里可关
    @AppStorage(DYVideoFit.preferenceKey) var autoFit = true
    /// 当前播放区是不是横的（宽 > 高），由页面布局同步
    var screenWide = false
    /// 候选池：拉到了但横屏限定下暂时不放的（保持推荐原顺序），以及启动时本地已缓存没看过的
    var pool: [DYAweme] = []
    static let poolCap = 80

    static func isPortrait(_ a: DYAweme) -> Bool { !a.images.isEmpty || a.isTallFrame }
    /// 「只放竖屏」的口径：直播间没有画面宽高，看它自己标的方向
    static func fitsPortrait(_ a: DYAweme) -> Bool { a.live == nil ? isPortrait(a) : Self.liveIsPortrait(a) }
    /// 启动时注入（同 isSeen）；脚本测试里默认都算竖的
    nonisolated(unsafe) static var liveIsPortrait: (DYAweme) -> Bool = { _ in true }
    /// 只放竖屏时翻了很多页仍凑不到：由推荐页弹一句提示
    var onPortraitShortage: (() -> Void)?

    /// 开了「只刷短视频」时横着看只放横屏
    var landscapeOnlyActive: Bool { screenWide && defaults.integer(forKey: "douyin_short_only_v1") > 0 }
    /// 竖着看且开了「竖屏时只放竖屏视频」（键名同 DYFeedExtras.portraitOnlyKey）：任何补货路径都不放横屏
    var portraitOnlyActive: Bool { !screenWide && defaults.bool(forKey: "douyin_portrait_only_v1") }

    /// 图文的规矩，哪一路来的都一样：单张图、点赞太少的不要，两条图文之间至少隔 galleryGap 条别的。
    /// App 推荐（OpenDy）一半以上是图文，还多是单张图，不限量就刷不到视频（2026-12 实测，换请求参数降不下来）
    nonisolated static let galleryGap = 9
    nonisolated static let galleryMinImages = 2
    nonisolated static let galleryMinLikes = 100
    /// 候选池里最多存几条图文，多了丢最早的
    nonisolated static let galleryStockCap = 10
    nonisolated static func galleryWanted(_ a: DYAweme) -> Bool {
        a.images.count >= galleryMinImages && a.stats.digg >= galleryMinLikes
    }
    /// 列表末尾能不能接一条图文。还没有过图文时不用等满一轮
    var galleryDue: Bool {
        let since = items.reversed().prefix { $0.images.isEmpty }.count
        return since + (since == items.count ? Self.galleryGap / 2 : 0) >= Self.galleryGap
    }

    /// 从候选池往列表里排最多 maxN 条，保持推荐原顺序；没轮到的图文留在池里；只放竖屏 / 只放横屏时不合适的留在池里，
    /// 换个方向拿还能用
    @discardableResult
    func fill(_ maxN: Int) -> Int {
        pool = allowedRecommendations(pool)
        let fits: (DYAweme) -> Bool = portraitOnlyActive ? Self.fitsPortrait
            : landscapeOnlyActive ? { !Self.isPortrait($0) } : { _ in true }
        var n = 0
        while n < maxN {
            let due = galleryDue
            guard let i = pool.firstIndex(where: { fits($0) && (due || $0.images.isEmpty) }) else { break }
            items.append(pool.remove(at: i)); n += 1
        }
        return n
    }

    /// 选片口径 / 方向变了：当前条之后的重新排（当前这条不动，不打断播放）
    func remix(after index: Int?) {
        let keep = (index ?? -1) + 1
        guard keep <= items.count else { return }
        let upcoming = Array(items[keep...])
        items.removeSubrange(keep...)
        pool = upcoming + pool
        fill(max(upcoming.count, 6))
        trimPool()
        resetTopUp()
    }

    /// 启动时把本地已缓存、没看过、又不在列表里的放到候选池最前（秒开）
    func seedPool(_ cached: [DYAweme]) {
        let have = Set(items.map(\.id)).union(pool.map(\.id))
        pool = allowedRecommendations(cached).filter { !have.contains($0.id) } + pool
    }

    private func trimPool() {
        var extra = pool.filter { !$0.images.isEmpty }.count - Self.galleryStockCap
        pool.removeAll { a in
            guard extra > 0, !a.images.isEmpty else { return false }
            extra -= 1
            return true
        }
        // 超上限：先丢当前用得少的那一类里最早的（横屏限定丢竖屏；竖着看丢横屏，接口横屏本来就多）
        while pool.count > Self.poolCap {
            let dropPortrait = landscapeOnlyActive
            if let i = pool.firstIndex(where: { Self.isPortrait($0) == dropPortrait }) { pool.remove(at: i) }
            else { pool.removeFirst() }
        }
    }

    /// 只放竖屏时约四五条才有一条能用，补得慢：多备一些，快划才不断货
    var upcomingTarget: Int { portraitOnlyActive ? 20 : 10 }
    /// 后台补货的刹车：连着没收获就越等越久（10、20、40、60 秒），有收获立刻恢复
    private var emptyTopUps = 0
    private(set) var nextTopUp = Date.distantPast
    func noteTopUp(added: Int, now: Date = Date()) {
        emptyTopUps = added > 0 ? 0 : emptyTopUps + 1
        nextTopUp = added > 0 ? now : now.addingTimeInterval(min(60, 10 * pow(2, Double(min(emptyTopUps, 4) - 1))))
    }

    // 划到末尾比后台补货更急。定时重试也要退避，避免空页或断网时不停请求。
    private var refillDelay: TimeInterval = 0
    private(set) var nextRefill = Date.distantPast
    func noteRefill(added: Int, now: Date = Date()) {
        refillDelay = added > 0 ? 0 : min(30, max(2, refillDelay * 2))
        nextRefill = now.addingTimeInterval(refillDelay)
    }

    func resetTopUp() {
        emptyTopUps = 0; nextTopUp = .distantPast
        refillDelay = 0; nextRefill = .distantPast
    }

    /// background = 停在一条上时的后台补货：每次最多翻 3 页（刷新要等它结束，不能占太久），凑不到也不弹提示
    @discardableResult
    func loadMore(_ bridge: DouyinBridge, background: Bool = false,
                  excluding previous: Set<String> = [], refresh: Bool = false) async -> Int {
        guard !offlinePlayback else { return 0 }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            if ProcessInfo.processInfo.environment["DOUDUO_TEST_RECONNECT_AFTER"] != nil {
                let seen = Set(items.map(\.id))
                items += allowedRecommendations(Self.hashtagFixtures).filter { !seen.contains($0.id) }
            }
            error = items.isEmpty ? "暂时没有符合屏蔽关键词条件的推荐" : nil
            return 0
        }
        #endif
        guard !loading, !Task.isCancelled else { return 0 }
        loading = true
        let epoch = offlineEpoch
        let want = 6
        // 列表是空的（冷启动 / 下拉刷新）：先拿到能播的第一条就返回让它起播，剩下的由划动时的补拉接上；
        // 否则要凑满 6 条，只放竖屏时会白等好几页（每页约 2 秒）
        let firstScreen = items.isEmpty
        let enough = firstScreen ? 1 : want
        var added = fill(want)
        defer {
            if epoch == offlineEpoch {
                trimPool()
                if added > 0 { resetTopUp() }
            }
            loading = false
        }
        do {
            var pages = 0
            // 推荐接口竖屏只占一小部分：只放竖屏时多翻几页
            let pageLimit = background ? 3 : portraitOnlyActive ? 16 : 8
            // 推荐流没有永久尾页。空页或 has_more=0 只影响本轮，定时器仍然可以续拉。
            var emptyPages = 0
            // 上一页一半以上是图文：视频不够，下一页改向网页推荐要（几乎全是视频）
            var galleryHeavy = false
            while added < enough && pages < pageLimit {
                try Task.checkCancellation()
                // 到底仍连续两页无收获时，最多用一次当前视频的相关推荐，再用网页补齐。
                let seed = pages == 2 && added == 0 ? relatedSeed : nil
                let page = try await bridge.fetchRecommendations(refresh: refresh && pages == 0,
                    relatedTo: seed, webOnly: seed == nil && (galleryHeavy || pages >= 2 && added == 0))
                guard !Task.isCancelled, !offlinePlayback, epoch == offlineEpoch else { return added }
                pages += 1
                galleryHeavy = !page.isEmpty && page.filter { !$0.images.isEmpty }.count * 2 >= page.count
                var seen = Set(items.map(\.id)).union(pool.map(\.id)).union(previous)
                let fresh = unseen(allowedRecommendations(page)).filter { a in
                    !a.id.isEmpty && (a.images.isEmpty ? a.play != nil || a.live != nil : Self.galleryWanted(a)) && seen.insert(a.id).inserted
                }
                emptyPages = page.isEmpty || (!items.isEmpty && fresh.isEmpty) ? emptyPages + 1 : 0
                // 账号里已点赞/已收藏的，进页面就是选中态
                for a in fresh {
                    if a.userDigged == 1 { liked.insert(a.id) }
                    if a.isCollect == 1 { collected.insert(a.id) }
                }
                pool.append(contentsOf: fresh)
                added += fill(want - added)
                if emptyPages >= 3 || (seed != nil && added > 0) { break }
            }
            if added == 0, !background, portraitOnlyActive, !items.isEmpty { onPortraitShortage?() }
            DYLiveModel.log("DDMIX added=\(added) pages=\(pages) pool=\(pool.count) galleries=\(pool.filter { !$0.images.isEmpty }.count) landscapeOnly=\(landscapeOnlyActive) wide=\(screenWide) recent=\(items.suffix(20).filter(Self.isPortrait).count)/\(min(20, items.count))")
            error = (items.isEmpty && added == 0) ? (DYHashtagFilter(rawValue: defaults.string(forKey: DYHashtagFilter.storageKey) ?? "").tags.isEmpty
                ? (portraitOnlyActive ? "暂时没刷到竖屏视频，可稍后重试，或在设置里关掉「竖屏时只放竖屏视频」"
                    : defaults.integer(forKey: "douyin_short_only_v1") > 0 ? "这几页没有符合时长的短视频，可稍后重试或在设置里放宽时长"
                    : "暂时没刷到推荐，登录后或稍后再试") : "暂时没有符合屏蔽关键词条件的推荐，可调整屏蔽关键词或稍后重试") : nil
        } catch {
            if !offlinePlayback, epoch == offlineEpoch, items.isEmpty { self.error = error.localizedDescription }
        }
        return added
    }

    private var relatedSeed: String? {
        guard let id = handoffCurrentID, let item = items.suffix(2).first(where: { $0.id == id }),
              item.live == nil, item.images.isEmpty, item.isAd != true else { return nil }
        return id
    }

    /// 点了「不感兴趣」：后面排好的和候选池里同一作者的也拿掉。返回拿掉的 id
    func dropUpcoming(sameAuthorAs item: DYAweme, after index: Int) -> [String] {
        func same(_ a: DYAweme) -> Bool {
            if let x = item.author.secUid, !x.isEmpty, x == a.author.secUid { return true }
            if let x = item.author.uid, !x.isEmpty, x != "0", x == a.author.uid { return true }
            return false
        }
        let queued = items.indices.contains(index + 1) ? items[(index + 1)...].filter(same) : []
        let gone = Set(queued.map(\.id)).union(pool.filter(same).map(\.id))
        guard !gone.isEmpty else { return [] }
        items = items.enumerated().filter { $0.offset <= index || !gone.contains($0.element.id) }.map(\.element)
        pool.removeAll { gone.contains($0.id) }
        return Array(gone)
    }

    func reset() { offlineEpoch += 1; handoffCurrentID = nil; items = []; error = nil; pool = []; resetTopUp() }
}
