// 抖多扩展功能：搜索 / 我的（喜欢·收藏·历史·稍后再看）/ 关注 / 作者主页 / 弹幕 / 楼中楼 / 保存到相册
// 全部接口都走隐藏签名页（DouyinBridge.call），和推荐流同一套签名，不逆向。
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 数据

extension DYAweme.Author: Identifiable { public var id: String { secUid ?? name } }

struct DYDanmaku: Identifiable, Decodable, Equatable {
    let id: String
    let text: String
    let offset: Double      // 秒
}
extension DYDanmaku {
    /// 合并分窗拉到的弹幕：按 id 去重，按时间排序
    static func merged(_ a: [DYDanmaku], _ b: [DYDanmaku]) -> [DYDanmaku] {
        var seen = Set<String>()
        var out: [DYDanmaku] = []
        for d in a + b where seen.insert(d.id).inserted { out.append(d) }
        return out.sorted { $0.offset < $1.offset }
    }
}

struct DYUser: Decodable, Equatable {
    let name: String
    let avatar: String?
    let signature: String
    let secUid: String
    let uid: String
    let followers: Int
    let following: Int
    let likes: Int
    let works: Int
    let ip: String?
    /// 仅「我的」页使用。作者页不读取，避免把别人的封面画进当前资料卡。
    let cover: String?
}

/// 评论表情（抖音官方表情包）
struct DYEmoji: Codable, Identifiable, Hashable {
    var id: String { displayName }
    let displayName: String      // 形如 [微笑]，发送时就发这个文本
    let url: String?             // CDN 图片（签名长期有效）
}
struct DYEmojiResp: Decodable { let status: Int; let items: [DYEmoji] }

/// @ 面板里的人（关注的人）
struct DYFriend: Codable, Identifiable, Hashable {
    var id: String { secUid.isEmpty ? name : secUid }
    let name: String
    let avatar: String?
    let secUid: String
}
struct DYFriendPage: Decodable { let status: Int; let items: [DYFriend]; let cursor: String; let hasMore: Bool }

/// 抖音热搜一条：pos 为空 = 置顶条
struct DYHot: Identifiable, Decodable, Equatable {
    var id: String { "\(pos ?? 0):\(word)" }
    let word: String
    let hot: Int
    let pos: Int?
}

struct DYSug: Identifiable, Decodable, Equatable {
    var id: String { word }
    let word: String
}

/// 「我的 · 收藏」分类，对应网页版 tQ：favorite_folder / video / music / compilation / playlet
enum DYCollectSub: String, CaseIterable, Identifiable {
    case folders, video, music, mix, series
    var id: String { rawValue }
    var title: String {
        switch self {
        case .folders: "我的收藏夹"
        case .video: "视频"
        case .music: "音乐"
        case .mix: "合集"
        case .series: "短剧"
        }
    }
}

enum DYListKind: String, CaseIterable, Identifiable {
    // 「私密作品」单独一栏
    case post, secret, like, collect, history, later
    var id: String { rawValue }
    /// 网页版「批量管理」在作品 / 私密作品 / 喜欢 / 收藏
    var supportsBatch: Bool { self == .post || self == .secret || self == .like || self == .collect }
    /// 作品类（可见范围 / 删除）
    var isWorks: Bool { self == .post || self == .secret }
    var title: String {
        switch self {
        case .post: "作品"
        case .secret: "私密作品"
        case .like: "喜欢"
        case .collect: "收藏"
        case .history: "历史"
        case .later: "稍后再看"
        }
    }
}

struct DYListPage: Decodable { let status: Int; let items: [DYAweme]; let cursor: String; let hasMore: Bool; let code: Int?; let msg: String? }
struct DYDanmakuPage: Decodable { let status: Int; let items: [DYDanmaku] }

struct DYReplyPage: Decodable { let status: Int; let items: [DYComment]; let cursor: Int; let hasMore: Bool; let msg: String? }
/// 一次性结束标记（firstWithin 用：结果和超时谁先到算谁）
@MainActor final class DYOnceFlag { var done = false; init() {} }

struct DYPublishResp: Decodable { let status: Int; let code: Int?; let msg: String?; let comment: DYComment?; let danmakuID: String?; let diagnostic: String?; var verify: String? = nil }
struct DYUserResp: Decodable { let status: Int; let user: DYUser?; let msg: String?; var code: Int? = nil }
struct DYSugResp: Decodable { let status: Int; let items: [DYSug] }
