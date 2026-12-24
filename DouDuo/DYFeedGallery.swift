import Foundation

/// 推荐流里的图文。
/// 网页推荐接口（tab/feed）几乎只给视频：2026-12 实测登录后 91 条里 0 条图文，换客户端标识也一样。
/// 图文改从「相似推荐」（related/recommend）要：拿推荐里的视频当起点，只留图文，隔几条视频插一条。
/// 起点要杂、每个起点只留两条、图文自己不当起点，否则题材会越走越窄。
@MainActor
final class DYFeedGallery {
    static let shared = DYFeedGallery()

    /// 每 10 条里 1 条：两条图文之间至少隔这么多条别的
    nonisolated static let gap = 9
    /// 插入点离当前条至少这么远：紧跟着的两条播放器已经备好，插在前面会白备
    nonisolated static let lead = 3
    /// 单张图多是一句心情配一张图，不要；点赞太少的多是冷门和商家号，也不要
    nonisolated static let minImages = 2
    nonisolated static let minLikes = 100
    nonisolated static let perSeed = 2
    /// 存货少于这么多才去要；一轮最多问几个起点
    nonisolated static let stockTarget = 2
    nonisolated static let seedsPerRound = 4

    private(set) var stock: [DYAweme] = []
    private var usedSeeds: Set<String> = []
    /// 最近问过的起点的作者：换着人问
    private var recentSeedAuthors: [String] = []
    /// 看完的视频（划走的不算），新的在后
    private var finished: [String] = []
    private var emptyRounds = 0
    private(set) var nextRound = Date.distantPast
    private(set) var fetching = false
    private var epoch = 0

    func noteFinished(_ id: String) {
        finished.removeAll { $0 == id }
        finished.append(id)
        if finished.count > 20 { finished.removeFirst() }
    }

    /// 换账号 / 重新登录：旧账号要来的不留
    func reset() {
        epoch += 1
        stock = []; usedSeeds = []; recentSeedAuthors = []; finished = []
        emptyRounds = 0; nextRound = .distantPast
    }

    nonisolated static func authorKey(_ a: DYAweme) -> String? {
        if let s = a.author.secUid, !s.isEmpty { return s }
        if let u = a.author.uid, !u.isEmpty, u != "0" { return u }
        return nil
    }

    /// 这条图文要不要
    nonisolated static func wanted(_ a: DYAweme) -> Bool {
        a.images.count >= minImages && a.stats.digg >= minLikes && a.live == nil && a.isAd != true
    }

    /// 选起点：看完 / 点赞过的和还没刷到的交替着来。划走的、图文、直播、广告、问过的不选，同作者不重复
    func pickSeeds(_ items: [DYAweme], current: Int, liked: Set<String>, limit: Int = DYFeedGallery.seedsPerRound) -> [DYAweme] {
        func usable(_ a: DYAweme) -> Bool {
            a.images.isEmpty && a.live == nil && a.isAd != true && a.play != nil && !usedSeeds.contains(a.id)
        }
        let enjoyed = items.prefix(current + 1).reversed().filter { usable($0) && (finished.contains($0.id) || liked.contains($0.id)) }
        let ahead = items.dropFirst(current + 1).filter(usable)
        var lists = [Array(enjoyed), Array(ahead)]
        var authors = Set(recentSeedAuthors), out: [DYAweme] = [], turn = 0
        while out.count < limit, lists.contains(where: { !$0.isEmpty }) {
            defer { turn += 1 }
            guard !lists[turn % 2].isEmpty else { continue }
            let a = lists[turn % 2].removeFirst()
            if let k = Self.authorKey(a), !authors.insert(k).inserted { continue }
            out.append(a)
        }
        return out
    }

    /// 一个起点要回来的：筛完最多留两条，和存货、列表都不重复。返回留下几条
    @discardableResult
    func accept(_ answer: [DYAweme], seed: DYAweme, feed: DYFeedModel) -> Int {
        usedSeeds.insert(seed.id)
        if let k = Self.authorKey(seed) {
            recentSeedAuthors.append(k)
            if recentSeedAuthors.count > 8 { recentSeedAuthors.removeFirst() }
        }
        var have = Set(feed.items.map(\.id)).union(feed.pool.map(\.id)).union(stock.map(\.id))
        var authors = Set(stock.compactMap(Self.authorKey))
        var n = 0
        for a in feed.unseen(feed.allowedRecommendations(answer.filter(Self.wanted))) where n < Self.perSeed {
            guard have.insert(a.id).inserted else { continue }
            if let k = Self.authorKey(a), !authors.insert(k).inserted { continue }
            stock.append(a)
            n += 1
        }
        return n
    }

    /// 下一个能插的位置（插在这个下标前面）；没有返回 nil。推荐自己带的图文也算一条
    nonisolated static func slot(in items: [DYAweme], current: Int) -> Int? {
        var since = gap / 2   // 刚打开时不用等满一轮
        for i in items.indices {
            since = items[i].images.isEmpty ? since + 1 : 0
            guard since >= gap, i + 1 >= current + lead else { continue }
            if items[(i + 1)...].prefix(gap / 2).contains(where: { !$0.images.isEmpty }) { continue }
            return i + 1
        }
        return nil
    }

    /// 把存货插到后面该有图文的位置。当前条和紧跟着的两条不动
    @discardableResult
    func weave(into feed: DYFeedModel, current: Int) -> Int {
        guard !stock.isEmpty, !feed.offlinePlayback, !feed.landscapeOnlyActive, feed.items.indices.contains(current) else { return 0 }
        // 排队期间用户可能改了屏蔽词，或在别处看过了
        let have = Set(feed.items.map(\.id)).union(feed.pool.map(\.id))
        stock = feed.unseen(feed.allowedRecommendations(stock)).filter { !have.contains($0.id) }
        var items = feed.items, placed = 0
        while !stock.isEmpty, let at = Self.slot(in: items, current: current) {
            let near = Set(items[max(0, at - 5)..<min(items.count, at + 5)].compactMap(Self.authorKey))
            let lastTags = Set(items[..<at].last { !$0.images.isEmpty }?.hashtagNames ?? [])
            let fits = stock.indices.filter { i in Self.authorKey(stock[i]).map { !near.contains($0) } ?? true }
            // 先挑话题和上一条图文不重样的，没有就按先来后到
            guard let i = fits.first(where: { lastTags.isDisjoint(with: stock[$0].hashtagNames ?? []) }) ?? fits.first else { break }
            items.insert(stock.remove(at: i), at: at)
            placed += 1
        }
        if placed > 0 {
            feed.items = items
            DYLiveModel.log("DDGALLERYMIX placed=\(placed) stock=\(stock.count) n=\(items.count) at=\(current)")
        }
        return placed
    }

    /// 一轮下来的间隔：有收获 20 秒，没收获 30、60、120、240、300 秒
    func noteRound(added: Int, now: Date = Date()) {
        emptyRounds = added > 0 ? 0 : emptyRounds + 1
        nextRound = now.addingTimeInterval(added > 0 ? 20 : min(300, 30 * pow(2, Double(min(emptyRounds, 5) - 1))))
    }
    /// 遇到验证停半小时，其他错误停 5 分钟；推荐照常刷
    func noteTrouble(captcha: Bool, now: Date = Date()) {
        nextRound = now.addingTimeInterval(captcha ? 1800 : 300)
    }

    /// 存货不够就去要一轮，一个一个问，够了就停。由推荐页的 2 秒定时器触发
    func topUp(_ bridge: DouyinBridge, feed: DYFeedModel, current: Int) async {
        guard !fetching, stock.count < Self.stockTarget, Date() >= nextRound,
              !feed.offlinePlayback, !feed.landscapeOnlyActive, !feed.loading else { return }
        let seeds = pickSeeds(feed.items, current: current, liked: feed.liked)
        guard !seeds.isEmpty else { return }
        fetching = true
        defer { fetching = false }
        let mine = epoch
        var added = 0
        for (i, seed) in seeds.enumerated() where stock.count < Self.stockTarget {
            if i > 0 { try? await Task.sleep(for: .milliseconds(1200)) }
            guard !Task.isCancelled, mine == epoch, !feed.offlinePlayback else { return }
            do {
                let answer = try await bridge.relatedGalleries(seed.id)
                guard mine == epoch else { return }
                let n = accept(answer, seed: seed, feed: feed)
                added += n
                DYLiveModel.log("DDGALLERYMIX seed=\(seed.id.suffix(6)) galleries=\(answer.count) kept=\(n) stock=\(stock.count)")
            } catch {
                guard mine == epoch else { return }
                let captcha = if case DYGalleryError.verify = error { true } else { false }
                noteTrouble(captcha: captcha)
                DYLiveModel.log("DDGALLERYMIX stop captcha=\(captcha) \(error.localizedDescription)")
                return
            }
        }
        noteRound(added: added)
    }
}

enum DYGalleryError: Error { case verify }
