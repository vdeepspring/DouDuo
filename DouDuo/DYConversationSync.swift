import Foundation
import WebKit

/// 会话列表的读取与合并。
/// 以前只有「消息页打开着」才读列表（`DYMessagesScreen.readConversations`），
/// 所以进信息页要等网页登录态、等 DOM、再扫一遍列表；点会话还要现场找行。
/// 抽出来以后后台预热（`DYChatPrewarm`）和消息页共用同一套逻辑：
/// 首页还在刷视频的时候列表就已经读好并落盘了，进消息页直接命中缓存。
@MainActor
enum DYConversationSync {
    struct Outcome {
        var rows: [DYConversationRow] = []
        /// 需要显示给用户的状态文案（空列表/登录失效/失败）
        var status: String?
        var changed = false
    }

    /// 读一次网页会话列表，把差异合并进缓存并落盘。调用方不再自己拼合并逻辑。
    static func read(web: WKWebView, account: String) async -> Outcome {
        let cache = DYMessageCache.shared
        guard !account.isEmpty else { return Outcome() }
        _ = try? await web.callAsyncJavaScript("window.__ddAccountScope = scope;",
                                              arguments: ["scope": account], contentWorld: .page)
        let raw: String?
        do {
            raw = try await web.evaluateJavaScript(DYMessagesScreen.conversationsJS) as? String
        } catch {
            return Outcome(status: "私信加载失败，请稍后重试")
        }
        guard let raw, let data = raw.data(using: .utf8),
              let delta = try? JSONDecoder().decode(DYMessagesScreen.ConversationDelta.self, from: data)
        else { return Outcome() }
        guard cache.accountScope == account else { return Outcome() }

        var outcome = Outcome()
        if delta.items.isEmpty {
            if delta.visible == 0 {
                let text = (try? await web.evaluateJavaScript("document.body.innerText")) as? String ?? ""
                outcome.status = text.contains("验证码登录") ? "私信需要登录，请使用网页版 / 登录" : "正在加载会话；如无记录可稍后重试"
            }
            _ = try? await web.callAsyncJavaScript(DYMessagesScreen.conversationsAckJS,
                                                  arguments: ["revision": delta.revision], contentWorld: .page)
            outcome.rows = cache.snapshot.conversations
            return outcome
        }

        let existing = cache.snapshot.conversations
        let oldRows = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let capturedAt = Date().timeIntervalSince1970
        let rows = delta.items.map { row -> DYConversationRow in
            var next = row
            next.avatar = DYChatImageCache.originalURL(next.avatar)
            if let old = oldRows[row.id], old.time == row.time, old.preview == row.preview {
                next.observedAt = old.observedAt ?? capturedAt
            } else { next.observedAt = capturedAt }
            return next
        }
        let updated = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let existingIDs = Set(existing.map(\.id))
        // 按最后消息时间倒序：有新消息的会话排最上面
        let merged = (rows.filter { !existingIDs.contains($0.id) } + existing.map { updated[$0.id] ?? $0 })
            .sorted(by: DYConversationRow.byTimeDesc)
        cache.reconcileHiddenConversations(merged)
        if merged != existing {
            cache.snapshot.conversations = merged
            cache.save()
            outcome.changed = true
        }
        outcome.rows = merged
        // 合并成功才推进网页差异基线；异常/换账号时下次仍会重发这些行
        _ = try? await web.callAsyncJavaScript(DYMessagesScreen.conversationsAckJS,
                                              arguments: ["revision": delta.revision], contentWorld: .page)
        cache.retainChat()
        await cache.resolveFollow(merged.compactMap { $0.kind == 1 ? $0.sec : nil })
        return outcome
    }

    private struct StreakItem: Decodable {
        let id: String
        let text: String
        let icon: String?
    }

    /// 原生会话接口不带火花天数，从常驻的私信网页列表里补：只读已经渲染出来的行，不滚动、不发请求。
    /// 网页没渲染到的会话保留原值；火花没了由打开聊天时的标题栏清掉。返回有没有变化。
    @discardableResult
    static func readStreaks(web: WKWebView, account: String) async -> Bool {
        let cache = DYMessageCache.shared
        guard !account.isEmpty, !web.isLoading,
              let raw = try? await web.evaluateJavaScript(streaksJS) as? String,
              let items = try? JSONDecoder().decode([StreakItem].self, from: Data(raw.utf8)),
              !items.isEmpty, cache.accountScope == account, cache.chatModel.web === web else { return false }
        let found = Dictionary(items.map { ($0.id, DYConversationStreak(text: $0.text, icon: DYChatImageCache.originalURL($0.icon))) },
                               uniquingKeysWith: { a, _ in a })
        var rows = cache.snapshot.conversations
        var changed = 0
        // 正开着的聊天以标题栏为准（DouyinMessages 每秒读一次），两边不抢着写
        let open = cache.selectedChat?.id
        for i in rows.indices {
            guard rows[i].id != open, let streak = found[rows[i].id], rows[i].streak != streak else { continue }
            rows[i].streak = streak
            changed += 1
        }
        guard changed > 0 else { return false }
        cache.snapshot.conversations = rows
        cache.save()
        DYLiveModel.log("DDSTREAK list found=\(found.count) changed=\(changed)")
        return true
    }

    static let streaksJS = #"""
    (() => {
      const convOf = e => {
        const k = Object.keys(e).find(k => k.startsWith('__reactFiber'));
        let f = k ? e[k] : null;
        for (let i = 0; f && i < 6; i++, f = f.return) if (f.memoizedProps?.conversation) return f.memoizedProps.conversation;
        return null;
      };
      return JSON.stringify([...document.querySelectorAll('[data-e2e="conversation-item"]')].flatMap(e => {
        const flame = e.querySelector('[class*="commonStreakstreakContainer"]');
        const id = flame ? convOf(e)?.id : null;
        if (typeof id !== 'string' || !id) return [];
        return [{id: 'conversation:' + id, text: flame.textContent.trim(), icon: flame.querySelector('img')?.src || null}];
      }));
    })()
    """#
}

/// 信息板块后台预热：刷视频时就把私信网页挂起来、列表读好。
/// 只在 App 前台、且消息页没打开时工作；进后台立刻停，不白耗电。
@MainActor
final class DYChatPrewarm {
    static let shared = DYChatPrewarm()
    private var lastRead = Date.distantPast
    private var lastPrepare = Date.distantPast
    private var lastLog = Date.distantPast
    private var reads = 0
    private var rows = 0
    /// 列表刷新间隔：够新鲜又不烧 CPU（网页自身也在走增量，这里只是兜一层）
    private let interval: TimeInterval = 5

    func tick(web: WKWebView?, messagesVisible: Bool) async {
        guard !messagesVisible else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        let now = Date()
        if now.timeIntervalSince(lastPrepare) > 30 {
            lastPrepare = now
            await DYMessageCache.shared.prepare()
        }
        let cache = DYMessageCache.shared
        guard cache.hasSession, !cache.accountScope.isEmpty else { return }
        guard now.timeIntervalSince(lastRead) >= (DYNativeChat.enabled ? 20 : interval) else { return }
        let out: DYConversationSync.Outcome
        let t0 = Date()
        if DYNativeChat.enabled, let bridge = DouyinBridge.primary {
            lastRead = now
            out = await DYNativeConversationSync.read(account: cache.accountScope, bridge: bridge, minInterval: 15)
            if let web { await DYConversationSync.readStreaks(web: web, account: cache.accountScope) }
        } else {
            guard let web, !web.isLoading else { return }
            lastRead = now
            out = await DYConversationSync.read(web: web, account: cache.accountScope)
        }
        reads += 1
        rows = out.rows.count
        if now.timeIntervalSince(lastLog) > 60 {
            lastLog = now
            DYLiveModel.log("DDMSGPREWARM reads=\(reads) rows=\(rows) last_ms=\(Int(Date().timeIntervalSince(t0) * 1000)) changed=\(out.changed)")
        }
    }
}
