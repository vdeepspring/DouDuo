// 陌生人消息页（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

// MARK: - 陌生人消息（原生二级页）

struct DYStrangerListScreen: View {
    var onOpen: ((DYConversationRow) -> Void)? = nil
    var onOpeningChanged: (Bool) -> Void = { _ in }
    @ObservedObject private var cache = DYMessageCache.shared
    @Environment(\.dismiss) private var dismiss
    @State private var status = "正在读取陌生人消息…"
    @State private var opening: String?

    /// Merge both sources, then keep the same pin/time ordering as the main list.
    private var allRows: [DYConversationRow] {
        let ids = Set(cache.unfollowedRows.map(\.id))
        return (cache.unfollowedRows + cache.strangerRows.filter { !ids.contains($0.id) }).sorted(by: DYConversationRow.byTimeDesc)
    }

    var body: some View {
        List {
            ForEach(allRows) { row in
                Button { Task { await open(row) } } label: { line(row) }
                    .foregroundStyle(.primary)
                    // 不禁用整列（会整列变暗闪一下），防连点靠 open() 里的 guard
                    .accessibilityIdentifier("douyin.stranger.row")
            }
            .listSectionSeparator(.hidden, edges: .top)
        }
        .listStyle(.plain)
        .overlay {
            if opening != nil { ProgressView() }
            else if allRows.isEmpty { ContentUnavailableView(status, systemImage: "person.crop.circle.badge.questionmark") }
        }
        .refreshable { await refresh() }
        .navigationTitle("陌生人消息")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .onDisappear { Task { await DYChatOpener.cancelStrangerScan() } }
    }

    private func refresh() async {
        if DYNativeSwitch.stranger.on, let fetched = await DYNativeStrangers.rows() {
            let rows = cache.applyReadMarks(fetched)
            cache.strangerRows = rows
            cache.strangerUnread = rows.reduce(0) { $0 + (Int($1.badge) ?? 0) }
            Task { await cache.resolveFollow(rows.compactMap(\.sec)) }
            status = rows.isEmpty ? "暂无陌生人消息" : ""
            DYLiveModel.log("DDSTRANGER native rows=\(rows.count) unread=\(cache.strangerUnread ?? 0)")
            return
        }
        guard let web = cache.chatModel.web else { status = "私信页面还没加载好"; return }
        guard let fetched = await DYChatOpener.strangerRows(web) else {
            DYLiveModel.log("DDSTRANGER rows=nil (box not ready)")
            status = "私信页面还没加载好，请稍后重试"; return
        }
        let rows = cache.applyReadMarks(fetched)
        cache.strangerRows = rows
        cache.strangerUnread = rows.reduce(0) { $0 + (Int($1.badge) ?? ($1.badge.isEmpty ? 0 : 1)) }
        Task { await cache.resolveFollow(rows.compactMap(\.sec)) }
        if rows.isEmpty { status = "暂无陌生人消息" }
        DYLiveModel.log("DDSTRANGER rows=\(rows.count) unread=\(cache.strangerUnread ?? 0)")
    }

    private func line(_ row: DYConversationRow) -> some View {
        DYConversationCell(row: row, followsMe: cache.followsMe(row))
    }

    /// 共用同一个网页聊天；嵌入模式由父级保存陌生人列表作为返回目的地。
    private func open(_ row: DYConversationRow) async {
        guard opening == nil else { return }
        // 原生拿到的陌生人会话带真实会话 id：直接按原生聊天打开，不用展开网页面板
        if DYNativeSwitch.stranger.on, DYNativeChat.enabled, row.id.hasPrefix("conversation:"), let onOpen {
            cache.selectedChat = row
            onOpen(row)
            return
        }
        guard let web = cache.chatModel.web else { return }
        opening = row.id
        onOpeningChanged(true)
        defer { opening = nil; onOpeningChanged(false) }
        switch await DYChatOpener.open(row, web: web) {
        case .opened:
            cache.selectedChat = row
            cache.markConversationReadLocally(row.id, lastMessageID: row.lastMessageID)
            if let onOpen { onOpen(row) } else { dismiss() }
        case .notReady: status = "私信页面还没加载好，请稍后重试"
        case .notFound:
            status = "这条会话位置变了，已刷新列表，请再点一次"
            await refresh()
        }
    }
}
