// 点赞状态在各页面间同步（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 全局喜欢同步状态与缓存协调

// BEGIN DYLikeSync
protocol DYLikeSyncItem {
    var id: String { get }
    var userDigged: Int? { get set }
}

/// 跨页面点赞状态机：维护会话内红心覆盖、乐观置顶队列与取消喜欢抑制窗口（TTL 45s）。
struct DYLikeSyncState<Item: DYLikeSyncItem> {
    typealias Page = (items: [Item], cursor: String, hasMore: Bool)

    private(set) var overrides: [String: Bool] = [:]
    private(set) var pendingAddOrder: [String] = []
    private(set) var pendingAdds: [String: (item: Item, at: Date)] = [:]
    private(set) var pendingRemovals: [String: Date] = [:]
    private(set) var needsLikePageSync = false
    let pendingTTL: TimeInterval

    init(pendingTTL: TimeInterval = 45) {
        self.pendingTTL = pendingTTL
    }

    mutating func reset() {
        overrides.removeAll()
        pendingAddOrder.removeAll()
        pendingAdds.removeAll()
        pendingRemovals.removeAll()
        needsLikePageSync = false
    }

    mutating func record(id: String, item: Item?, liked: Bool, now: Date = Date()) {
        overrides[id] = liked
        if liked {
            pendingRemovals.removeValue(forKey: id)
            if var likedItem = item {
                likedItem.userDigged = 1
                pendingAddOrder.removeAll { $0 == id }
                pendingAddOrder.insert(id, at: 0)
                pendingAdds[id] = (likedItem, now)
            }
            needsLikePageSync = true
        } else {
            pendingAddOrder.removeAll { $0 == id }
            pendingAdds.removeValue(forKey: id)
            pendingRemovals[id] = now
        }
    }

    mutating func pruneExpired(now: Date = Date()) {
        let expiredAdds = Set(pendingAdds.compactMap { now.timeIntervalSince($0.value.at) > pendingTTL ? $0.key : nil })
        if !expiredAdds.isEmpty {
            pendingAddOrder.removeAll { expiredAdds.contains($0) }
            for id in expiredAdds { pendingAdds.removeValue(forKey: id) }
        }
        for (id, at) in pendingRemovals where now.timeIntervalSince(at) > pendingTTL {
            pendingRemovals.removeValue(forKey: id)
        }
    }

    func activePendingAdds(now: Date = Date()) -> [Item] {
        pendingAddOrder.compactMap { id in
            guard let entry = pendingAdds[id], now.timeIntervalSince(entry.at) <= pendingTTL else { return nil }
            return entry.item
        }
    }

    func isRemoved(_ id: String, now: Date = Date()) -> Bool {
        pendingRemovals[id].map { now.timeIntervalSince($0) <= pendingTTL } ?? false
    }

    mutating func project(items: [Item], now: Date = Date()) -> [Item] {
        pruneExpired(now: now)
        let adds = activePendingAdds(now: now)
        let addIDs = Set(adds.map(\.id))
        var result = adds
        result.reserveCapacity(adds.count + items.count)
        for var item in items where !isRemoved(item.id, now: now) && !addIDs.contains(item.id) {
            item.userDigged = 1
            result.append(item)
        }
        return result
    }

    mutating func filterPageItems(_ items: [Item], now: Date = Date()) -> [Item] {
        pruneExpired(now: now)
        let addIDs = Set(activePendingAdds(now: now).map(\.id))
        return items.compactMap { item in
            guard !isRemoved(item.id, now: now), !addIDs.contains(item.id) else { return nil }
            var copy = item
            copy.userDigged = 1
            return copy
        }
    }

    /// 主动刷新重置分页，但仍用近期已确认的操作过滤尚未同步的列表。
    mutating func reconcileFirstPage(server: Page, existing: Page, explicit: Bool, now: Date = Date()) -> Page {
        needsLikePageSync = false

        pruneExpired(now: now)
        for item in server.items where pendingAdds[item.id] != nil {
            pendingAdds.removeValue(forKey: item.id)
            pendingAddOrder.removeAll { $0 == item.id }
        }

        let remainingAdds = activePendingAdds(now: now)
        let remainingAddIDs = Set(remainingAdds.map(\.id))
        var mergedHead = remainingAdds
        for var item in server.items where !isRemoved(item.id, now: now) && !remainingAddIDs.contains(item.id) {
            item.userDigged = 1
            mergedHead.append(item)
        }

        // 已翻过后续分页时保留尾部条目与游标，不丢阅读进度。
        let keepTail = !explicit && existing.cursor != "0"
            && existing.cursor != server.cursor
            && !server.items.isEmpty
            && existing.items.count > server.items.count + remainingAddIDs.count
        if keepTail {
            var seen = Set(mergedHead.map(\.id))
            var combined = mergedHead
            for var item in existing.items.dropFirst(min(existing.items.count, server.items.count)) {
                guard !isRemoved(item.id, now: now), seen.insert(item.id).inserted else { continue }
                item.userDigged = 1
                combined.append(item)
            }
            return (combined, existing.cursor, existing.hasMore)
        }

        return (mergedHead, server.cursor, server.hasMore)
    }
}
// END DYLikeSync

extension DYAweme: DYLikeSyncItem {}

extension EnvironmentValues {
    @Entry var dyMineVisible = true
}

struct DYLikeChange {
    let id: String
    let liked: Bool
}

@MainActor
final class DYLikeSyncCenter: ObservableObject {
    static let shared = DYLikeSyncCenter()

    @Published private(set) var lastChange: DYLikeChange?
    private(set) var state = DYLikeSyncState<DYAweme>()
    private(set) var lastSyncedAt: Date?

    var overrides: [String: Bool] { state.overrides }
    var hasPendingAdds: Bool { !state.activePendingAdds().isEmpty }

    func record(id: String, item: DYAweme?, liked: Bool) {
        state.record(id: id, item: item, liked: liked)
        lastChange = DYLikeChange(id: id, liked: liked)
        DYLiveModel.log("DDLIKESYNC record id=\(id) liked=\(liked) pendingAdds=\(state.activePendingAdds().count)")
    }

    func project(items: [DYAweme]) -> [DYAweme] {
        state.project(items: items)
    }

    func filterPageItems(_ items: [DYAweme]) -> [DYAweme] {
        state.filterPageItems(items)
    }

    func reconcileFirstPage(
        server: DYPagedModel.PagePayload,
        existing: DYPagedModel.PagePayload,
        explicit: Bool
    ) -> DYPagedModel.PagePayload {
        lastSyncedAt = Date()
        return state.reconcileFirstPage(server: server, existing: existing, explicit: explicit)
    }

    func reset(reason: String) {
        guard !state.overrides.isEmpty || !state.pendingAdds.isEmpty || !state.pendingRemovals.isEmpty
                || state.needsLikePageSync || lastChange != nil else { return }
        state.reset()
        lastSyncedAt = nil
        lastChange = nil
        DYLiveModel.log("DDLIKESYNC reset reason=\(reason)")
    }
}

extension DouyinBridge {
    /// 推荐流、列表播放器和关注流共用：点赞或取消，成功返回 nil，没成返回要提示的话。
    func diggProblem(_ id: String, like: Bool, itemType: Int) async -> String? {
        do {
            switch try await digg(id, like: like, itemType: itemType) {
            case .ok: return nil
            case .notLoggedIn: return "抖音未登录：菜单 → 网页版 / 登录"
            case .failed(let why): return "点赞失败：\(why)"
            }
        } catch {
            #if DEBUG
            ddWrite("DDACT digg ERROR \(error)")
            #endif
            return "点赞失败：\(error.localizedDescription)"
        }
    }
}
