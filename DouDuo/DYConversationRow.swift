// 会话行、已读标记和通知分组（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

/// 本机已读标记：会话 id → 已读到的最新消息 id。最新消息没有超过标记时，列表不显示未读。
struct DYConversationReadMarks {
    private var marks: [String: String] = [:]
    mutating func mark(_ id: String, lastMessageID: String?) {
        let new = lastMessageID ?? ""
        if let old = marks[id], !Self.isNewer(new, than: old) { return }
        marks[id] = new
    }
    func covers(_ id: String, lastMessageID: String?) -> Bool {
        guard let seen = marks[id] else { return false }
        return !Self.isNewer(lastMessageID ?? "", than: seen)
    }
    private static func isNewer(_ a: String, than b: String) -> Bool {
        if let x = UInt64(a), let y = UInt64(b) { return x > y }
        return a != b
    }
}

struct DYConversationRow: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    /// var：网页图片缓存改写过的 ddimg:// 地址要还原成原地址（见 DYChatImageCache.originalURL）
    var avatar: String?
    let preview: String
    let time: String
    var badge: String
    let index: String
    /// true = 行在网页「陌生人面板」里（打开时要先展开面板）
    let stranger: Bool
    /// 网页 IM 会话类型：1 单聊 / 2 群聊
    var kind: Int?
    /// 单聊对方 sec_uid，用来查关注关系
    var sec: String?
    var observedAt: Double? = nil
    var streak: DYConversationStreak?
    var isPinned: Bool?
    /// Server message time (seconds since 1970), independent of relative labels.
    var lastMessageTime: Double?
    var lastMessageID: String?
    /// 免打扰：列表照样显示未读数，但不计入「信息」入口红点（同官方）
    var muted: Bool?
}

extension DYConversationRow {
    /// Ignore clock labels, read receipts, pin/name/avatar changes and older pages.
    func hasNewMessage(since hidden: DYConversationRow) -> Bool {
        if let current = lastMessageTime, let previous = hidden.lastMessageTime {
            if current != previous { return current > previous }
        }
        if let current = lastMessageID, let previous = hidden.lastMessageID,
           !current.isEmpty, !previous.isEmpty { return current != previous }
        return preview != hidden.preview || (Int(badge) ?? 0) > (Int(hidden.badge) ?? 0)
    }

    var sortTime: Double { sortTime(at: Date()) }
    func sortTime(at now: Date) -> Double {
        if let lastMessageTime, lastMessageTime.isFinite, lastMessageTime > 0 { return lastMessageTime }
        let captured = observedAt.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        return Self.parseTime(time, now: captured ?? now)
    }

    static func parseTime(_ value: String, now: Date) -> Double {
        let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return 0 }
        let cal = Calendar.current
        let day = cal.startOfDay(for: now)
        func groups(_ pattern: String) -> [Int]? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
                  m.range.length == (t as NSString).length else { return nil }
            return (1..<m.numberOfRanges).map { i in
                m.range(at: i).location == NSNotFound ? -1 : Int((t as NSString).substring(with: m.range(at: i))) ?? -1
            }
        }
        func clock(_ base: Date, _ h: Int, _ m: Int) -> Double {
            guard (0...23).contains(h), (0...59).contains(m) else { return 0 }
            return cal.date(bySettingHour: h, minute: m, second: 0, of: base)?.timeIntervalSince1970 ?? 0
        }
        if ["现在", "刚刚", "刚才"].contains(t) { return now.timeIntervalSince1970 }
        if let p = groups(#"^(\d+)\s*秒前$"#) { return now.timeIntervalSince1970 - Double(p[0]) }
        if let p = groups(#"^(\d+)\s*分钟前$"#) { return now.timeIntervalSince1970 - Double(p[0]) * 60 }
        if let p = groups(#"^(\d+)\s*小时前$"#) { return now.timeIntervalSince1970 - Double(p[0]) * 3600 }
        if let p = groups(#"^(\d+)\s*天前$"#) { return cal.date(byAdding: .day, value: -p[0], to: day)?.timeIntervalSince1970 ?? 0 }
        for (prefix, days) in [("今天", 0), ("昨天", -1), ("前天", -2)] where t.hasPrefix(prefix) {
            guard let base = cal.date(byAdding: .day, value: days, to: day) else { return 0 }
            let rest = String(t.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty { return base.timeIntervalSince1970 }
            let p = rest.split(separator: ":").compactMap { Int($0) }
            return p.count == 2 ? clock(base, p[0], p[1]) : 0
        }
        if let p = groups(#"^(\d{1,2}):(\d{2})$"#) {
            let ts = clock(day, p[0], p[1])
            if ts > now.timeIntervalSince1970 + 3600, let yesterday = cal.date(byAdding: .day, value: -1, to: day) { return clock(yesterday, p[0], p[1]) }
            return ts
        }
        if let p = groups(#"^(?:(\d{4})[/-])?(\d{1,2})[/-](\d{1,2})(?:\s+(\d{1,2}):(\d{2}))?$"#) {
            var year = p[0] >= 0 ? p[0] : cal.component(.year, from: now)
            func date(_ y: Int) -> Date? {
                let c = DateComponents(year: y, month: p[1], day: p[2], hour: p[3] >= 0 ? p[3] : 0, minute: p[4] >= 0 ? p[4] : 0)
                guard let d = cal.date(from: c), cal.component(.month, from: d) == p[1], cal.component(.day, from: d) == p[2] else { return nil }
                return d
            }
            guard var d = date(year) else { return 0 }
            if p[0] < 0, d > now { year -= 1; guard let last = date(year) else { return 0 }; d = last }
            return d.timeIntervalSince1970
        }
        // 未识别的时间排最后，不能回退成“现在”。
        return 0
    }
    static func byTimeDesc(_ a: DYConversationRow, _ b: DYConversationRow) -> Bool {
        if (a.isPinned == true) != (b.isPinned == true) { return a.isPinned == true }
        let now = Date(), first = a.sortTime(at: now), second = b.sortTime(at: now)
        return first != second ? first > second : a.id < b.id
    }
}

enum DYNoticeGroup: Int, CaseIterable, Identifiable {
    case all = 700
    case comment = 2
    case digg = 3
    /// @我的
    case at = 6
    case fans = 401
    case system = 961
    /// 推荐：分组号不固定，由 notice/count 的 interactive_group（type "26"）下发；这里只是占位键
    case recommend = -26

    var id: Int { rawValue }
    var title: String {
        switch self {
        case .all: "全部"
        case .comment: "评论"
        case .digg: "赞"
        case .at: "@我的"
        case .fans: "粉丝"
        case .system: "系统"
        case .recommend: "推荐"
        }
    }

    /// 实际请求 / 缓存用的分组号。推荐没拿到服务端分组号时退回 700，再在本地只留推荐类条目
    var requestGroup: Int {
        guard self == .recommend else { return rawValue }
        return DYNoticeGroupMap.group(forType: "26") ?? DYNoticeGroup.all.rawValue
    }
    /// 推荐退回 700 时要本地过滤
    var filtersLocally: Bool { self == .recommend && DYNoticeGroupMap.group(forType: "26") == nil }

    /// 在这个筛选里看过，退出时也要标已读的分组（互动页本身的 2/3 由路由给）
    var extraReadGroups: [Int] {
        switch self {
        case .at: [DYNoticeGroup.at.rawValue]
        case .fans: [DYNoticeGroup.fans.rawValue]
        case .recommend: DYNoticeGroupMap.group(forType: "26").map { [$0] } ?? []
        default: []
        }
    }
}

/// 网页版 notice/count 下发的 interactive_group（[{type:"26", group:N}]）：推荐等动态分组号。存 UserDefaults，下次启动直接可用
enum DYNoticeGroupMap {
    private static let key = "douduo_notice_group_map_v1"
    static func group(forType t: String) -> Int? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: Int])?[t]
    }
    static func update(_ pairs: [DYNoticeInteractiveGroup]) {
        guard !pairs.isEmpty else { return }
        var m = (UserDefaults.standard.dictionary(forKey: key) as? [String: Int]) ?? [:]
        for p in pairs where p.group != 0 { m[p.type] = p.group }
        UserDefaults.standard.set(m, forKey: key)
    }
}

/// 「通知」页的三个分段
enum DYMsgRoute: Hashable, CaseIterable {
    case interactive, fans, system

    var title: String {
        switch self {
        case .interactive: "互动"
        case .fans: "粉丝"
        case .system: "系统"
        }
    }

    /// 退出分类要标已读的服务端分组号
    var readGroups: [Int] {
        switch self {
        case .interactive: [2, 3]
        case .fans: [401]
        case .system: [961]
        }
    }

    /// 筛选菜单可切的接口分组
    var filters: [DYNoticeGroup] {
        switch self {
        // 对齐网页版「互动消息」下拉：全部 / 粉丝 / @我的 / 评论 / 赞 / 推荐（网页版本身也不显示「弹幕」）
        case .interactive: [.all, .fans, .at, .comment, .digg, .recommend]
        case .fans: [.fans]
        case .system: [.system]
        }
    }

    func filterTitle(_ g: DYNoticeGroup) -> String {
        guard self == .interactive else { return title }
        switch g {
        case .all, .system: return "全部互动"
        default: return g.title
        }
    }
}

/// notice 列表里的 type（不是 group）：31 评论 / 41 赞 / 45 @ / 9009 推荐 / 33 关注
enum DYNoticeKind {
    static let follow = 33
    static let mention = 45
    /// 网页版 I6：RECOMMEND 9009 / FOLLOW_RECOMMEND 9002 / FOLLOW_DIGG_RECOMMEND 514 / FOLLOWER_DIGG_RECOMMEND 9067
    static let recommend: Set<Int> = [9009, 9002, 514, 9067]
    static func isInteractive(_ n: DYNotice) -> Bool {
        n.type != follow && (n.author != nil || (n.awemeID ?? "").isEmpty == false)
    }
}
