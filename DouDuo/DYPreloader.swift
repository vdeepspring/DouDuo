// 预加载：提前缓冲后面几条（原来在 DouyinFeedView.swift 里）
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

// MARK: - 预加载（抖音同款：提前缓冲后面几条）

/// 当前条后面 N 条提前建好 AVPlayer 并缓冲开头几秒（不出声、不播放），滑到时页面直接接管 → 秒开。
/// 封面同时预取。窗口外的立即释放（硬解码会话有限，不能无限开）。
@MainActor
final class DYPreloader {
    /// 播放当前条时，后面 5 条已经建好播放器并开始取开头几秒，划过去直接起播。
    /// 上限 5 是资源账：每多一个 AVPlayerItem 就多一份缓冲和一路解码会话，
    /// 再往上（设置里缓存条数可到 10）只会吃内存和射频，起播并不会更快。
    /// 发热按档位降（serious 2、critical 1），蜂窝按流量策略降，不硬顶 5 条。
    static let maxPlayers = 5
    static var ahead: Int {
        // 对照用：DOUDUO_PRELOAD=<条数> 临时改预热条数；没设时行为不变
        if let n = ProcessInfo.processInfo.environment["DOUDUO_PRELOAD"].flatMap(Int.init), n >= 0 { return min(maxPlayers, n) }
        return min(maxPlayers, DYNetPolicy.current.preload)
    }
    /// 最近几条做「预解码首帧 + preroll」（更远的只备播放器）；但**数据一到就登记可播**，
    /// 这样「下一条没加载好就滑不动」不会变成每次都要滑两次
    /// 只给紧挨着的下一条预解码首帧（preroll 会把解码器跑起来）；再往后的只备好数据，划到前一条时自然轮到它。
    /// 以前 5 条都 preroll = 屏外同时开着好几个解码器（抖音做法：只解码可见页 + 下一页）
    static let prerollAhead = 1
    private var players: [String: AVPlayer] = [:]
    private var handedOut: Set<String> = []
    private var obs: [String: NSKeyValueObservation] = [:]
    /// 当前预热窗口里的条目（页面归还播放器时用来判断还要不要留着）
    private var window: [String: DYAweme] = [:]
    private var last: (items: [DYAweme], index: Int, localOnly: Bool)?
    /// 分帧预热的批次号。滑走/清理后旧批次必须作废，否则会把已经不在窗口里的条目又建回来。
    private var prepGeneration = 0
    /// 连续预热失败（双重重试都挂）时临时缩小窗口：网络已经被几条同时预热拖垮时，
    /// 再硬顶 5 条只会让正在播的这条也超时。60 秒内 2 次失败 → 2 分钟内只预热 2 条。
    private var failureTimes: [Date] = []
    private var penaltyUntil: Date?
    #if DEBUG
    var disabled = ProcessInfo.processInfo.environment["WUWEI_DEBUG_DOUYIN_NOPRELOAD"] == "1"
    #else
    let disabled = false
    #endif

    func update(_ items: [DYAweme], current index: Int, localOnly: Bool = false) {
        guard !disabled, items.indices.contains(index) else { return }
        // 同一条视频上的重复调用什么也不做：分页器每次重算几何都会调到，
        // 以前每帧都重建窗口数组、Set 和播放器字典。
        // 后面几条也要比：重排（换方向 / 改筛选）可能条数没变、内容换了，只比条数会漏掉新的下一条
        if let last, last.index == index, last.items.count == items.count, last.localOnly == localOnly {
            let watched = index...min(items.count - 1, index + Self.maxPlayers)
            if watched.allSatisfy({ last.items[$0].id == items[$0].id }) { return }
        }
        let th = ProcessInfo.processInfo.thermalState
        var ahead = th == .critical ? 1 : (th == .serious ? min(2, Self.ahead) : Self.ahead)
        if let until = penaltyUntil, until > Date() { ahead = min(ahead, 2) }
        // 当前这条也登记进边下边播：没预热到的当前条以前直接在线播，播放器会满速把整条拉完，
        // 下载不跟播放进度走（日志里一半以上的当前条走的是 https 直连）
        let cur = items[index]
        if cur.images.isEmpty, DYVideoCache.localURL(cur.id) == nil, let u = cur.play.flatMap(URL.init(string:)), !u.isFileURL {
            DYStreamStore.shared.register(cur, remote: u)
        }
        let lo = index + 1, hi = min(items.count - 1, index + ahead)
        let window = lo <= hi ? Array(items[lo...hi]) : []
        let ids = Set(window.map(\.id))
        self.window = Dictionary(window.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        last = (items, index, localOnly)
        // 下一条/下下条标成高优先级下载：它们可以抢预热，但不能抢当前条。
        if index + 1 < items.count {
            DYStreamStore.shared.setNext(Array(items[(index + 1)...].prefix(2).map(\.id)))
        } else {
            DYStreamStore.shared.setNext([])
        }
        // 离开窗口的：释放没被领走的；已领走的只要离当前 ≥2 条就不再记账（页面已经销毁）
        for (id, p) in players where !ids.contains(id) { release(id, p) }
        let near = Set(items[max(0, index - 1)...min(items.count - 1, index + 1)].map(\.id))
        handedOut = handedOut.filter { near.contains($0) || ids.contains($0) }
        DYStreamStore.shared.setKept(near.union(ids), owner: ObjectIdentifier(self))
        let pending = window.filter { players[$0.id] == nil && !handedOut.contains($0.id) }
        guard !pending.isEmpty else { return }
        prepGeneration &+= 1
        let generation = prepGeneration
        let nextID = index + 1 < items.count ? items[index + 1].id : nil
        // 紧挨着的下一条当帧建好（下一帧就可能要播）；后面几条分帧建。
        // 一次 update 里连建 5 个 AVPlayerItem 会在滑动那一帧集中做 IO 和对象初始化，
        // 分帧后每帧只干一个，滑走前的批次号作废，不会把旧窗口的条目又建回来。
        for a in pending where a.id == nextID {
            prepare(a, items: items, index: index, window: window, localOnly: localOnly)
        }
        let deferred = pending.filter { $0.id != nextID }
        guard !deferred.isEmpty else { return }
        Task { @MainActor [weak self] in
            for a in deferred {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, self.prepGeneration == generation,
                      self.window[a.id] != nil, self.players[a.id] == nil,
                      !self.handedOut.contains(a.id) else { continue }
                self.prepare(a, items: items, index: index, window: window, localOnly: localOnly)
            }
        }
    }

    /// 建一个预热播放器。只由 update()（含它的分帧批次）调用。
    private func prepare(_ a: DYAweme, items: [DYAweme], index: Int,
                         window: [DYAweme], localOnly: Bool) {
        guard a.images.isEmpty, let s = a.play, let url = URL(string: s) else {
            for c in a.images.prefix(4).compactMap(URL.init(string:)) { Task { _ = await ImageCache.shared.load(c) } }
            if !localOnly, a.liveVideos != nil {
                DYLiveClipStore.shared.prefetch(DYLiveClipStore.upcoming(
                    DYLiveClipStore.clips(a.liveVideos, alts: a.liveVideoAlts),
                    next: index + 1 < items.count && a.id == items[index + 1].id, cellular: DYNetPath.shared.cellular))
            }
            // 图文没有视频要解码，直接算「可播」，否则分页器会一直把它拦下（图文页根本划不过去）
            DYReadiness.mark(a.id)
            return
        }
        let local = DYVideoCache.localURL(a.id)
        if localOnly, local == nil {
            DYReadiness.mark(a.id)
            return
        }
        // 边下边播：预热的条经 ddstream 只取开头几秒（DYStreamPlan.horizon），划到才继续往后下
        let asset = local.map { AVURLAsset(url: $0) } ?? DYStream.asset(for: a, remote: url)
        let item = AVPlayerItem(asset: asset)
        // 紧挨着的下一条留 12 秒：够起播，又不会让播放器一路要到前瞻之外
        // （0 = 交给系统时，它会拼命往后要，被 ddstream 拦下就 park，划过去反而更慢）。
        // 再后面的留 8 秒，省流量（实际下多少仍由 ddstream 的允许范围决定）。
        item.preferredForwardBufferDuration = index + 1 < items.count && a.id == items[index + 1].id ? 12 : 8
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = true
        players[a.id] = p
        DDAudioPreloadPool.shared.prewarm(id: a.id, asset: asset, item: item)
        // 数据一到位就登记「可播」——分页器据此放行（这里是预热池，跟页面挂没挂载无关，
        // 所以窗口内的条目在滑到之前就已经是 ready 了）
        let nearIndex = window.firstIndex(where: { $0.id == a.id }) ?? 0
        obs[a.id] = item.observe(\.status, options: [.new]) { [weak self, weak p] it, _ in
            if it.status == .failed {
                // 预热失败
                let e = it.error as NSError?
                let src = (it.asset as? AVURLAsset)?.url
                DYLiveModel.log("DDPRELOADFAIL \(a.id.suffix(6)) local=\(src?.isFileURL ?? false) err=\(e?.domain ?? "-")/\(e?.code ?? 0) under=\((e?.userInfo[NSUnderlyingErrorKey] as? NSError).map { "\($0.domain)/\($0.code)" } ?? "-")")
                if localOnly {
                    DYReadiness.mark(a.id)
                } else {
                    DispatchQueue.main.async { [weak self, weak p] in
                        guard let self, let p, self.players[a.id] === p else { return }
                        self.retry(a, remote: url, wasLocal: src?.isFileURL ?? false)
                    }
                }
                return
            }
            guard it.status == .readyToPlay else { return }
            DYReadiness.mark(a.id)
            // 最近的几条再补一次 preroll，把首帧解码出来，滑过去就是真画面
            if nearIndex < Self.prerollAhead {
                DispatchQueue.main.async { p?.preroll(atRate: 1) { _ in } }
            }
        }
        if let c = a.cover.flatMap(URL.init(string:)) {
            // 封面类黑边填充：预热时顺手把封面色 / 模糊图算好缓存，页面出现时同步取到
            Task { _ = await DYCoverArt.load(c) }
        }
    }

    /// 页面起播时来领；领走后由页面负责释放
    func take(_ id: String) -> AVPlayer? {
        guard let p = players[id] else { return nil }
        // 失败的预热播放器不交给页面（交出去页面就拿着一个坏播放器等超时）
        if p.currentItem?.status == .failed { return nil }
        players.removeValue(forKey: id)
        obs.removeValue(forKey: id)?.invalidate()
        handedOut.insert(id)
        return p
    }

    /// 页面还没轮到播就被回收（惰性分页只留屏幕上那一两页）：把领走的播放器还回来，不销毁。
    /// 以前页面一回收播放器就跟着销毁，而这里还记着「已交给页面」不再重建 →
    /// 这条永远等不到「可播」，上滑被拦 3 次才放行（真机日志：刚启动时最常见）。
    /// 返回 false = 不收（已经不在预热窗口 / 播放器坏了），由页面自己销毁。
    func giveBack(_ id: String, _ p: AVPlayer) -> Bool {
        let wasOut = handedOut.remove(id) != nil
        guard !disabled, window[id] != nil, players[id] == nil,
              let item = p.currentItem, item.status != .failed,
              last?.localOnly != true || (item.asset as? AVURLAsset)?.url.isFileURL == true else {
            // 页面那份没了、这里也没有：窗口内的重新备一份
            if wasOut, window[id] != nil, players[id] == nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let last = self.last, self.window[id] != nil else { return }
                    self.update(last.items, current: last.index, localOnly: last.localOnly)
                }
            }
            return false
        }
        p.pause()
        p.isMuted = true
        players[id] = p
        if item.status == .readyToPlay {
            DYReadiness.mark(id)
        } else {
            obs[id] = item.observe(\.status, options: [.new]) { [weak self, weak p] it, _ in
                if it.status == .readyToPlay { DYReadiness.mark(id) }
                else if it.status == .failed {
                    DispatchQueue.main.async { [weak self, weak p] in
                        guard let self, let p, self.players[id] === p else { return }
                        self.retryReturned(id, player: p)
                    }
                }
            }
        }
        return true
    }

    private func retryReturned(_ id: String, player: AVPlayer) {
        if last?.localOnly == true {
            DYReadiness.mark(id)
            return
        }
        guard let a = window[id], let s = a.play, let url = URL(string: s) else { return }
        retry(a, remote: url, wasLocal: (player.currentItem?.asset as? AVURLAsset)?.url.isFileURL ?? false)
    }

    func clear() {
        prepGeneration &+= 1   // 作废还没跑完的分帧预热
        DYStreamStore.shared.setKept(nil, owner: ObjectIdentifier(self))
        for (id, p) in players { release(id, p) }
        DDAudioPreloadPool.shared.clear()
        handedOut.removeAll()
        window = [:]
        last = nil
    }

    /// 预热失败只重试一次：本地文件坏了就改用在线地址，在线失败就再建一次
    private var retried: Set<String> = []
    private func retry(_ a: DYAweme, remote: URL, wasLocal: Bool) {
        guard let old = players[a.id], !retried.contains(a.id) else { return }
        retried.insert(a.id)
        release(a.id, old)
        // 重试一律直连在线地址（ddstream 出问题时的退路）
        let item = AVPlayerItem(asset: DYMedia.asset(remote))
        item.preferredForwardBufferDuration = 15
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = true
        players[a.id] = p
        obs[a.id] = item.observe(\.status, options: [.new]) { [weak self, weak p] it, _ in
            if it.status == .failed {
                DYLiveModel.log("DDPRELOADFAIL2 \(a.id.suffix(6)) err=\((it.error as NSError?).map { "\($0.domain)/\($0.code)" } ?? "-")")
                // 两次都不行就别拦着用户了，放行给页面自己处理
                DYReadiness.mark(a.id)
                DispatchQueue.main.async { self?.noteFailure() }
                return
            }
            guard it.status == .readyToPlay else { return }
            DYReadiness.mark(a.id)
            DispatchQueue.main.async { p?.preroll(atRate: 1) { _ in } }
        }
        DYLiveModel.log("DDPRELOADRETRY \(a.id.suffix(6)) wasLocal=\(wasLocal) → 在线")
    }

    /// 预热连续失败：把窗口缩到 2 条，避免几条一起超时把正在播的这条也拖下水。
    private func noteFailure() {
        let now = Date()
        failureTimes = failureTimes.filter { now.timeIntervalSince($0) < 60 } + [now]
        guard failureTimes.count >= 2 else { return }
        failureTimes.removeAll()
        penaltyUntil = now.addingTimeInterval(120)
        DYLiveModel.log("DDPRELOADPENALTY 2 次预热失败，120 秒内只预热 2 条")
    }

    private func release(_ id: String, _ p: AVPlayer) {
        // 播放器都被释放了，就别再说它「可播」（否则分页器会放行到一条其实没准备好的）
        if !handedOut.contains(id) { DYReadiness.clear(id) }
        obs.removeValue(forKey: id)?.invalidate()
        DDAudioPreloadPool.shared.discard(id: id)
        p.pause()
        p.replaceCurrentItem(with: nil)
        players[id] = nil
    }
}
