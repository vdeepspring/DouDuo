// 作品、评论、直播间等数据结构，以及接口返回的解析（原来在 DouyinFeedView.swift 里）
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

struct DYLiveResp: Decodable { let status: Int; let items: [DYLiveRoom] }

struct DYFollowLiveResult: Equatable {
    var kind: DYFollowLiveKind
    var items: [DYLiveRoom]
    var status: Int
    var stats: DYFollowLiveStats?
    var fromCache = false
    var stale = false
}

struct DYFollowLivePayload: Decodable {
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

struct DYFeedPage: Decodable { let status: Int; let items: [DYAweme]; let hasMore: Bool; let msg: String?; var diag: String? = nil; var mix: String? = nil }
struct DYCommentPage: Decodable { let status: Int; let items: [DYComment]; let cursor: Int; let hasMore: Bool; let total: Int; let msg: String? }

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
