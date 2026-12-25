// 消息缓存（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

struct DYCachedNoticePage: Codable, Equatable {
    var items: [DYNotice] = []
    var maxTime = 0
    var hasMore = true
}

/// 消息按登录会话分区缓存；只保存会话的哈希，不保存 cookie/token。
@MainActor
final class DYMessageCache: ObservableObject {
    static let shared = DYMessageCache()
    /// 当前打开的会话；root 与「陌生人消息」二级页共用同一份状态
    @Published var selectedChat: DYConversationRow?
    /// Memory-only route for a banner tap. Not part of the saved snapshot.
    @Published var directRouteID: String?
    /// 陌生人二级列表（网页展开陌生人面板后读出的每个人）与总未读
    @Published var strangerRows: [DYConversationRow] = []
    @Published var strangerUnread: Int?
    /// 主列表里「我没关注」的单聊：抖音网页把它们混在普通会话里，按官方 App 归到陌生人
    @Published var unfollowedRows: [DYConversationRow] = []
    /// sec_uid → follow_status（0 未关注 / 1 已关注 / 2 互关），落盘让下次进来分类不闪
    @Published var follow: [String: Int] = [:]
    /// sec_uid → follower_status（对方有没有关注我：0 没有 / >0 关注了我）。和 follow 同一次请求拿到。
    @Published var follower: [String: Int] = [:]
    private var followChecked = Set<String>()

    /// 对方关注了我（follower_status > 0，含互关）→ 头像上的红心
    func followsMe(_ row: DYConversationRow) -> Bool {
        guard row.kind == 1, let sec = row.sec, !sec.isEmpty else { return false }
        return (follower[sec] ?? 0) > 0 || follow[sec] == 2
    }

    /// Local to this account. Hiding never deletes the official conversation or history.
    @Published private(set) var hiddenConversations: [String: DYConversationRow] = [:]

    func hide(_ row: DYConversationRow) {
        hiddenConversations[row.id] = row
        persistHiddenConversations()
    }
    func unhide(_ id: String) {
        guard hiddenConversations.removeValue(forKey: id) != nil else { return }
        persistHiddenConversations()
    }
    func reconcileHiddenConversations(_ rows: [DYConversationRow]) {
        let restored = rows.filter { row in
            hiddenConversations[row.id].map { row.hasNewMessage(since: $0) } ?? false
        }
        guard !restored.isEmpty else { return }
        for row in restored { hiddenConversations.removeValue(forKey: row.id) }
        persistHiddenConversations()
    }
    private func persistHiddenConversations() {
        snapshot.hiddenConversations = hiddenConversations
        save()
    }

    /// 用户删除过的会话：id → 删除时间（秒）。原生列表同步靠它挡住已删会话被重新拉回列表；
    /// 删除之后再有新消息时同步会清掉墓碑让会话回到列表（与官方表现一致）。
    @Published private(set) var deletedConversations: [String: Double] = [:]
    private static let deletedConversationsCap = 500

    func markDeleted(_ id: String) {
        deletedConversations[id] = Date().timeIntervalSince1970
        if deletedConversations.count > Self.deletedConversationsCap {
            let excess = deletedConversations.count - Self.deletedConversationsCap
            for old in deletedConversations.sorted(by: { $0.value < $1.value }).prefix(excess) {
                deletedConversations.removeValue(forKey: old.key)
            }
        }
        persistDeletedConversations()
    }
    func reviveDeleted(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids { deletedConversations.removeValue(forKey: id) }
        persistDeletedConversations()
    }
    private func persistDeletedConversations() {
        snapshot.deletedConversations = deletedConversations
        save()
    }

    /// 本机已读标记：进过的会话在同一条最新消息下不再显示未读，不等服务端回写、也不被在途的旧同步覆盖
    private var readMarks = DYConversationReadMarks()
    func isReadLocally(_ rowID: String, lastMessageID: String?) -> Bool {
        readMarks.covers(rowID, lastMessageID: lastMessageID)
    }
    /// 标记会话已读：立即清掉列表角标（缓存与落盘一起），返回清完角标的会话列表
    @discardableResult
    func markConversationReadLocally(_ rowID: String, lastMessageID: String?) -> [DYConversationRow] {
        readMarks.mark(rowID, lastMessageID: lastMessageID)
        var changed = false
        for i in snapshot.conversations.indices where snapshot.conversations[i].id == rowID && !snapshot.conversations[i].badge.isEmpty {
            snapshot.conversations[i].badge = ""
            changed = true
        }
        if changed { save() }
        // 陌生人列表（含「我没关注」的单聊）也清掉这一行，陌生人总未读跟着重算
        clearStrangerBadge(rowID)
        return snapshot.conversations
    }

    /// 陌生人列表里看过的会话：清角标并重算总未读
    func clearStrangerBadge(_ rowID: String) {
        if let i = strangerRows.firstIndex(where: { $0.id == rowID }), !strangerRows[i].badge.isEmpty {
            strangerRows[i].badge = ""
            strangerUnread = strangerRows.reduce(0) { $0 + (Int($1.badge) ?? ($1.badge.isEmpty ? 0 : 1)) }
        }
        if let i = unfollowedRows.firstIndex(where: { $0.id == rowID }), !unfollowedRows[i].badge.isEmpty {
            unfollowedRows[i].badge = ""
        }
    }

    /// 服务端未读可能还没回写（或这次退回了网页列表）：本机看过、且没有更新消息的行不再显示未读
    func applyReadMarks(_ rows: [DYConversationRow]) -> [DYConversationRow] {
        rows.map { r in
            guard !r.badge.isEmpty, readMarks.covers(r.id, lastMessageID: r.lastMessageID) else { return r }
            var r = r; r.badge = ""; return r
        }
    }

    func isUnfollowed(_ row: DYConversationRow) -> Bool {
        guard !row.stranger, row.kind == 1, let sec = row.sec, !sec.isEmpty else { return false }
        return follow[sec] == 0
    }

    /// 原生私信列表：关注关系直接用 im/user/info 带回来的（同官方私信页），不再逐个查网页主页
    func applyFollow(_ pairs: [String: (follow: Int, follower: Int?)]) {
        guard !pairs.isEmpty else { return }
        for (sec, v) in pairs {
            follow[sec] = v.follow
            if let f = v.follower { follower[sec] = f }
            followChecked.insert(sec)
        }
        snapshot.follow = follow; snapshot.follower = follower; save()
        DYLiveModel.log("DDSTRANGER follow via=im-user-info n=\(pairs.count) unfollowed=\(pairs.values.filter { $0.follow == 0 }.count) fans=\(pairs.values.filter { ($0.follower ?? 0) > 0 }.count)")
    }

    /// 查单聊对方的关注关系；每次启动每人只查一次（关注关系可能变）
    func resolveFollow(_ secs: [String]) async {
        let need = Array(Set(secs.filter { !$0.isEmpty && !followChecked.contains($0) }))
        guard !need.isEmpty, let web = chatModel.web else { return }
        let account = scope
        need.forEach { followChecked.insert($0) }
        let js = """
        const out = {};
        await Promise.all(secs.map(async s => {
          try {
            const r = await fetch('/aweme/v1/web/user/profile/other/?device_platform=webapp&aid=6383&sec_user_id=' + encodeURIComponent(s), { credentials: 'include' });
            const u = (JSON.parse(await r.text()) || {}).user || {};
            if (typeof u.follow_status === 'number') out[s] = [u.follow_status, typeof u.follower_status === 'number' ? u.follower_status : -1];
          } catch (e) {}
        }));
        return JSON.stringify(out);
        """
        guard let str = try? await web.callAsyncJavaScript(js, arguments: ["secs": need], contentWorld: .page) as? String,
              let d = str.data(using: .utf8),
              let pairs = try? JSONDecoder().decode([String: [Int]].self, from: d) else {
            if scope == account { need.forEach { followChecked.remove($0) } }
            return
        }
        guard scope == account else { return }
        if pairs.count >= 5, pairs.values.allSatisfy({ $0.first == 0 && ($0.count < 2 || $0[1] <= 0) }) {
            need.forEach { followChecked.remove($0) }
            DYLiveModel.log("DDSTRANGER follow suspicious all-zero n=\(pairs.count) → 丢弃（多半是登录失效或被限流）")
            return
        }
        let m = pairs.compactMapValues { $0.first }
        let fm = pairs.compactMapValues { $0.count > 1 && $0[1] >= 0 ? $0[1] : nil }
        need.filter { m[$0] == nil }.forEach { followChecked.remove($0) }
        follow.merge(m) { _, new in new }
        follower.merge(fm) { _, new in new }
        snapshot.follow = follow; snapshot.follower = follower; save()
        DYLiveModel.log("DDSTRANGER follow resolved=\(m.count) unfollowed=\(m.values.filter { $0 == 0 }.count) fans=\(fm.values.filter { $0 > 0 }.count)")
    }
    struct Snapshot: Codable {
        /// 结构版本：DYNotice 加了 images（评论配图）后升 2；旧文件缺该字段，消息页必须作废重拉
        var v: Int = 1
        /// 3：通知 author 加了 follow/follower（互动消息头像红心 / 粉丝标签），旧缓存没有 → 清一次重拉
        /// 4：@我的（type 45）以前解析成空白「通知」，旧缓存里的这些行要重拉
        static let currentV = 4
        var pages: [String: DYCachedNoticePage] = [:]
        var counts: [Int: Int] = [:]
        var friends: [DYFriend] = []
        var conversations: [DYConversationRow] = []
        var follow: [String: Int]?
        var follower: [String: Int]?
        var friendCursor: String?
        var friendHasMore: Bool?
        var hiddenConversations: [String: DYConversationRow]?
        var deletedConversations: [String: Double]?
    }
    var snapshot = { var s = Snapshot(); s.v = Snapshot.currentV; return s }()
    let chatModel = DouyinWebModel()
    private var retainedChatWeb: WKWebView?
    @Published private(set) var scope = ""
    /// Increments on every real scope change, including a return to a previous account.
    @Published private(set) var scopeGeneration = 0
    /// True only when a Douyin session cookie is present. The cookie value is not stored.
    @Published private(set) var hasSession = false
    var accountScope: String { scope }
    private var refreshing = Set<String>()
    private var lastSavedData: Data?
    /// 缓存落盘：JSON 编码 + 原子写全部放并发队列，主线程不再被几百 KB 的编码/写盘卡住。
    /// 同一时刻只跑一次，期间新的 save() 只更新「待写快照」，结束时写最新那份。
    private let saveQueue = DispatchQueue(label: "ddmsgcache.save", qos: .utility)
    private var savePending: Snapshot?
    private var saveRunning = false
    private var file: URL? {
        #if DEBUG
        if DYMessageFixture.enabled { return nil }
        #endif
        guard !scope.isEmpty else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("message-cache-v3", isDirectory: true).appendingPathComponent(scope + ".json")
    }
    private var scopeCheckedAt = Date.distantPast

    /// 账号缓存目录名：由登录 cookie（sessionid / sessionid_ss / uid_tt）算出，没登录时为 guest 的哈希
    static func scope(of cookies: [HTTPCookie]) -> String {
        let identity = cookies.filter { $0.domain.hasSuffix("douyin.com") && ["sessionid", "sessionid_ss", "uid_tt"].contains($0.name) }
            .sorted { $0.name < $1.name }.map { $0.name + "=" + $0.value }.joined(separator: "|")
        return SHA256.hash(data: Data((identity.isEmpty ? "guest" : identity).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 删掉某个账号在本机的消息相关缓存：通知/会话快照、联系人、原生聊天记录；
    /// 不分账号存的头像昵称、私信图片缓存也一并清掉
    static func purge(scope: String) {
        guard !scope.isEmpty else { return }
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? fm.removeItem(at: support.appendingPathComponent("message-cache-v3/\(scope).json"))
        try? fm.removeItem(at: support.appendingPathComponent("people-cache-v1/\(scope).json"))
        let chats = caches.appendingPathComponent("native-chat", isDirectory: true)
        let prefix = scope.replacingOccurrences(of: "[^A-Za-z0-9_]", with: "_", options: .regularExpression) + "_"
        for f in (try? fm.contentsOfDirectory(atPath: chats.path)) ?? [] where f.hasPrefix(prefix) {
            try? fm.removeItem(at: chats.appendingPathComponent(f))
        }
        try? fm.removeItem(at: caches.appendingPathComponent("im-users.json"))
        try? fm.removeItem(at: caches.appendingPathComponent("native-chat-img", isDirectory: true))
        try? fm.removeItem(at: caches.appendingPathComponent("dd-chat-images", isDirectory: true))
        DYLiveModel.log("DDACCOUNT purge caches scope=\(scope.prefix(6))")
    }
    /// 切账号（登录/退出）时调用，下次进信息页重新核对
    func invalidateScope() { scopeCheckedAt = .distantPast }

    func prepare() async {
        #if DEBUG
        if DYMessageFixture.enabled {
            if scope != DYMessageFixture.scope {
                scope = DYMessageFixture.scope
                snapshot = Snapshot()
                selectedChat = nil; strangerRows = []; strangerUnread = nil; unfollowedRows = []
                follow = [:]; follower = [:]; followChecked = []; hiddenConversations = [:]
                deletedConversations = [:]
                DYMessageFixture.seed(self)
            }
            return
        }
        #endif
        // 进信息页的首屏要快：同一账号刚确认过（5 分钟内）就直接用缓存，不再读全部 cookie
        // （getAllCookies + 哈希实测占首屏 ~100ms，是「点信息要卡一下」的主要来源）
        if !scope.isEmpty, Date().timeIntervalSince(scopeCheckedAt) < 300 {
            DYPeopleCache.shared.activate(scope: scope)
            return
        }
        defer { scopeCheckedAt = Date() }
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
        let next = Self.scope(of: cookies)
        hasSession = next != Self.scope(of: [])
        guard next != scope else { DYPeopleCache.shared.activate(scope: scope); return }
        let changingAccount = !scope.isEmpty
        scope = next
        scopeGeneration &+= 1
        var fresh = Snapshot(); fresh.v = Snapshot.currentV
        snapshot = fresh; lastSavedData = nil
        // 读盘 + JSON 解码放后台：快照含会话、好友与各分组通知，几百 KB～几 MB，
        // 原来在主线程同步读，是「点信息页先卡一下」的另一半来源。
        var loaded: (snapshot: Snapshot, data: Data)?
        if let file {
            loaded = await Task.detached(priority: .userInitiated) { () -> (Snapshot, Data)? in
                guard let data = try? Data(contentsOf: file),
                      let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
                return (snap, data)
            }.value
        }
        // 解码期间又切了账号（退出/换号）：这次读到的快照属于上一个账号，整份作废
        guard scope == next else { scopeCheckedAt = .distantPast; return }
        if let loaded {
            var cached = loaded.snapshot
            let data = loaded.data
            if cached.v < Snapshot.currentV {
                // 旧缓存的评论通知没有 images 字段且 refresh 不会重取老通知：作废消息页重拉（朋友/会话历史保留）
                cached.pages = [:]
                cached.v = Snapshot.currentV
                DYLiveModel.log("DDMSGCACHE schema v<\(Snapshot.currentV) → pages cleared")
            }
            snapshot = cached; lastSavedData = data
            // 旧版写进缓存的 ddimg:// 头像还原成原地址：原生列表加载不了 ddimg，那 20 个好友头像就是这么空的
            var repaired = 0
            for i in snapshot.conversations.indices {
                let fixed = DYChatImageCache.originalURL(snapshot.conversations[i].avatar)
                if fixed != snapshot.conversations[i].avatar { snapshot.conversations[i].avatar = fixed; repaired += 1 }
            }
            if repaired > 0 { lastSavedData = nil; save(); DYLiveModel.log("DDMSGCACHE repaired ddimg avatars=\(repaired)") }
        }
        selectedChat = nil; strangerRows = []; strangerUnread = nil; lastNoticeBadge = nil; unfollowedRows = []
        follow = snapshot.follow ?? [:]; follower = snapshot.follower ?? [:]; followChecked = []
        hiddenConversations = snapshot.hiddenConversations ?? [:]
        deletedConversations = snapshot.deletedConversations ?? [:]
        readMarks = DYConversationReadMarks()
        DYPeopleCache.shared.activate(scope: scope)
        if !DYPeopleCache.shared.hasFriendsSnapshot && !snapshot.friends.isEmpty {
            DYPeopleCache.shared.mergeFriends(snapshot.friends, scope: scope)
        }
        if changingAccount {
            // 丢弃旧账号的DOM，避免新scope误读取旧页面；视图用scope作为实例ID重建。
            let old = chatModel.web
            old?.stopLoading()
            old?.removeFromSuperview()
            chatModel.web = nil
            retainedChatWeb = nil
            if DYDMProbe.enabled { DYChatWebSession.shared.noteAccountReset() }
            DYLiveModel.log("DDMSGSCOPE account changed → chat web reset")
        }
    }
    func retainChat() { retainedChatWeb = chatModel.web }
    func save() {
        guard file != nil else { return }
        savePending = snapshot
        startSaveIfNeeded()
    }

    /// 只在主线程调用（DYMessageCache 是 @MainActor）
    private func startSaveIfNeeded() {
        guard !saveRunning, let snap = savePending, let url = file else { return }
        saveRunning = true
        savePending = nil
        let previous = lastSavedData
        saveQueue.async { [weak self] in
            let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
            let data = try? encoder.encode(snap)
            if let data, data != previous {
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch { DYLiveModel.log("DDMSGCACHE save failed") }
            }
            DispatchQueue.main.async {
                // 回到主线程才能碰 @MainActor 状态（assumeIsolated 是本工程在 GCD 回调里统一的写法）
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let data, data != previous { self.lastSavedData = data }
                    self.saveRunning = false
                    if self.savePending != nil { self.startSaveIfNeeded() }
                }
            }
        }
    }
    func page(_ group: Int) -> DYCachedNoticePage? { snapshot.pages[String(group)] }
    func refresh(_ group: Int, bridge: DouyinBridge) async throws -> DYCachedNoticePage {
        let account = scope, key = scope + "|" + String(group)
        if refreshing.contains(key) { return page(group) ?? DYCachedNoticePage() }
        refreshing.insert(key)
        defer { refreshing.remove(key) }
        let old = page(group)
        let boundary = Int(old?.items.map(\.time).max() ?? 0)
        let known = Set(old?.items.map(\.id) ?? [])
        var incoming: [DYNotice] = []
        var cursor = 0
        var initialCursor = 0
        var initialMore = false
        for batch in 0..<12 {
            let fresh = try await bridge.notices(group: group, maxTime: cursor, minTime: boundary)
            guard scope == account else { throw CancellationError() }
            // 翻页游标要停在「已拉到的最后一页」之后：以前只记第 1 页的游标，空缓存首拉 3 页后，
            // 下滑分页从第 2 页重拉 → 全是已有的 → 列表不增长、转圈不再触发，就卡在第一屏
            if batch == 0 || old == nil { initialCursor = fresh.maxTime; initialMore = fresh.hasMore }
            incoming.append(contentsOf: fresh.items)
            if !fresh.hasMore || fresh.items.isEmpty || fresh.maxTime == cursor || fresh.items.contains(where: { known.contains($0.id) }) { break }
            // 没有缓存（或缓存不足一页）时也要连拉几页：抖音单页只给 10 条，
            // 首屏给到 3 页（约 30 条）够填满一屏，再往下由用户下滑分页继续。
            if old == nil && batch >= 2 { break }
            cursor = fresh.maxTime
        }
        var byID = Dictionary((old?.items ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for notice in incoming { byID[notice.id] = notice }
        let merged = Array(byID.values.sorted { $0.time == $1.time ? $0.id > $1.id : $0.time > $1.time }.prefix(500))
        let result = DYCachedNoticePage(items: merged, maxTime: old?.maxTime ?? initialCursor, hasMore: old?.hasMore ?? initialMore)
        if page(group) != result { snapshot.pages[String(group)] = result; save() }
        DYLiveModel.log("DDMSGCACHE refresh group=\(group) min=\(boundary) new=\(incoming.filter { !known.contains($0.id) }.count) cached=\(merged.count)")
        return result
    }
    func store(_ page: DYCachedNoticePage, group: Int) { snapshot.pages[String(group)] = page; save() }
    /// 刚标已读的分组 → 时间。抖音标已读后未读数接口要过一会才归零，期间以本地 0 为准，
    /// 否则返回后角标还在，要再点进别的分类（再触发一次刷新）才清掉。
    private var justRead: [Int: Date] = [:]
    /// 服务端未读数 → 显示用：刚读过的分组在 30 秒内按 0 显示
    func applyReadMask(_ server: [Int: Int]) -> [Int: Int] {
        let now = Date()
        justRead = justRead.filter { now.timeIntervalSince($0.value) < 30 }
        var out = server
        for g in justRead.keys { out[g] = 0 }
        return out
    }
    /// 上一次成功拉到的通知未读数（入口红点用；接口失败时沿用）
    var lastNoticeBadge: Int?
    /// 首页 / 导航胶囊「信息」角标里的私信未读：只算好友会话。
    /// 陌生人和「我没关注」的会话只在信息页的陌生人入口上提示，不进首页角标
    var conversationUnread: Int {
        func n(_ r: DYConversationRow) -> Int { Int(r.badge) ?? (r.badge.isEmpty ? 0 : 1) }
        return snapshot.conversations
            .filter { hiddenConversations[$0.id] == nil && $0.muted != true && !$0.stranger && !isUnfollowed($0) }
            .reduce(0) { $0 + n($1) }
    }
    /// 底栏「信息」总角标：刚读过的分组从总数里扣掉（总数 700 是服务端合计，同样滞后）
    func maskedBadge(_ groups: [DYNoticeCount]) -> Int {
        let raw = Dictionary(groups.map { ($0.group, $0.count) }, uniquingKeysWith: { a, _ in a })
        let masked = applyReadMask(raw)
        let parts = [DYNoticeGroup.comment, .digg, .fans, .system].map(\.rawValue)
        let cleared = parts.reduce(0) { $0 + ((raw[$1] ?? 0) - (masked[$1] ?? 0)) }
        if let all = raw[DYNoticeGroup.all.rawValue] { return max(0, all - cleared) }
        return parts.reduce(0) { $0 + (masked[$1] ?? 0) }
    }
    /// 退出分类时先在本地把角标清零（立即生效），再去服务端标已读
    func clearCountsLocally(_ groups: Set<Int>) {
        guard !groups.isEmpty else { return }
        let now = Date()
        for g in groups { justRead[g] = now; snapshot.counts[g] = 0 }
    }
    func markReadAfterExit(_ groups: Set<Int>, bridge: DouyinBridge) async {
        clearCountsLocally(groups)
        for group in groups {
            do {
                _ = try await bridge.notices(group: group, maxTime: 0, markRead: true)
                for key in Array(snapshot.pages.keys) {
                    guard var page = snapshot.pages[key] else { continue }
                    for i in page.items.indices {
                        let type = page.items[i].type
                        if key == String(group) || (group == 2 && type == 31) || (group == 3 && type == 41) || (group == 401 && type == 33) {
                            page.items[i].hasRead = true
                        }
                    }
                    snapshot.pages[key] = page
                }
                DYLiveModel.log("DDNOTICE read-on-exit group=\(group)")
            } catch { DYLiveModel.log("DDNOTICE read-on-exit failed group=\(group)") }
        }
        if let values = try? await bridge.noticeCounts() {
            snapshot.counts = applyReadMask(Dictionary(values.map { ($0.group, $0.count) }, uniquingKeysWith: { a, _ in a }))
        }
        save()
    }
}
