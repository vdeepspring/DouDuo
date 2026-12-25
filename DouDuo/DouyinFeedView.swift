// 抖多：抖音第三方客户端。数据走抖音网页端接口，界面 / 播放全原生。
// - 一个看不见的 WKWebView（电脑版 UA）挂在抖音页面上，只当「签名代理」：在页面里发 XHR，
//   抖音自己的安全 SDK 自动补 a_bogus 等签名，签名算法跟着官方更新走，我们不用逆向。
// - 登录态与「网页版」共用 WKWebsiteDataStore.default()，在网页版登录后原生模式即带账号。
// - 推荐流：GET /aweme/v1/web/tab/feed/（网页首页「推荐」竖屏流，不用精选 module/feed）；
//   播放用 /aweme/v1/play/ 链接（302 到 CDN mp4，不需要 cookie，系统播放器直接播）。
// - 评论：GET /aweme/v1/web/comment/list/。
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

// MARK: - 数据

struct DYAweme: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let desc: String
    let width: Double
    let height: Double
    let duration: Double
    let play: String?
    /// 优先用同档的另一条地址，其次用默认清晰度，供主地址失败时重试。
    var playAlt: String? = nil
    /// 秒开用的低码率地址（冷启动先放它，高清好了再换）
    var playFast: String? = nil
    /// 省流量档：≥540p 里码率最低的一档（多为 H.265，约为高清的一半），用流量时边下边播用它
    var playSaver: String? = nil
    var gears: [Gear]? = nil
    struct Gear: Codable, Equatable, Sendable {
        let res: Int
        let url: String
    }
    /// 选中的清晰度说明（调试日志用）
    var q: String? = nil
    let cover: String?
    let images: [String]
    /// 实况照片：与 images 一一对应的短视频地址，非实况的那张为空串；整组都不是实况时为 nil
    var liveVideos: [String]? = nil
    /// 上面每段短视频的备用地址，同样逐张对齐，没有的为空串
    var liveVideoAlts: [String]? = nil
    let author: Author
    let stats: Stats
    let music: String
    /// 图文作品的背景音乐地址（视频作品不用它）
    var musicURL: String? = nil
    /// 背景音乐 id（收藏音乐用）、所属合集（收藏合集 / 看全集用）。旧缓存缺字段为空
    var musicID: String? = nil
    var mixID: String? = nil
    var mixName: String? = nil
    /// 该视频在你账号里是否已点赞 / 已收藏（未登录时一般没有这些字段）
    var userDigged: Int?
    let isCollect: Int?
    /// 0=视频 68=图文；上报观看时要带
    var awemeType: Int? = nil
    /// 抖音 digg / 批量取消接口的 item_type：107 = 西瓜视频 → 1，其余 0
    var diggItemType: Int { awemeType == 107 ? 1 : 0 }
    /// 作品原始发布时间（Unix 秒）；可选以兼容已保存的旧播放会话。
    var publishedAt: TimeInterval? = nil
    /// Optional work-level fields; old sessions remain decodable.
    var publicationCityCode: String? = nil
    var publicationCountry: String? = nil
    /// 保留平台返回的 AI 声明原文；没有标记不代表非 AI。
    var aiDeclaration: String? = nil
    /// Optional for compatibility with sessions saved before hashtag support.
    var hashtagNames: [String]? = nil
    /// 网页推荐里的广告（is_ads / raw_ad_data）。以前直接丢，现在保留并在简介下方标「广告」，设置可关（DYFeedExtras.adKey）
    var isAd: Bool? = nil
    /// 推荐流里混进来的直播间卡片（cell_room）。有值时这一页是直播，不是视频。
    var live: FeedLive? = nil
    struct FeedLive: Codable, Hashable, Sendable {
        let roomID: String
        var webRid: String = ""
        let title: String
        let owner: String
        var avatar: String? = nil
        var cover: String? = nil
        var viewers: String = ""
        var hls: [String: String] = [:]
        var flv: [String: String] = [:]
        var portrait: Bool = true
        var def: String? = nil
        var ownerSec: String? = nil
        var ownerUID: String? = nil
        var ownerFollow: Int? = nil
    }
    /// 视频挂的商品（小黄车）。来自 anchor_info.extra；没有商品为 nil。可选以兼容旧会话。
    var product: Product? = nil
    struct Product: Codable, Hashable, Sendable {
        let id: String
        let title: String
        var image: String? = nil
        var sales: Int? = nil
        /// 抖音 App 打开商品页用的 promotion_id（多数情况等于 product_id）
        var promotionId: String? = nil
        /// 抖音官方商品详情页（ecom.douyin.com），网页能直接下单
        let detailURL: String
    }

    func publicationText(now: Date = Date()) -> String? {
        guard let publishedAt, publishedAt.isFinite, publishedAt > 0,
              publishedAt <= now.timeIntervalSince1970 else { return nil }
        let age = now.timeIntervalSince1970 - publishedAt
        if age < 60 { return "刚刚发布" }
        if age < 3600 { return "\(Int(age / 60))分钟前发布" }
        if age < 86400 { return "\(Int(age / 3600))小时前发布" }
        if age < 604800 { return "\(Int(age / 86400))天前发布" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: publishedAt)) + " 发布"
    }

    /// 收起时的日期行：广告标记 · 日期 · 省份。今年的不写年份；发布地没查到就不写
    func compactMetadataText(place: String?, now: Date = Date()) -> String? {
        var date = publicationText(now: now).map { $0.replacingOccurrences(of: "发布", with: "").trimmingCharacters(in: .whitespaces) }
        if let publishedAt, let text = date, text.contains("-") {
            let day = Date(timeIntervalSince1970: publishedAt)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.dateFormat = Calendar.current.isDate(day, equalTo: now, toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
            date = formatter.string(from: day)
        }
        let province = place?.split(separator: "·").first.map(String.init)
        let parts = [isAd == true ? "广告" : nil, date, province].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    func metadataText(now: Date = Date()) -> String? {
        let parts = [isAd == true ? "广告" : nil, publicationText(now: now), aiDeclaration?.trimmingCharacters(in: .whitespacesAndNewlines)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    struct Author: Codable, Hashable { let name: String; let avatar: String?; let secUid: String?; var uid: String? = nil; var follow: Int? = nil; var follower: Int? = nil }
    struct Stats: Codable, Equatable { let digg: Int; let comment: Int; let collect: Int; let share: Int; var play: Int? = nil }

    /// 视频画面高宽比，不是界面方向。界面布局看容器尺寸 / size class。
    var isTallFrame: Bool { height > width * 1.05 }
    var videoAspect: Double {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return 0 }
        return width / height
    }
    var webURL: URL { URL(string: "https://www.douyin.com/video/\(id)")! }
    /// 图文配乐的几个地址：图文的 play / playAlt 也是配乐，只是换了服务器
    var galleryMusicURLs: [URL] {
        guard musicURL != nil, !images.isEmpty else { return [] }
        var out: [URL] = []
        for s in [musicURL, playAlt, play] { if let u = s.flatMap(URL.init(string:)), !out.contains(u) { out.append(u) } }
        return out
    }
}

/// 点赞/收藏的结果：成功 / 没登录 / 其它失败（带原因）
enum DYActionResult {
    case ok
    case notLoggedIn
    case failed(String)
}

// BEGIN DYDiggEvaluation
struct DYActionResp: Decodable {
    let status: Int
    let statusCode: Int?
    let msg: String?
    var hooked: Bool? = nil
    var verify: String? = nil
    var bdt: Int? = nil
}

enum DYDiggOutcome: Equatable {
    case ok
    case notLoggedIn
    case needsVerify(String)
    case needsRearm(String)
    case failed(String)
}

enum DYDiggEvaluator {
    /// 严格校验点赞回执：拒绝「HTTP 200 空回执 / 缺 status_code」被误判为成功，并识别挂钩缺失 / 风控验证
    static func evaluate(_ r: DYActionResp) -> DYDiggOutcome {
        if r.statusCode == 8 || (r.msg ?? "").contains("未登录") {
            return .notLoggedIn
        }
        if r.status == 200, r.statusCode == 0 {
            return .ok
        }
        if let decision = r.verify?.trimmingCharacters(in: .whitespacesAndNewlines), !decision.isEmpty {
            return .needsVerify(decision)
        }
        if (r.bdt ?? 0) != 0 {
            let reason = r.msg?.isEmpty == false ? r.msg! : "需要完成安全验证，请先在网页版完成验证后重试"
            return .failed(reason)
        }
        if r.hooked == false || r.status == 403 {
            let reason = r.msg?.isEmpty == false ? r.msg! : "HTTP \(r.status)"
            return .needsRearm(reason)
        }
        if let msg = r.msg, !msg.isEmpty {
            return .failed(msg)
        }
        if r.status == 200 && r.statusCode == nil {
            return .failed("抖音返回空响应，点赞未确认生效")
        }
        return .failed("HTTP \(r.status) / code \(r.statusCode ?? -1)")
    }
}
// END DYDiggEvaluation

struct DYComment: Identifiable, Decodable, Equatable {
    let id: String
    let text: String
    let name: String
    let avatar: String?
    let digg: Int
    let time: Double
    let replies: Int
    let ip: String?
    /// 评论作者的 sec_uid，用来认出「这条是我发的」（能删）。缺字段时为空。
    var sec: String? = nil
    /// 这条评论在账号里是否已赞。缺字段当未赞。
    var userDigged: Int? = nil
    /// 评论配图（image_list）与表情包贴纸（sticker），缺字段为空
    var images: [DYCommentImage]? = nil
    var sticker: DYCommentImage? = nil
    /// 定位评论时接口随一级评论一起带回的楼中楼（只在 insert_ids 请求里有）
    var pinned: [DYComment]? = nil
    /// 楼中楼被 insert_ids 直接顶到一级列表时，它所属的一级评论 cid（回复它要用）
    var parent: String? = nil
    /// 稳定作者 UID 与精确被回复目标；缺字段时不得猜测送达。
    var uid: String? = nil
    var replyTo: String? = nil
    /// 接口直接给的被回复者昵称（楼中楼回复他人时），目标没加载出来时兜底显示
    var replyToName: String? = nil
}

/// 评论里的一张图：缩略图用于列表，原图用于点开全屏
struct DYCommentImage: Decodable, Equatable, Hashable {
    let thumb: String
    let full: String
    let w: Double
    let h: Double
}

struct DYLiveRoom: Identifiable, Decodable, Equatable {
    let id: String
    let webRid: String
    let title: String
    let owner: String
    let avatar: String?
    let cover: String?
    let viewers: String
    var hls: [String: String]      // FULL_HD1 / HD1 / SD1 / SD2
    var flv: [String: String]? = nil
    let portrait: Bool
    var def: String? = nil
    /// 主播 sec_uid / uid / 关注状态：直播间顶部「关注」和点主播进主页用。旧数据没有就是 nil。
    var ownerSec: String? = nil
    var ownerUID: String? = nil
    var ownerFollow: Int? = nil

    /// 直播间主播当作作者用：打开原生主页、关注都走视频作者同一套。没有 sec_uid 时返回 nil。
    var ownerAuthor: DYAweme.Author? {
        guard let sec = ownerSec, !sec.isEmpty else { return nil }
        return DYAweme.Author(name: owner, avatar: avatar, secUid: sec,
                              uid: ownerUID?.isEmpty == false ? ownerUID : nil, follow: ownerFollow)
    }

    /// 有没有 VLC 能快速起播的 H.264 FLV（compatibleLiveFLV 只留明确标成 H.264 的）
    var hasFLV: Bool { !(flv ?? [:]).isEmpty }

    var isAudioOnly: Bool {
        let urls = Array(hls.values) + Array((flv ?? [:]).values)
        return !urls.isEmpty && urls.allSatisfy { $0.contains("/radio/") }
    }

    var bestHLS: URL? {
        for k in ["HD1", "FULL_HD1", "SD2", "SD1"] { if let s = hls[k], let u = URL(string: s) { return u } }
        return hls.values.first.flatMap(URL.init(string:))
    }
    var webURL: URL { URL(string: "https://live.douyin.com/\(webRid)")! }
}

extension DYLiveRoom {
    var followMetadata: DYFollowMetadata {
        DYFollowMetadata(id: id, webRid: webRid, title: title, owner: owner, avatar: avatar, cover: cover, viewers: viewers, portrait: portrait,
                         ownerSec: ownerSec, ownerUID: ownerUID, ownerFollow: ownerFollow)
    }

    init(_ metadata: DYFollowMetadata) {
        self.init(id: metadata.id, webRid: metadata.webRid, title: metadata.title, owner: metadata.owner,
                  avatar: metadata.avatar, cover: metadata.cover, viewers: metadata.viewers, hls: [:], portrait: metadata.portrait,
                  ownerSec: metadata.ownerSec, ownerUID: metadata.ownerUID, ownerFollow: metadata.ownerFollow)
    }

    init(playback resolved: DYLiveRoom, fallback: DYLiveRoom) {
        let meta = resolved.followMetadata.fillingEmpty(from: fallback.followMetadata)
        self.init(id: meta.id, webRid: meta.webRid, title: meta.title, owner: meta.owner, avatar: meta.avatar,
                  cover: meta.cover, viewers: meta.viewers, hls: resolved.hls, flv: resolved.flv, portrait: meta.portrait, def: resolved.def,
                  ownerSec: meta.ownerSec, ownerUID: meta.ownerUID, ownerFollow: meta.ownerFollow)
    }
}

private struct DYLiveResp: Decodable { let status: Int; let items: [DYLiveRoom] }

struct DYFollowLiveResult: Equatable {
    var kind: DYFollowLiveKind
    var items: [DYLiveRoom]
    var status: Int
    var stats: DYFollowLiveStats?
    var fromCache = false
    var stale = false
}

private struct DYFollowLivePayload: Decodable {
    let status: Int
    let items: [DYLiveRoom]
    let stats: DYFollowLiveStats?
}

/// 直播专区（网页版「游戏」下的专区；id 取自 live.douyin.com/categorynew/4_103_1_<id>）
/// shortcut: 写死网页版游戏页上的几个专区，网页改版/要别的分类时再从页面里抓
struct DYLiveZone: Hashable {
    let id: String, type: String, name: String
    static let all: [DYLiveZone] = [
        ("1010017", "无畏契约"), ("1011032", "三角洲行动"), ("1010045", "王者荣耀"), ("1010014", "英雄联盟"),
        ("1010032", "和平精英"), ("1010037", "穿越火线"), ("1010026", "绝地求生"), ("1010146", "QQ飞车端游"),
    ].map { DYLiveZone(id: $0.0, type: "1", name: $0.1) }
}

private struct DYFeedPage: Decodable { let status: Int; let items: [DYAweme]; let hasMore: Bool; let msg: String?; var diag: String? = nil; var mix: String? = nil }
private struct DYCommentPage: Decodable { let status: Int; let items: [DYComment]; let cursor: Int; let hasMore: Bool; let total: Int; let msg: String? }

enum DYError: LocalizedError {
    case notReady, blocked(String), bad(String)
    var errorDescription: String? {
        switch self {
        case .notReady: "抖音页面还没加载好"
        case .blocked(let m): "抖音拦截了请求（\(m)），在「网页版」里过一下验证或登录后重试"
        case .bad(let m): m
        }
    }
}

// MARK: - 签名代理（隐藏网页）

@MainActor
final class DouyinBridge: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var ready = false
    /// 签名完成：签名页已加载、安全 SDK 已接管 XHR+fetch、本页登录凭证已刷新（/passport/token/beat/web）。
    /// 没完成前不许发评论。
    @Published private(set) var signReady = false
    /// 这一轮签名从什么时候开始（倒计时用）
    @Published private(set) var signStartedAt = Date()
    private var signGen = 0
    private var signPreparing = false
    /// 只在 `reload` 推进。界面用它清掉上一账号的关注直播，不代表登录态本身。
    @Published private(set) var followSession = 0
    @Published private(set) var authorFollowStates: [String: Bool] = [:]

    func rememberFollow(_ author: DYAweme.Author, followed: Bool) {
        if let sec = author.secUid, !sec.isEmpty { authorFollowStates[sec] = followed }
        if let uid = author.uid, !uid.isEmpty { authorFollowStates[uid] = followed }
    }
    let web: WKWebView
    private final class ReadyWait {
        let resume: () -> Void
        var done = false
        init(_ cont: CheckedContinuation<Void, Never>) { resume = { cont.resume() } }
        func finish() {
            guard !done else { return }
            done = true
            resume()
        }
    }
    private var readyWaiters: [ReadyWait] = []
    private var pageFailCount = 0

    private let startURL: URL
    private var liveContext: DouyinBridge?

    override convenience init() {
        self.init(startURL: URL(string: "https://www.douyin.com/jingxuan")!)
    }

    /// 主签名页（App 里第一个按默认地址建的桥）：转发面板的「复制短链」、收藏后的「加入收藏夹」这些没有直接拿到桥的地方用
    static weak var primary: DouyinBridge?

    init(startURL: URL) {
        self.startURL = startURL
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        // 隐藏签名页只要接口，不要视频：⚠️ 不能设 allowsInlineMediaPlayback=false——
        // 抖音页自动播放时会弹系统全屏播放器盖住整个原生界面（UI 测试实测）。改成允许内联 + 脚本禁掉所有媒体播放
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = false
        cfg.userContentController.addUserScript(WKUserScript(source: Self.noMediaJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        DYTrustLogin.install(in: cfg)   // 签名页上弹「是否保存登录信息？」也默认点「保存」
        DYLogoutBlock.install(in: cfg)  // 后台签名页无人操作，不许它自己调抖音登出
        DYKeyStateProbe.install(in: cfg, tag: "signer")
        DYWriteCapture.install(in: cfg)
        DYIMSendCapture.install(in: cfg)
        cfg.userContentController.addUserScript(WKUserScript(source: Self.beatWatchJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: cfg)
        web.customUserAgent = DouyinWeb.userAgent
        super.init()
        web.navigationDelegate = self
        if Self.primary == nil, startURL.host == "www.douyin.com" { Self.primary = self }
        reload()
    }

    func reload() {
        #if DEBUG
        // Layout fixtures must not bootstrap the live website or share its request budget.
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            ready = true
            // UI 测试：DOUDUO_SIGN_DELAY=<秒> 模拟签名还没完成，到点自动完成
            if let d = ProcessInfo.processInfo.environment["DOUDUO_SIGN_DELAY"].flatMap(Double.init), d > 0 {
                signReady = false
                signStartedAt = Date()
                UserDefaults.standard.set(d, forKey: Self.signSecsKey)
                Task { @MainActor in try? await Task.sleep(for: .seconds(d)); self.signReady = true; DYLiveModel.log("DDSIGN ready fixture") }
            } else {
                signReady = true
            }
            return
        }
        #endif
        authorFollowStates = [:]
        // 登录态可能已换成别的账号：自己的 sec_uid 下次用到时重新读
        selfSecCache = nil
        followSessionCache.invalidate()
        followSession = followSessionCache.generation
        ready = false
        pageFailCount = 0
        markSignPending()
        web.load(URLRequest(url: startURL))
        liveContext?.reload()
    }

    /// 直播专区请求在 live.douyin.com 的网页 SDK 中发出，共享真实登录态，避免跨域签名/请求被拒。
    private func callLive(_ body: String, args: [String: Any]) async throws -> Data {
        if liveContext == nil {
            let context = DouyinBridge(startURL: URL(string: "https://live.douyin.com/")!)
            context.web.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
            web.superview?.addSubview(context.web)
            liveContext = context
        }
        guard let context = liveContext, context.web.superview != nil else { throw DYError.notReady }
        return try await context.call(body, args: args, attempts: 1)
    }

    // WebKit 在后台回收页面后可以自行载入新文档，未必经过 reload()。
    // 仅在新文档实际替换旧页面时失效，取消导航不影响仍在使用的页面。
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard startURL.host == "www.douyin.com" else { return }
        ready = false
        markSignPending()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let gen = signGen
        // 安全 SDK 在 load 之后还要初始化一小会儿
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.signGen == gen else { return }
            self.ready = true
            self.pageFailCount = 0
            self.releaseReadyWaiters()
            // 签名 SDK 完全挂好（XHR + fetch 都被接管）后再把整页 DOM 清空：隐藏页面不再持续渲染
            // （真机上 WebContent 曾占约 43% 一个核，手机发烫）。
            // 以前固定 1.2 秒就清：SDK 的 fetch 挂钩还没装上就被清掉，之后评论 POST 一律 200 空回执（发不出去）。
            Task { @MainActor in
                #if DEBUG
                if ProcessInfo.processInfo.environment["DOUDUO_HOOKPROBE"] == "1" {
                    DYLiveModel.log("DDHOOK start \(await self.writeHookState())")
                    if self.startURL.host == "www.douyin.com", !Self.hookProbeStarted {
                        Self.hookProbeStarted = true
                        Task { @MainActor in try? await Task.sleep(nanoseconds: 3_000_000_000); _ = await self.ensureWriteReady() }
                    }
                }
                #endif
                guard gen == self.signGen else { return }
                let hooked = await self.waitWriteHooks(seconds: 10)
                guard gen == self.signGen else { return }
                let state = await self.writeHookState()
                if hooked { await self.finishSigning(gen: gen) }
                guard gen == self.signGen else { return }
                self.web.evaluateJavaScript(Self.quietPageJS) { r, _ in
                    DYLiveModel.log("DDQUIET \(r.map { String(describing: $0) } ?? "nil") hooked=\(hooked) \(state) \(self.startURL.host ?? "")")
                }
                if DDPerfExperiment.on("SIGNFREEZE") {
                    self.web.evaluateJavaScript(DYChatWebSession.freezeJS) { r, _ in
                        DYLiveModel.log("DDPERF signer freeze \(r.map { String(describing: $0) } ?? "nil")")
                    }
                }
                if DDPerfExperiment.on("SIGNTINY") {
                    self.web.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
                    DYLiveModel.log("DDPERF signer tiny")
                }
            }
        }
    }

    #if DEBUG
    private static var hookProbeStarted = false
    #endif

    /// 记下本页登录凭证刷新（/passport/token/beat/web）完成的时间。只读 Resource Timing，不碰 XHR/fetch
    /// （否则会干扰「SDK 是否接管」的判断），不记 URL 参数和内容。
    static let beatWatchJS = #"""
    (() => { try { window.__ddBeatAt = 0;
      const seen = l => { for (const e of l) if (/\/passport\/token\/beat\/web/.test(e.name) && e.responseEnd > 0) window.__ddBeatAt = Date.now(); };
      new PerformanceObserver(x => seen(x.getEntries())).observe({ type: 'resource', buffered: true }); } catch (e) {} })();
    """#

    private func markSignPending() {
        signGen += 1
        signStartedAt = Date()
        if signReady { signReady = false }
    }

    /// 实测的签名耗时（秒，平滑后），给「约 N 秒」用；没有记录时按 12 秒估
    static let signSecsKey = "douduo_sign_secs_v1"
    var signEstimateSecs: Double {
        let v = UserDefaults.standard.double(forKey: Self.signSecsKey)
        return v > 0 ? v : 12
    }
    /// 还要等几秒（至少 1；超过估计时返回 nil = 马上就好）
    func signSecondsLeft(now: Date = Date()) -> Int? {
        let left = signEstimateSecs - now.timeIntervalSince(signStartedAt)
        return left > 0.5 ? Int(left.rounded(.up)) : nil
    }

    /// 签名 SDK 挂好后，再等本页登录凭证刷新完（最多 12 秒，没等到也放行并记日志）
    private func finishSigning(gen: Int) async {
        guard startURL.host == "www.douyin.com", ready, gen == signGen, !signReady else { return }
        let t0 = Date()
        var beat = false
        while Date().timeIntervalSince(t0) < 12, gen == signGen {
            let at = (try? await web.evaluateJavaScript("window.__ddBeatAt || 0")) as? Double ?? 0
            if at > 0 { beat = true; break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        guard gen == signGen else { return }
        if beat { try? await Task.sleep(nanoseconds: 500_000_000) }  // 给 SDK 一点时间把新凭证落盘
        guard gen == signGen, !signReady else { return }
        signReady = true
        #if DEBUG
        // 干跑抓包：签名页就绪后让网页「发」一条评论，但 DRYRUN 拦住不发出去，只记录安全 SDK 加的头
        if DYWriteCapture.dryRun, let aw = ProcessInfo.processInfo.environment["DOUDUO_CAPTURE_PUBLISH"], !aw.isEmpty {
            Task { @MainActor in
                _ = try? await self.call(Self.capturePublishJS, args: ["id": aw, "text": "dryrun", "reply": "0", "replyTo": "0",
                                                                     "imgUri": "", "imgW": "0", "imgH": "0", "imgFmt": ""], attempts: 1)
                // 用网页那条的同一秒时间戳算原生签名，便于逐字节比对
                await DYWriteCapture.logNative(path: "/aweme/v1/web/comment/publish", web: self.web, now: DYWriteCapture.lastWebTimestamp())
                DYLiveModel.log("DDCAPTURE publish dry-run done")
            }
        }
        #endif
        // 记下这次从开页到签名完成用了多久，下次的「约 N 秒」更准（新旧各半，限 3–30 秒）
        let took = min(max(Date().timeIntervalSince(signStartedAt), 3), 30)
        let old = UserDefaults.standard.double(forKey: Self.signSecsKey)
        UserDefaults.standard.set(old > 0 ? (old + took) / 2 : took, forKey: Self.signSecsKey)
        DYLiveModel.log("DDSIGN ready took=\(Int(took))s beat=\(beat ? 1 : 0) waitMs=\(Int(Date().timeIntervalSince(t0) * 1000))")
    }

    /// 用户点发送时签名还没完成：在后台把签名页准备好（挂钩没装上就重开），完成后 signReady 变 true
    func prepareSigning() async {
        guard !signReady, !signPreparing else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" { return }
        #endif
        signPreparing = true
        defer { signPreparing = false }
        if await ensureWriteReady() { await finishSigning(gen: signGen) }
    }

    /// 页面安全 SDK 是否已同时接管 XHR 和 fetch（写接口签名靠它）
    private static let hookStateJS = #"""
    (() => { const n = f => { try { return !/native code/.test(f().toString()) } catch (e) { return false } };
      return 'a' + (typeof window.byted_acrawler !== 'undefined' ? 1 : 0) + 'x' + (n(() => XMLHttpRequest.prototype.send) ? 1 : 0)
        + 'f' + (n(() => window.fetch) ? 1 : 0); })()
    """#

    /// a1x1f1 = SDK 对象在、XHR 与 fetch 都已被接管
    func writeHookState() async -> String {
        ((try? await web.evaluateJavaScript(Self.hookStateJS)) as? String) ?? "?"
    }

    func writeHooksReady() async -> Bool { await writeHookState() == "a1x1f1" }

    @discardableResult
    func waitWriteHooks(seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await writeHooksReady() { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    /// 写操作（发评论）前确认签名页完整：抖音安全 SDK 在 WKWebView 里每次加载不一定把 fetch 挂钩装上，
    /// 没装上的那一轮发评论会被抖音 200 空回执静默丢弃（真机日志：成功的发送全是 fetchHooked=true，失败的全是 false）。
    /// 这里只在发送前检查，没装全就重开签名页再等，最多 3 轮；不会重发已经发出的请求，所以不会重复评论。
    @discardableResult
    func ensureWriteReady() async -> Bool {
        // 原生登录的会话：写接口完全由 App 自己签名，不需要等网页签名页（以前这里会白等约 30 秒）
        if await MainActor.run(body: { DYNativeTicket.hasTicket }) { return true }
        await waitReady()
        if await waitWriteHooks(seconds: 2) { return true }
        for round in 1...3 {
            DYLiveModel.log("DDSEND rearm round=\(round) state=\(await writeHookState())")
            // 只重开签名页本身：不动直播页、不清关注缓存（reload() 会让界面以为换了账号）
            ready = false
            markSignPending()
            web.load(URLRequest(url: startURL))
            await waitReady()
            if await waitWriteHooks(seconds: 8) {
                DYLiveModel.log("DDSEND rearm ok round=\(round)")
                return true
            }
        }
        DYLiveModel.log("DDSEND rearm gave-up state=\(await writeHookState())")
        return false
    }

    /// 写请求被拒（403）后重开签名页一次，等挂钩装好再放行；原生登录的会话不经过签名页，直接放行。
    func rearmWritePage() async -> Bool {
        if await MainActor.run(body: { DYNativeTicket.hasTicket }) { return true }
        ready = false
        markSignPending()
        web.load(URLRequest(url: startURL))
        await waitReady()
        let ok = await waitWriteHooks(seconds: 8)
        DYLiveModel.log("DDSEND rearm-after-403 ok=\(ok)")
        return ok
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let s = action.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["http", "https", "about", "blob", "data"].contains(s) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        notePageLoadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        notePageLoadFailed(error)
    }

    /// 首屏在权限弹窗期间失败时不要把 `waitReady` 挂死。取消（自己 reload 引起的 -999）忽略。
    private func notePageLoadFailed(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        DYLiveModel.log("DDPAGE fail code=\(ns.code) host=\(startURL.host ?? "")")
        guard !ready else { return }
        pageFailCount += 1
        if pageFailCount >= 3 { releaseReadyWaiters() }
    }

    /// 签名页还没就绪就再载一次。授权回到前台后调用，避免第一次加载失败后一直等不到 ready。
    func reloadIfStalled() {
        guard !ready else { return }
        pageFailCount = 0
        ready = false
        markSignPending()
        web.load(URLRequest(url: startURL))
        DYLiveModel.log("DDPAGE reload stalled host=\(startURL.host ?? "")")
    }

    private func releaseReadyWaiters() {
        let waiting = readyWaiters
        readyWaiters.removeAll()
        waiting.forEach { $0.finish() }
    }

    private func waitReady() async {
        if ready { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let wait = ReadyWait(cont)
            readyWaiters.append(wait)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, !wait.done else { return }
                self.readyWaiters.removeAll { $0 === wait }
                wait.finish()
                DYLiveModel.log("DDPAGE wait-timeout host=\(self.startURL.host ?? "")")
            }
        }
    }

    /// 在抖音页面里发请求（页面 SDK 自动签名），JS 端把大 JSON 裁成精简结构再回传
    func call(_ body: String, args: [String: Any], attempts: Int = 3) async throws -> Data {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            throw DYError.bad("本地标签回归已禁用网络请求")
        }
        #endif
        let isWrite = DYNativeJS.isWrite(body)
        let hasNativeTicket = DYNativeTicket.hasTicket
        // 读脚本和原生登录的写脚本优先在原生引擎里跑；原生票据写失败时绝不回落到 Safari 网页，防止双端环境混用伤登录态
        if DYNative.enabled, let name = DYNativeJS.name(of: body) {
            let started = Date()
            if let s = await DYNativeJS.shared.run(prelude: Self.requestJS, body: body, args: args, name: name),
               let d = s.data(using: .utf8) {
                let blocked = await MainActor.run { DYNative.lastReadCaptcha.map { $0.at >= started } ?? false }
                if !blocked || DYNative.nativeOnly || (isWrite && hasNativeTicket) { return d }
                DYLiveModel.log("DDNATIVEJS captcha-fallback name=\(name) → page")
            } else if DYNative.nativeOnly || (isWrite && hasNativeTicket) {
                throw DYError.bad("原生接口失败：\(name)")
            }
        } else if DYNative.nativeOnly, !DYNativeJS.isPageOnly(body), !isWrite {
            // 这段脚本依赖网页（DOM / 页面 SDK），原生跑不了：只走原生模式下照实报出来
            let tag = DYNativeJS.path(of: body) ?? "页面脚本"
            DYLiveModel.log("DDNATIVEJS needs-page \(tag)")
            throw DYError.bad("这项还没接原生：\(tag)")
        }
        await waitReady()
        let script = Self.requestJS + (isWrite && !DYNativeJS.isPostRead(body) ? Self.bindingJS : "") + body
        var lastErr: Error = DYError.notReady
        for attempt in 0..<attempts {
            do {
                // 大响应（如消息列表 ~150KB）冷网络下求值慢，失败时记录真实错误码便于定位
                let r = try await web.callAsyncJavaScript(script, arguments: args, contentWorld: .page)
                guard let s = r as? String, let d = s.data(using: .utf8) else { throw DYError.bad("返回为空") }
                if s == Self.unboundReply {  // 没发出去，也不用重试：已经等满 10 秒
                    DYLiveModel.log("DDWRITE unsent \(DYNativeJS.path(of: body) ?? "-") state=\(await writeHookState())")
                    lastErr = DYError.bad("抖音网页签名尚未就绪，请稍后重试")
                    break
                }
                return d
            } catch {
                lastErr = error
                #if DEBUG
                DYLiveModel.log("DDCALL err code=\(String(describing: (error as? WKError)?.code)) \(error.localizedDescription) attempt=\(attempt)")
                #endif
                try? await Task.sleep(nanoseconds: UInt64(600_000_000 * (attempt + 1)))
            }
        }
        throw lastErr
    }

    private var refreshIndex = 0

    /// 观看上报：跟网页版一样，起播时报播放(aweme/stats)、登录时写观看历史(history/write)。
    /// 不上报，账号就学不到你在抖多里看了什么，推荐会和 App 越走越远。
    func reportWatch(_ a: DYAweme, preID: String?, preSeen: Bool) async {
        let d = try? await call(Self.watchJS, args: [
            "id": a.id, "type": String(a.awemeType ?? 0), "author": a.author.uid ?? "",
            "pre": preID ?? "", "seen": preSeen ? "1" : "0"], attempts: 1)
        #if DEBUG
        DYLiveModel.log("DDWATCH \(a.id) \(d.flatMap { String(data: $0, encoding: .utf8) } ?? "fail")")
        #endif
    }
    /// 自己的 sec_uid（拉「喜欢」列表要用）
    var selfSecCache: String?

    /// 后台「真人方式」评论页也用同一份：只要评论区，不要视频声音和全屏
    static var composerNoMediaJS: String { noMediaJS }

    private static let noMediaJS = """
    (() => {
      const P = HTMLMediaElement.prototype;
      P.play = function () { try { this.muted = true; this.pause(); } catch (e) {} return Promise.resolve(); };
      const V = HTMLVideoElement.prototype;
      // 签名页绝不能占用原生全屏播放器；部分网站会直接请求全屏而不调用 play()。
      V.webkitEnterFullscreen = V.webkitEnterFullScreen = function () {};
      for (const key of ['requestFullscreen', 'webkitRequestFullscreen', 'webkitRequestFullScreen']) {
        Element.prototype[key] = function () { return Promise.resolve(); };
      }
      const kill = () => document.querySelectorAll('video,audio').forEach(v => { try {
        v.muted = true; v.pause(); v.removeAttribute('autoplay'); v.preload = 'none';
        v.playsInline = true; v.setAttribute('playsinline', ''); v.setAttribute('webkit-playsinline', '');
      } catch (e) {} });
      const observe = () => {
        kill();
        if (document.documentElement) new MutationObserver(kill).observe(document.documentElement, { childList: true, subtree: true });
      };
      document.addEventListener('DOMContentLoaded', observe);
      if (document.documentElement) observe();
    })();
    """

    func fetchFeed() async throws -> (items: [DYAweme], hasMore: Bool) {
        refreshIndex += 1
        #if DEBUG
        // 复现「开 App 时拉推荐失败」：前 N 次直接当网络失败（DOUDUO_FAIL_FEED=N）
        if let n = ProcessInfo.processInfo.environment["DOUDUO_FAIL_FEED"].flatMap(Int.init), refreshIndex <= n {
            DYLiveModel.log("DDFEED idx=\(refreshIndex) tab s=-1 signed=false len=0 more=false msg= (DOUDUO_FAIL_FEED)")
            throw DYError.blocked("HTTP -1")
        }
        #endif
        let args: [String: Any] = ["refresh": String(refreshIndex)]
        let p = try JSONDecoder().decode(DYFeedPage.self, from: try await call(Self.tabFeedJS, args: args))
        DYLiveModel.log("DDFEED idx=\(refreshIndex) \(p.diag ?? "-") more=\(p.hasMore) msg=\(p.msg ?? "-")")
        if let mix = p.mix { DYLiveModel.log("DDFEEDMIX idx=\(refreshIndex) \(mix)") }
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        if p.items.isEmpty, let m = p.msg, !m.isEmpty { throw DYError.blocked(m) }
        return (p.items, p.hasMore)
    }

    /// 真点赞 / 取消喜欢（网页签名 SDK 或原生票据签名，禁止静默吞掉 200 空回执）
    func digg(_ id: String, like: Bool, itemType: Int = 0) async throws -> DYActionResult {
        let nativeWrite = DYNativeTicket.hasTicket
        if !nativeWrite {
            guard await ensureWriteReady() else {
                #if DEBUG
                ddWrite("DDACT digg abort not-ready id=\(id) like=\(like) itemType=\(itemType)")
                #endif
                return .failed("签名页未就绪，点赞未发送")
            }
        }
        let args: [String: Any] = ["id": id, "type": like ? "1" : "0", "itemType": String(itemType)]
        func requestOnce() async throws -> DYDiggOutcome {
            let d = try await call(Self.diggJS, args: args, attempts: 1)
            let r = try JSONDecoder().decode(DYActionResp.self, from: d)
            #if DEBUG
            ddWrite("DDACT digg id=\(id) like=\(like) itemType=\(itemType) status=\(r.status) code=\(r.statusCode ?? -1) hooked=\(r.hooked.map { $0 ? 1 : 0 } ?? -1) bdt=\(r.bdt ?? 0) vp=\(r.verify != nil ? 1 : 0) msg=\(r.msg ?? "-")")
            #endif
            return DYDiggEvaluator.evaluate(r)
        }

        var outcome = try await requestOnce()
        if case .needsRearm(let why) = outcome {
            guard !nativeWrite, await rearmWritePage() else { return .failed(why) }
            outcome = try await requestOnce()
        }
        if case .needsVerify(let decision) = outcome {
            DYLiveModel.log("DDACT digg verify-required id=\(id) like=\(like)")
            switch await DYPassportVerify.run(decision: decision) {
            case .passed:
                if nativeWrite { await DYCookieJar.shared.pullFromWebKit(tag: "digg") }
                outcome = try await requestOnce()
            case .cancelled:
                return .failed("已取消身份验证")
            case .failed(let why):
                return .failed("身份验证没完成（\(why)）")
            }
        }
        switch outcome {
        case .ok: return .ok
        case .notLoggedIn: return .notLoggedIn
        case .needsVerify: return .failed("验证通过了，但抖音仍要求验证，请稍后再试")
        case .needsRearm(let why), .failed(let why): return .failed(why)
        }
    }

    /// 不感兴趣：网页版同一个接口（commit/dislike/item），抖音据此减少同类推荐
    func dislike(_ id: String) async throws -> DYActionResult {
        let d = try await call(Self.dislikeJS, args: ["id": id], attempts: 2)
        let r = try JSONDecoder().decode(DYActionResp.self, from: d)
        #if DEBUG
        ddWrite("DDACT dislike id=\(id) status=\(r.status) code=\(r.statusCode ?? -1) msg=\(r.msg ?? "-")")
        #endif
        return Self.interpret(r)
    }

    /// 统一解读：status_code 8 = 用户未登录；0 = 成功
    private static func interpret(_ r: DYActionResp) -> DYActionResult {
        if r.status == 200, (r.statusCode ?? 0) == 0 { return .ok }
        if r.statusCode == 8 || (r.msg ?? "").contains("未登录") { return .notLoggedIn }
        return .failed(r.msg?.isEmpty == false ? r.msg! : "HTTP \(r.status) / code \(r.statusCode ?? -1)")
    }

    /// 真收藏 / 取消收藏
    func favorite(_ id: String, add: Bool) async throws -> DYActionResult {
        #if DEBUG
        ddWrite("DDACT fav start id=\(id) add=\(add)")
        #endif
        let d = try await call(Self.favJS, args: ["id": id, "action": add ? "1" : "0"])
        #if DEBUG
        ddWrite("DDACT fav raw \(String(data: d, encoding: .utf8)?.prefix(200) ?? "-")")
        #endif
        let r = try JSONDecoder().decode(DYActionResp.self, from: d)
        #if DEBUG
        ddWrite("DDACT fav id=\(id) add=\(add) status=\(r.status) code=\(r.statusCode ?? -1) msg=\(r.msg ?? "-")")
        #endif
        return Self.interpret(r)
    }

    #if DEBUG
    /// 模拟器扫码登录：直接走抖音 SSO 的二维码接口，二维码存 Documents/qr.png，扫完自动跳 redirect 落 cookie
    func debugQRLogin() async {
        await waitReady()
        let getJS = #"""
        const r = await fetch('https://sso.douyin.com/get_qrcode/?service=' + encodeURIComponent('https://www.douyin.com') + '&need_logo=false&need_short_url=false&aid=6383&account_sdk_source=sso&language=zh', { credentials: 'include' });
        const t = await r.text();
        return t;
        """#
        guard let raw = try? await web.callAsyncJavaScript(getJS, arguments: [:], contentWorld: .page) as? String,
              let d = raw.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let data = j["data"] as? [String: Any],
              let b64 = data["qrcode"] as? String, let token = data["token"] as? String,
              let png = Data(base64Encoded: b64) else {
            DYLiveModel.log("DDQR get 失败 \((try? await web.callAsyncJavaScript(getJS, arguments: [:], contentWorld: .page)) as? String ?? "nil")")
            return
        }
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("qr.png")
        try? png.write(to: u)
        DYLiveModel.log("DDQR 二维码已生成 token=\(token.prefix(8))")
        let checkJS = #"""
        const r = await fetch('https://sso.douyin.com/check_qrconnect/?service=' + encodeURIComponent('https://www.douyin.com') + '&token=' + token + '&need_logo=false&aid=6383&account_sdk_source=sso&language=zh', { credentials: 'include' });
        return await r.text();
        """#
        for _ in 0..<100 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let s = try? await web.callAsyncJavaScript(checkJS, arguments: ["token": token], contentWorld: .page) as? String,
                  let cd = s.data(using: .utf8), let cj = try? JSONSerialization.jsonObject(with: cd) as? [String: Any],
                  let dd = cj["data"] as? [String: Any] else { continue }
            let st = "\(dd["status"] ?? "?")"
            DYLiveModel.log("DDQR status=\(st)")
            if let redirect = dd["redirect_url"] as? String, let ru = URL(string: redirect), !redirect.isEmpty {
                DYLiveModel.log("DDQR 已确认，跳转落 cookie")
                web.load(URLRequest(url: ru))
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                reload()
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if let me = try? await selfProfile() { DYLiveModel.log("DDQR 登录成功 \(me.name)") }
                else { DYLiveModel.log("DDQR 跳转后仍未登录") }
                return
            }
            if st == "5" || st == "4" { DYLiveModel.log("DDQR 二维码过期"); return }
        }
    }

    /// 调试：把真机登录态导出 / 导入到模拟器（只在 DEBUG，本机两台设备之间搬，不上传）
    func debugExportCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let cs = await store.allCookies().filter { $0.domain.contains("douyin") }
        let arr: [[String: Any]] = cs.map { c in
            var p: [String: Any] = ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path,
                                    "secure": c.isSecure, "httpOnly": c.isHTTPOnly]
            if let e = c.expiresDate { p["expires"] = e.timeIntervalSince1970 }
            return p
        }
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dd-cookies.json")
        if let d = try? JSONSerialization.data(withJSONObject: arr) { try? d.write(to: u) }
        DYLiveModel.log("DDCK export \(arr.count) sessionid=\(cs.contains { $0.name == "sessionid" })")
    }

    func debugImportCookies() async {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dd-cookies.json")
        guard let d = try? Data(contentsOf: u), let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
            DYLiveModel.log("DDCK import 没有文件"); return
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        var n = 0
        for p in arr {
            var props: [HTTPCookiePropertyKey: Any] = [.name: p["name"] ?? "", .value: p["value"] ?? "",
                                                      .domain: p["domain"] ?? "", .path: p["path"] ?? "/"]
            if (p["secure"] as? Bool) == true { props[.secure] = "TRUE" }
            if (p["httpOnly"] as? Bool) == true { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let e = p["expires"] as? Double { props[.expires] = Date(timeIntervalSince1970: e) }
            if let c = HTTPCookie(properties: props) { await store.setCookie(c); n += 1 }
        }
        try? FileManager.default.removeItem(at: u)
        DYLiveModel.log("DDCK import \(n)")
        reload()
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        if let me = try? await selfProfile() { DYLiveModel.log("DDCK 登录成功 \(me.name)") } else { DYLiveModel.log("DDCK 导入后仍未登录") }
    }

    /// 探针：在签名页里跑一段 JS（可用 req/base/parse/first），返回字符串
    func probe(_ body: String) async -> String {
        (try? await call(body, args: [:])).flatMap { String(data: $0, encoding: .utf8) } ?? "ERR"
    }
    #endif

    /// 是否已登录（登录后推荐流才跟着账号走）
    func isLoggedIn() async -> Bool {
        // 原生开关：直接读共享 cookie 里的登录票据，不用等网页
        if DYNativeSwitch.loginCookie.on {
            let ok = await DYNativeCookies.loggedIn()
            DYLiveModel.log("DDACT login check native -> \(ok)")
            return ok
        }
        let r = try? await web.callAsyncJavaScript(Self.loginJS, arguments: [:], contentWorld: .page)
        let s = (r as? String) ?? ""
        #if DEBUG
        ddWrite("DDACT login check -> \(s)")
        #endif
        return s.contains("sessionid") || s == "1"
    }

    /// insert：要「插到最前」的评论 cid（逗号分隔，一级评论在前、楼中楼在后）。网页从消息点评论跳视频就是这么定位的，
    /// 实测传楼中楼 cid 时会把它的一级评论顶到第一条，并把那条回复放进 reply_comment。
    func fetchComments(_ id: String, cursor: Int, insert: String? = nil) async throws -> (items: [DYComment], cursor: Int, hasMore: Bool, total: Int) {
        // 原生签名直连：不等签名页就绪；拿不到再走网页
        if DYNative.enabled, let p = await DYNative.comments(id, cursor: cursor, insert: insert) { return p }
        if DYNative.nativeOnly { throw DYError.bad("原生接口失败：评论") }
        let d = try await call(Self.commentJS, args: ["id": id, "cursor": String(cursor), "ins": insert ?? ""])
        let p = try JSONDecoder().decode(DYCommentPage.self, from: d)
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        let withImg = p.items.filter { !($0.images ?? []).isEmpty }.count
        let withStk = p.items.filter { $0.sticker != nil }.count
        if withImg + withStk > 0 { DYLiveModel.log("DDCOMMENTIMG aweme=\(id) n=\(p.items.count) images=\(withImg) stickers=\(withStk)") }
        return (p.items, p.cursor, p.hasMore, p.total)
    }

    private var liveMaxTime = "0"
    private var liveOffset = 0
    private var liveCursorGeneration = UUID()

    /// 关注的主播里正在直播的。列表只带展示信息；播放地址等选中单个主播再解析。
    func fetchFollowLive() async throws -> [DYLiveRoom] {
        let result = await followLiveResult()
        switch result.kind {
        case .rooms:
            return result.items
        case .nobodyLive, .filtered:
            return []
        case .notLoggedIn:
            throw DYError.blocked("HTTP 401")
        case .decodeFailed, .unexpectedShape:
            throw DYError.bad("直播数据无法解析")
        case .requestFailed:
            throw DYError.blocked(result.status == 200 ? "连接失败" : "HTTP \(result.status)")
        }
    }

    /// 同一次关注直播请求的分类结果。空列表不会一律当成没人直播。
    /// `ignoreCache` 用于手动刷新。15 秒内的缓存只有主播信息，没有播放地址。
    func followLiveResult(ignoreCache: Bool = false) async -> DYFollowLiveResult {
        let generation = followSessionCache.generation
        if !ignoreCache, let cached = followSessionCache.cachedItems(now: Date()) {
            let rooms = DYFollowLiveIdentity.unique(cached.map { DYLiveRoom($0) }, id: \.id, webRid: \.webRid)
            DYLiveModel.log("DDFOLLOWLIVE outcome=rooms source=cache n=\(rooms.count) listRequests=0 detailRequests=0")
            return DYFollowLiveResult(kind: .rooms, items: rooms, status: 200, stats: nil, fromCache: true)
        }
        let joining = followSessionCache.beginList(generation: generation)
        let epoch = followSessionCache.listEpoch
        if joining, let followLiveTask {
            let result = await followLiveTask.value
            return scopedFollowResult(result, generation: generation, epoch: epoch)
        }
        followLiveTicket += 1
        let ticket = followLiveTicket
        let task = Task { await self.performFollowLive(generation: generation, epoch: epoch) }
        followLiveTask = task
        let result = await task.value
        if followLiveTicket == ticket {
            followLiveTask = nil
            followSessionCache.finishList(generation: generation)
        }
        return scopedFollowResult(result, generation: generation, epoch: epoch)
    }

    /// 只解析当前这一间。已有可播地址时不再请求。同一个 webRid、同一代际的进行中请求会合并。
    func resolveFollowRoom(webRid: String) async -> DYFollowLiveResult {
        let generation = followSessionCache.generation
        let epoch = followSessionCache.listEpoch
        let result: DYFollowLiveResult
        if followSessionCache.beginRoom(webRid: webRid), let current = followRoomTask, current.rid == webRid {
            result = await current.task.value
        } else {
            followRoomTicket += 1
            let ticket = followRoomTicket
            let task = Task { await self.performFollowRoom(webRid) }
            followRoomTask = (webRid, ticket, task)
            result = await task.value
            if followRoomTask?.ticket == ticket {
                followRoomTask = nil
                followSessionCache.finishRoom(webRid: webRid, generation: generation)
            }
        }
        if result.kind == .notLoggedIn {
            followSessionCache.noteNotLoggedIn(generation: generation, epoch: epoch)
        }
        return scopedFollowResult(result, generation: generation, epoch: epoch)
    }

    private var followLiveTask: Task<DYFollowLiveResult, Never>?
    private var followLiveTicket = 0
    private var followSessionCache = DYFollowSessionCache(ttl: 15)
    private var followRoomTask: (rid: String, ticket: Int, task: Task<DYFollowLiveResult, Never>)?
    private var followRoomTicket = 0

    private func scopedFollowResult(_ result: DYFollowLiveResult, generation: Int, epoch: Int) -> DYFollowLiveResult {
        if result.kind == .notLoggedIn, followSessionCache.generation == generation, followSessionCache.listEpoch == epoch {
            var visible = result
            visible.items = []
            visible.stale = false
            return visible
        }
        guard followSessionCache.accepts(generation: generation, epoch: epoch) else {
            var hidden = result
            hidden.items = []
            hidden.stale = true
            return hidden
        }
        return result
    }

    private func performFollowLive(generation: Int, epoch: Int) async -> DYFollowLiveResult {
        let started = ProcessInfo.processInfo.systemUptime
        let data: Data
        do { data = try await call(DYFollowLiveScripts.list, args: [:], attempts: 2) }
        catch {
            DYLiveModel.log("DDFOLLOWLIVE outcome=request_failed listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .requestFailed, items: [], status: -1, stats: nil)
        }
        do {
            let page = try JSONDecoder().decode(DYFollowLivePayload.self, from: data)
            let items = DYFollowLiveIdentity.unique(page.items, id: \.id, webRid: \.webRid)
            let kind = DYFollowLiveClassify.kind(status: page.status, itemCount: items.count, stats: page.stats)
            let stats = page.stats
            if kind == .rooms, !items.isEmpty {
                followSessionCache.store(items: items.map(\.followMetadata), generation: generation, epoch: epoch, now: Date())
            } else if kind == .notLoggedIn {
                followSessionCache.noteNotLoggedIn(generation: generation, epoch: epoch)
            }
            DYLiveModel.log("DDFOLLOWLIVE outcome=\(kind.rawValue) status=\(page.status) http=\(stats?.http ?? -1) code=\(stats?.code.map(String.init) ?? "-") list=\(stats?.list ?? -1) kept=\(items.count) dropped=\(stats?.dropped ?? -1) listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: kind, items: kind == .rooms ? items : [], status: page.status, stats: stats)
        } catch {
            DYLiveModel.log("DDFOLLOWLIVE outcome=decode_failed listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .decodeFailed, items: [], status: -1, stats: nil)
        }
    }

    private func performFollowRoom(_ webRid: String) async -> DYFollowLiveResult {
        let started = ProcessInfo.processInfo.systemUptime
        let data: Data
        do { data = try await call(DYFollowLiveScripts.room, args: ["rid": webRid], attempts: 1) }
        catch {
            DYLiveModel.log("DDFOLLOWROOM outcome=request_failed detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .requestFailed, items: [], status: -1, stats: nil)
        }
        do {
            let page = try JSONDecoder().decode(DYFollowLivePayload.self, from: data)
            let decoded = DYFollowLiveClassify.kind(status: page.status, itemCount: page.items.count, stats: page.stats)
            let playable = page.items.filter { !$0.liveStreams.isEmpty }
            let kind: DYFollowLiveKind = decoded == .rooms && playable.isEmpty ? .filtered : decoded
            DYLiveModel.log("DDFOLLOWROOM outcome=\(kind.rawValue) status=\(page.status) detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: kind, items: kind == .rooms ? playable : [], status: page.status, stats: page.stats)
        } catch {
            DYLiveModel.log("DDFOLLOWROOM outcome=decode_failed detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .decodeFailed, items: [], status: -1, stats: nil)
        }
    }

    private static func elapsed(since started: TimeInterval) -> String {
        String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started)
    }

    func fetchLive(reset: Bool, zone: DYLiveZone? = nil) async throws -> [DYLiveRoom] {
        if reset { liveMaxTime = "0"; liveOffset = 0; liveCursorGeneration = UUID() }
        let generation = liveCursorGeneration
        if let zone {
            let d = try await callLive(Self.zoneJS, args: ["partition": zone.id, "ptype": zone.type, "offset": String(liveOffset)])
            guard liveCursorGeneration == generation else { return [] }
            let p = try JSONDecoder().decode(DYLiveResp.self, from: d)
            guard p.status == 200 else {
                throw DYError.bad("专区连接失败（HTTP \(p.status)），可打开网页版检查或返回推荐直播")
            }
            liveOffset += 15
            return p.items
        }
        let d = try await call(Self.liveJS, args: ["maxtime": liveMaxTime])
        guard liveCursorGeneration == generation else { return [] }
        let p = try JSONDecoder().decode(DYLiveResp.self, from: d)
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        liveMaxTime = String(Int(Date().timeIntervalSince1970))
        return p.items
    }

    // 直播专区（网页版 live.douyin.com/categorynew/4_103_1_<id> 同一接口）：一页 15 个，按 offset 翻页
    private static let zoneJS = #"""
    const P = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', enter_from: 'page_refresh',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', os_name: 'Mac OS', os_version: '10.15.7',
      count: '15', offset: offset, partition: partition, partition_type: ptype, req_from: '2' };
    const r = await req('GET', 'https://live.douyin.com/webcast/web/partition/detail/room/v2/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    const arr = d && d.data && Array.isArray(d.data.data) ? d.data.data : null;
    if (!arr) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [] });
    const items = arr.filter(it => it && it.room && it.room.stream_url).map(it => {
      const room = it.room, su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id), webRid: String(it.web_rid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || (room.user_count ? String(room.user_count) : ''),
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    }).filter(x => Object.keys(x.hls).length > 0 || Object.keys(x.flv).length > 0);
    return JSON.stringify({ status: r.s, items });
    """#

    // 直播推荐：live.douyin.com/webcast/feed/（跨子域 XHR 同样被页面 SDK 签名，实测 200 / 20 条）
    private static let liveJS = #"""
    const P = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', enter_from: 'link_share',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', os_name: 'Mac OS', os_version: '10.15.7', channel: 'channel_pc_web',
      request_tag_from: 'web', need_map: '1', liveid: '1', is_draw: '1', inner_from_drawer: '0', custom_count: '20',
      action: 'load_more', action_type: 'loadmore', enter_source: 'web_homepage_hot_web_live_card',
      source_key: 'web_homepage_hot_web_live_card', is_ssr: 'true', maxtime: maxtime };
    const r = await req('GET', 'https://live.douyin.com/webcast/feed/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    if (!d || !Array.isArray(d.data)) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [] });
    const items = d.data.filter(it => it && it.type === 1 && it.data && it.data.stream_url).map(it => {
      const room = it.data, su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id), webRid: String(it.web_rid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || '',
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    }).filter(x => Object.keys(x.hls).length > 0 || Object.keys(x.flv).length > 0);
    return JSON.stringify({ status: r.s, items });
    """#

    private static let diggJS = #"""
    const sdkOk = typeof sdkReady === 'function' ? await sdkReady(6000) : true;
    if (!sdkOk) {
      return JSON.stringify({ status: 403, statusCode: null, msg: '签名模块未就绪', hooked: false, verify: null, bdt: 0 });
    }
    const it = (typeof itemType === 'string' && itemType) ? itemType : '0';
    // 网页版同款：参数在表单里（只放 query、body 为空时会被人机验证 bdturing 拦下）
    const u = '/aweme/v1/web/commit/item/digg/?' + q({});
    const r = await req('POST', u, new URLSearchParams({ aweme_id: id, item_type: it, type: type }).toString());
    const raw = r.t || '';
    const d = parse(raw) || {};
    const statusCode = typeof d.status_code === 'number' ? d.status_code : null;
    const h = String(r.h || '');
    const vm = h.match(/\nx-tt-verify-passport-decision:\s*([^\r\n]*)/i);
    const verify = statusCode !== 0 && vm && vm[1].trim() ? vm[1].trim() : null;
    const bdt = statusCode !== 0 && /\nx-vc-bdturing-parameters:/i.test(h) ? 1 : 0;
    const empty200 = r.s === 200 && statusCode === null && !raw.trim();
    const fallback = empty200 ? '抖音返回空响应，点赞未确认生效' : (r.s === -10 ? '登录签名票据未就绪' : (r.s === 200 ? '' : raw.slice(0, 120)));
    return JSON.stringify({ status: r.s, statusCode, msg: d.status_msg || fallback, hooked: true, verify, bdt });
    """#

    private static let dislikeJS = #"""
    const r = await req('POST', '/aweme/v1/web/commit/dislike/item/?' + q({ aweme_id: id }),
      new URLSearchParams({ aweme_id: id }).toString());
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, statusCode: d.status_code, msg: d.status_msg || (r.s === 200 ? '' : (r.t || '').slice(0, 120)) });
    """#

    private static let favJS = #"""
    const P = Object.assign({}, base, { aweme_id: id, action: action });
    const tries = ['/aweme/v1/web/commit/item/collect/', '/aweme/v1/web/aweme/collect/'];
    let last = { status: -1 };
    for (const u of tries) {
      const r = await req('POST', u + '?' + new URLSearchParams(P).toString(), '');
      const d = parse(r.t) || {};
      if (r.s === 200 && (d.status_code === 0 || d.status_code === undefined)) return JSON.stringify({ status: 200, statusCode: 0 });
      last = { status: r.s, statusCode: d.status_code, msg: (d.status_msg || r.t.slice(0, 120)) };
    }
    return JSON.stringify(last);
    """#

    /// SDK 就绪后清空隐藏页：停媒体、清 body 与样式表，之后新增元素（脚本除外）也移除。
    /// 清空后签名请求照常（热搜、观看上报、作品列表都验证过）。
    private static let quietPageJS = #"""
    (() => { try {
      document.querySelectorAll('video,audio').forEach(v => { try { v.pause(); v.removeAttribute('src'); v.load(); } catch (e) {} });
      if (document.body) {
        document.body.replaceChildren();
        new MutationObserver(ms => ms.forEach(m => m.addedNodes.forEach(n => { if (n.nodeType === 1 && n.tagName !== 'SCRIPT' && n.tagName !== 'IFRAME') n.remove(); })))
          .observe(document.body, { childList: true });
      }
      document.querySelectorAll('style,link[rel=stylesheet]').forEach(e => e.remove());
      return 'quiet';
    } catch (e) { return 'err ' + e; } })()
    """#

    private static let loginJS = #"""
    return (document.cookie || '').includes('sessionid') ? 'sessionid' : '0';
    """#

    // 共用：在页面世界里发 XHR（被抖音 SDK hook，自动加签名）
    static let unboundReply = "ddUnbound"
    /// 加在每个写请求前面：网页给请求带上登录绑定（`bd-ticket-guard-*`、`x-tt-session-dtrait`）之前不许发，
    /// 缺了抖音会回「用户未登录」并作废登录。完整网页显示加载完、`bdms` 就绪后，约 2 秒才装好这两样。
    /// `DTraitSDK` 比它的头早一点出现，所以再等 0.5 秒。移植自 MyDouyin 151a02a9。
    static let bindingJS = #"""
    if (!await (async () => {
      for (const start = Date.now(); ;) {
        const sdk = window.ucSecureConsumerSDK;
        const status = sdk && typeof sdk.getStatus === 'function' && sdk.getStatus();
        if (document.readyState === 'complete' && window.bdms && window.DTraitSDK && (!status || status.state === 'ready')) {
          if (!window.__ddBoundSince) window.__ddBoundSince = Date.now();
          if (Date.now() - window.__ddBoundSince >= 500) return true;
        }
        if (Date.now() - start >= 10000) return false; // 看钟不数次数：隐藏网页的定时器会变慢
        await new Promise(ok => setTimeout(ok, 100));
      }
    })()) return 'ddUnbound';

    """#

    static let requestJS = #"""
    // VLCKit 3 能播 AVC-FLV，但部分 HEVC-FLV 会一直等首帧；先读网页 SDK 明确给出的编码，不能盲试 6 秒。
    const compatibleLiveFLV = su => {
      const raw = su.live_core_sdk_data && su.live_core_sdk_data.pull_data && su.live_core_sdk_data.pull_data.stream_data;
      const sdk = typeof raw === 'string' ? parse(raw) : raw;
      const streams = [];
      for (const [name, group] of Object.entries((sdk && sdk.data) || {})) {
        if (name === 'ao') continue; // ao 是纯音频，不能拿它的 h264 标记判定同路径视频流。
        for (const stream of Object.values(group || {})) {
          if (!stream || !stream.flv || stream.enableEncryption) continue;
          const params = typeof stream.sdk_params === 'string' ? parse(stream.sdk_params) : stream.sdk_params;
          const codec = String((params && params.VCodec) || '').toLowerCase();
          if ((codec === 'h264' || codec === 'avc') && Number(params.vbitrate) > 0) streams.push(stream.flv);
        }
      }
      const urls = new Set(streams);
      const out = Object.fromEntries(Object.entries(su.flv_pull_url || {}).filter(([_, u]) => urls.has(u)));
      // 原画档只出现在 SDK 数据里（flv_pull_url 最高到蓝光）；已有可播的 H.264 FLV 时才补上，免得跳过 H.265 房间的换流
      const origin = sdk && sdk.data && sdk.data.origin && sdk.data.origin.main;
      if (origin && origin.flv && !origin.enableEncryption && Object.keys(out).length && !out.ORIGION) {
        const params = typeof origin.sdk_params === 'string' ? parse(origin.sdk_params) : origin.sdk_params;
        const codec = String((params && params.VCodec) || '').toLowerCase();
        if ((codec === 'h264' || codec === 'avc') && Number(params.vbitrate) > 0) out.ORIGION = origin.flv;
      }
      return out;
    };
    const req = (method, path, body, headers = {}) => new Promise(ok => {
      const x = new XMLHttpRequest();
      let done = false;
      const fin = r => { if (!done) { done = true; ok(r) } };
      x.timeout = 12000;
      x.ontimeout = () => fin({ s: -2, t: '' });
      // 硬超时：页面安全 SDK 会接管 XHR，部分接口它压着不放、x.timeout 也不触发 → Promise 永远挂死
      setTimeout(() => { try { x.abort() } catch (e) {} fin({ s: -3, t: '' }) }, 14000);
      x.open(method, path); x.withCredentials = true;
      const extraHeaders = Object.entries(headers || {});
      const hasHeader = name => extraHeaders.some(([key]) => key.toLowerCase() === name);
      if (!hasHeader('accept')) x.setRequestHeader('Accept', 'application/json, text/plain, */*');
      if (method === 'POST' && !hasHeader('content-type')) x.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded; charset=UTF-8');
      for (const [name, value] of extraHeaders) x.setRequestHeader(name, String(value));
      x.onload = () => { let h = ''; try { h = '\n' + (x.getAllResponseHeaders() || ''); } catch (e) {} fin({ s: x.status, t: x.responseText, u: String(x.responseURL || ''), h }); }; x.onerror = () => fin({ s: -1, t: '' });
      x.send(body || null);
    });
    const base = { device_platform: 'webapp', aid: '6383', channel: 'channel_pc_web', pc_client_type: '1', pc_libra_divert: 'Mac',
      update_version_code: '170400', support_h265: '1', support_dash: '0', version_code: '170400', version_name: '17.4.0',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', browser_online: 'true', engine_name: 'WebKit', engine_version: '605.1.15',
      os_name: 'Mac OS', os_version: '10.15.7', cpu_core_num: '8', device_memory: '8', platform: 'PC', downlink: '10',
      effective_type: '4g', round_trip_time: '50' };
    const parse = t => { try { return JSON.parse(t) } catch (e) { return null } };
    // 抖音安全 SDK 在 load 之后还要一会儿才接管 XHR；没接管就发写请求会不带 a_bogus 签名，
    // 服务端直接丢弃（200 空 body 或 403），而读接口不受影响。写接口一律先等它就绪。
    const sdkReady = async (ms) => {
      const t0 = Date.now();
      while (Date.now() - t0 < (ms || 6000)) {
        let hooked = false;
        try { hooked = !/native code/.test(XMLHttpRequest.prototype.send.toString()) && !/native code/.test(window.fetch.toString()) } catch (e) {}
        if (typeof window.byted_acrawler !== 'undefined' && hooked) return true;
        await new Promise(r => setTimeout(r, 150));
      }
      return false;
    };
    const first = o => (o && o.url_list && o.url_list[0]) || null;
    const q = s => new URLSearchParams(Object.assign({}, base, s)).toString();
    // 只去掉 os_name 就有作品；主页资料等接口不受影响）→ 主页作品一直「这里还没有内容」
    const qPost = s => { const o = Object.assign({}, base, s); delete o.os_name; return new URLSearchParams(o).toString(); };
    // 直连 CDN（douyinvod）优先：实测首字节 0.27–0.30s；www.douyin.com/aweme/v1/play/ 多跳一次 0.95–1.85s
    const pickPlay = l => (l || []).find(u => !u.includes('/aweme/v1/play/')) || (l && l[0]) || null;
    const pickRedirect = l => (l || []).find(u => u.includes('/aweme/v1/play/')) || null;
    // 清晰度：按「有效码率」挑最高一档（H.265 同码率约等于 H.264 的 1.4 倍），跳过弱网档
    const resOf = r => {
      const pa = r.play_addr || {}, w = pa.width || 0, h = pa.height || 0;
      if (w && h) return Math.min(w, h);
      // 档名两种：normal_540_0（分辨率在中间）/ 540_3_1、1080_1_1（分辨率在开头，多为 H.265）
      const m = /(?:^|_)(\d{3,4})_/.exec(r.gear_name || ''); return m ? +m[1] : 0;
    };
    // format=dash 的档只有画面没有声音（音轨单独给），只能用 format=mp4 的
    // 档名末位 _2 = 字节自研 ByteVC2（文件里是 bvc2），iPhone 解不了 → 有声没画面。
    // 普通视频的 H.265 档末位是 _1（hvc1，能解）。播放地址只从能解的档里挑。
    const decodable = r => !/_2$/.test(r.gear_name || '');
    const withAudio = r => (!r.format || r.format === 'mp4') && decodable(r);
    // 弱网档：档名带 adapt_lowest / lower 且不超过 1080p。
    // 2K / 4K 档也叫 adapt_lowest_1440_1、adapt_lowest_4_1、…_adapt_lower_4_1（H.265，码率不低），不能按名字一起丢掉
    const weakGear = r => /adapt_lowest|lower/i.test(r.gear_name || '') && resOf(r) <= 1080;
    // 帧率：每档自带 FPS（30 / 59 / 60 …）。高帧档只出现在 2K / 4K（2026-12 实测 89 条里 25 条有），多数时候码率也最高、本来就会选中
    const fpsOf = r => +r.FPS || 0;
    const effRate = r => (r.bit_rate || 0) * (r.is_h265 ? 1.4 : 1);
    const bestRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length)
        .filter(r => !weakGear(r));
      rs.sort((a, b) => effRate(b) - effRate(a));
      const top = rs[0] || null;
      if (!top || fpsOf(top) >= 48) return top;
      // 画质相近就要高帧：分辨率不低于最高码率那档，有效码率不低于它的 6 成
      return rs.find(r => fpsOf(r) >= 48 && resOf(r) >= resOf(top) && effRate(r) >= effRate(top) * 0.6) || top;
    };
    const fastRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length && resOf(r) >= 540);
      rs.sort((a, b) => (a.bit_rate || 0) - (b.bit_rate || 0));
      return rs[0] || null;
    };
    // 省流量档：≥540p、非弱网档里码率最低的（H.265 优先，同画质约省一半）
    const saverRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length
        && resOf(r) >= 540 && !/adapt_lowest|lower/i.test(r.gear_name || ''));
      rs.sort((a, b) => (a.bit_rate || 0) - (b.bit_rate || 0));
      return rs[0] || null;
    };
    const gearList = v => {
      const best = {};
      for (const r of (v.bit_rate || [])) {
        if (!r || !withAudio(r) || !r.play_addr || !r.play_addr.url_list || !r.play_addr.url_list.length) continue;
        if (weakGear(r)) continue;
        const res = resOf(r);
        if (!res) continue;
        const score = effRate(r);
        if (!best[res] || score > best[res].score) best[res] = { score, url: pickRedirect(r.play_addr.url_list) || pickPlay(r.play_addr.url_list) };
      }
      return Object.keys(best).map(k => ({ res: +k, url: best[k].url })).filter(g => g.url).sort((x, y) => y.res - x.res);
    };
    // 抖音作品 → 精简结构（推荐 / 关注 / 搜索 / 喜欢 / 收藏 / 历史 / 作品 共用）
    // 图文的背景音乐：音乐播放地址优先；部分作品的 play_url 是空的（授权曲目常见），
    // 这时作品自带的视频地址就是一条纯音频音轨，直接拿来当背景音乐。
    const audioURL = o => {
      if (!o) return null;
      const list = Array.isArray(o.url_list) ? o.url_list : [];
      const u = list.find(x => typeof x === 'string' && /^https?:\/\//.test(x));
      if (u) return u;
      return (typeof o.uri === 'string' && /^https?:\/\//.test(o.uri)) ? o.uri : null;
    };
    const galleryMusic = a => {
      const m = audioURL(a && a.music && a.music.play_url);
      if (m) return m;
      if (!(a && a.images && a.images.length)) return null;
      return audioURL(a && a.video && a.video.play_addr);
    };
    // 实况照片：images[i].video 是那张照片配的几秒短视频。与 images 逐张对齐（没有视频的给空串），全无则返回 null；alts 是各自的备用地址
    const liveVideoList = a => {
      const out = [], alts = [];
      for (const i of (a.images || [])) {
        if (!first(i)) continue;
        const pa = i.video && (i.video.play_addr || i.video.play_addr_h264);
        const l = (pa && pa.url_list) || [];
        const main = pickRedirect(l) || pickPlay(l) || '';
        out.push(main);
        alts.push(pickPlay(l.filter(u => u !== main)) || '');
      }
      return out.some(Boolean) ? { out, alts } : null;
    };
    const mapA = a => {
      const v = a.video || {}, urls = (v.play_addr && v.play_addr.url_list) || [];
      const st = a.statistics || {};
      const allURLs = [...urls, ...((v.bit_rate || []).filter(withAudio).flatMap(r => (r.play_addr && r.play_addr.url_list) || []))];
      const def = pickPlay(urls), br = bestRate(v), best = br ? pickPlay(br.play_addr.url_list) : null;
      // 最优档没有重定向地址时，退而求其次找任意一档的重定向地址（直连 CDN 现在 403，不能用来起播）
      const anyRedirect = pickRedirect(br ? br.play_addr.url_list : urls) || pickRedirect(allURLs);
      const primary = anyRedirect || best || def;
      const chosen = br && br.play_addr.url_list.includes(primary) ? br.play_addr.url_list : urls;
      const backup = [...chosen, best, def].find(u => u && u !== primary && /^https?:\/\//.test(u));
      const fr = fastRate(v), fast = fr ? pickPlay(fr.play_addr.url_list) : null;
      const pd = v.play_addr || {}, live = liveVideoList(a);
      return {
        id: String(a.aweme_id), desc: a.desc || '',
        hashtagNames: [...new Set([...(a.text_extra || []).map(t => t.hashtag_name), ...(a.cha_list || []).map(t => t.cha_name)].filter(t => typeof t === 'string' && t.trim()))], width: v.width || 0, height: v.height || 0, duration: (v.duration || 0) / 1000,
        // ⚠️ 播放优先用重定向地址 /aweme/v1/play/：直连 CDN(douyinvod) 现在一律 403
        //（2026-11 实测新拉的数据也是 403），拿它起播会一直等到 AVPlayer 超时（10–30 秒黑屏）。
        // play = 重定向（能播、稳定）；playAlt = 直连 CDN（仅作兜底，下载仍优先用它快速重定向都行）
        play: primary,
        playAlt: backup || null,
        playFast: fast && fast !== (best || def) ? fast : null,
        playSaver: (() => { const r = saverRate(v); return r ? (pickRedirect(r.play_addr.url_list) || pickPlay(r.play_addr.url_list)) : null; })(),
        gears: gearList(v),
        q: (br ? (br.gear_name || '?') + ' ' + resOf(br) + 'p h265=' + (br.is_h265 ? 1 : 0) + ' ' + Math.round((br.bit_rate || 0) / 1000) + 'k' : 'nolist')
          + ' | def ' + (pd.width || 0) + 'x' + (pd.height || 0) + ' | gears ' + (v.bit_rate || []).map(r => (r.gear_name || '?') + ':' + Math.round((r.bit_rate || 0) / 1000) + 'k' + (r.is_h265 ? 'h' : '') + (fpsOf(r) ? '@' + fpsOf(r) : '')).join(','),
        // origin_cover = 原比例首帧（竖屏就是竖的）；cover 是网页推荐用的 4:3 横版裁切，会让竖屏视频先显示成横的
        cover: (a.__ddSelfList ? (first(v.cover) || first(v.origin_cover)) : (first(v.origin_cover) || first(v.cover)))
          || (a.images && a.images[0] && first(a.images[0])) || null,
        images: (a.images || []).map(i => first(i)).filter(Boolean),
        liveVideos: live && live.out,
        liveVideoAlts: live && live.alts,
        author: { name: (a.author && a.author.nickname) || '', avatar: a.author && first(a.author.avatar_thumb), secUid: a.author && a.author.sec_uid, uid: a.author && a.author.uid ? String(a.author.uid) : null, follow: a.author ? (a.author.follow_status || 0) : 0 },
        awemeType: a.aweme_type || 0,
        publishedAt: typeof a.create_time === 'number' && Number.isFinite(a.create_time) && a.create_time > 0 ? a.create_time : null,
        publicationCityCode: typeof a.city === 'string' ? a.city : Number.isSafeInteger(a.city) ? String(a.city) : null,
        publicationCountry: a.region == null ? null : typeof a.region === 'string' ? a.region : '?',
        aiDeclaration: a.risk_infos && typeof a.risk_infos.content === 'string' && /(?:\bAI\b|人工智能)/i.test(a.risk_infos.content) ? (a.risk_infos.content.trim() || null) : null,
        stats: { digg: st.digg_count || 0, comment: st.comment_count || 0, collect: st.collect_count || 0, share: st.share_count || 0, play: st.play_count == null ? null : Number(st.play_count) },
        music: (a.music && a.music.title) || '',
        musicURL: galleryMusic(a),
        musicID: (a.music && (a.music.id_str || (a.music.id != null ? String(a.music.id) : ''))) || null,
        mixID: (a.mix_info && a.mix_info.mix_id) ? String(a.mix_info.mix_id) : null,
        mixName: (a.mix_info && a.mix_info.mix_name) || null,
        userDigged: a.user_digged ? 1 : 0,
        isCollect: (a.is_collect || a.is_collected || (a.collect_stat === 1)) ? 1 : 0,
        product: mapProduct(a)
      };
    };
    // 小黄车：anchor_info.extra 是 JSON 字符串数组，商品项带 product_id + product_detail_schema（ecom.douyin.com 详情页）。
    // anchor_info 也用于地点/游戏/小程序等挂件，只认带商品详情页的那种。
    function mapProduct(a) {
      try {
        const ai = a && a.anchor_info;
        if (!ai || typeof ai.extra !== 'string') return null;
        const list = JSON.parse(ai.extra);
        const p = (Array.isArray(list) ? list : [list]).find(x => x && x.product_id && /^https:\/\/[a-z0-9.-]*(douyin|jinritemai)\.com\//.test(x.product_detail_schema || x.jump_schema || ''));
        if (!p) return null;
        const img = p.elastic_images && p.elastic_images[0] && ((p.elastic_images[0].url_list || [])[0] || p.elastic_images[0].uri);
        return { id: String(p.product_id), promotionId: p.promotion_id ? String(p.promotion_id) : null, title: p.title || p.elastic_title || '商品',
          image: img || null, sales: typeof p.sales === 'number' ? p.sales : null,
          detailURL: p.product_detail_schema || p.jump_schema };
      } catch (e) { return null; }
    }
    """#

    // 网页推荐与 MyDouyin 的 Feed 一致：refresh_index 从 1 递增，pull_type 始终为 0。
    private static let tabFeedJS = #"""
    const r = await req('GET', '/aweme/v1/web/tab/feed/?' + q({ count: '10', refresh_index: refresh,
      video_type_select: '1', aweme_pc_rec_raw_data: '{}', globalwid: '', pull_type: '0' }));
    const d = parse(r.t);
    if (!d) return JSON.stringify({ status: r.s, items: [], hasMore: false, msg: (r.t || '').replace(/[^\u4e00-\u9fa5A-Za-z0-9 ]/g, '').slice(-20),
      diag: 'tab s=' + r.s + ' signed=' + /a_bogus=/.test(r.u || '') + ' len=' + (r.t || '').length });
    const raw = d.aweme_list || [];
    """# + "\n" + feedItemsJS + "\n" + #"""
    // 推荐流成分统计（只读、不改过滤）：被丢的按原因分；保留的里标出带商品 / 直播中 / 软广的。
    // 字段名以网页接口实际为准，未知字段一并按 key 名收集，便于第一次拿到真实样本。
    const mix = { ad: 0, live: 0, noVideo: 0, other: 0, shop: 0, liveAuthor: 0, softAd: 0, keys: {} };
    const hasAny = (o, ks) => ks.some(k => o && o[k] != null && o[k] !== 0 && o[k] !== '' && !(Array.isArray(o[k]) && !o[k].length));
    for (const a of raw) {
      if (!a) continue;
      const isAd = !!(a.is_ads || a.raw_ad_data || a.ad_info);
      const isLive = !!(a.cell_room || a.room_id || (a.aweme_type === 101) || a.live_reason || a.web_rawdata && /room/.test(a.web_rawdata));
      const kept = a.video && !a.is_ads && !a.raw_ad_data;   // 统计口径不变：ad= 仍是广告条数
      if (!kept) {
        if (isAd) mix.ad++; else if (isLive) mix.live++; else if (!a.video) mix.noVideo++; else mix.other++;
        if (!a.video) for (const k of Object.keys(a)) if (/room|live|ad|ecom|shop|product|cell/i.test(k)) mix.keys['drop.' + k] = 1;
        if (isLive && !mix.liveSample) mix.liveSample = JSON.stringify({ t: a.aweme_type, id: a.aweme_id, cell_room: a.cell_room, live_sort_info: a.live_sort_info }).slice(0, 4000);
        continue;
      }
      if (hasAny(a, ['anchor_info', 'product_info', 'products_info', 'commerce_info', 'shop_info', 'promotions', 'simple_promotions', 'ecom_info', 'commodity_info'])
          || (a.commerce_info && (a.commerce_info.head_image_num || a.commerce_info.ad_source || a.commerce_info.ad_auction_type))) mix.shop++;
      if (a.author && (a.author.room_id || a.author.live_status === 1 || a.author.room_data)) mix.liveAuthor++;
      if (a.anchor_info && !mapProduct(a) && (mix.anchorSamples || 0) < 2) { mix.anchorSamples = (mix.anchorSamples || 0) + 1; mix.anchorSample = (mix.anchorSample || '') + ' ## ' + JSON.stringify({ type: a.anchor_info.type, title: a.anchor_info.title, extra: String(a.anchor_info.extra || '').slice(0, 700), sp: a.simple_promotions ? String(a.simple_promotions).slice(0, 500) : null }); }
      if (a.simple_promotions && (mix.spSamples || 0) < 1) { mix.spSamples = 1; mix.anchorSample = (mix.anchorSample || '') + ' ## SP ' + String(typeof a.simple_promotions === 'string' ? a.simple_promotions : JSON.stringify(a.simple_promotions)).slice(0, 1500); }
      if (a.is_ads === false && (a.ad_aweme_source || (a.commerce_config_data && a.commerce_config_data.length))) mix.softAd++;
      for (const k of Object.keys(a)) if (/anchor|product|promotion|commerce|ecom|shop|goods|commodity|cart|room/i.test(k)) mix.keys[k] = (mix.keys[k] || 0) + 1;
    }
    const mixLine = 'ad=' + mix.ad + ' live=' + mix.live + ' noVideo=' + mix.noVideo + ' other=' + mix.other +
      ' | kept shop=' + mix.shop + ' liveAuthor=' + mix.liveAuthor + ' softAd=' + mix.softAd +
      ' | keys=' + Object.keys(mix.keys).sort().join(',') + (mix.liveSample ? ' | LIVESAMPLE ' + mix.liveSample : '') + (mix.anchorSample ? ' | ANCHOR' + mix.anchorSample : '');
    return JSON.stringify({ status: r.s, items, hasMore: !!d.has_more, msg: d.status_msg || null, mix: mixLine,
      diag: 'tab s=' + r.s + ' code=' + d.status_code + ' signed=' + /a_bogus=/.test(r.u || '') + ' raw=' + raw.length + ' kept=' + items.length + ' tall=' + tall + ' follow=' + fol });
    """#

    static let feedItemsJS = #"""
    // 推荐里的直播卡片（cell_room.rawdata 是直播间 JSON）：能拿到拉流地址的才留，按原位置插在视频之间
    const mapLiveCard = a => {
      const rd = a.cell_room && (typeof a.cell_room.rawdata === 'string' ? parse(a.cell_room.rawdata) : a.cell_room.rawdata);
      if (!rd || rd.status !== 2 || !rd.stream_url) return null;
      const su = rd.stream_url, o = rd.owner || {};
      const hls = Object.assign({}, su.hls_pull_url_map || {});
      if (!Object.keys(hls).length && su.hls_pull_url) hls[su.default_resolution || 'HD1'] = su.hls_pull_url;
      const flv = compatibleLiveFLV(su);
      if (!Object.keys(hls).length && !Object.keys(flv).length) return null;
      const portrait = su.stream_orientation !== 2;
      const cover = first(rd.cover) || first(o.avatar_large) || null;
      const viewers = (rd.stats && rd.stats.user_count_str) || rd.user_count_str || (rd.user_count ? String(rd.user_count) : '');
      // 标题：直播间标题为空 / 只是「xx正在直播」时，用卡片自带的文案（a.desc），再不行用「主播名 正在直播」
      const generic = !rd.title || /正在直播$/.test(rd.title);
      const liveTitle = (generic && a.desc) ? a.desc : (rd.title || a.desc || ((o.nickname || '') + ' 正在直播'));
      return { id: 'live_' + String(rd.id_str || rd.id), desc: liveTitle, width: portrait ? 1080 : 1920, height: portrait ? 1920 : 1080, duration: 0,
        play: null, cover, images: [],
        author: { name: o.nickname || '', avatar: first(o.avatar_thumb), secUid: o.sec_uid || null, uid: o.id_str || (o.id ? String(o.id) : null), follow: (o.follow_info && o.follow_info.follow_status) || 0 },
        stats: { digg: 0, comment: 0, collect: 0, share: 0 }, music: '', userDigged: 0, isCollect: 0, awemeType: 101,
        live: { roomID: String(rd.id_str || rd.id), webRid: String(o.web_rid || rd.web_rid || (a.cell_room && a.cell_room.web_rid) || ''), title: liveTitle,
          owner: o.nickname || '', avatar: first(o.avatar_thumb), cover, viewers, hls, flv, portrait, def: su.default_resolution || null, ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0 } };
    };
    // 广告不再丢：带 isAd 标记交给原生侧，设置里关了「推荐里显示广告」再过滤（以前 a.is_ads / raw_ad_data 直接丢）
    const items = raw.map(a => !a ? null : (a.cell_room ? mapLiveCard(a) : (a.video ? Object.assign(mapA(a), (a.is_ads || a.raw_ad_data) ? { isAd: true } : {}) : null))).filter(Boolean);
    const tall = raw.filter(a => a && a.video && a.video.height > a.video.width * 1.05).length;
    const fol = raw.filter(a => a && a.author && a.author.follow_status).length;
    """#

    private static let watchJS = #"""
    const s = await req('POST', '/aweme/v2/web/aweme/stats/?' + q({}),
      new URLSearchParams({ aweme_type: type, item_id: id, source: '0', play_delta: '1' }).toString());
    const ds = parse(s.t) || {};
    let h = { s: 0 }, dh = {};
    if (author) {
      h = await req('POST', '/aweme/v1/web/history/write/?' + q({}),
        new URLSearchParams({ aweme_id: id, author_id: author, pre_item_seen: seen, pre_item_id: pre }).toString());
      dh = parse(h.t) || {};
    }
    return JSON.stringify({ stats: [s.s, ds.status_code], history: [h.s, dh.status_code] });
    """#

    private static let commentJS = #"""
    const P = Object.assign({}, base, { aweme_id: id, cursor: cursor, count: '20', item_type: '0', whale_cut_token: '', cut_version: '1', rcFT: '' });
    if (ins) P.insert_ids = ins;
    const r = await req('GET', '/aweme/v1/web/comment/list/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    if (!d) return JSON.stringify({ status: r.s, items: [], cursor: 0, hasMore: false, total: 0, msg: 'blocked' });
    const ddImg = o => { const u = o && o.url_list && o.url_list[0]; return u ? { u, w: o.width || 0, h: o.height || 0 } : null; };
    const ddImages = c => (c.image_list || []).map(x => {
      const m = ddImg(x.medium_url) || ddImg(x.thumb_url) || ddImg(x.crop_url) || ddImg(x.origin_url);
      const o = ddImg(x.origin_url) || m;
      return m ? { thumb: m.u, full: o.u, w: o.w || m.w, h: o.h || m.h } : null;
    }).filter(Boolean);
    const ddSticker = c => {
      const s = c.sticker; if (!s) return null;
      const st = ddImg(s.static_url) || ddImg(s.animate_url); if (!st) return null;
      const an = ddImg(s.animate_url) || st;
      return { thumb: st.u, full: an.u, w: s.width || st.w, h: s.height || st.h };
    };
    const ddStableID = v => typeof v === 'string' ? (v && v !== '0' ? v : null) : Number.isSafeInteger(v) && v > 0 ? String(v) : null;
    const ddCommentID = c => [c.cid, c.user && c.user.uid, c.reply_id, c.reply_to_reply_id].some(v => typeof v === 'number' && !Number.isSafeInteger(v)) ? '' : ddStableID(c.cid) || '';
    const one = c => ({
      id: ddCommentID(c), text: c.text || '', name: (c.user && c.user.nickname) || '', sec: (c.user && c.user.sec_uid) || null, avatar: c.user && first(c.user.avatar_thumb),
      digg: c.digg_count || 0, time: c.create_time || 0, replies: c.reply_comment_total || 0, ip: c.ip_label || null, userDigged: c.user_digged ? 1 : 0,
      images: ddImages(c), sticker: ddSticker(c),
      parent: ddStableID(c.reply_id),
      uid: ddStableID(c.user && c.user.uid),
      replyTo: ddStableID(c.reply_to_reply_id),
      replyToName: c.reply_to_username || null
    });
    // insert_ids 定位楼中楼时，那条回复挂在一级评论的 reply_comment 里
    const items = (d.comments || []).map(c => Object.assign(one(c), (ins && c.reply_comment && c.reply_comment.length) ? { pinned: c.reply_comment.map(r => Object.assign(one(r), { replies: 0 })) } : {}));
    return JSON.stringify({ status: r.s, items, cursor: d.cursor || 0, hasMore: !!d.has_more, total: d.total || 0, msg: null });
    """#
}

/// 隐藏网页要挂进窗口里，JS 定时器 / 网络才不被系统节流
private struct DouyinBridgeHost: UIViewRepresentable {
    let bridge: DouyinBridge
    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.accessibilityElementsHidden = true
        v.alpha = 0.01
        v.clipsToBounds = true
        bridge.web.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        if !DDPerfExperiment.off("SIGNWEB") { v.addSubview(bridge.web) }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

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
    private let defaults: UserDefaults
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

    private func resetTopUp() {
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

private struct DYFeedHostFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > value.width { value = next }
    }
}

extension EnvironmentValues {
    /// 评论区点头像/昵称：打开该用户的原生作者主页（由所在的 feed 页注入）
    @Entry var dyOpenCommentAuthor: ((DYAweme.Author) -> Void)? = nil
    @Entry var duoSystemBars = false
    @Entry var dyOfflineVideoPlayback: DYOfflinePlaybackContext? = nil
    /// 全屏播放器打开时的遮罩层级（见 DDPlayback.coverLevels）；首页为 0
    @Entry var ddCoverLevel = 0
    @Entry var duoInlineVideoNavigation = false
    @Entry var duoContentInsets = EdgeInsets()
    @Entry var duoCleanScreen = false
    /// 左下信息区底下暗色渐变的高度，0 = 不画。播放器把它画在进度条下面，不压暗进度条
    @Entry var dyInfoScrim: CGFloat = 0
}

struct DYUpstreamFeedScreen: DYRecommendFeedHost {
    init(bridge: DouyinBridge, feed: DYFeedModel) {
        self.bridge = bridge
        self.feed = feed
        // 从另一套界面切过来：接着播同一条、同一进度
        // 首次布局 LazyVStack 不认 scrollPosition 初值（会停在第一条），由 DYFeedPager.onAppear 显式滚到当前条。
        let handoff = feed.handoff()
        _resume = State(initialValue: handoff?.positions ?? [:])
        _handoffID = State(initialValue: handoff?.currentID)
        _currentID = State(initialValue: handoff?.currentID)
        _scrollID = State(initialValue: handoff?.currentID)
    }
    @State private var handoffID: String?

    @State private var followCommentItem: DYAweme?
    // 评论排布与经典同一份（DYCommentStage）；系统铰链状态同一来源（DYHingeStateRoot）
    @Environment(\.dyStacksLandscapeComments) private var stacksLandscapeComments
    @Environment(\.dyDuoLandscapeWindow) private var duoLandscapeWindow
    @Environment(\.dyHingeClosed) private var hingeClosed
    @State private var residentComments = false
    @State private var bookFoldComments = false
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    /// 签名页和推荐流由 DouyinFeedScreen 持有，两套根视图共用：切换界面模式不重新连接、不换一批视频。
    @ObservedObject var bridge: DouyinBridge
    @ObservedObject var feed: DYFeedModel
    @Environment(\.dyHashtagFilterPresented) private var hashtagFilterPresented
    @State private var insets = EdgeInsets()
    @State var preloader = DYPreloader()
    @State var resume: [String: Double] = [:]
    @State var currentID: String?
    @State var scrollID: String?
    @State var userScrolling = false
    @State var scrollEndTask: Task<Void, Never>?
    @State var initialized = false
    @State var refreshing = false
    @State var showComments = false
    /// 评论面板收起时下滑动画还没走完：这段时间右侧按钮列先不回来
    @State private var commentRailSettle = false
    @State private var commentRailSettleToken = UUID()
    @State private var web: DYWebTarget?
    /// App 内登录页（关注页「登录」等入口）
    @State private var showAppLogin = false
    @State private var showSettings = false
    @State private var settingsCoverID = UUID()
    @State var tab: DYTab = {
        let e = ProcessInfo.processInfo.environment
        if e["DOUDUO_STARTLIVE"] == "1" { return .live }
        if e["DOUDUO_STARTFOLLOW"] == "1" { return .follow }
        return .recommend
    }()
    @StateObject private var live = DYLiveModel()
    /// 从推荐流点进的直播间：退出直播间就回推荐原位（不留在直播频道）
    @State private var liveFromFeed = false
    @State var searchSession: DYSearchSession?
    @State private var searchIsSplit = false
    private var showSearch: Bool { searchSession != nil }
    @State var lastFeedPull = Date.distantPast
    @State private var showMine = false
    /// 顶栏「我的」按钮用的账号头像
    @State private var myUser: DYUser?
    /// 作者主页。点头像 = 内外屏都是从右侧推入的整页；
    /// 视频上左滑 = 内屏等宽屏开右侧 1/3 栏、视频照播，外屏等窄屏也是整页
    @State private var authorFullTarget: DYAweme.Author?
    /// 当前宽度放得下右侧作者栏
    @State private var authorMeasuredSide = false
    /// 实际用的：作者栏里开着作品播放器时冻结，折叠 / 展开不把播放器的宿主换掉
    @State private var authorSidePanel = false
    /// 作者栏里点开了作品（全屏播放器盖着）
    @State private var authorWorkOpen = false
    /// 侧栏里点了「进入主页」：同一个作者改成整页
    @State private var authorExpanded = false
    private var authorInPane: Bool { authorSidePanel && !authorExpanded }
    /// 左滑作者页正以整页（而不是侧栏）盖着
    private var authorCovers: Bool { authorFullTarget != nil && !authorInPane }
    /// 内屏右侧作者栏开着：视频上的按钮和标签栏收起。整页是系统推入的，首页原样留在下面，不收
    private var authorPaneOpen: Bool { authorFullTarget != nil && showsAuthorPane }
    /// 从侧栏点「进入主页」：侧栏先留在底下，整页盖严了再收。一起动的话右边会闪一下黑
    @State private var authorPaneUnder = false
    private var showsAuthorPane: Bool { authorInPane || authorPaneUnder }
    /// 整页作者主页交给系统导航推入：返回 / 关注在外屏右侧栏里，由系统跟标签栏一起过渡。
    /// 自己盖一层滑进来的话，系统不知道在换页，工具栏会先跳到上方，返回时还残留在右侧
    private var pushedAuthor: DYAweme.Author? { authorCovers ? authorFullTarget : nil }
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @State private var showMessages = false
    /// 从模块菜单「我的」打开信息页时直接停在「我的」
    @State private var messagesStartOnMine = false
    /// 信息页「已盖上」：比 showMessages 晚一点置位。
    /// 点信息时如果同一帧就把所有视频页标成 inactive，整列视频页重建 + 播放器拆停都挤在弹出前（实测 ~550ms 才开始弹）。
    /// 先弹页面、动画走完再让视频页退场；弹出时外层视频已经由 pauseAll(.cover) 暂停，不会漏声。
    @State private var messagesCovering = false
    /// 盖在视频上的页面（我的/信息/搜索/作者）打开时，所有视频和直播都停
    private var overlayOpen: Bool { hashtagFilterPresented || (showSearch && (!searchIsSplit || searchSession?.presentsVideo == true)) || showMine || messagesCovering || authorCovers || (authorWorkOpen && authorFullTarget != nil) }
    /// 设置「胶囊靠左」：概念模式的两根胶囊（按钮列 + 导航胶囊）和直播信息块换到左缘
    private var capsuleOnLeft: Bool { DYSideColumn.followsLeft }
    /// 单列侧栏（自改，见 DYSideColumn）
    private var navItems: Int { DYSideColumn.navItems }
    /// 关注流列表与当前条留在屏幕上：切回关注页直接复用，不再每次重建、重新拉第一页。
    @StateObject private var followList = DYPagedModelHolder()
    @State private var followCurrentID: String?
    /// 半折叠/合屏：顶栏要整体左移躲开前摄挖孔，间距也收紧（默认模式用）
    @State private var topNudge: CGFloat = 0
    /// 顶栏可用宽度：评论栏从右侧滑出时 = 视频区宽度，顶栏跟着视频居中、自适应收紧（默认模式用）
    @State private var topBarWidth: CGFloat?
    @State private var topChrome = CGRect.zero
    /// 直播视图报上来的布局 A 下窗格，坐标在 `douduo.feed`。
    /// 本视图在 `douduo.feed` 里的框，用来把窗格坐标换成 overlay 的本地坐标。
    @State private var feedHost = CGRect.zero
    @State private var railInputActive = false
    /// 极简模式：长按模块入口时显示当前视频的作者和标题，松开消失
    private let peek = DDPeekInfo.shared
    /// 播放速度（更多 → 倍速）：全局速度，长按锁定只作用于单条视频，不写这里
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    @State var noticeUnread = 0
    @State private var wideToken = UUID()

    /// 时间 / 信号：Duo 沉浸播放时藏，暂停就回来；直板机照常显示（灵动岛进度圈在中间，不挡）
    private var statusBarHidden: Bool {
        guard immersiveOn, DYDuoMetrics.isDuoHardware, !DYImmersiveState.shared.fullPicture else { return false }
        return DYImmersiveState.shared.on
    }
    /// 推荐里刷到的是直播卡：直播没有进度，灵动岛进度圈收起
    private var currentIsLiveCard: Bool {
        guard let id = currentID else { return false }
        return feed.items.first(where: { $0.id == id })?.live != nil
    }
    /// 灵动岛进度圈：沉浸模式播放时画；概念模式横屏收起了导航胶囊（进度原本画在它外圈），也改画到灵动岛 / 前摄
    private var showsIslandRing: Bool {
        guard immersiveOn, !DYImmersiveState.shared.fullPicture, !overlayOpen, !showSettings, web == nil, !currentIsLiveCard else { return false }
        return DYImmersiveState.shared.on
    }
    /// 沉浸只在播放时生效：暂停后顶栏 / 状态栏 / 模块入口都回来（直播卡没有暂停态，一直沉浸）
    private var immersiveOn: Bool {
        guard tab != .live, !DYPlaybackVisibility.shared.paused else { return false }
        // 概念简洁：视频播放时同样藏时间 / 信号（灵动岛两侧），盖着别的页面时不藏
        let conceptPlaying = !overlayOpen && !showSettings && web == nil
        return DYImmersiveState.shared.on || conceptPlaying
    }

    private var chrome: some View {
        // 关注页和推荐页用同一套简洁模式控件：右下角那颗「…」模块入口必须一直在，
        // 否则进关注页就没有回推荐 / 切模块的入口了。
        ZStack(alignment: .top) {
            layoutRoot
                .ignoresSafeArea(edges: [.top, .horizontal])
                .environment(\.dyRootRailTab, (tab != .live) ? tab : nil)
        }
        // 单列侧栏：频道和搜索在画面顶上，按画面宽度居中（外屏竖拿画面靠左，要扣掉侧栏那一条）
        .overlay {
            ZStack {
            if !(tab == .live && (live.clean || live.entered)), !commentChromeHidden, !authorPaneOpen,
               !DYImmersiveState.shared.on || DYPlaybackVisibility.shared.paused && !DYImmersiveState.shared.fullPicture {
                DYSideColumnTabs(tab: tab, onTab: { tapChannel($0, switchTab: selectTab) }, onSearch: { openSearch() })
                    // 内屏竖拿跟时间中线对齐；外屏跟摄像头平齐；内屏横拿离顶边 16；分屏窄窗排在时间下面，贴近一点
                    .padding(.top, DYSideColumn.tabsBesideClock(width: feedHost.width) ? 30
                             : hingeClosed ? DYSideColumnTabs.cameraTop : !DYSideColumn.shared.barAtBottom ? 16 : 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(capsuleOnLeft ? .leading : .trailing,
                             hingeClosed && feedHost.height > feedHost.width ? DYSideColumn.width : 0)
                    .ignoresSafeArea(.container, edges: DYSideColumn.tabsBesideClock(width: feedHost.width) ? [.horizontal, .top] : .horizontal)
            }
            }
            .opacity(sidePanelHidesChrome ? 0 : 1)
            .animation(nil, value: sidePanelHidesChrome)
        }
        .overlayPreferenceValue(DYFeedRailPreference.self) { entries in
            ZStack {
                if !commentChromeHidden, !authorPaneOpen {
                    conceptTopRail(entries.filter { $0.tab == tab })
                }
            }
            .opacity(sidePanelHidesChrome ? 0 : 1)
            .animation(nil, value: sidePanelHidesChrome)
        }
        .overlay {
            if !(tab == .live && (live.clean || live.entered)), !commentChromeHidden, !authorPaneOpen {
                conceptNavDock
            }
        }
        // 放在全部菜单栏 overlay 之后，确保发送键视觉和触摸层级都在最前。
        .overlayPreferenceValue(DYFeedComposerPreference.self) { entries in
            if let composer = entries.first(where: { $0.tab == tab && (tab != .recommend || $0.id == currentID) }) {
                composer.content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .onPreferenceChange(DYFeedInputActivePreference.self) { railInputActive = $0 }
        .environment(\.dyRailInputActive, railInputActive)
        .onPreferenceChange(DYTopChromeFrameKey.self) { next in
            guard abs(next.maxY - topChrome.maxY) > 0.5 || abs(next.minY - topChrome.minY) > 0.5 else { return }
            topChrome = next
        }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: DYFeedHostFrameKey.self, value: proxy.frame(in: .named("douduo.feed")))
            }
            .allowsHitTesting(false)
        }
        .onPreferenceChange(DYFeedHostFrameKey.self) { next in
            guard abs(next.minX - feedHost.minX) > 0.5 || abs(next.minY - feedHost.minY) > 0.5
                    || abs(next.width - feedHost.width) > 0.5 || abs(next.height - feedHost.height) > 0.5 else { return }
            feedHost = next
        }
        // 简洁/极简模式的 ignoresSafeArea 已在 layoutRoot 上，这里不重复加，避免影响侧边栏的安全区测量。
        .coordinateSpace(.named("douduo.feed"))
        .environment(\.dyCommentsOpen, commentsOpen)
        // 外屏叠放评论时状态栏让位（与经典首页同口径）
        .modifier(DYCommentBarPolicy(hidesStatus: hidesCommentStatus,
                                     usesHorizontalStatus: horizontalCommentStatus,
                                     hasTabBar: true))
        // 直播间返回键只保留 DYLiveRoomPage 里那一颗画面内「返回」胶囊：
        // 主视图不挂 NavigationStack / toolbar，避免 Duo 系统侧栏再渲染一个重复的返回按钮。
    }

    /// 单列侧栏：首页 / 信息 / 我的 放进系统标签栏，滑块、拖动、图标变形都由系统做；切页只换内容，栏不动。
    /// 选中哪格沿用 showMessages + messagesStartOnMine，原有的停播、未读、横幅逻辑照旧生效
    @ViewBuilder private var tabbedChrome: some View {
        TabView(selection: columnTab) {
            Tab(value: DYMainTab.home) {
                chrome
                    .environment(\.dyUnderPushedPage, homeCovered)
                    .tint(nil)
                    .environment(\.colorScheme, scheme)   // 评论等面板仍跟随系统
                    .background(Color.black.ignoresSafeArea())   // 放视频的地方，出画前保持黑底
                    .toolbarVisibility(hidesSystemBar ? .hidden : .visible, for: .tabBar)
                    .toolbarColorScheme(.dark, for: .tabBar)
            } label: { columnLabel("首页", "dy.home", .home) }
            Tab(value: DYMainTab.messages) {
                DYMessagesScreen(bridge: bridge,
                                 onUnread: { noticeUnread = $0 },
                                 onLogin: { reloadAfterLogin() },
                                 onWeb: { u in
                    showMessages = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { web = DYWebTarget(url: u) }
                })
                .tint(nil)
            } label: { columnLabel("信息", "dy.message", .messages) }
            .badge(noticeUnread)
            Tab(value: DYMainTab.mine) {
                DYMineScreen(bridge: bridge,
                             onLogin: { reloadAfterLogin() },
                             onAuthor: { a in showMessages = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openAuthorPage(a.author) } },
                             embedded: true,
                             onSettings: { showSettings = true })
                    .environment(\.dyMineVisible, showMessages && messagesStartOnMine)
                    .tint(nil)
            } label: { columnLabel("我的", "dy.person", .mine) }
        }
        // 选中图标用黑 / 白，不用系统蓝；页面内容里再还原
        .tint(Color.primary)
        // 首页背后是视频：标签栏跟按钮列一样按深色画；信息 / 我的跟随系统
        .environment(\.colorScheme, columnTab.wrappedValue == .home && !authorPaneOpen ? .dark : scheme)
    }
    /// 自己画的图标：当前页实心，其余描边
    private func columnLabel(_ title: String, _ icon: String, _ t: DYMainTab) -> some View {
        Label(title, image: columnTab.wrappedValue == t ? icon + ".fill" : icon)
    }
    private var columnTab: Binding<DYMainTab> {
        Binding(get: { !showMessages ? .home : messagesStartOnMine ? .mine : .messages }, set: { t in
            messagesStartOnMine = t == .mine
            showMessages = t != .home
        })
    }
    /// 系统标签栏让位：评论 / 作者整页 / 直播间 / 沉浸 / 外屏横放看视频
    /// 只在停在首页时算：在信息 / 我的页合上手机，首页不重新排版，还记着内屏的宽高，
    /// 会误判成「外屏横放」，把整个标签栏藏掉
    private var hidesSystemBar: Bool {
        guard !showMessages else { return false }
        return commentChromeHidden || authorPaneOpen || (tab == .live && (live.clean || live.entered))
            || (DYImmersiveState.shared.on && tab != .live) || hidesConceptNavForLandscape
    }

    private var loadedFeed: some View {
        DYPagePush(item: pushedAuthor, onPop: { if authorCovers { closeAuthorFull() } }, onShown: {
            guard authorPaneUnder else { return }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { authorPaneUnder = false }
        }) {
            tabbedChrome
        } page: { a in
            DYAuthorScreen(bridge: bridge, author: a, onClose: { closeAuthorFull() })
                .dySwipeRightToClose { closeAuthorFull() }
        }
        .ignoresSafeArea()
        .onChange(of: authorCovers) { _, covers in
            // 一开始返回就恢复播放。等作者页消失再恢复的话，视频会先播一下、停住、再接着播
            if covers { DDPlayback.shared.pauseAll(reason: .cover); return }
            DDPlayback.shared.releaseCover()
            flushHeldPages()
        }
        // 签名网页放在导航外面：推入作者页时首页会被系统移走，网页跟着走就取不到数据了
        .background(DouyinBridgeHost(bridge: bridge).frame(width: 1, height: 1).allowsHitTesting(false))
        .modifier(DYFeedLifecycle(host: self, feed: feed, live: live, handoffID: handoffID, settingsCoverID: settingsCoverID,
                                  onLaunch: { Task { myUser = try? await bridge.selfProfile() } },
                                  debugOpen: debugOpen))
    }

    /// 首页被作者页或信息 / 我的盖着，马上会回来：播放器先留着，回来接着是原来那一帧，不重建。
    /// messagesCovering 晚一步复位，要一起算，否则切回首页那一下弹幕会被拆掉重来
    private var homeCovered: Bool { authorCovers || showMessages || messagesCovering }
    /// 返回动画走完，没再出现的播放页就是真没了，补上收尾
    private func flushHeldPages() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if !homeCovered { DYPushedPage.shared.flush() }
        }
    }

    /// 调试 DOUDUO_OPEN：需要本界面私有状态的入口
    private func debugOpen(_ o: String) {
        switch o {
        case "mine": showMine = true
        case "author": if let a = current?.author { openAuthorPage(a) }
        case "messages": showMessages = true
        case "login": web = DYWebTarget(url: URL(string: "https://www.douyin.com/?recommend=1")!)
        default: break
        }
    }

    /// 登录页 / 网页关掉后：重开签名页重新读登录态，再刷推荐，推荐流跟着账号走
    private func reloadAfterLogin() {
        DYLikeSyncCenter.shared.reset(reason: "reloadAfterLogin")
        live.reset()
        followList.resetModel(); followCurrentID = nil
        reloadRecommendationsAfterLogin()
        if tab == .live { Task { await live.load(bridge, reset: true) } }
    }

    var body: some View {
        loadedFeed
        .modifier(DYSearchPresentation(bridge: bridge, session: $searchSession, isSplit: $searchIsSplit,
                                      onOpen: { showComments = false }))
        .environment(\.dyOpenLiveRoom, { room in
            DYSearchSession.transition { searchSession = nil }
            enterFeedLive(room)
        })
        .onChange(of: showComments) { _, shown in
            if shown {
                searchSession = nil
                commentRailSettle = false
            } else {
                settleCommentRail()
            }
        }
        .environment(\.dyOpenCommentAuthor, { a in openAuthorPage(a) })
        .environment(\.dyOpenSettings, { showSettings = true })
        .sheet(isPresented: $showSettings, onDismiss: {
            DDPlayback.shared.endSettingsCover(settingsCoverID)
            if feed.offlinePlayback { Task { await updateOfflineFeed(true, refresh: true) } }
        }) {
            DYSettingsScreen(onCacheCleared: { focusCurrent() },
                             offlineCandidateSource: { try await offlineCandidates($0) },
                             offlineInteractionBridge: bridge)
                .onAppear { DDPlayback.shared.beginSettingsCover(settingsCoverID) }
        }
        .fullScreenCover(item: $web, onDismiss: {
            // 人还在直播间里（点礼物去官网）时只关网页：重置直播会把人甩出直播间
            if tab == .live, live.entered { return }
            // 网页里可能登录 / 过了验证：重开签名页，先重新读登录态，再刷推荐
            reloadAfterLogin()
        }) { t in
            DouyinWebScreen(start: t.url)
        }
        .sheet(isPresented: $showAppLogin, onDismiss: { reloadAfterLogin() }) { DYAppLoginScreen() }
        .modifier(DYSessionLostAlert { showAppLogin = true })
        .onChange(of: bridge.followSession) { _, _ in
            followList.resetModel()
            followCurrentID = nil
        }
        .task { await pollNoticeUnread() }
        .task {
            #if DEBUG
            // 模拟器无触摸输入：DOUDUO_MSGTEST=1 → 起播后自动打开消息页
            if ProcessInfo.processInfo.environment["DOUDUO_MSGTEST"] == "1" {
                try? await Task.sleep(for: .seconds(8))
                showMessages = true
                DYLiveModel.log("DDMSGTEST auto-open messages")
            }
            #endif
        }
        .task {
            // 只预取一页直播元数据，不拉流、不进房；用户点直播时不必再从零等列表。
            guard tab != .live else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard live.rooms.isEmpty, !Task.isCancelled else { return }
            await live.load(bridge, reset: true)
        }
        .onChange(of: showMessages) { _, open in
            if open {
                DYMessageOpenProbe.tapped()
                DDPlayback.shared.pauseAll(reason: .cover)   // 立即停声，不等视频页退场
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))   // 弹出动画走完再让视频页退场
                    if showMessages { messagesCovering = true }
                }
            } else {
                messagesCovering = false
                DDPlayback.shared.releaseCover()   // 系统标签栏切页没有 onDismiss
                flushHeldPages()
                Task { await refreshNoticeUnread() }
            }
        }
        .modifier(DYDMBannerModifier(messagesVisible: showMessages, openMessages: { messagesStartOnMine = false; showMessages = true }))
        // 启动查新版本 / 刚升级完显示一次本次更新内容
        .modifier(DDReleaseNotesModifier())
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { feed.applyExternalLikeChange($0) }
    }

    @ViewBuilder
    private var layoutRoot: some View {
        GeometryReader { geo in
            let wide = DYFeedOrientation.playAreaIsWide(geo)
            let panelW = sidePanelWidth(geo)
            // 右侧有评论栏时前摄落在评论栏上，顶栏不用再躲（默认模式的顶栏用）
            let nudge = panelW > 0 ? 0 : DYDuoMetrics.topBarLeftShift(geo)
            let barW: CGFloat? = panelW > 0 ? geo.size.width - panelW : nil
            flatArrangement(geo)
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width >= DYDuoMetrics.legacyWideMin || (DYDuoMetrics.foldIsActive(proxy) && proxy.size.width > proxy.size.height)
                } action: { authorMeasuredSide = $0 }
                .onChange(of: authorMeasuredSide, initial: true) { _, side in
                    if !authorWorkOpen { authorSidePanel = side }
                }
                .onChange(of: authorWorkOpen) { _, open in
                    if !open { authorSidePanel = authorMeasuredSide }
                }
                .onAppear { topNudge = nudge; topBarWidth = barW }
                .onChange(of: nudge) { _, n in topNudge = n }
                .onChange(of: barW) { _, v in withAnimation(.snappy) { topBarWidth = v } }
                .onAppear { feed.screenWide = wide }
                .onChange(of: wide) { _, w in
                    // 转屏过程中尺寸会抖几下，稳定 0.4 秒再重排
                    let token = UUID(); wideToken = token
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        guard wideToken == token, feed.screenWide != w else { return }
                        feed.screenWide = w
                        remixUpcoming()
                    }
                }
        }
    }

    /// 一套布局通吃所有状态，且**不换容器**（换容器会重建播放器 → 黑屏 / 重播）：
    /// - 平放/外屏：视频铺满；够宽时评论从右侧滑出（视频缩窄），窄屏走底部 sheet
    /// - 半折叠：视频自动缩到一多半，另一半常驻评论（宽>高→左右分；高>宽→上下分）
    /// 右侧评论栏宽度（没有右侧栏 = 0）；布局和顶栏共用同一算法
    private var commentItem: DYAweme? { tab == .follow ? followCommentItem : (current?.live == nil ? current : nil) }

    private var horizontalCommentStatus: Bool {
        (bookFoldComments || (duoLandscapeWindow && showComments))
            && !showSearch && !authorCovers && tab != .live && commentItem != nil
    }
    private var hidesCommentStatus: Bool {
        (hingeClosed || stacksLandscapeComments) && showComments && !showSearch
            && !authorCovers && tab != .live && commentItem != nil
    }
    /// 评论打开 → 顶栏、右侧栏、模块圆钮、视频上的按钮全部收起，评论在最顶层
    /// 评论打开或半折常驻 → 菜单和视频上的按钮全部收起，评论在最顶层（与经典 hidesVideoChrome 同口径）
    private var commentsOpen: Bool {
        !showSearch && tab != .live && commentItem != nil && (showComments || residentComments)
    }
    /// 右侧按钮列要不要收起：评论打开期间，以及评论面板滑下去的那段动画里。
    /// 按钮列画在这一层（评论区在视频页里面），面板收起时按钮列回来早了会压在面板上。
    private var commentChromeHidden: Bool { commentsOpen || commentRailSettle }
    /// 评论面板滑下去要这么久，按钮列等它走完再回来
    private static let commentRailSettleDelay: Duration = .seconds(DYCommentMotion.seconds)
    /// 宽屏的侧栏评论是当场出现的，频道栏和按钮列也当场收起。只靠上面的 if 拆掉，启动后第一次打开时
    /// 玻璃会慢慢散，半透明地压在评论上，所以外面这层容器直接不可见
    private var sidePanelHidesChrome: Bool { commentsOpen && feedHost.width >= DYDuoMetrics.legacyWideMin }

    private func settleCommentRail() {
        commentRailSettle = true
        let token = UUID()
        commentRailSettleToken = token
        Task { @MainActor in
            try? await Task.sleep(for: Self.commentRailSettleDelay)
            guard commentRailSettleToken == token else { return }
            commentRailSettle = false
        }
    }

    private func sidePanelWidth(_ geo: GeometryProxy) -> CGFloat {
        if authorPaneOpen {
            let m = DYCommentPaneMetrics(geo, isPresented: true, allowsResident: false,
                                         paneFraction: Self.authorPaneFraction(geo), keepsSideBySide: true)
            return geo.size.width - m.videoSize.width
        }
        let resident = DYCommentPaneMetrics(geo, isPresented: false, allowsResident: !showSearch && tab != .live)
        return resident.showsPane && resident.sideBySide ? geo.size.width - resident.videoSize.width : 0
    }

    private func flatArrangement(_ geo: GeometryProxy) -> some View {
        // 评论排布四种界面同一份：DYCommentStage（搬自经典）
        DYCommentStage(geo: geo, bridge: bridge, aweme: commentItem, showComments: $showComments,
                       showSearch: showSearch, isLive: tab == .live,
                       stacksLandscapeComments: stacksLandscapeComments,
                       hidesCommentStatus: hidesCommentStatus, horizontalCommentStatus: horizontalCommentStatus,
                       authorPane: (id: showsAuthorPane ? authorFullTarget?.id : nil,
                                    workOpen: authorWorkOpen, supportsSidePanel: authorSidePanel),
                       authorPaneFraction: Self.authorPaneFraction(geo),
                       authorPaneSlides: true,
                       onPage: tab == .recommend ? { pageBy($0) } : nil,
                       onLiveTap: tab == .recommend ? current?.live.map { l in { enterFeedLive(l.room) } } : nil,
                       feed: { feedArea },
                       author: {
                           if showsAuthorPane, let a = authorFullTarget {
                               NavigationStack {
                                   DYAuthorScreen(bridge: bridge, author: a,
                                                  onClose: { closeAuthorFull() },
                                                  onWorkPresentationChange: { authorWorkOpen = $0 },
                                                  inlineChrome: true,
                                                  onExpand: { authorPaneUnder = true; authorExpanded = true })
                               }
                               .background(Color.ddBackground)
                               .dySwipeRightToClose { closeAuthorFull() }
                               .id(a.id)
                           }
                       },
                       onLayout: { resident, bookFold in
                           residentComments = resident
                           bookFoldComments = bookFold
                       })
    }

    /// 点页签只切页，不再顺手刷新（点顶部会误触成「刷新视频」）。
    /// 要换一批推荐走「更多 → 刷新推荐」。
    private func selectTab(_ target: DYTab) {
        DYLiveModel.log("DDTAB select target=\(target) from=\(tab) screen=upstream")
        guard tab != target else { return }
        if target != .live {
            liveModuleRequest = nil
        }
        tab = target
    }

    @ViewBuilder
    private var feedArea: some View {
        ZStack(alignment: .top) {
            if tab == .live {
                DYLiveFeed(bridge: bridge, model: live, onWeb: { u in web = DYWebTarget(url: u) }, active: web == nil && !overlayOpen,
                           topChrome: .zero, screenInsets: insets,
                           moduleRequest: liveModuleRequest,
                           previewMenu: { liveMoreItems },
                           // 简洁 / 极简：直播分类还没进房时右滑回推荐。
                           // 默认模式走频道分页自己的横滑，这里不重复接管。
                           onChannelDragEnd: { dx, _, _, _ in
                               guard !live.entered, dx > 70 else { return }
                               DYLiveModel.log("DDLIVE swipe-back dx=\(Int(dx))")
                               selectTab(.recommend)
                           })
            } else if tab == .follow {
                DYFollowFeed(bridge: bridge, insets: insets, active: tab == .follow && web == nil && !overlayOpen,
                             sharedPreloader: preloader,
                             onAuthor: { a in openAuthorPage(a.author) },
                             onAuthorFull: { a in openAuthorFull(a.author) },
                             onLogin: { showAppLogin = true },
                             onToast: { showToast($0) }, onComments: { item in
                                 followCommentItem = item; showComments = true
                             },
                             retainedList: followList,
                             preservedSelection: $followCurrentID)
            } else {
                recommendArea
            }
            if let t = feed.toast {
                Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.62)))
                    // 跟 DYActionHUD 同一位置
                    .padding(.bottom, DYSideColumn.noticeBottom)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(.container)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("douyin.toast")
            }
            #if DEBUG
            // UI 测试锚点：当前视频 id / 当前锁定倍速
            Text(currentID ?? "-").font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.currentID")
                .allowsHitTesting(false)
            Text(String(format: "%g", playbackRate)).font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.rate")
                .allowsHitTesting(false)
            DYRefreshProbeAnchor()
            #endif
        }
        // 顶栏要压在系统状态栏那一行，所以整块忽略顶部安全区；
        // 外屏左右有侧边控制区，安全区会把顶栏整行往左挤，所以水平方向也忽略（视频本来就铺满）
        .ignoresSafeArea(edges: [.top, .horizontal])
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { insets = geo.safeAreaInsets
                    }
                    .onChange(of: geo.safeAreaInsets) { _, v in insets = v }
            }
        }
        .onChange(of: tab) { _, t in
            // 关注流复用同一个预热池，切过去不清；只有进直播才收掉短视频播放器。
            if t == .follow { DYImmersiveState.shared.on = false }
            if t == .recommend { focusCurrent() } else if t == .live { preloader.clear() }
            if t != .live {
                live.stop()
                // 从横屏直播间直接切走也要回竖屏，别把直播间的方向锁带到推荐页。
                if DYLiveOrientation.shared.landscape { DYLiveOrientation.shared.exit() }
            }
        }
        .onChange(of: live.entered) { _, entered in
            guard !entered, liveFromFeed else { return }
            liveFromFeed = false
            DYLiveModel.log("DDFEEDLIVE back to recommend")
            if tab == .live { selectTab(.recommend) }
        }
        .onChange(of: tab) { _, t in if t != .live { liveFromFeed = false } }
        // 沉浸模式：进度画成彩虹圈套在灵动岛 / 外屏前摄外面（设置里可关）
        .overlay {
            if showsIslandRing {
                DYIslandProgressRing()
            }
        }
        // 沉浸模式同时藏时间 / 信号（根视图按 DDStatusBarPolicy 藏）
        .onChange(of: statusBarHidden, initial: true) { _, on in DDStatusBarPolicy.shared.immersive = on }
        .onDisappear { DDStatusBarPolicy.shared.immersive = false }
        // 完整画面只属于内屏竖拿：转横屏或合上就退出，不然界面一直藏着找不到退出键
        .onChange(of: DYSideColumn.fillsByDefault) { _, fills in
            guard !fills else { return }
            DYImmersiveState.shared.on = false
            DYImmersiveState.shared.listOn = false
        }
        .fullScreenCover(isPresented: $showMine, onDismiss: { DDPlayback.shared.releaseCover() }) {
            DYMineScreen(bridge: bridge,
                         onLogin: { reloadAfterLogin() },
                         onAuthor: { a in
                             showMine = false
                             DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openAuthorPage(a.author) }
                         })
                .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        }
        .animation(DYMotion.panel, value: authorFullTarget?.id)
        .animation(DYMotion.panel, value: authorExpanded)
        // 右滑关栏时手指底下的作品格子会同时认成一次点击，栏随即被拆，onDismiss 永远不来：
        // 作者页没了就把 authorWorkOpen 归零，否则首页每条都不激活
        .onChange(of: authorFullTarget == nil) { _, gone in
            if gone { authorWorkOpen = false }
        }
        // 侧栏开着时换了视频：作者栏跟着换成新视频的作者
        .onReceive(NotificationCenter.default.publisher(for: DYCurrentVideo.changed)) { _ in
            followCurrentVideoAuthor()
        }

        .task(id: tab == .recommend && !feed.items.isEmpty) {
            guard tab == .recommend, !feed.items.isEmpty,
                  !UserDefaults.standard.bool(forKey: DYSideColumn.hintKey) else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            UserDefaults.standard.set(true, forKey: DYSideColumn.hintKey)
            showToast(DYSideColumn.hint)
        }

    }

    private func openAuthorFull(_ a: DYAweme.Author) { showComments = false; authorFullTarget = a }
    /// 点头像：内外屏都直接进整页，不经过右侧作者栏
    private func openAuthorPage(_ a: DYAweme.Author) { authorExpanded = true; openAuthorFull(a) }
    /// 关左滑打开的作者页：动画交给上面的 .animation(value:)，向右退出
    private func closeAuthorFull() { authorFullTarget = nil; authorExpanded = false; authorPaneUnder = false }
    /// 只在侧栏里跟随：整页盖着时视频划不动；作者栏里点开了作品时，当前条是作者自己的作品，不跟
    private func followCurrentVideoAuthor() {
        guard authorInPane, !authorWorkOpen, let shown = authorFullTarget,
              let next = DYCurrentVideo.author, next.id != shown.id else { return }
        authorFullTarget = next
    }
    /// 内屏右侧作者栏：内容占「扣掉右侧状态栏后」宽度的 1/3（状态栏那一列另算，挂在栏的右边）。
    /// Duo 内屏右侧状态栏不在 SwiftUI 安全区里，要用窗口量到的 windowRightInset 扣。
    static func authorPaneFraction(_ geo: GeometryProxy) -> CGFloat {
        let t = geo.safeAreaInsets.trailing
        let full = geo.size.width + t
        let status = max(t, DYDuoMetrics.windowRightInset)
        return ((full - status) / 3 + status) / max(full, 1)
    }




    /// 概念简洁：右缘上面那根按钮胶囊（当前视频的点赞等；直播频道放直播那一列），坐在导航胶囊正上方
    /// 和概念模式同一套尺寸：列中心对齐屏幕中心；外屏横放等矮屏按可用高度自动收行距、缩图标，绝不压住导航胶囊。
    private func conceptTopRail(_ entries: [DYFeedRailEntry]) -> some View {
        // 直播页不放右侧那根，关注 / 发现 / 铺满在顶上的「更多」里
        GeometryReader { screen in
            let h = screen.size.height
            // 直板机横屏收起了导航胶囊：不用再给它让位，按整屏高度取尺寸、上下居中
            let navHidden = hidesConceptNavForLandscape
            let layout = navHidden ? DYConceptRailLayout.fitting(h - 24, avatar: false)
                                   : DYConceptRailLayout.forScreen(height: h, avatar: false, items: navItems)
            DDBoostFade {
                ZStack(alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing) {
                    ForEach(entries, id: \.id) { entry in
                        entry.actions.modifier(DYRailSlideEffect(id: entry.id, current: entry.isCurrent && (tab != .recommend || entry.id == currentID)))
                    }
                }
            }
            .environment(\.dyConceptRailLayout, layout)
            // 列宽 54、胶囊宽 44 居中：外边距扣掉多出的一半，按钮和下面那根对齐
            .padding(capsuleOnLeft ? .leading : .trailing,
                     DYConceptMetrics.edge - (DYRailCapsule.columnWidth - DYConceptMetrics.width) / 2)
            .padding(.bottom, navHidden ? max(12, (h - layout.height) / 2)
                                        : DYSideColumn.railBottom(DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: layout.height, items: navItems), bottomInset: insets.bottom))
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
            .animation(.easeOut(duration: 0.2), value: layout)
        }
        // 挪动量要在忽略安全区之前加：加在外面会叠上系统那一列的宽度，挪过头
        .modifier(DYStatusColumnAlign(enabled: alignsConceptToStatusColumn, tag: "rail", onLeft: capsuleOnLeft))
        .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.top, .bottom, .leading] : [.top, .bottom, .trailing])
        .ignoresSafeArea(.keyboard)
        .modifier(DYRailInputLock())
    }

    /// 横屏看视频：黑色导航胶囊挡画面，收起。直板机看尺寸类；Duo 只在合上用外屏横放时收（展开的大屏不收）
    private var hidesConceptNavForLandscape: Bool {
        guard tab != .live else { return false }
        if DYDuoMetrics.isDuoHardware {
            return hingeClosed && (vSize == .compact || feedHost.width > feedHost.height)
        }
        return vSize == .compact
    }

    /// 沉浸退出键；外屏横放收起标签栏时换成解锁横屏的按钮
    @ViewBuilder
    private var conceptNavDock: some View {
        if hidesConceptNavForLandscape {
            // 横屏收起了导航胶囊；锁着横屏时常驻一颗解锁按钮（播放中也在），不然转不回竖屏
            if conceptOrientation == DYOrientationLock.landscape.rawValue {
                Button { DYOrientationLock.set(.auto) } label: {
                    Image(systemName: "lock.rotation")
                        .font(.headline)
                        .foregroundStyle(theme.media.onMedia.color(for: scheme))
                        .frame(width: DYRailCapsule.width, height: DYRailCapsule.width)
                        .contentShape(Circle())
                        .ddMediaGlassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("解除横屏锁定")
                .accessibilityIdentifier("douyin.orientation.unlock")
                .padding(capsuleOnLeft ? .leading : .trailing, 12).padding(.bottom, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
                .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.bottom, .leading] : [.bottom, .trailing])
            }
        } else if DYImmersiveState.shared.on, tab != .live {
            DYImmersiveExitButton(tint: theme.media.onMedia.color(for: scheme), hidesWhilePlaying: !DYImmersiveState.shared.fullPicture) {
                withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.on = false }
            }
                .padding(capsuleOnLeft ? .leading : .trailing, DYConceptMetrics.edge)
                // 看完整画面时标签栏收起了，退出键落到右下角，跟进度条一行
                .padding(.bottom, DYImmersiveState.shared.fullPicture ? 34 : DYSideColumn.shared.barAtBottom ? 90 : DYConceptMetrics.bottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
                .modifier(DYStatusColumnAlign(enabled: alignsConceptToStatusColumn, tag: "nav", onLeft: capsuleOnLeft))
                .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.bottom, .leading] : [.bottom, .trailing])
                .ignoresSafeArea(.keyboard)
                .modifier(DYRailInputLock())
        }
    }

    /// Duo 展开横放：系统把时间/电池放进右侧竖列，位置由系统定、App 挪不动。右缘两根胶囊对齐到这一列
    /// 外屏、内屏分别由设置开关决定（默认只对齐内屏）；胶囊挪到左边就不用对齐了
    private var alignsConceptToStatusColumn: Bool { true }

    @AppStorage(DYOrientationLock.key) private var conceptOrientation = DYOrientationLock.auto.rawValue
    /// 直播预览长按画面弹出的菜单：只放直播用得上的
    private var liveMoreItems: [DYMoreAction] {
        [
            DYMoreAction(id: "douyin.live.more.follow", title: "关注的直播", icon: "person.2") { publishLiveModule(.followedLive) },
            DYMoreAction(id: "douyin.live.more.discover", title: "发现", icon: "square.grid.2x2") { publishLiveModule(.discover) },
            DYMoreAction(id: "douyin.live.more.muted", title: "静音", icon: "speaker.slash", isOn: live.muted, group: 1) { live.muted.toggle() },
            DYMoreAction(id: "douyin.live.more.fill", title: "铺满屏幕", icon: "rectangle.expand.vertical", isOn: live.fillScreen, group: 1) {
                withAnimation(.easeInOut(duration: 0.2)) { live.fillScreen.toggle() }
            },
            DYMoreAction(id: "douyin.live.more.retry", title: "重新连接", icon: "arrow.clockwise", group: 1) { live.retry() },
            DYMoreAction(id: "douyin.settings", title: "设置", icon: "gearshape", group: 2) { showSettings = true },
        ]
    }

    @State private var liveModuleRequest: DYLiveModuleRequest?

    private func publishLiveModule(_ action: DYLiveModuleRequest.Action) {
        let token = (liveModuleRequest?.token ?? 0) + 1
        DYLiveModel.log("DDLIVEMODULE publish \(action) token=\(token)")
        liveModuleRequest = DYLiveModuleRequest(token: token, action: action)
    }

    @ViewBuilder
    private var recommendArea: some View {
        ZStack(alignment: .topLeading) {
            if feed.items.isEmpty {
                VStack(spacing: WuWeiDesign.Spacing.md) {
                    if let e = feed.error {
                        Text(e).font(.footnote).multilineTextAlignment(.center)
                            .foregroundStyle(Color.secondary)
                        HStack {
                            Button("重试") { Task { await retryEmptyRecommendations() } }
                                .buttonStyle(.borderedProminent)
                                .tint(.pink)   // 首页的强调色是白的，不指定就成了白底白字
                            Button("打开网页版") { web = DYWebTarget(url: DouyinWeb.home) }
                                .buttonStyle(.bordered)
                        }
                        DYHashtagFilterButton(tags: []).buttonStyle(.bordered)
                    } else {
                        ProgressView().tint(.primary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.colorScheme, .dark)
            } else {
                // 分页器（含「更快」收尾）见 DYFeedPager.swift
                DYFeedPager(items: feed.items, currentID: $currentID, scrollID: $scrollID,
                            userScrolling: $userScrolling, scrollEndTask: $scrollEndTask) { item, isCurrentItem in
                    if let live = item.live {
                        DYFeedLivePage(item: item, live: live,
                                       isCurrent: isCurrentItem && web == nil && tab == .recommend && !overlayOpen && !showSettings,
                                       insets: insets, onEnter: { enterFeedLive($0) },
                                       onEnded: { dropEndedLive(item.id) })
                    } else {
                        page(for: item, isCurrentItem: isCurrentItem)
                    }
                }
            }
        }
    }

    /// 推荐里刷到的直播 → 切到「直播」频道并直接进这一间（直播间页带弹幕、商品）
    private func enterFeedLive(_ room: DYLiveRoom) {
        liveFromFeed = true
        selectTab(.live)
        live.open(room)
    }

    /// 单页构造拆成独立函数：参数太多，写在 ForEach 里会让类型检查超时。
    private func page(for item: DYAweme, isCurrentItem: Bool) -> some View {
        let active = isCurrentItem && web == nil && tab == .recommend && !overlayOpen && !showSettings
        return DYVideoPage(item: item,
                           isCurrent: active,
                           insets: insets,
                           resume: resume[item.id],
                           liked: feed.liked.contains(item.id),
                           collected: feed.collected.contains(item.id),
                           onLike: { toggleLike(item.id, force: nil) },
                           onCollect: { toggleCollect(item.id) },
                           onDoubleTap: { toggleLike(item.id, force: true) },
                           onComments: { showComments.toggle() },
                           onSearch: { openSearch() },
                           onAuthor: { openAuthorPage(item.author) },
                           onSavePosition: { resume[item.id] = $0; saveSession() },
                           preloader: preloader,
                           bridge: bridge,
                           onToast: { showToast($0) },
                           onDislike: { dislike(item.id) },
                           onEnded: { playNext(after: item.id) },
                           // 左滑：打开作者主页（内屏先开右侧作者栏）
                           onNavigateLeft: { openAuthorFull(item.author) })
            .environment(\.dyOfflineVideoPlayback, offlinePlaybackContext(for: item))
            .environment(\.dyPiPChain, DYPiPChain.Hooks(next: { await pipNext(after: $0) }, settle: { pipSettle($0, $1) }))
    }

    private func rateTitle(_ r: Double) -> String { r == 1 ? "正常速度" : String(format: "%g 倍速", r) }
}

struct DYWebTarget: Identifiable { let id = UUID(); let url: URL }

/// 右侧功能栏的几何：进度环外径 = 玻璃胶囊宽（50pt）；入口到胶囊的间距沿用胶囊到「更多」的间距（actionGroupSpacing）。
enum DDRailMetrics {
    static let entryDiameter: CGFloat = DYRailCapsule.width
}

/// 按住 ≥ threshold 秒算「长按」，抬手前一直保持；不满 threshold 抬手算「单击」。
/// 用 DragGesture(minimumDistance: 0) 自己计时：系统的 onLongPressGesture 达到时长后会自动结束，
/// 无法做到「按住期间一直显示、抬手才消失」。

/// 当前安装的版本号与构建号，读自 Info.plist。
enum DDAppVersion {
    static var display: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }
}

enum DYTab: CaseIterable { case follow, recommend, live
    var symbol: String {
        switch self {
        case .follow: "heart.fill"
        case .recommend: "play.rectangle"
        case .live: "dot.radiowaves.left.and.right"
        }
    }

    var title: String {
        switch self {
        case .follow: "关注"
        case .recommend: "推荐"
        case .live: "直播"
        }
    }
}

// MARK: - follow-selection

/// 关注流回来时按作品 ID 恢复，ID 不在当前列表里才落到第一条。
enum DYFollowFeedSelection {
    static func restored(preserved: String?, ids: [String]) -> String? {
        if let preserved, ids.contains(preserved) { return preserved }
        return ids.first
    }
}

// MARK: - follow-selection-end

// MARK: - 单页

struct DYVideoPage: View {
    @Environment(\.dySearchCoversVideo) private var searchCoversVideo
    @Environment(\.dyHashtagFilterPresented) private var filterPresented
    @Environment(\.dyStandaloneBack) private var standaloneBack
    let onSearch: () -> Void
    var onBack: (() -> Void)?
    let item: DYAweme
    let isCurrent: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let onLike: () -> Void
    let onCollect: () -> Void
    let onDoubleTap: () -> Void
    let onComments: () -> Void
    let onAuthor: () -> Void
    let onSavePosition: (Double) -> Void
    let preloader: DYPreloader
    let bridge: DouyinBridge?
    let onToast: ((String) -> Void)?
    /// 只有推荐流传：关注 / 搜索 / 我的 里不显示「不感兴趣」
    let onDislike: (() -> Void)?
    /// 播完切下一条（「自动连播」打开才生效）
    var onEnded: (() -> Void)? = nil
    var onShowFollowing: (() -> Void)? = nil
    var onNavigateLeft: (() -> Void)? = nil
    var onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil
    var onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil
    init(item: DYAweme, isCurrent: Bool, insets: EdgeInsets, resume: Double?, liked: Bool, collected: Bool,
         onLike: @escaping () -> Void, onCollect: @escaping () -> Void, onDoubleTap: @escaping () -> Void,
         onComments: @escaping () -> Void, onSearch: @escaping () -> Void = {}, onAuthor: @escaping () -> Void, onSavePosition: @escaping (Double) -> Void,
         preloader: DYPreloader, bridge: DouyinBridge? = nil, onToast: ((String) -> Void)? = nil,
         onDislike: (() -> Void)? = nil,
         onEnded: (() -> Void)? = nil,
         onShowFollowing: (() -> Void)? = nil, onNavigateLeft: (() -> Void)? = nil, onBack: (() -> Void)? = nil,
         onChannelDrag: ((CGFloat, CGFloat) -> Void)? = nil,
         onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil) {
        self.item = item; self.isCurrent = isCurrent; self.insets = insets; self.resume = resume
        self.liked = liked; self.collected = collected
        self.onLike = onLike; self.onCollect = onCollect; self.onDoubleTap = onDoubleTap
        self.onComments = onComments; self.onAuthor = onAuthor; self.onSavePosition = onSavePosition
        self.preloader = preloader; self.bridge = bridge; self.onToast = onToast
        self.onDislike = onDislike
        self.onEnded = onEnded
        self.onShowFollowing = onShowFollowing
        self.onNavigateLeft = onNavigateLeft
        self.onSearch = onSearch; self.onBack = onBack
        self.onChannelDrag = onChannelDrag
        self.onChannelDragEnd = onChannelDragEnd
    }

    var body: some View {
        Group {
            DYUpstreamVideoPage(item: item, isCurrent: isCurrent && !searchCoversVideo && !filterPresented, insets: insets, resume: resume,
                liked: liked, collected: collected, onLike: onLike, onCollect: onCollect,
                onDoubleTap: onDoubleTap, onComments: onComments, onSearch: onSearch, onAuthor: onAuthor,
                onSavePosition: onSavePosition, preloader: preloader, bridge: bridge, onToast: onToast,
                onDislike: onDislike, onEnded: onEnded, onBack: onBack ?? standaloneBack,
                onSwipeLeft: onNavigateLeft)
        }
        .modifier(DYForwardFeedbackPresentation(bottomInset: insets.bottom, isCurrent: isCurrent))
        .onAppear {
            if isCurrent { DYCurrentVideo.author = item.author }
        }
        .onChange(of: isCurrent) { _, on in
            if on { DYCurrentVideo.author = item.author }
        }
    }
}

/// 签名页 + 推荐流：挂在 DouyinFeedScreen 上，经典与默认/简洁/极简两套根视图共用。
/// 以前两套根视图各建一份，切换界面模式等于重新启动一次推荐流（换一批视频、进度丢失）。
/// 不带 @Published：外层不需要跟着推荐流的变化重算。
@MainActor
final class DYFeedShared: ObservableObject {
    let bridge = DouyinBridge()
    let feed = DYFeedModel()
}

struct DouyinFeedScreen: View {
    @StateObject private var shared = DYFeedShared()
    var body: some View {
        Group {
            DYUpstreamFeedScreen(bridge: shared.bridge, feed: shared.feed)
        }
        .modifier(DYHashtagFilterPresentation())
        // 剪贴板里有抖音视频链接：回到 App 直接打开播放
        .modifier(DYSharedLinkOpener(bridge: shared.bridge))
        .background(alignment: .topLeading) {
            DYDMMonitorHost()
        }
        .task { DYLaunchMute.announce(shared.feed) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            DYLaunchMute.announce(shared.feed)
        }
    }
}

extension DYLaunchMute {
    static let notice = "已静音播放 · 按音量键或在菜单里取消静音"
    /// 开着「默认静音」且当前确实静音时才提示（用户在菜单里取消了静音就不再提示）
    @MainActor static func announce(_ feed: DYFeedModel) {
        guard UserDefaults.standard.bool(forKey: key), UserDefaults.standard.bool(forKey: mutedKey) else { return }
        // 首屏刚出来时让开 0.6 秒，免得和启动画面挤在一起
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { feed.showToast(notice) }
    }
}

extension EnvironmentValues {
    @Entry var dyStandaloneBack: (() -> Void)? = nil
    @Entry var dyStandaloneBackIdentifier = "douyin.list.back"
}

struct DYUpstreamVideoPage: View {
    @Environment(\.dyConceptRailLayout) private var conceptRailLayout
    @Environment(\.dyStandaloneBackIdentifier) private var backIdentifier
    @Environment(\.dyOfflineVideoPlayback) private var offlinePlayback
    private var usesOfflineFile: Bool { offlinePlayback?.inLibrary == true }
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    private var actionColumnWidth: CGFloat { 54 }
    /// 跟底部进度条同一条左边线
    private var chromeSidePadding: CGFloat { 16 }
    // Full-bleed ancestors may report zero safe-area insets. Read the app's
    // foreground key window as a fallback, never a guessed device/rail width.
    @Environment(\.dyCommentsOpen) private var commentsOpen
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    let item: DYAweme
    let isCurrent: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let onLike: () -> Void
    let onCollect: () -> Void
    let onDoubleTap: () -> Void
    let onComments: () -> Void
    let onSearch: () -> Void
    let onAuthor: () -> Void
    let onSavePosition: (Double) -> Void
    let preloader: DYPreloader
    let bridge: DouyinBridge?
    let onToast: ((String) -> Void)?
    /// 只有推荐流传：关注 / 搜索 / 我的 里不显示「不感兴趣」
    let onDislike: (() -> Void)?
    /// 「更多」菜单末尾追加的条目（消息 / 我的 / 设置），由推荐流注入
    /// 播完切下一条（「自动连播」打开才生效）
    var onEnded: (() -> Void)? = nil
    var onBack: (() -> Void)? = nil
    /// 左滑进作者主页；没给就跟点头像一样
    var onSwipeLeft: (() -> Void)? = nil
    @AppStorage("douyin_autoplay_v1") private var autoNext = false
    @AppStorage("douyin_muted_v1") private var muted = false
    @AppStorage("douyin_bg_play_v1") private var bgPlay = false
    @State private var heart = false
    @State private var shareCoversOfflineVideo = false
    /// 概念简洁：转发对话框开着没有、分享键在屏幕上的位置（对话框的尖角指着它）
    @State private var showForward = false
    @State private var saving = false
    @FocusState private var danmakuFocused: Bool
    @StateObject private var dm = DYDanmakuModel()
    @AppStorage(DYVideoFit.preferenceKey) private var autoFit = true
    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    @AppStorage(DYOrientationLock.key) private var orientationLock = DYOrientationLock.auto.rawValue
    @Environment(\.dyOpenSettings) private var openSettings
    /// 设置「胶囊靠左」：互动按钮列 / 导航胶囊换到左缘，文案跟着让位
    private var capsuleOnLeft: Bool { DYSideColumn.followsLeft }
    /// 单列侧栏（自改，见 DYSideColumn）
    @Environment(\.dyHingeClosed) private var hingeClosed
    /// 左滑进作者页、进度改拖底部进度条：默认界面和单列侧栏（底部有进度条的两种）。
    /// 简洁 / 极简 / TikTok 概念版没有底部进度条，保留作者原来的横滑快进。
    private var swipesToAuthor: Bool { true }
    /// 单列侧栏：进度条只画在画面下面，不伸进侧栏
    private var progressInsets: EdgeInsets {
        return capsuleOnLeft ? EdgeInsets(top: 0, leading: DYSideColumn.width, bottom: DYSideColumn.bottomLift, trailing: 0)
                             : EdgeInsets(top: 0, leading: 0, bottom: DYSideColumn.bottomLift, trailing: DYSideColumn.width)
    }
    /// 单独视频页的按钮列对齐右侧时间 / 电池列：条件与首页 alignsConceptToStatusColumn 相同
    private var alignsToStatusColumn: Bool {
        // 单列侧栏：跟着系统那一侧，总是对齐时间 / 摄像头
        return capsuleOnLeft == DYSideColumn.followsLeft
    }
    @ObservedObject private var peek = DDPeekInfo.shared
    /// 长按加速时右侧按钮/作者区淡出；这些控件按住也能触发加速（见 DYHoldBoost）。
    @StateObject private var boost = DYBoostControl()
    private var immersive: DYImmersiveState { DYImmersiveState.shared }
    /// 首页和点进去的视频各记各的沉浸，互不带入
    private var immersed: Bool { onBack == nil ? immersive.on : immersive.listOn }
    private func setImmersed(_ on: Bool) {
        withAnimation(.easeOut(duration: 0.2)) { if onBack == nil { immersive.on = on } else { immersive.listOn = on } }
    }
    /// 沉浸只在播放时藏界面：暂停后侧栏 / 信息都回来，「更多」位仍是退出沉浸。
    /// 播放器自身的干净画面（duoCleanScreen）仍按 immersed，切暂停不重绑画中画音频。
    private var chromeHidden: Bool { immersed && (fullPicture || !DYPlaybackVisibility.shared.paused) }
    /// 内屏竖拿的沉浸 = 看完整画面：平时铺满，捏拢进来、捏开或点退出键回去
    private var fullPicture: Bool { immersed && DYSideColumn.fillsByDefault }

    init(item: DYAweme, isCurrent: Bool, insets: EdgeInsets, resume: Double?, liked: Bool, collected: Bool,
         onLike: @escaping () -> Void, onCollect: @escaping () -> Void, onDoubleTap: @escaping () -> Void,
         onComments: @escaping () -> Void, onSearch: @escaping () -> Void, onAuthor: @escaping () -> Void, onSavePosition: @escaping (Double) -> Void,
         preloader: DYPreloader, bridge: DouyinBridge? = nil, onToast: ((String) -> Void)? = nil,
         onDislike: (() -> Void)? = nil,
         onEnded: (() -> Void)? = nil, onBack: (() -> Void)? = nil, onSwipeLeft: (() -> Void)? = nil) {
        self.item = item; self.isCurrent = isCurrent; self.insets = insets; self.resume = resume
        self.liked = liked; self.collected = collected
        self.onLike = onLike; self.onCollect = onCollect; self.onDoubleTap = onDoubleTap
        self.onComments = onComments; self.onSearch = onSearch; self.onAuthor = onAuthor; self.onSavePosition = onSavePosition
        self.preloader = preloader; self.bridge = bridge; self.onToast = onToast
        self.onDislike = onDislike
        self.onEnded = onEnded
        self.onBack = onBack
        self.onSwipeLeft = onSwipeLeft
    }

    var body: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        ZStack(alignment: .bottomLeading) {
            if item.images.isEmpty,
               let source = usesOfflineFile ? offlinePlayback?.localURL() : item.play.flatMap(URL.init(string:)) {
                // 只用「整条缓存」或「在线流」：不再走头部缓存 + 接续（那一下切换必然闪/卡）
                // 注意：不要拿「预存的第一段」起播——半截 MP4 的样本表指向文件尾，
                // AVFoundation 会直接报 -11828（实测长横屏视频因此黑屏 14–28 秒）。
                // 长视频：整条缓存好了本地播，没缓存好就走重定向地址流播（1–2 秒起播）。
                let url = usesOfflineFile ? source : (DYVideoCache.localURL(item.id) ?? source)
                // 复用影库播放器：横滑快进（带预览缩略图）、双击、长按 2 倍速、竖滑切视频、底部可拖进度条、VLC 兜底
                DYDanmakuFed(feed: dm.feed, enabled: danmakuOn) { danmaku in
                    PlayerPage.external(id: item.id, title: item.desc, url: url, durationSec: item.duration,
                                        isActive: isCurrent && !shareCoversOfflineVideo, topInset: insets.top, bottomInset: insets.bottom,
                                        resumePosition: resume, compactChrome: true,
                                        preparedPlayer: usesOfflineFile ? nil : { preloader.take(item.id) },
                                        returnPlayer: usesOfflineFile ? nil : { preloader.giveBack(item.id, $0) },
                                        onEnded: autoNext ? onEnded : nil,
                                        onDoubleTap: {
                                            onDoubleTap()
                                            heart = true
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                                        },
                                        onSavePosition: onSavePosition, onClose: {}, fillWidth: DYSideColumn.fillsByDefault ? !immersed : autoFit && !hingeClosed,
                                        onFillWidthChange: { fill in
                                            if DYSideColumn.fillsByDefault { setImmersed(!fill) } else { autoFit = fill }
                                        },
                                        danmaku: danmaku,
                                        altURL: usesOfflineFile ? nil : source,
                                        quality: item.q,
                                        fastURL: usesOfflineFile ? nil : item.playFast.flatMap(URL.init(string:)),
                                        posterURL: usesOfflineFile ? nil : item.cover.flatMap(URL.init(string:)),
                                        videoAspect: item.height > 0 ? item.width / item.height : 0,
                                        headEndSeconds: nil,
                                        continuationURL: nil,
                                        onSwipeLeft: swipesToAuthor ? { if !boost.blocksTap { (onSwipeLeft ?? onAuthor)() } } : nil,
                                        // 长按画面中间弹系统菜单，长按两侧仍是 2 倍速
                                        contextMenu: immersed ? nil : { moreItems },
                                        boost: boost)
                        .environment(\.duoCleanScreen, immersed)
                        .environment(\.dyFullPicture, fullPicture)
                        .environment(\.duoContentInsets, progressInsets)
                        .environment(\.dyInfoScrim, showsInfoScrim ? (captionExpanded ? 420 : 260) : 0)
                }
            } else if usesOfflineFile {
                ContentUnavailableView("这个离线视频已移除", systemImage: "airplane")
            } else {
                // 图集也要有背景音乐（原来只翻图、没声音）
                DYImageGallery(images: item.images,
                               liveClips: DYLiveClipStore.clips(item.liveVideos, alts: item.liveVideoAlts),
                               musicURLs: item.galleryMusicURLs,
                               isActive: isCurrent,
                               muted: muted,
                               onDoubleTap: {
                                   onDoubleTap()
                                   heart = true
                                   DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                               })
                    .overlay { DYInfoScrim(height: showsInfoScrim ? (captionExpanded ? 420 : 260) : 0) }
            }

            if heart {
                Image(systemName: "heart.fill")
                    .font(.system(size: theme.typography.pointSize(.splash)))
                    .scaleEffect(1.7)
                    .foregroundStyle(theme.status.danger.color(for: scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.scale.combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            if commentsOpen {
                // 评论打开：视频上的按钮 / 信息全部收起，评论在最顶层
            } else {
                // 整组按钮跟着系统侧栏边缘走
                DYAdaptiveActionRail { edge in
                    HStack(alignment: .bottom, spacing: 12) {
                        // 胶囊靠左：给按钮列让位的占位块换到左边，文案跟着右移
                        if edge == .leading || capsuleOnLeft { railSpacer }
                        if !chromeHidden { info(fg).transition(.opacity) }
                        Spacer(minLength: 0)
                        if edge == .trailing, !capsuleOnLeft { railSpacer }
                    }
                    .padding(.horizontal, chromeSidePadding)
                    .padding(.bottom, max(insets.bottom, 18))
                    .padding(.bottom, DYSideColumn.bottomLift)
                }
                // 长按加速时淡出按钮和信息，画面干净；不禁用点击区，手指按在按钮上也能继续加速。
                .opacity(boost.boosting ? 0 : 1)
                .animation(.easeOut(duration: 0.15), value: boost.boosting)
            }
        }
        .overlay {
            if conceptStandalone, !commentsOpen { conceptStandaloneRail(fg) }
        }
        .overlay(alignment: .bottom) {
            if dm.showInput, rootRailTab == nil || onBack != nil {
                DYDanmakuBar(model: dm, focused: $danmakuFocused, onSend: sendDanmaku).padding(.bottom, max(insets.bottom, 12) + 6)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: liked) { old, new in !old && new }
        .preference(key: DYFeedInputActivePreference.self, value: isCurrent && dm.showInput)
        .preference(key: DYFeedComposerPreference.self, value: composerEntry)
        .preference(key: DYFeedRailPreference.self, value: railEntry(fg))
        .modifier(DYShareCardPresentation(isPresented: $showForward) {
            DYForwardScreen(item: item, fromOfflineLibrary: usesOfflineFile,
                            onlineActionsAllowed: offlinePlayback?.onlineActionsAllowed != false,
                            onWatchLater: bridge == nil ? nil : { addWatchLater() }, onDislike: onDislike)
        })
        .preference(key: DYTouchpadActionsKey.self, value: isCurrent && onBack == nil ? DYTouchpadActions(id: item.id, view: AnyView(actions(fg))) : nil)
        .animation(.snappy, value: heart)
        .onChange(of: isCurrent) { _, c in
            if !c { dm.showInput = false; showForward = false }
            if c, onBack == nil { DYBoostRouter.shared.adopt(boost) }
        }
        .onAppear { if isCurrent, onBack == nil { DYBoostRouter.shared.adopt(boost) } }
        // 弹幕：轮到这条时才拉（一次拉整条视频的）——共用 DYDanmakuModel
        .task(id: isCurrent) { await dm.load(item, isCurrent: isCurrent, bridge: bridge) }
        .onReceive(bridge?.$authorFollowStates.eraseToAnyPublisher() ?? Just([:]).eraseToAnyPublisher()) { states in
            followedOverride = item.author.secUid.flatMap { states[$0] } ?? item.author.uid.flatMap { states[$0] }
        }
    }
    @State private var followedOverride: Bool?

    private func sendDanmaku() {
        Task { if await dm.send(item, bridge: bridge, onToast: onToast) { danmakuFocused = false } }
    }

    private var composerEntry: [DYFeedComposerEntry] {
        guard isCurrent, dm.showInput, onBack == nil, let rootRailTab else { return [] }
        return [DYFeedComposerEntry(id: item.id, tab: rootRailTab,
                                   content: AnyView(DYDanmakuBar(model: dm, focused: $danmakuFocused, onSend: sendDanmaku).padding(.bottom, 8)))]
    }

    private func railEntry(_ fg: Color) -> [DYFeedRailEntry] {
        guard onBack == nil, let rootRailTab else { return [] }
        let column = AnyView(conceptColumn(fg))
        return [DYFeedRailEntry(id: item.id, tab: rootRailTab, isCurrent: isCurrent, actions: column)]
    }

    /// 加入稍后再看。抖音确认了才提示成功。
    private func addWatchLater() {
        guard let bridge else { return }
        Task {
            do {
                switch try await bridge.addWatchLater(item.id) {
                case .ok: onToast?("已加入稍后再看")
                case .notLoggedIn: onToast?("抖音未登录")
                case .failed(let why): onToast?("没加进去：" + why)
                }
            } catch { onToast?("没加进去：" + error.localizedDescription) }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        onToast?("正在保存…")
        Task {
            do {
                try await DYSaver.save(item, fromOfflineLibrary: usesOfflineFile)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onToast?(item.images.isEmpty ? "视频已保存到相册" : "图集已保存到相册")
            } catch {
                onToast?("保存失败：\(error.localizedDescription)")
            }
            saving = false
        }
    }

    @State private var captionExpanded = false
    private var showsInfoScrim: Bool { !chromeHidden && !commentsOpen && !boost.boosting }

    /// 左下信息区三层：作者和关注、文案、日期。小黄车单独在最上面一排
    private func info(_ fg: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let product = item.product {
                DYProductPill(product: product, foreground: fg)
                    // 直板机横屏时这一行贴左缘，正好压在灵动岛上：相交就整行往屏内让开
                    .modifier(DYIslandSideAvoid())
            }
            HStack(spacing: 12) {
                Button(action: { if !boost.blocksTap { onAuthor() } }) {
                    HStack(spacing: 8) {
                        CachedAsyncImage(url: item.author.avatar.flatMap(URL.init(string:))) { img in
                            img.resizable().scaledToFill()
                        } placeholder: { theme.media.chromeFill.color(for: scheme) }
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                        Text(item.author.name).font(.dyMediaName).foregroundStyle(fg).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .modifier(DYHoldBoost(control: boost))
                .accessibilityIdentifier("douyin.author")
                // 关注过就不显示。主页里关注的以 bridge 记下的为准，返回后立即消失
                if bridge != nil, !(followedOverride ?? ((item.author.follow ?? 0) > 0)) { followButton }
            }
            if !item.desc.isEmpty {
                DYExpandableTitle(text: item.desc, foreground: fg,
                                  secondary: theme.media.onMediaSecondary.color(for: scheme),
                                  hashtagNames: item.hashtagNames ?? [],
                                  expanded: $captionExpanded)
            }
            DYWorkMetadataText(item: item, active: isCurrent, compact: !captionExpanded)
                .font(.caption)
                .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                .lineLimit(captionExpanded ? 3 : 1)
                .fixedSize(horizontal: false, vertical: true)
                // 文案短、没有「展开」时，点日期也能看完整信息（城市、AI 生成声明）
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(DYMotion.panel) { captionExpanded.toggle() } }
            // 不放音乐行：同款音乐的作品列表接口（music/aweme）被风控拦着，点了也去不了
        }
        .themeShadow(.mediaLabel)
        .dyMediaTypeLimit()
        .onChange(of: isCurrent) { _, current in if !current { captionExpanded = false } }
    }

    @State private var followBusy = false
    /// 单列侧栏：关注键跟作者名放一起
    private var followButton: some View {
        Button {
            guard !boost.blocksTap, let bridge, !followBusy else { return }
            followBusy = true
            Task {
                defer { followBusy = false }
                do { if let failure = try await bridge.followVideoAuthor(item.author) { onToast?(failure) } }
                catch { onToast?("关注失败：" + error.localizedDescription) }
            }
        } label: {
            Text("关注").font(.caption.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 24)
                .background(theme.status.danger.color(for: scheme), in: .capsule)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(followBusy)
        .padding(.vertical, -7)   // 点按区 44，不撑高这一行
        .accessibilityLabel("关注 " + item.author.name)
        .accessibilityIdentifier("douyin.author.follow")
    }

    /// 小红书式右侧栏：一根竖向液态玻璃胶囊（赞 / 评论 / 收藏 / 搜索，数字在图标下），下方单独一颗「更多」圆按钮
    @Environment(\.dyRootRailTab) private var rootRailTab

    /// 概念简洁里不在首页按钮列里的视频（朋友发的、博主主页、我的作品、搜索…）：按钮列自己画，和首页同位置同尺寸
    private var conceptStandalone: Bool { rootRailTab == nil || onBack != nil }

    /// 按钮列画在外层，这里只给它让出宽度
    private var railSpacer: some View {
        Color.clear.frame(width: actionColumnWidth, height: 0).allowsHitTesting(false)
        .padding(.horizontal, hSize == .compact ? 9 : 0)
    }

    /// 简洁 / 极简：点开的视频（搜索、博主主页、我的、消息）没有底部进度条，
    /// 进度画在返回键外圈——跟首页模块入口同一颗进度环（同尺寸、同线宽、同颜色）。
    private func backButton(_ fg: Color, _ onBack: @escaping () -> Void) -> some View {
        ZStack {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(fg)
                    .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .ddMediaGlassCircle()   // 亮色模式下视频上的玻璃控件仍保持暗色
        }
        .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("返回上一层")
        .accessibilityIdentifier(backIdentifier)
    }

    /// 概念简洁的单独视频：按钮列和首页 conceptTopRail 同一套位置（列中心对齐屏幕中心、右缘对齐），返回键独立放在点赞上面
    private func conceptStandaloneRail(_ fg: Color) -> some View {
        GeometryReader { screen in
            let h = screen.size.height
            let base = DYConceptRailLayout.forScreen(height: h, avatar: false, items: 3)
            let above = CGFloat((onBack == nil ? 0 : 1) + (immersed ? 1 : 0)) * (DDRailMetrics.entryDiameter + theme.media.actionGroupSpacing)
            let place = DYSideColumn.belowStatus(
                height: h, barTop: DYSideColumn.shared.barTop, above: above,
                bottom: DYSideColumn.railBottom(DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: base.height, items: 3), bottomInset: insets.bottom),
                layout: base)
            let layout = place.layout
            VStack(spacing: theme.media.actionGroupSpacing) {
                if immersed { DYImmersiveExitButton(tint: fg, hidesWhilePlaying: !fullPicture) { setImmersed(false) }.themeShadow(.mediaLabel) }
                // 看完整画面时只剩退出键，跟首页一样落到右下角
                if !fullPicture {
                    if let onBack {
                        backButton(fg, onBack).themeShadow(.mediaLabel)
                            .opacity(chromeHidden ? 0 : 1).allowsHitTesting(!chromeHidden)
                    }
                    conceptColumn(fg)
                }
            }
            .frame(width: DYRailCapsule.columnWidth)
            .environment(\.dyConceptRailLayout, layout)
            .padding(capsuleOnLeft ? .leading : .trailing,
                     DYConceptMetrics.edge - (DYRailCapsule.columnWidth - DYConceptMetrics.width) / 2)
            .padding(.bottom, fullPicture ? 34 : place.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
            .animation(.easeOut(duration: 0.2), value: layout)
            .animation(.easeOut(duration: 0.2), value: place.bottom)
        }
        // 跟首页 conceptTopRail 一样让开右侧时间 / 电池那一列；要加在忽略安全区之前，加在外面会挪过头
        .modifier(DYStatusColumnAlign(enabled: alignsToStatusColumn, tag: "standalone", onLeft: capsuleOnLeft))
        .ignoresSafeArea()
        .opacity(boost.boosting ? 0 : 1)
        .animation(.easeOut(duration: 0.15), value: boost.boosting)
    }

    private func actions(_ fg: Color) -> some View {
        VStack(spacing: theme.media.actionGroupSpacing) {
            if let onBack { backButton(fg, onBack).opacity(chromeHidden ? 0 : 1).allowsHitTesting(!chromeHidden) }
            DYRailCapsule(slots: railSlots(fg), blocksTap: { boost.blocksTap }, boost: boost)
                .opacity(chromeHidden ? 0 : 1)
                .allowsHitTesting(!chromeHidden)
                .accessibilityHidden(chromeHidden)
            if immersed {
                DYImmersiveExitButton(tint: fg) { setImmersed(false) }
            } else {
                moreMenu(fg)
            }
        }
        .themeShadow(.mediaLabel)
    }

    /// 概念 / 概念简洁按钮列：点赞、收藏点完给一句提示（按点之前的状态说结果）
    private func likeWithHUD() {
        DYActionHUD.show(liked ? "已取消点赞" : "已点赞", icon: liked ? "heart.slash" : "heart.fill")
        onLike()
    }
    private func collectWithHUD() {
        DYActionHUD.show(collected ? "已取消收藏" : "已收藏", icon: collected ? "star.slash" : "star.fill")
        onCollect()
    }

    /// 概念简洁首页的按钮列：不放头像（左下作者区已有），只有实心图标。尺寸同概念模式，由外壳按屏幕高度给（矮屏自动收）。
    /// 分享键就是转发（弹对话框）；不感兴趣 / 倍速 / 稍后再看等在导航胶囊的「更多」里。
    private func conceptColumn(_ fg: Color) -> some View {
        let l = conceptRailLayout
        return VStack(spacing: l.spacing) {
            DYConceptRailButton(icon: DYSideColumn.icon("heart", "heart", on: liked), text: DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                                tint: liked ? theme.status.danger.color(for: scheme) : fg, id: "douyin.like", name: "点赞",
                                scale: l.glyph, number: l.number, blocksTap: { boost.blocksTap }, action: likeWithHUD)
            DYConceptRailButton(icon: DYSideColumn.icon("ellipsis.bubble", "comment"), text: DYFormat.count(item.stats.comment), tint: fg,
                                id: "douyin.comments", name: "评论", scale: l.glyph, number: l.number,
                                blocksTap: { boost.blocksTap }, action: onComments)
            DYConceptRailButton(icon: DYSideColumn.icon("star", "star", on: collected), text: DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                                tint: collected ? theme.status.warning.color(for: scheme) : fg, id: "douyin.collect", name: "收藏",
                                scale: l.glyph, number: l.number, blocksTap: { boost.blocksTap }, action: collectWithHUD)
            // 分享键就是转发：弹系统卡片（好友 / 复制链接 / 下载 / 更多分享）
            DYConceptRailButton(icon: DYSideColumn.icon("arrowshape.turn.up.right", "share", on: showForward), text: DYFormat.count(item.stats.share), tint: fg,
                                id: "douyin.share", name: "转发", scale: l.glyph, number: l.number,
                                blocksTap: { boost.blocksTap }) {
                DYLiveModel.log("DDFORWARD share tap ")
                showForward = true
            }
        }
        .padding(.vertical, DYConceptRailLayout.verticalPadding)
        .frame(width: DYConceptMetrics.width)
        .ddConceptRailBackground()
        .frame(width: DYRailCapsule.columnWidth)
        .modifier(DYHoldBoostArea(control: item.images.isEmpty ? boost : nil))
        .opacity(chromeHidden ? 0 : 1)
        .allowsHitTesting(!chromeHidden)
        .accessibilityHidden(chromeHidden)
        .frame(width: DYRailCapsule.columnWidth)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.video.actions")
    }

    private func railSlots(_ fg: Color) -> [DYRailSlot] {
        var out = [
            DYRailSlot(id: "douyin.like", icon: liked ? "heart.fill" : "heart", text: DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                       tint: liked ? theme.status.danger.color(for: scheme) : fg, action: onLike),
            DYRailSlot(id: "douyin.comments", icon: "ellipsis.bubble", text: DYFormat.count(item.stats.comment), tint: fg, action: onComments),
            DYRailSlot(id: "douyin.collect", icon: collected ? "star.fill" : "star", text: DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                       tint: collected ? theme.status.warning.color(for: scheme) : fg, action: onCollect),
        ]
        // 原来的全屏（铺满）键换成转发，铺满收进「更多」；转发弹分享卡片
        out.append(DYRailSlot(id: "douyin.share", icon: "arrowshape.turn.up.right", text: DYFormat.count(item.stats.share),
                              tint: fg, label: "转发") {
            DYLiveModel.log("DDFORWARD share tap  bar=rail")
            showForward = true
        })
        return out
    }

    private func rateTitle(_ r: Double) -> String { r == 1 ? "正常速度" : String(format: "%g 倍速", r) }

    /// 半折叠时按钮栏上的「更多」
    private func moreMenu(_ fg: Color) -> some View {
        Menu { DYMoreMenuContent(items: moreItems) } label: { DYRailMoreLabel(tint: fg) }
            .buttonStyle(.plain)
            .environment(\.colorScheme, .dark)   // 跟旁边的按钮栏一样，固定深色
            .accessibilityLabel("更多")
            .accessibilityIdentifier("douyin.more")
    }

    /// 长按视频、半折叠「更多」共用的菜单
    private var moreItems: [DYMoreAction] {
        // 顶上一排图标：最常用的三个
        var out: [DYMoreAction] = [
            DYMoreAction(id: "douyin.save", title: saving ? "正在保存…" : "下载", icon: "arrow.down.to.line", compact: true) {
                if !saving { save() }
            },
        ]
        if bridge != nil {
            out.append(DYMoreAction(id: "douyin.watchlater.add", title: "稍后再看", icon: "clock", compact: true) { addWatchLater() })
        }
        if let onDislike {
            out.append(DYMoreAction(id: "douyin.dislike", title: "不感兴趣", icon: "hand.thumbsdown", compact: true, action: onDislike))
        }
        if item.images.isEmpty {
            out.append(DYMoreAction(id: "douyin.quick.speed", title: "倍速", icon: "speedometer",
                                    choices: [0.75, 1.0, 1.25, 1.5, 2.0].map { r in
                .init(id: "douyin.quick.speed.\(r)", title: rateTitle(r), isOn: playbackRate == r) { playbackRate = r }
            }, group: 1))
        }
        out += [
            DYMoreAction(id: "douyin.quick.autonext", title: "自动连播", icon: "play.square.stack", isOn: autoNext, group: 1) { autoNext.toggle() },
            DYMoreAction(id: "douyin.quick.muted", title: "静音", icon: "speaker.slash", isOn: muted, group: 1) { muted.toggle() },
            DYMoreAction(id: "douyin.quick.bgplay", title: "后台播放", icon: "headphones", isOn: bgPlay, group: 1) { bgPlay.toggle() },
            DYMoreAction(id: "douyin.immersive", title: "沉浸播放", icon: "arrow.up.left.and.arrow.down.right", group: 2) { setImmersed(true) },
        ]
        // 外屏合着时画面固定完整显示，内屏竖拿固定铺满（捏拢看完整），铺满不起作用，不列出来
        if item.images.isEmpty, !hingeClosed, !DYSideColumn.fillsByDefault {
            out.append(DYMoreAction(id: DYVideoFit.moreIdentifier, title: "铺满屏幕", icon: "rectangle.expand.vertical",
                                    isOn: autoFit, group: 2) { autoFit.toggle() })
        }
        let o = DYOrientationLock(rawValue: orientationLock) ?? .auto
        out.append(DYMoreAction(id: DYOrientationLock.moreIdentifier, title: "锁定横屏", icon: o.icon,
                                isOn: o != .auto, group: 2) { DYOrientationLock.set(o.next) })
        if item.images.isEmpty, bridge != nil {
            out.append(DYMoreAction(id: "douyin.danmaku.open", title: "发弹幕", icon: "text.bubble", group: 3) {
                dm.showInput = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { danmakuFocused = true }
            })
        }
        if let openSettings, offlinePlayback?.inLibrary != true {
            out.append(DYMoreAction(id: "douyin.settings", title: "设置", icon: "gearshape", group: 3, action: openSettings))
        }
        return out
    }


}

enum DYFormat {
    private static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func dateTime(_ date: Date) -> String {
        dateTimeFormatter.string(from: date)
    }

    static func clock(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let i = Int(t.rounded(.down))
        return i >= 3600 ? String(format: "%d:%02d:%02d", i / 3600, i % 3600 / 60, i % 60) : String(format: "%d:%02d", i / 60, i % 60)
    }
    static func count(_ n: Int) -> String {
        // 10.7万、3万、383万、1.2亿：整数不带「.0」，过百万不留小数，按钮列放得下
        func short(_ v: Double, _ unit: String) -> String {
            let s = String(format: v >= 100 ? "%.0f" : "%.1f", v)
            return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + unit
        }
        if n >= 100_000_000 { return short(Double(n) / 1e8, "亿") }
        if n >= 10_000 { return short(Double(n) / 1e4, "万") }
        return "\(n)"
    }
    static func time(_ ts: Double) -> String {
        let d = Date().timeIntervalSince1970 - ts
        if d < 3600 { return "\(max(1, Int(d / 60)))分钟前" }
        if d < 86400 { return "\(Int(d / 3600))小时前" }
        if d < 86400 * 30 { return "\(Int(d / 86400))天前" }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }
}

// MARK: - 评论

private struct DYHorizontalCommentCloseButton: UIViewRepresentable {
    let tint: UIColor
    let onClose: () -> Void

    final class Anchor: UIView {
        let button = UIButton(type: .system)
        var onClose: (() -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            button.setImage(UIImage(systemName: "xmark",
                                    withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)),
                            for: .normal)
            button.accessibilityLabel = "关闭评论"
            button.accessibilityIdentifier = "douyin.comments.close"
            button.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .touchUpInside)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            positionButton()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            positionButton()
        }

        func positionButton() {
            guard let window else {
                button.removeFromSuperview()
                return
            }
            // The split panel can draw above its host's tappable bounds.
            // Keep the visual anchor in the header and receive touches at window level.
            if button.superview !== window { window.addSubview(button) }
            button.frame = convert(bounds, to: window)
        }
    }

    func makeUIView(context: Context) -> Anchor {
        Anchor(frame: .zero)
    }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.onClose = onClose
        anchor.button.tintColor = tint
        anchor.positionButton()
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.button.removeFromSuperview()
    }
}

struct DYCommentPanel: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    let bridge: DouyinBridge
    let aweme: DYAweme
    let onClose: (() -> Void)?
    /// 从消息点评论进来：首屏用 insert_ids 把这条评论顶到第一条并高亮
    let focus: DYCommentFocus?
    let fillsPane: Bool
    let trailingInset: CGFloat
    let horizontalStatus: Bool
    @State private var items: [DYComment] = []
    @State private var cursor = 0
    @State private var hasMore = true
    @State private var total = 0
    @State private var loading = false
    @State private var error: String?
    @State private var replies: [String: [DYComment]] = [:]
    @State private var replyCursor: [String: Int] = [:]
    @State private var replyMore: [String: Bool] = [:]
    @State private var replyLoading: Set<String> = []
    @State private var replyErr: [String: String] = [:]
    @State private var draft = ""
    @State private var replyTo: DYComment?
    /// replyTo 是楼中楼时它所在的一级评论 cid（发送走 reply_id=一级、reply_to_reply_id=这条）
    @State private var replyParent: String?
    @State private var highlight: String?
    @State private var focusMiss = false
    @State private var showEmoji = false
    @State private var showAt = false
    @State private var emojis: [DYEmoji] = []
    @State private var friends: [DYFriend] = []
    @State private var atLoading = false
    @State private var atError: String?
    @State private var sending = false
    /// 先上屏的本地评论（id 以 local- 开头）：发送中 / 失败可重发 / 结果不明
    @State private var pending: [String: DYPendingSend] = [:]
    /// 结果不明的那条要重发：先二次确认，免得发两条
    @State private var confirmResend: String?
    /// 草稿当前对应的「作品+回复目标」；切换目标时先把旧草稿存好再换
    @State private var draftKey: String?
    @State private var sendErr: String?
    @State private var showRelogin = false
    /// 我自己的 sec_uid，用来认出哪些评论能删
    @State private var mySec: String?
    @State private var myName: String?
    @State private var myAvatar: String?
    @State private var deletingComment: DYComment?
    @State private var deletingParent: String?
    @State private var deleteBusy = false
    /// 评论翻译结果（cid → 译文）
    @State private var translated: [String: String] = [:]
    /// 评论配图：相册里选中的那一项 → 处理好等着发的图 → 已经传上去的结果（发评论失败再点发送时不重传）
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var imageDraft: DYCommentImageDraft?
    @State private var imageUploaded: DYImageXUploadResult?
    @State private var imageLoading = false
    @State private var digged: Set<String> = []
    @State private var diggShown: [String: Int] = [:]
    @Environment(\.dyOpenSearch) private var openSearch
    @Environment(\.dyOpenCommentAuthor) private var openCommentAuthor
    @State private var listAtTop = true
    @State private var bottomSafeArea = DYDuoMetrics.windowBottomInset
    /// 评论区位置记忆：当前屏幕最上面那条一级评论（关掉再开时滚回这里）
    @State private var topVisibleID: String?
    @State private var restoredFromMemory = false
    /// 恢复完数据后要滚到的那条：数据是在列表出现之后才填进来的，
    /// 所以不能在列表 onAppear 里滚（那时还是空的），要等数据到了再滚
    @State private var pendingRestoreID: String?
    /// 滚回去之前别让可见性回调把「最上面那条」改成第一条
    @State private var restoringScroll = false
    @FocusState private var inputFocused: Bool
    /// 点评论 / 名字回复时自动弹出键盘
    private let replyAutoKeyboard = true

    init(bridge: DouyinBridge, aweme: DYAweme, onClose: (() -> Void)?, focus: DYCommentFocus? = nil,
         fillsPane: Bool = false, trailingInset: CGFloat = 0, horizontalStatus: Bool = false) {
        self.bridge = bridge; self.aweme = aweme; self.onClose = onClose
        self.fillsPane = fillsPane
        self.trailingInset = trailingInset
        self.horizontalStatus = horizontalStatus
        self.focus = focus?.awemeID == aweme.id ? focus : nil
    }

    @Environment(\.dyExpandedCaptionID) private var expandedCaptionID
    private var showsCaption: Bool { expandedCaptionID == aweme.id }

    private var headerTrailingInset: CGFloat {
        horizontalStatus ? max(trailingInset, 184) : trailingInset
    }

    private var captionHeader: some View {
        VStack(spacing: 0) {
            DYVideoCaptionHeader(bridge: bridge, aweme: aweme, onClose: onClose,
                                 authorTrailingInset: max(0, headerTrailingInset - trailingInset),
                                 closeAtLeading: horizontalStatus,
                                 stacksAuthorInfo: horizontalStatus)
                .padding(.trailing, trailingInset)
            Divider()
        }
    }

    private var commentTitle: some View {
        Text(total > 0 ? "\(DYFormat.count(total)) 条评论" : "评论")
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("douyin.comments.title")
    }

    @ViewBuilder
    private var closeButton: some View {
        if !showsCaption, let onClose {
            Button(action: onClose) {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭评论")
            .accessibilityIdentifier("douyin.comments.close")
        }
    }

    private var commentHeading: some View {
        VStack(spacing: 0) {
            Group {
                if horizontalStatus && !showsCaption {
                    HStack(spacing: 4) {
                        if let onClose {
                            DYHorizontalCommentCloseButton(tint: UIColor(Color.themeTextPrimary), onClose: onClose)
                                .frame(width: 44, height: 44)
                        }
                        HStack(spacing: 0) {
                            commentTitle
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .modifier(DYPanelDismissGesture(allowsSwipeRight: true, onClose: onClose))
                    }
                    .frame(minHeight: max(44, DYDuoMetrics.windowSafeTop))
                } else {
                    ZStack(alignment: .trailing) {
                        commentTitle.frame(maxWidth: .infinity)
                        closeButton
                    }
                    .frame(minHeight: showsCaption ? 30 : 44)
                }
            }
            .padding(.horizontal, 16)
            .padding(.trailing, showsCaption ? trailingInset : headerTrailingInset)
            if !showsCaption { Divider() }
        }
        .foregroundStyle(.themeTextPrimary)
        .contentShape(Rectangle())
        .modifier(DYPanelDismissGesture(allowsSwipeRight: true,
                                        onClose: horizontalStatus && !showsCaption ? nil : onClose))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.comments.header")
    }

    var body: some View {
        Group {
            classicBody
        }
        .accessibilityValue("评论")
        .dyReloginSheet(isPresented: $showRelogin, bridge: bridge) { ok in
            sendErr = ok ? "已核验账号资料；评论权限未确认，草稿已保留，请勿连续重发" : "未完成账号核验；原登录和草稿未自动清理"
        }
    }


    private var classicBody: some View {
        panelContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(fillsPane ? Color.ddBackground : .clear)   // 跟下面输入栏同色，不然中间有一道色差
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("douyin.comments.panel")
            .onGeometryChange(for: CGFloat.self) { geo in
                DYDuoMetrics.bottomSafeAreaOverlap(in: geo)
            } action: { bottomSafeArea = $0 }
            .onDisappear { saveCommentPosition() }
            .onReceive(bridge.$signReady) { ok in signDone(ok) }
    }

    private var panelContent: some View {
        VStack(spacing: 0) {
            if !showsCaption { commentHeading }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if showsCaption {
                            VStack(spacing: 0) {
                                captionHeader
                                commentHeading
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 8)
                        }
                        Group {
                            if focusMiss {
                                Text("这条评论已删除或暂不可见").font(.footnote).foregroundStyle(.themeTextSecondary)
                                    .frame(maxWidth: .infinity)
                            }
                            ForEach(items) { c in
                                VStack(alignment: .leading, spacing: 12) {
                                    row(c, parent: nil)
                                    if c.replies > 0 || !(replies[c.id] ?? []).isEmpty { replyBlock(c) }
                                }
                                .id(c.id)
                            }
                            if let error {
                                Text(error).font(.caption).foregroundStyle(.themeTextSecondary)
                                    .frame(maxWidth: .infinity)
                            }
                            if hasMore {
                                ProgressView().frame(maxWidth: .infinity)
                                    .onAppear { Task { await load() } }
                            } else if items.isEmpty {
                                Text("还没有评论").font(.footnote).foregroundStyle(.themeTextSecondary)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.trailing, trailingInset)
                        .padding(.bottom, 16)
                    }
                    .scrollTargetLayout()
                    .padding(.top, showsCaption ? 0 : 16)
                }
                .clipped()
                .modifier(DYScrollTopObserver(atTop: $listAtTop))
                .modifier(DYPanelDismissGesture(isAtTop: listAtTop, allowsSwipeRight: true, onClose: onClose))
                .accessibilityIdentifier("douyin.comments.list")
                .modifier(DYCommentTopTracker(ids: items.map(\.id), top: $topVisibleID, paused: restoringScroll))
                .task(id: pendingRestoreID) {
                    guard !showsCaption, let id = pendingRestoreID else { return }
                    await restoreCommentPosition(proxy, to: id)
                }
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(TapGesture().onEnded { if inputFocused, !replyAutoKeyboard { inputFocused = false } })
                .onChange(of: highlight) { _, h in
                    guard !showsCaption, let h else { return }
                    withAnimation(.snappy) { proxy.scrollTo(h, anchor: .center) }
                }
            }
            .id(showsCaption)
            .transition(.identity)
            .onChange(of: showsCaption) { _, expanded in
                guard expanded else { return }
                restoringScroll = false
                pendingRestoreID = nil
                listAtTop = true
            }
            VStack(spacing: 0) {
                Divider()
                inputBar
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(fillsPane ? Color.ddBackground : .clear)
        }
    }

    /// 关掉评论区：把已加载的评论、楼中楼和当前位置存下，同一条视频再打开时原样恢复
    private func saveCommentPosition() {
        guard focus == nil, !items.isEmpty else { return }
        // 没确认的本地评论不进记忆：重开评论区时它会变成一条看起来已发出的普通评论
        let keep = { (c: DYComment) in !DYPendingSend.isLocal(c.id) }
        DYCommentMemory.shared.put(aweme.id, .init(
            items: items.filter(keep), cursor: cursor, hasMore: hasMore, total: total,
            replies: replies.mapValues { $0.filter(keep) }, replyCursor: replyCursor, replyMore: replyMore,
            digged: digged, diggShown: diggShown, topID: topVisibleID))
        DYLiveModel.log("DDCOMMENTMEM save aweme=\(aweme.id.suffix(6)) n=\(items.count) top=\(topVisibleID?.suffix(6) ?? "-")")
    }

    /// 打开评论区：数据恢复后滚回上次看到的那条（不带动画）。
    /// LazyVStack 第一次布局还没量出远处行的高度，单次 scrollTo 可能停在半路，
    /// 所以下一帧和稍后各补一次，最后再放开「最上面那条」的跟踪。
    private func restoreCommentPosition(_ proxy: ScrollViewProxy, to id: String) async {
        defer {
            if !Task.isCancelled {
                restoringScroll = false
                pendingRestoreID = nil
            }
        }
        guard items.contains(where: { $0.id == id }) else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        await Task.yield()
        for interval in [80, 120, 0] {
            guard !Task.isCancelled else { return }
            withTransaction(tx) { proxy.scrollTo(id, anchor: .top) }
            if interval > 0 { try? await Task.sleep(for: .milliseconds(interval)) }
        }
        DYLiveModel.log("DDCOMMENTMEM scrolled aweme=\(aweme.id.suffix(6)) to=\(id.suffix(6)) top_now=\(topVisibleID?.suffix(6) ?? "-")")
    }


    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showAt { atPanel }
            if let r = replyTo {
                HStack {
                    Text("回复 @\(r.name)").font(.caption).foregroundStyle(.themeTextSecondary).lineLimit(1)
                    Spacer()
                    Button { replyTo = nil; replyParent = nil; inputFocused = false } label: { Image(systemName: "xmark.circle.fill").font(.caption) }
                        .buttonStyle(.plain).foregroundStyle(.themeTextSecondary)
                }
            }
            if sendErr == Self.waitSignText {
                DYSignWaitHint(bridge: bridge, color: theme.status.danger.color(for: scheme))
                    .accessibilityIdentifier("douyin.comment.sendErr")
            } else if let e = sendErr {
                Text(e).font(.dyNote)
                    .foregroundStyle(e == Self.signDoneText ? theme.status.success.color(for: scheme) : theme.status.danger.color(for: scheme))
                    .accessibilityIdentifier("douyin.comment.sendErr")
            }
            if imageLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("处理图片…").font(.caption).foregroundStyle(.themeTextSecondary)
                }
            } else if let img = imageDraft {
                ZStack(alignment: .topTrailing) {
                    Image(uiImage: img.preview).resizable().scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    Button { clearCommentImage() } label: {
                        Image(systemName: "xmark.circle.fill").font(.body)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 6, y: -6)
                    .disabled(sending)
                    .accessibilityLabel("移除图片")
                    .accessibilityIdentifier("douyin.comment.image.remove")
                }
                .padding(.top, 8)
                .accessibilityIdentifier("douyin.comment.image.preview")
            }
            HStack(spacing: 8) {
                Button {
                    showEmoji.toggle()
                    showAt = false
                    if showEmoji, emojis.isEmpty { Task { emojis = await bridge.emojiList() } }
                } label: {
                    Image(systemName: showEmoji ? "keyboard" : "face.smiling")
                        .font(.body).foregroundStyle(showEmoji ? theme.accent.color(for: scheme) : .themeTextSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.comment.emoji")
                Button {
                    showAt.toggle()
                    showEmoji = false
                    if showAt { Task { await loadFriends() } }
                } label: {
                    Image(systemName: "at").font(.body.weight(.medium))
                        .foregroundStyle(showAt ? theme.accent.color(for: scheme) : .themeTextSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.comment.at")
                PhotosPicker(selection: $pickedPhoto, matching: .images) {
                    Image(systemName: "photo").font(.body)
                        .foregroundStyle(imageDraft != nil ? theme.accent.color(for: scheme) : .themeTextSecondary)
                }
                .buttonStyle(.plain)
                .disabled(sending)
                .accessibilityLabel("添加图片")
                .accessibilityIdentifier("douyin.comment.image")
                .onChange(of: pickedPhoto) { _, item in
                    guard let item else { return }
                    Task { await loadCommentImage(item) }
                }
                TextField(replyTo == nil ? "说点什么…" : "回复 \(replyTo!.name)", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($inputFocused)
                    .onChange(of: inputFocused) { _, on in if on { DYCommentTiming.composeBegan() } }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(minHeight: 44)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .accessibilityIdentifier("douyin.comment.input")
                if inputFocused {
                    Button { inputFocused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").font(.body)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.themeTextSecondary)
                    .accessibilityLabel("收起键盘")
                    .accessibilityIdentifier("douyin.comment.dismissKeyboard")
                }
                Button { Task { await send() } } label: {
                    if sending { ProgressView().controlSize(.small) }
                    else { Image(systemName: "paperplane.fill").font(.headline) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(hasCommentContent ? theme.accent.color(for: scheme) : Color.secondary)
                .disabled(!hasCommentContent || sending || imageLoading)
                .accessibilityIdentifier("douyin.comment.send")
            }
            if showEmoji {
                if emojis.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.mini)
                        Text("加载表情…").font(.caption).foregroundStyle(.themeTextSecondary)
                    }
                    .frame(height: 60)
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 8), spacing: 8) {
                            ForEach(emojis) { e in
                                Button { draft += e.displayName } label: {
                                    CachedAsyncImage(url: e.url.flatMap(URL.init(string:))) { img in
                                        img.resizable().scaledToFit()
                                    } placeholder: { Color.clear }
                                    .frame(width: 30, height: 30)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(height: 150)
                    .accessibilityIdentifier("douyin.comment.emojis")
                }
            }
        }
        .padding(.horizontal, 12).padding(.top, 8)
        .padding(.bottom, max(18, bottomSafeArea + 4))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.comments.composer")
        .task { await DYEmojiStore.shared.load(bridge: bridge) }
        .task {
            guard mySec == nil, let me = try? await bridge.selfProfile() else { return }
            mySec = me.secUid; myName = me.name; myAvatar = me.avatar
        }
        .task { restoreDraft() }
        .onChange(of: draft) { _, text in DYCommentDraftStore.save(currentDraftKey, text: text) }
        .onChange(of: replyTo?.id) { _, _ in switchDraftTarget() }
        // 选着要回复的人 / 输入框里有字：半折叠下半屏不切成触控板（DYTouchpad）
        .onChange(of: replyTo != nil, initial: true) { _, busy in DYTouchpadHold.shared.composing = busy }
        .onDisappear { DYTouchpadHold.shared.composing = false }
        .alert("这条可能已经发出去了", isPresented: Binding(get: { confirmResend != nil }, set: { if !$0 { confirmResend = nil } })) {
            Button("仍要重发") { if let id = confirmResend { Task { await deliver(id) } }; confirmResend = nil }
            Button("先不发", role: .cancel) { confirmResend = nil }
        } message: { Text("抖音没给明确结果。重发前建议先下拉刷新看看评论区有没有这条，否则可能发两条。") }
        .alert("删除这条评论？", isPresented: Binding(get: { deletingComment != nil }, set: { if !$0 { deletingComment = nil } })) {
            Button("删除", role: .destructive) {
                if let c = deletingComment { Task { await deleteComment(c, parent: deletingParent) } }
                deletingComment = nil
            }
            Button("取消", role: .cancel) { deletingComment = nil }
        } message: { Text("删除后找不回来。") }
    }

    /// 拉「我关注的人」给 @ 面板用
    private func loadFriends() async {
        guard friends.isEmpty, !atLoading else { return }
        atLoading = true
        defer { atLoading = false }
        do {
            let r = try await bridge.followingUsers()
            friends = r.items
            atError = r.items.isEmpty ? "没拿到关注列表（可能未登录）" : nil
        } catch {
            atError = "关注列表加载失败：\(error.localizedDescription)"
        }
    }

    /// @ 面板：优先「我关注的人」，拿不到时退回本视频评论区里的人
    @ViewBuilder
    private var atPanel: some View {
        let people: [DYFriend] = friends.isEmpty
            ? atCandidates.map { DYFriend(name: $0.name, avatar: $0.avatar, secUid: $0.id) }
            : friends
        // 跟抖音一致：输入框上方一排头像 + 昵称，横滑
        VStack(alignment: .leading, spacing: 4) {
            if atLoading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("加载朋友…").font(.caption).foregroundStyle(.themeTextSecondary)
                }
                .padding(.vertical, 8)
            } else if people.isEmpty {
                Text(atError ?? "没有可 @ 的人").font(.caption).foregroundStyle(.themeTextSecondary)
                    .padding(.vertical, 8)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(people, id: \.id) { u in
                            Button {
                                draft += "@\(u.name) "
                                showAt = false
                                inputFocused = true
                            } label: {
                                VStack(spacing: 4) {
                                    CachedAsyncImage(url: u.avatar.flatMap(URL.init(string:))) { img in
                                        img.resizable().scaledToFill()
                                    } placeholder: { Color.primary.opacity(0.08) }
                                    .frame(width: 50, height: 50).clipShape(Circle())
                                    Text(u.name)
                                        .font(.dyMeta)
                                        .foregroundStyle(.themeTextPrimary)
                                        .lineLimit(1)
                                        .frame(width: 56)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 8)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 2)
    }

    /// @ 候选：评论作者 + 楼中楼作者，去重
    private var atCandidates: [DYComment] {
        var seen = Set<String>()
        var out: [DYComment] = []
        for c in items {
            if seen.insert(c.name).inserted { out.append(c) }
            for r in replies[c.id] ?? [] where seen.insert(r.name).inserted { out.append(r) }
        }
        return Array(out.prefix(30))
    }

    /// 有字或有图就能发（网页同款：带图时正文可以为空）
    private var currentDraftKey: String {
        DYCommentDraftStore.id(aweme.id, top: replyParent ?? replyTo?.id, to: replyParent == nil ? nil : replyTo?.id)
    }

    /// 打开评论区：把这条作品上次没发的草稿放回来
    private func restoreDraft() {
        draftKey = currentDraftKey
        if draft.isEmpty, let saved = DYCommentDraftStore.load(currentDraftKey) { draft = saved }
    }

    /// 换了回复对象：旧目标的草稿已随打字存好；新目标有草稿就换上，没有就保留当前输入
    private func switchDraftTarget() {
        let key = currentDraftKey
        guard key != draftKey else { return }
        if let old = draftKey { DYCommentDraftStore.save(old, text: draft) }
        draftKey = key
        if let saved = DYCommentDraftStore.load(key) { draft = saved }
    }

    private var hasCommentContent: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || imageDraft != nil
    }

    private func clearCommentImage() {
        pickedPhoto = nil; imageDraft = nil; imageUploaded = nil
    }

    private func loadCommentImage(_ item: PhotosPickerItem) async {
        imageLoading = true
        defer { imageLoading = false }
        imageUploaded = nil
        guard let raw = try? await item.loadTransferable(type: Data.self) else {
            imageDraft = nil; pickedPhoto = nil
            sendErr = "没能读取这张图片"
            return
        }
        let prepared = await Task.detached(priority: .userInitiated) { DYCommentImagePrep.prepare(raw) }.value
        guard pickedPhoto == item else { return }   // 处理期间又换了一张或点了移除
        if let prepared {
            imageDraft = prepared; sendErr = nil
        } else {
            imageDraft = nil; pickedPhoto = nil
            sendErr = "这张图片用不了（格式不支持或太大）"
        }
    }

    /// 点发送：先把评论放进列表（发送中），输入框立刻清空可继续操作；结果回来再更新那一行。
    private func send() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasCommentContent, !sending, !imageLoading else { return }
        // 原生直发纯文字评论不靠签名页；带图仍要等签名页
        guard bridge.signReady || (DYNative.enabled && DYNative.writeEnabled && imageDraft == nil) else { waitForSigning(); return }
        // 回楼中楼：reply_id 必须是一级评论，被回的那条放 reply_to_reply_id（网页同款）
        let top = replyParent ?? replyTo?.id
        let to = replyParent == nil ? nil : replyTo?.id
        let localID = DYPendingSend.prefix + UUID().uuidString
        pending[localID] = DYPendingSend(text: text, imageDraft: imageDraft, uploaded: imageUploaded, top: top, replyTo: to,
                                         replyTarget: replyTo, sentAt: Date().timeIntervalSince1970)
        let local = DYComment(id: localID, text: text, name: myName ?? "我", avatar: myAvatar, digg: 0,
                              time: Date().timeIntervalSince1970, replies: 0, ip: nil, sec: mySec,
                              parent: top, replyTo: to)
        if let top { replies[top, default: []].insert(local, at: 0) } else { items.insert(local, at: 0) }
        DYCommentDraftStore.remove(currentDraftKey)
        draft = ""; replyTo = nil; replyParent = nil; sendErr = nil
        clearCommentImage()
        inputFocused = false
        await deliver(localID)
    }

    static let waitSignText = "等待签名完成才可以发送评论"
    static let signDoneText = "签名完成，现在可以发送了"

    /// 签名完成：等待提示换成「现在可以发送了」，3 秒后自己消失
    private func signDone(_ ok: Bool) {
        guard ok, sendErr == Self.waitSignText else { return }
        sendErr = Self.signDoneText
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if sendErr == Self.signDoneText { sendErr = nil }
        }
    }

    /// 签名没完成：什么都不发、草稿原样留着，提示一句并在后台把签名准备好；完成后提示自动消失
    private func waitForSigning() {
        sendErr = Self.waitSignText
        DYLiveModel.log("DDSIGN send-blocked waiting")
        Task { await bridge.prepareSigning() }
    }

    /// 真正发出去。只对这一条本地评论负责：成功换成服务器那条，失败/不明就地标在那一行上。
    private func deliver(_ localID: String) async {
        guard var job = pending[localID] else { return }
        guard bridge.signReady || (DYNative.enabled && DYNative.writeEnabled && job.imageDraft == nil) else { waitForSigning(); return }
        job.state = .sending; pending[localID] = job
        sending = true
        defer { sending = false }
        do {
            // 先传图再发评论；图传上去了但评论没发成时留着结果，重发不重传
            var image: DYImageXUploadResult?
            if let img = job.imageDraft {
                if job.uploaded == nil {
                    do { job.uploaded = try await bridge.uploadCommentImage(img.data, fileName: img.fileName, measured: img.measured) }
                    catch { throw DYError.bad("图片没传上去：\(error.localizedDescription)") }
                    pending[localID]?.uploaded = job.uploaded
                }
                image = job.uploaded
            }
            let c = try await bridge.publishComment(aweme.id, text: job.text, replyID: job.top,
                                                    replyToReplyID: job.replyTo, image: image)
            replaceLocal(localID, with: c, top: job.top)
            pending[localID] = nil
            if job.top == nil { total += 1 }
        } catch is DYLoginExpired {
            pending[localID]?.state = .failed("抖音拦下了这条（需要验证或暂时受限）")
            sendErr = "抖音拦下了这次评论（需要验证或暂时受限）；评论留在列表里，处理后可点重发"
            DYRelogin.start { showRelogin = true }
        } catch let e as DYCommentUnconfirmed {
            pending[localID]?.state = .unknown(e.message)
        } catch {
            pending[localID]?.state = .failed(error.localizedDescription)
        }
    }

    private func replaceLocal(_ localID: String, with c: DYComment, top: String?) {
        if let top, let i = replies[top]?.firstIndex(where: { $0.id == localID }) { replies[top]?[i] = c }
        else if let i = items.firstIndex(where: { $0.id == localID }) { items[i] = c }
    }

    private func removeLocal(_ localID: String) {
        guard let job = pending.removeValue(forKey: localID) else { return }
        if let top = job.top { replies[top]?.removeAll { $0.id == localID } } else { items.removeAll { $0.id == localID } }
    }

    /// 失败那条「改一改」：拿回输入框（文字、图片、回复目标都还原），列表里那条撤掉
    private func editLocal(_ localID: String) {
        guard let job = pending[localID] else { return }
        removeLocal(localID)
        replyTo = job.replyTarget; replyParent = job.replyTarget == nil ? nil : (job.top == job.replyTarget?.id ? nil : job.top)
        draft = job.text; imageDraft = job.imageDraft; imageUploaded = job.uploaded
        inputFocused = true
    }

    @ViewBuilder
    private func row(_ c: DYComment, parent: String?) -> some View {
        if let job = pending[c.id] {
            VStack(alignment: .leading, spacing: 8) {
                rowBody(c).opacity(job.state == .sending ? 0.6 : 1)
                pendingStatus(c.id, job)
            }
            .accessibilityIdentifier("douyin.comment.pending")
        } else {
            sentRow(c, parent: parent)
        }
    }

    @ViewBuilder
    private func pendingStatus(_ id: String, _ job: DYPendingSend) -> some View {
        let danger = theme.status.danger.color(for: scheme)
        HStack(spacing: 12) {
            switch job.state {
            case .sending:
                ProgressView().controlSize(.mini)
                Text("发送中…").foregroundStyle(.themeTextSecondary)
            case .failed(let why):
                Label("没发出去：\(why)", systemImage: "exclamationmark.circle.fill").foregroundStyle(danger).lineLimit(2)
                Spacer(minLength: 4)
                Button("重发") { Task { await deliver(id) } }.disabled(sending).accessibilityIdentifier("douyin.comment.retry")
                Button("改一改") { editLocal(id) }
                Button("删除", role: .destructive) { removeLocal(id) }
            case .unknown(let why):
                Label(why, systemImage: "questionmark.circle.fill").foregroundStyle(.themeTextSecondary).lineLimit(2)
                Spacer(minLength: 4)
                Button("仍要重发") { confirmResend = id }.disabled(sending).accessibilityIdentifier("douyin.comment.retry")
                Button("删除", role: .destructive) { removeLocal(id) }
            }
        }
        .font(.caption)
        .buttonStyle(.borderless)
        .padding(.leading, 44)
    }

    private func sentRow(_ c: DYComment, parent: String?) -> some View {
        rowBody(c)
            .contentShape(Rectangle())
            .onTapGesture {
                if inputFocused, replyTo?.id == c.id { inputFocused = false; return }   // 再点同一条 = 收键盘
                replyTo = c; replyParent = parent ?? c.parent
                if replyAutoKeyboard { inputFocused = true }
            }
            .padding(highlight == c.id ? 6 : 0)
            .background {
                if highlight == c.id {
                    RoundedRectangle(cornerRadius: 10).fill(theme.accent.color(for: scheme).opacity(0.16))
                }
            }
            .accessibilityIdentifier(highlight == c.id ? "douyin.comment.focused" : "douyin.comment.row")
            .contextMenu {
                Button(translated[c.id] == nil ? "翻译" : "查看原文", systemImage: "character.bubble") {
                    if translated[c.id] != nil { translated[c.id] = nil } else { Task { await translate(c) } }
                }
                .accessibilityIdentifier("douyin.comment.translate")
                Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = c.text }
                if canDelete(c) {
                    Button("删除", systemImage: "trash", role: .destructive) {
                        deletingParent = parent ?? c.parent
                        deletingComment = c
                    }
                    .accessibilityIdentifier("douyin.comment.delete")
                }
            }
    }

    /// 评论翻译（comment/translate）：结果只放在内存里，关掉评论区就没了
    private func translate(_ c: DYComment) async {
        do {
            let t = try await bridge.translateComment(c)
            translated[c.id] = t
        } catch { DYLiveModel.log("DDCOMMENT translate err \(error.localizedDescription)") }
    }

    /// 能删的评论：我自己发的，或者这条作品是我的（作者能删自己作品下的评论）。认不出我是谁时不给删。
    private func canDelete(_ c: DYComment) -> Bool {
        guard !DYPendingSend.isLocal(c.id), let me = mySec, !me.isEmpty else { return false }
        return c.sec == me || aweme.author.secUid == me
    }

    /// 删除评论。抖音确认了才从列表里拿掉；失败时原样留着并说明原因。
    private func deleteComment(_ c: DYComment, parent: String?) async {
        guard !deleteBusy else { return }
        deleteBusy = true
        defer { deleteBusy = false }
        do {
            switch try await bridge.deleteComment(c.id) {
            case .ok:
                if let parent, replies[parent]?.contains(where: { $0.id == c.id }) == true {
                    replies[parent]?.removeAll { $0.id == c.id }
                } else {
                    items.removeAll { $0.id == c.id }
                    replies[c.id] = nil
                }
                if replyTo?.id == c.id { replyTo = nil; replyParent = nil }
                if total > 0 { total -= 1 }
                sendErr = nil
            case .notLoggedIn:
                sendErr = "抖音未登录"
            case .failed(let why):
                sendErr = "没删掉：" + why
            }
        } catch {
            sendErr = "没删掉：" + error.localizedDescription
        }
    }

    /// 楼中楼回复的是哪位：先在已加载的回复里按被回复评论的 cid 找，找不到再用接口给的昵称。
    /// 直接回一级评论（没有 reply_to_reply_id）不标，上下文本来就是那条一级评论。
    private func replyTargetName(_ c: DYComment) -> String? {
        if c.replyTo != nil, let t = pending[c.id]?.replyTarget, !t.name.isEmpty { return t.name }
        guard let to = c.replyTo, !to.isEmpty, to != c.parent else { return nil }
        var pool = c.parent.flatMap { replies[$0] } ?? []
        if pool.isEmpty { pool = replies.values.flatMap { $0 } }
        if let hit = pool.first(where: { $0.id == to }), !hit.name.isEmpty { return hit.name }
        if let n = c.replyToName, !n.isEmpty { return n }
        return nil
    }

    /// 头像 / 昵称可点进作者主页。没有 sec_uid（匿名、已注销）或是本地待发送的评论时原样显示，点击仍落到整行的回复。
    @ViewBuilder
    private func authorLink<Label: View>(_ c: DYComment, @ViewBuilder label: () -> Label) -> some View {
        if let open = openCommentAuthor, let sec = c.sec, !sec.isEmpty, !DYPendingSend.isLocal(c.id) {
            Button {
                open(DYAweme.Author(name: c.name, avatar: c.avatar, secUid: sec, uid: c.uid))
            } label: { label() }
            .buttonStyle(.plain)
            .accessibilityIdentifier("douyin.comment.author")
        } else {
            label()
        }
    }

    /// 这条评论是视频作者本人发的（一级评论和楼中楼都用同一判断）。
    private func isVideoAuthor(_ c: DYComment) -> Bool {
        guard !DYPendingSend.isLocal(c.id) else { return false }
        if let s = c.sec, !s.isEmpty, let a = aweme.author.secUid, !a.isEmpty { return s == a }
        if let u = c.uid, !u.isEmpty, let a = aweme.author.uid, !a.isEmpty { return u == a }
        return false
    }

    private func rowBody(_ c: DYComment) -> some View {
        HStack(alignment: .top, spacing: 12) {
            authorLink(c) {
                CachedAsyncImage(url: c.avatar.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                    placeholder: { Color.primary.opacity(0.08) }
                    .frame(width: 32, height: 32).clipShape(Circle())
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    authorLink(c) { Text(c.name).font(.dyCommentName).lineLimit(1) }
                    if isVideoAuthor(c) {
                        Text("作者").font(.dyBadge)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                            .accessibilityIdentifier("douyin.comment.authorBadge")
                    }
                    if let to = replyTargetName(c) {
                        Image(systemName: "arrowtriangle.right.fill").font(.caption2).imageScale(.small)
                        Text(to).font(.dyCommentName).lineLimit(1)
                            .accessibilityIdentifier("douyin.comment.replyto")
                    }
                }
                .foregroundStyle(.themeTextSecondary)
                if !c.text.isEmpty {
                    DYEmojiStore.shared.rich(translated[c.id] ?? c.text).font(.subheadline).foregroundStyle(.themeTextPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if translated[c.id] != nil {
                        Text("已翻译 · 长按查看原文").font(.caption).foregroundStyle(.themeTextSecondary)
                            .accessibilityIdentifier("douyin.comment.translated")
                    }
                }
                DYCommentMedia(comment: c)
                HStack(spacing: 8) {
                    Text(DYFormat.time(c.time))
                    if let ip = c.ip, !ip.isEmpty { Text(ip) }
                }
                .font(.dyMeta).foregroundStyle(.themeTextSecondary)
            }
            Spacer(minLength: 4)
            if !DYPendingSend.isLocal(c.id) { commentDigg(c) }
        }
    }

    private func commentDigg(_ c: DYComment) -> some View {
        let on = digged.contains(c.id)
        let n = diggShown[c.id] ?? c.digg
        return Button { Task { await toggleDigg(c) } } label: {
            VStack(spacing: 2) {
                Image(systemName: on ? "heart.fill" : "heart").font(.footnote)
                Text(DYFormat.count(max(0, n))).font(.dyMeta)
            }
            .foregroundStyle(on ? theme.status.danger.color(for: scheme) : Color.themeTextSecondary)
            .frame(minWidth: 32, minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("douyin.comment.digg")
    }

    private func toggleDigg(_ c: DYComment) async {
        let want = !digged.contains(c.id)
        let before = diggShown[c.id] ?? c.digg
        if want { digged.insert(c.id) } else { digged.remove(c.id) }
        diggShown[c.id] = max(0, before + (want ? 1 : -1))
        do {
            switch try await bridge.diggComment(c.id, awemeID: aweme.id, like: want) {
            case .ok:
                break
            case .notLoggedIn:
                revertDigg(c, want: want, before: before)
                sendErr = "抖音未登录"
            case .failed(let why):
                revertDigg(c, want: want, before: before)
                sendErr = why
            }
        } catch {
            revertDigg(c, want: want, before: before)
            sendErr = error.localizedDescription
        }
    }

    private func revertDigg(_ c: DYComment, want: Bool, before: Int) {
        if want { digged.remove(c.id) } else { digged.insert(c.id) }
        diggShown[c.id] = before
    }

    @ViewBuilder
    private func replyBlock(_ c: DYComment) -> some View {
        let got = replies[c.id] ?? []
        VStack(alignment: .leading, spacing: 12) {
            ForEach(got) { r in row(r, parent: c.id).id(r.id) }
            if replyErr[c.id] != nil {
                Button { replyErr[c.id] = nil; Task { await loadReplies(c) } } label: {
                    Text("回复加载失败，点此重试").font(.dyNote).foregroundStyle(.themeTextSecondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
            } else if replies[c.id] == nil || (replyMore[c.id] ?? false) {
                Button { Task { await loadReplies(c) } } label: {
                    HStack(spacing: 8) {
                        Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 18, height: 1)
                        Text(replies[c.id] == nil ? "展开 \(c.replies) 条回复" : "展开更多回复")
                        if replyLoading.contains(c.id) { ProgressView().controlSize(.mini) }
                    }
                    .font(.dyCommentName).foregroundStyle(.themeTextSecondary)
                    // 往上靠自己那条评论，跟下一条拉开（归属看得出来）；点按区往下补，不误点到上一条
                    .padding(.bottom, 8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.replies")
            }
        }
        .padding(.leading, 44)
    }

    /// insert_ids 回来后：一级评论已在第一条；楼中楼挂在它的 pinned 里，先塞进回复区再高亮
    private func applyFocus(_ f: DYCommentFocus, page: [DYComment]) {
        // 接口两种形态（2026-11 实测）：
        // A. 一级评论排第一，楼中楼挂在它的 reply_comment 里；
        // B. 一级评论没回来时，楼中楼本身直接排在一级列表第一条（reply_id = 一级评论）。
        let top = f.parentCid ?? f.cid
        var target: String?
        if let head = page.first(where: { $0.id == top }) {
            if f.parentCid != nil, let pinned = head.pinned, !pinned.isEmpty {
                replies[top] = pinned
                replyMore[top] = head.replies > pinned.count
            }
            target = (replies[top] ?? []).contains { $0.id == f.cid } ? f.cid : top
        }
        if target == nil || target == top, page.contains(where: { $0.id == f.cid }) { target = f.cid }
        // 「@我的」通知只带被 @ 那条的 cid，不知道它是不是楼中楼（parentCid 为空）。
        // 接口把它挂在某条一级评论的 reply_comment 里回来时，上面两步都找不到 → 误报「已删除」。
        // 兜底：在本页所有一级评论的 pinned 里找它，找到就按楼中楼展开并定位。
        if target == nil, let owner = page.first(where: { ($0.pinned ?? []).contains { $0.id == f.cid } }), let pinned = owner.pinned {
            replies[owner.id] = pinned
            replyMore[owner.id] = owner.replies > pinned.count
            target = f.cid
        }
        guard let target else {
            focusMiss = true
            DYLiveModel.log("DDFOCUS miss aweme=\(f.awemeID) cid=\(f.cid) parent=\(f.parentCid ?? "-")")
            return
        }
        let head = page.first(where: { $0.id == top })
        DYLiveModel.log("DDFOCUS hit aweme=\(f.awemeID) cid=\(f.cid) parent=\(f.parentCid ?? "-") target=\(target) pinned=\(head?.pinned?.count ?? 0) reply=\(f.startReply ? 1 : 0)")
        if f.startReply, let c = page.first(where: { $0.id == target }) ?? replies[top]?.first(where: { $0.id == target }) {
            replyTo = c
            replyParent = target == top ? nil : top
            inputFocused = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            highlight = target
            try? await Task.sleep(for: .seconds(6))
            withAnimation(.easeOut(duration: 0.8)) { if highlight == target { highlight = nil } }
        }
    }

    private func loadReplies(_ c: DYComment) async {
        guard !replyLoading.contains(c.id) else { return }
        replyLoading.insert(c.id)
        defer { replyLoading.remove(c.id) }
        do {
            let r = try await bridge.fetchReplies(aweme.id, commentID: c.id, cursor: replyCursor[c.id] ?? 0)
            DYLiveModel.log("DDREPLY cid=\(c.id) n=\(r.items.count) first=\(r.items.first?.text ?? "-")")
            let seen = Set((replies[c.id] ?? []).map(\.id))
            replies[c.id, default: []].append(contentsOf: r.items.filter { !seen.contains($0.id) })
            replyCursor[c.id] = r.cursor
            replyMore[c.id] = r.hasMore && !r.items.isEmpty
            replyErr[c.id] = nil
        } catch {
            DYLiveModel.log("DDREPLY cid=\(c.id) error=\(error)")
            replyErr[c.id] = "回复加载失败：\(error.localizedDescription)"
        }
    }

    private func load() async {
        if items.isEmpty, focus == nil, !restoredFromMemory, let m = DYCommentMemory.shared.take(aweme.id) {
            // 关掉再开：直接用上次加载好的评论和楼中楼，不重新拉
            restoredFromMemory = true
            items = m.items; cursor = m.cursor; hasMore = m.hasMore; total = m.total
            replies = m.replies; replyCursor = m.replyCursor; replyMore = m.replyMore
            digged = m.digged; diggShown = m.diggShown
            topVisibleID = m.topID
            if !showsCaption, let t = m.topID, t != m.items.first?.id {
                restoringScroll = true
                pendingRestoreID = t
            }
            DYLiveModel.log("DDCOMMENTMEM restore aweme=\(aweme.id.suffix(6)) n=\(m.items.count) top=\(m.topID?.suffix(6) ?? "-")")
            return
        }
        guard !loading, hasMore else { return }
        loading = true
        defer { loading = false }
        do {
            let first = cursor == 0 && items.isEmpty
            let ins = first ? focus.map { f in [f.parentCid, f.cid].compactMap { $0 }.joined(separator: ",") } : nil
            let r = try await bridge.fetchComments(aweme.id, cursor: cursor, insert: ins)
            let seen = Set(items.map(\.id))
            items.append(contentsOf: r.items.filter { !seen.contains($0.id) })
            if let f = focus, first { applyFocus(f, page: r.items) }
            for c in r.items where c.userDigged == 1 { digged.insert(c.id) }
            cursor = r.cursor
            hasMore = r.hasMore && !r.items.isEmpty
            total = max(total, r.total, aweme.stats.comment)
            error = nil
            #if DEBUG
            if ProcessInfo.processInfo.environment["DOUDUO_AUTOREPLY"] == "1", let c = items.first(where: { $0.replies > 0 }), replies[c.id] == nil {
                Task { await loadReplies(c) }
            }
            #endif
        } catch {
            self.error = error.localizedDescription
            hasMore = false
        }
    }
}

// MARK: - 评论表情

// MARK: - 评论配图 / 表情包贴纸

/// 评论里的图片与贴纸：缩略图按原比例限高显示，点开全屏横滑看原图（同图集用 TabView 分页）
struct DYCommentMedia: View {
    let comment: DYComment
    /// 点开时建一次：id 是现生成的，每次重画都新建会被当成换了一张，先关再弹
    @State private var viewer: DYPhotoViewerTarget?

    private var pics: [DYCommentImage] { comment.images ?? [] }

    var body: some View {
        // 评论图片也走原生看大图（照片 App 同款：缩放 / 双击 / 下滑关闭）
        content.dyPhotoViewer($viewer)
    }

    private func open(_ images: [DYCommentImage], start: Int) {
        viewer = DYPhotoViewerTarget(urls: images.compactMap { URL(string: $0.full) }, start: start, tapToClose: true)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) { media }
    }

    @ViewBuilder
    private var media: some View {
        if let s = comment.sticker {
            // 贴纸：表情包尺寸，不放大
            thumb(s, maxSide: 96)
                .onTapGesture { open([s], start: 0) }
                .accessibilityIdentifier("douyin.comment.sticker")
        }
        if !pics.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(pics.prefix(3).enumerated()), id: \.offset) { i, img in
                    thumb(img, maxSide: pics.count == 1 ? 160 : 96)
                        .overlay(alignment: .bottomTrailing) {
                            if i == 2, pics.count > 3 {
                                Text("+\(pics.count - 3)").font(.caption.weight(.semibold)).foregroundStyle(.white)
                                    .padding(4).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                                    .padding(4)
                            }
                        }
                        .onTapGesture { open(pics, start: i) }
                }
            }
            .accessibilityIdentifier("douyin.comment.images")
        }
    }

    private func thumb(_ img: DYCommentImage, maxSide: CGFloat) -> some View {
        let ratio = (img.w > 0 && img.h > 0) ? img.w / img.h : 1
        let w = ratio >= 1 ? maxSide : maxSide * ratio
        let h = ratio >= 1 ? maxSide / ratio : maxSide
        return CachedAsyncImage(url: URL(string: img.thumb)) { i in i.resizable().scaledToFill() }
            placeholder: { Color.primary.opacity(0.08) }
            .frame(width: max(w, 44), height: max(h, 44))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

private struct DYTopChromeFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.maxY > value.maxY { value = next }
    }
}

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

/// 铺满/还原：两枚对角框，统一圆头笔画，不使用粗箭头。
struct DYFitCornerGlyph: Shape {
    var inward: Bool
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let a = rect.width * 0.17, b = rect.width * 0.83
        let leg = rect.width * 0.29
        if inward {
            p.move(to: CGPoint(x: a, y: a + leg)); p.addLine(to: CGPoint(x: a + leg, y: a + leg)); p.addLine(to: CGPoint(x: a + leg, y: a))
            p.move(to: CGPoint(x: b, y: b - leg)); p.addLine(to: CGPoint(x: b - leg, y: b - leg)); p.addLine(to: CGPoint(x: b - leg, y: b))
        } else {
            p.move(to: CGPoint(x: a, y: a + leg)); p.addLine(to: CGPoint(x: a, y: a)); p.addLine(to: CGPoint(x: a + leg, y: a))
            p.move(to: CGPoint(x: b - leg, y: b)); p.addLine(to: CGPoint(x: b, y: b)); p.addLine(to: CGPoint(x: b, y: b - leg))
        }
        return p
    }
}

/// 评论区位置记忆（内存里，按视频 id，最多记 20 条视频）。
/// 关掉评论区再打开：不重新加载，评论、展开的楼中楼、点赞状态原样恢复，并滚回上次看到的那条。
@MainActor
final class DYCommentMemory {
    static let shared = DYCommentMemory()
    struct Entry {
        var items: [DYComment]; var cursor: Int; var hasMore: Bool; var total: Int
        var replies: [String: [DYComment]]; var replyCursor: [String: Int]; var replyMore: [String: Bool]
        var digged: Set<String>; var diggShown: [String: Int]
        var topID: String?
    }
    private var store: [String: Entry] = [:]
    private var order: [String] = []
    private let limit = 20

    func put(_ id: String, _ e: Entry) {
        store[id] = e
        order.removeAll { $0 == id }; order.append(id)
        while order.count > limit { store[order.removeFirst()] = nil }
    }
    /// 取出不删：同一条视频反复开关都能恢复
    func take(_ id: String) -> Entry? { store[id] }
}

/// 跟踪评论列表里「当前最上面那条」一级评论
struct DYCommentTopTracker: ViewModifier {
    let ids: [String]
    @Binding var top: String?
    /// 正在滚回记忆位置时暂停记录（否则刚打开那一帧会把「第一条」写进去，覆盖掉记忆）
    var paused = false
    func body(content: Content) -> some View {
        content.onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { visible in
            guard !paused else { return }
            // 可见集合按列表顺序取第一个，就是屏幕最上面那条
            let set = Set(visible)
            if let first = ids.first(where: { set.contains($0) }) { top = first }
        }
    }
}

/// 签名未完成时的提示：带倒计时，让用户知道大概还要等几秒
struct DYSignWaitHint: View {
    @ObservedObject var bridge: DouyinBridge
    let color: Color
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(Self.text(left: bridge.signSecondsLeft(now: ctx.date)))
                    .font(.caption).foregroundStyle(color)
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func text(left: Int?) -> String {
        if let left { return "等待签名完成才可以发送评论，约 \(left) 秒后再点发送" }
        return "等待签名完成才可以发送评论，马上就好"
    }
}

final class DDRingArcView: UIView {
    let shape = CAShapeLayer()
    private var last: Double = -1
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        shape.fillColor = UIColor.clear.cgColor
        shape.lineCap = .round
        shape.strokeStart = 0
        shape.strokeEnd = 0
        layer.addSublayer(shape)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shape.frame = bounds
        let r = min(bounds.width, bounds.height) / 2
        // 从 12 点方向顺时针
        shape.path = UIBezierPath(arcCenter: CGPoint(x: bounds.midX, y: bounds.midY), radius: r,
                                  startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true).cgPath
        CATransaction.commit()
    }
    func set(_ f: Double) {
        let v = CGFloat(max(0, min(1, f)))
        guard Double(v) != last else { return }
        // 往回跳（换条 / 拖动 / 循环）直接到位；往前走 0.25s 线性补间（跟进度更新间隔一致，看起来连续）
        let back = last >= 0 && Double(v) < last
        last = Double(v)
        CATransaction.begin()
        if back { CATransaction.setDisableActions(true) }
        else { CATransaction.setAnimationDuration(0.25); CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear)) }
        shape.strokeEnd = v
        CATransaction.commit()
    }
}

/// 左下信息区底下的暗色渐变：白色画面上白字也看得清。不挡触摸
struct DYInfoScrim: View {
    let height: CGFloat
    var body: some View {
        LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.28), location: 0.45),
                               .init(color: .black.opacity(0.5), location: 1)], startPoint: .top, endPoint: .bottom)
            .frame(height: max(height, 1))
            .frame(maxHeight: .infinity, alignment: .bottom)
            .opacity(height > 0 ? 1 : 0)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.15), value: height)
    }
}
