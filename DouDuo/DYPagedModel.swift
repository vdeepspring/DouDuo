// 通用分页列表（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 通用分页列表模型

@MainActor
final class DYPagedModel: ObservableObject {
    typealias PagePayload = (items: [DYAweme], cursor: String, hasMore: Bool)
    @Published var items: [DYAweme] = []
    @Published var loading = false
    @Published var error: String?
    @Published var hasMore = true
    private(set) var hasLoadedFirstPage = false
    private var cursor = "0"
    private let fetch: (String) async throws -> PagePayload
    private let reconcile: ((_ reqCursor: String, _ server: PagePayload, _ existing: PagePayload, _ explicit: Bool) -> PagePayload)?

    init(
        fetch: @escaping (String) async throws -> PagePayload,
        reconcile: ((_ reqCursor: String, _ server: PagePayload, _ existing: PagePayload, _ explicit: Bool) -> PagePayload)? = nil
    ) {
        self.fetch = fetch
        self.reconcile = reconcile
    }

    func reset() { items = []; cursor = "0"; hasMore = true; error = nil; hasLoadedFirstPage = false }

    /// 下拉刷新：重新拉第一页。拉到了才替换（旧内容先留着，失败也不清空页面）。返回这次有没有拉到
    @discardableResult
    func refresh(explicit: Bool = true) async -> Bool {
        while loading { try? await Task.sleep(for: .milliseconds(100)) }
        loading = true
        defer { loading = false }
        do {
            let r = try await fetch("0")
            let playable = r.items.filter { $0.play != nil || !$0.images.isEmpty }
            let serverHasMore = r.hasMore && !r.items.isEmpty && r.cursor != "0"
            hasLoadedFirstPage = true
            if let reconcile {
                let next = reconcile("0", (playable, r.cursor, serverHasMore), (items, cursor, hasMore), explicit)
                items = next.items
                cursor = next.cursor
                hasMore = next.hasMore
            } else {
                items = playable
                hasMore = serverHasMore
                cursor = r.cursor
            }
            error = nil
            return true
        } catch {
            if items.isEmpty { self.error = error.localizedDescription }
            DYLiveModel.log("DDMINE refresh err " + error.localizedDescription)
            return false
        }
    }

    @discardableResult
    func loadMore() async -> [DYAweme] {
        guard !loading, hasMore else { return [] }
        let reqCursor = cursor
        loading = true
        error = nil
        defer { loading = false }
        do {
            let r = try await fetch(reqCursor)
            let playable = r.items.filter { $0.play != nil || !$0.images.isEmpty }
            let serverHasMore = r.hasMore && !r.items.isEmpty && r.cursor != reqCursor
            if reqCursor == "0", !hasLoadedFirstPage, let reconcile {
                hasLoadedFirstPage = true
                let next = reconcile("0", (playable, r.cursor, serverHasMore), (items, cursor, hasMore), false)
                items = next.items
                cursor = next.cursor
                hasMore = next.hasMore
                error = nil
                return next.items
            }
            if reqCursor == "0" { hasLoadedFirstPage = true }
            let seen = Set(items.map(\.id))
            let candidates = reconcile?(reqCursor, (playable, r.cursor, serverHasMore), (items, cursor, hasMore), false).items ?? playable
            let fresh = candidates.filter { !seen.contains($0.id) }
            items.append(contentsOf: fresh)
            hasMore = serverHasMore
            cursor = r.cursor
            error = nil
            return fresh
        } catch {
            // 不动 hasMore 和游标：断一次网不等于到头，列表尾部的报错能点重试接着拉
            self.error = error.localizedDescription
            return []
        }
    }
}

@MainActor
struct DYListTarget: Identifiable {
    let id = UUID()
    let title: String
    let model: DYPagedModel?
    let playback: DYListPlayback

    init(title: String, items: [DYAweme], start: Int, model: DYPagedModel?) {
        self.title = title
        self.model = model
        playback = DYListPlayback(items: items, start: start)
    }
}
