// 搜索、我的、关注、弹幕和评论的接口（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 接口

extension DouyinBridge {
    /// 列表通用：喜欢 / 收藏 / 历史 / 稍后再看 / 关注 / 搜索，统一回 (items, cursor, hasMore)
    private func list(_ js: String, _ args: [String: Any]) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        let d: Data
        if js == Self.searchJS {
            let key = "video|\(args["kw"] ?? "")|\(args["cursor"] ?? "")"
            d = try await DYSearchGate.fetch(key: key) { [self] in try await self.call(js, args: args) }
        } else {
            d = try await call(js, args: args)
        }
        let p = try JSONDecoder().decode(DYListPage.self, from: d)
        if p.code == 8 || p.code == 2483 || (p.msg ?? "").contains("未登录") || (p.msg ?? "").contains("请先登录") {
            throw DYError.bad(js == Self.searchJS ? DYSearchGate.loginRequiredMessage : "抖音未登录：请在「我的」中登录后重试")
        }
        if js == Self.searchJS, p.status < 0 {
            throw DYError.bad(p.status == -2 || p.status == -3 ? "搜索请求超时，请稍后重试" : "搜索连接失败，请稍后重试")
        }
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        if js == Self.searchJS, let m = p.msg, m.hasPrefix("DIAG ") { DYLiveModel.log("DDSEARCH tab=video empty \(m)") }
        if js == Self.searchJS, let code = p.code, code != 0 {
            let message = p.msg.flatMap { $0.isEmpty ? nil : $0 } ?? "搜索暂不可用（\(code)）"
            throw DYError.bad(message)
        }
        return (p.items, p.cursor, p.hasMore)
    }

    func selfSecUid() async throws -> String {
        if let s = selfSecCache { return s }
        let u = try await selfProfile()
        selfSecCache = u.secUid
        return u.secUid
    }

    func selfProfile() async throws -> DYUser {
        let d = try await call(Self.selfJS, args: [:])
        let r = try JSONDecoder().decode(DYUserResp.self, from: d)
        if let u = r.user, !u.secUid.isEmpty { return u }
        // 只有抖音明确回了「未登录」才说未登录：以前超时 / 断网 / 403 / 风控空包也报「抖音未登录」
        // 「我的」据此自动弹登录页、评论恢复页判成登录作废——隔天冷启动网络一慢，用户就以为每天都被退出了
        if r.status < 0 { throw DYError.bad("读取账号资料超时或网络不通，请稍后重试") }
        guard r.status == 200 else { throw DYError.blocked("HTTP \(r.status)") }
        // 真未登录时抖音回 status_code 8 /「用户未登录」；既没错误码也没提示 = 被拦 / 空包，不是未登录
        if let m = r.msg, !m.isEmpty { throw DYError.bad(m) }
        if r.code == 8 { throw DYError.bad("抖音未登录") }
        throw DYError.blocked(r.code.map { "资料接口 code=\($0)" } ?? "资料接口返回为空")
    }

    func userProfile(_ sec: String) async throws -> DYUser {
        let d = try await call(Self.otherJS, args: ["sec": sec])
        let r = try JSONDecoder().decode(DYUserResp.self, from: d)
        guard let u = r.user else { throw DYError.bad(r.msg ?? "读取作者信息失败") }
        return u
    }

    func myList(_ kind: DYListKind, cursor: String) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        switch kind {
        case .post:
            let sec = try await selfSecUid()
            // 私密作品在接口里被筛掉后，一页可能空了：接着往后拉（最多 5 页），免得列表以为到底了停在半路
            var cur = cursor
            for _ in 0..<5 {
                let r = try await list(Self.postJS, ["sec": sec, "cursor": cur])
                if !r.items.isEmpty || !r.hasMore || r.cursor == cur { return r }
                cur = r.cursor
            }
            return try await list(Self.postJS, ["sec": sec, "cursor": cur])
        case .secret:
            _ = try await selfSecUid()   // 没登录先报未登录
            return try await list(Self.privateJS, ["cursor": cursor])
        case .like:
            let sec = try await selfSecUid()
            return try await list(Self.likeJS, ["sec": sec, "cursor": cursor])
        case .collect: return try await list(Self.collectJS, ["cursor": cursor])
        case .history: return try await list(Self.historyJS, ["cursor": cursor])
        case .later: return try await list(Self.laterJS, ["cursor": cursor])
        }
    }

    func followFeed(cursor: String) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        // 未登录时抖音的关注流接口不报错，会塞推荐内容（游客兜底）。
        // 只查本地 cookie 的 sessionid：以前先打一次 selfProfile，关注页首屏白等 0.3~1 秒。
        if cursor == "0" {
            let logged = await DYLoginState.hasSession()
            if !logged { throw DYError.bad("抖音未登录：请在「我的」中登录后重试") }
        }
        let r = try await list(Self.followJS, ["cursor": cursor])
        #if DEBUG
        if cursor == "0" {
            let me = try? await selfProfile()
            let who = me.map { "\($0.name)(关注\($0.following)/粉丝\($0.followers))" } ?? "未登录"
            let names = r.items.prefix(6).map { "\($0.author.name)[f\($0.author.follow ?? -1)]" }.joined(separator: " | ")
            DYLiveModel.log("DDFOLLOW me=\(who) n=\(r.items.count) more=\(r.hasMore) cur=\(r.cursor) first=\(names)")
        }
        #endif
        return r
    }

    /// 评论表情列表（抖音官方表情包，214 个；displayName 形如 [微笑]，发送时就发这个文本）
    func emojiList() async -> [DYEmoji] {
        guard let d = try? await call(Self.emojiJS, args: [:], attempts: 2),
              let r = try? JSONDecoder().decode(DYEmojiResp.self, from: d) else { return [] }
        let items = r.items.filter { !$0.displayName.isEmpty }
        #if DEBUG
        DYLiveModel.log("DDEMOJI status=\(r.status) n=\(items.count) hasUrl=\(items.filter { $0.url != nil }.count)")
        #endif
        return items
    }

    /// @ 面板的人：抖音评论 @ 的专用接口 familiar/atlist（返回「朋友」：互关/最近互动）
    func followingUsers(cursor: String = "0") async throws -> (items: [DYFriend], cursor: String, hasMore: Bool) {
        let d = try await call(Self.atListJS, args: ["cursor": cursor], attempts: 2)
        let p = try JSONDecoder().decode(DYFriendPage.self, from: d)
        // 发布包也记：换号后朋友头像排一直空，要看接口到底回了什么
        DYLiveModel.log("DDFOLLOWING status=\(p.status) n=\(p.items.count) more=\(p.hasMore)")
        if p.status != 200 { throw DYError.blocked("HTTP \(p.status)") }
        return (p.items, p.cursor, p.hasMore)
    }

    /// 视频分类搜索：在隐藏网页里跑（DYNativeJS.isPageOnly），按 cursor 翻页
    func search(_ kw: String, offset: String) async throws -> (items: [DYAweme], cursor: String, hasMore: Bool) {
        let r = try await list(Self.searchJS, ["kw": kw, "cursor": offset])
        DYLiveModel.log("DDSEARCH tab=video off=\(offset.split(separator: "|").first ?? "") sid=\(offset.contains("|") ? 1 : 0) n=\(r.items.count) more=\(r.hasMore)")
        return r
    }

    /// 抖音热搜
    func hotSearch() async -> [DYHot] {
        guard let d = try? await call(Self.hotJS, args: [:], attempts: 1) else { return [] }
        return (try? JSONDecoder().decode([DYHot].self, from: d)) ?? []
    }

    func suggest(_ kw: String) async -> [DYSug] {
        guard let d = try? await call(Self.sugJS, args: ["kw": kw], attempts: 1),
              let r = try? JSONDecoder().decode(DYSugResp.self, from: d) else { return [] }
        return r.items
    }

    func danmaku(_ id: String, durationMs: Int) async throws -> [DYDanmaku] {
        let d = try await call(Self.danmakuJS, args: ["id": id, "dur": String(max(durationMs, 15000))], attempts: 1)
        let r = try JSONDecoder().decode(DYDanmakuPage.self, from: d)
        return r.items.sorted { $0.offset < $1.offset }
    }

    /// 指定时间窗拉弹幕（毫秒）。
    func danmakuWindow(_ id: String, startMs: Int, endMs: Int, durationMs: Int) async throws -> [DYDanmaku] {
        let d = try await call(Self.danmakuWindowJS,
                               args: ["id": id, "from": String(startMs), "to": String(endMs), "dur": String(durationMs)],
                               attempts: 1)
        let r = try JSONDecoder().decode(DYDanmakuPage.self, from: d)
        return r.items.sorted { $0.offset < $1.offset }
    }

    /// 弹幕分窗拉取：接口单次请求只返回约 30 秒（实测传更长会被截断）。
    /// 所以按 30 秒一窗、并根据「上一次实际返回的最后一条时间」继续，保证时间轴连续覆盖，
    /// 不会出现「每 60 秒只补前 30 秒」那种一段一段的空档。
    func danmakuStream(_ id: String, durationMs: Int) -> AsyncStream<[DYDanmaku]> {
        AsyncStream { continuation in
            let task = Task {
                let total = max(durationMs, 15_000)
                let windowMs = 30_000
                var seen = Set<String>()
                var startMs = 0
                var rounds = 0
                while startMs < total, rounds < 40 {
                    if Task.isCancelled { break }
                    let endMs = min(startMs + windowMs, total)
                    do {
                        let chunk = try await self.danmakuWindow(id, startMs: startMs, endMs: endMs, durationMs: total)
                        let fresh = chunk.filter { seen.insert($0.id).inserted }
                        if !fresh.isEmpty { continuation.yield(fresh) }
                        if chunk.isEmpty {
                            startMs = endMs                                  // 整段没弹幕，直接跳到下一段
                        } else {
                            let maxMs = Int((chunk.map(\.offset).max() ?? 0) * 1000)
                            // 从实际覆盖到的地方继续；至少前进 5 秒，避免原地打转
                            startMs = max(startMs + 5_000, min(endMs, maxMs + 500))
                        }
                    } catch {
                        break
                    }
                    rounds += 1
                    // 控制请求节奏：既不给服务端压力，也让后面的段落在观看过程中陆续补齐
                    try? await Task.sleep(nanoseconds: 600_000_000)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func fetchReplies(_ id: String, commentID: String, cursor: Int) async throws -> (items: [DYComment], cursor: Int, hasMore: Bool) {
        if DYNative.enabled, let p = await DYNative.replies(id, commentID: commentID, cursor: cursor) { return p }
        if DYNative.nativeOnly { throw DYError.bad("原生接口失败：回复") }
        let d = try await call(Self.replyJS, args: ["id": id, "cid": commentID, "cursor": String(cursor)], attempts: 1)
        let p = try JSONDecoder().decode(DYReplyPage.self, from: d)
        guard p.status == 200 else { throw DYError.blocked(p.msg ?? "HTTP \(p.status)") }
        return (p.items, p.cursor, p.hasMore)
    }

    /// 发评论 / 回复评论（replyID 非空 = 回复那条）
    /// 回复楼中楼：replyID = 一级评论 cid，replyToReplyID = 被回复的那条楼中楼 cid（网页 publishCommentItem 同款）
    /// image：已经传到 ImageX 的评论图片（`uploadCommentImage` 的结果）。带图时正文可以为空；一次一张（网页同款）
    func publishComment(_ awemeID: String, text: String, replyID: String? = nil, replyToReplyID: String? = nil,
                        image: DYImageXUploadResult? = nil, meta: DYCommentMeta? = nil) async throws -> DYComment {
        // enterFrom 留空 = 网页路径按签名页当前地址自己判断；原生路径 referer 是视频页，固定 video_detail
        let meta = meta ?? DYCommentTiming.meta(awemeID, enterFrom: "")
        let args: [String: Any] = ["id": awemeID, "text": text, "reply": replyID ?? "0", "replyTo": replyToReplyID ?? "0",
                                   "imgUri": image?.uri ?? "", "imgW": String(image?.width ?? 0),
                                   "imgH": String(image?.height ?? 0), "imgFmt": image?.format ?? "",
                                   "sendCell": String(meta.sendCellMS), "videoCell": String(meta.videoCellMS),
                                   "enterFrom": meta.enterFrom]
        DYLiveModel.log("DDSEND comment meta send=\(meta.sendCellMS) video=\(meta.videoCellMS) from=\(meta.enterFrom)")
        let operationID = UUID().uuidString
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=prepare")
        // 原生直发（纯文字/回复）：自己签 a_bogus + 登录票据，不等签名页 SDK。
        // 只有「确定没发出去」才回落网页；明确拒绝、结果不明都不再发第二次。
        // 网页登录的会话不直发：App 自签直发评论连续第 4 条必被 403 并作废登录，评论只走签名页
        if image == nil, DYNative.enabled, DYNative.writeEnabled {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=native-start session=\(DYNativeTicket.hasTicket ? "native-login" : "web-login")")
            let identity = try? await selfProfile()
            let t0 = Date().timeIntervalSince1970
            switch await DYNative.publishComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                 meta: meta, ticketWeb: web, op: operationID) {
            case .sent(let c):
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=acknowledged via=native")
                return c
            case .rejected(let code, let msg):
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=rejected via=native code=\(code)")
                if code == 8 { throw DYLoginExpired() }
                throw DYError.bad(msg?.isEmpty == false ? msg! : "评论被拒绝（\(code)），草稿已保留")
            case .unknown:
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=reconcile via=native")
                if let mine = await Self.firstWithin(Self.reconcileTimeout, { [weak self] in
                    await self?.findMySentComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                  imageSentAt: t0, identity: identity, hasImage: false)
                }) {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=verified via=native")
                    return mine
                }
                throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
            case .needsVerify(let decision):
                // 抖音风控要求身份验证（短时间评论多了常见）。先回查确认确实没收下，再弹官方验证，通过后原生再发一次
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-required via=native")
                if let mine = await Self.firstWithin(Self.reconcileTimeout, { [weak self] in
                    await self?.findMySentComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                  imageSentAt: t0, identity: identity, hasImage: false)
                }) {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=verified via=native")
                    return mine
                }
                switch await DYPassportVerify.run(decision: decision) {
                case .passed:
                    if DYNativeTicket.hasTicket { await DYCookieJar.shared.pullFromWebKit(tag: "comment") }
                    switch await DYNative.publishComment(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                         meta: meta, ticketWeb: web, op: operationID) {
                    case .sent(let c):
                        DYLiveModel.log("DDSEND comment op=\(operationID) phase=acknowledged via=native-after-verify")
                        return c
                    case .rejected(let code, let msg):
                        if code == 8 { throw DYLoginExpired() }
                        throw DYError.bad(msg?.isEmpty == false ? msg! : "评论被拒绝（\(code)），草稿已保留")
                    case .needsVerify:
                        DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-again via=native")
                        throw DYError.bad("验证通过了，但抖音仍要求验证，这条没发出去；草稿已保留，稍后再试")
                    case .unknown, .notSent:
                        throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
                    }
                case .cancelled:
                    throw DYError.bad("已取消身份验证，这条没发出去；草稿已保留")
                case .failed(let why):
                    throw DYError.bad("身份验证没完成（\(why)），这条没发出去；草稿已保留")
                }
            case .notSent(let why):
                if DYNative.nativeOnly {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=native-not-sent native-only")
                    throw DYError.bad("原生发评论没发出（\(why)），草稿已保留")
                }
                DYLiveModel.log("DDSEND comment op=\(operationID) phase=native-fallback-web")
            }
        }
        guard await ensureWriteReady() else {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=not-ready")
            throw DYError.bad("评论签名页尚未就绪，未发送；草稿已保留")
        }
        // 在写入前获取本次身份；无法获取时可发一次，但不能把列表里的其他评论当作确认。
        let identity = try? await selfProfile()
        do {
            return try await publishViaAPI(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                           image: image, args: args, identity: identity, operationID: operationID, phase: "submit")
        } catch let v as DYCommentNeedsVerify {
            // 官方网页版同款：抖音要求身份验证 → 弹官方验证 → 通过后把同一条再发一次（只一次，不循环）
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-required")
            switch await DYPassportVerify.run(decision: v.decision) {
            case .passed:
                do {
                    return try await publishViaAPI(awemeID, text: text, replyID: replyID, replyToReplyID: replyToReplyID,
                                                   image: image, args: args, identity: identity, operationID: operationID, phase: "resubmit")
                } catch is DYCommentNeedsVerify {
                    DYLiveModel.log("DDSEND comment op=\(operationID) phase=verify-again")
                    throw DYError.bad("验证通过了，但抖音仍要求验证，这条没发出去；草稿已保留，稍后再试")
                }
            case .cancelled:
                throw DYError.bad("已取消身份验证，这条没发出去；草稿已保留")
            case .failed(let why):
                throw DYError.bad("身份验证没完成（\(why)），这条没发出去；草稿已保留")
            }
        }
    }

    /// 接口方式发一次。抖音要求身份验证且确认没收下时抛 DYCommentNeedsVerify（由上层弹验证后重发一次）。
    private func publishViaAPI(_ awemeID: String, text: String, replyID: String?, replyToReplyID: String?, image: DYImageXUploadResult?,
                               args: [String: Any], identity: DYUser?, operationID: String, phase: String) async throws -> DYComment {
        let sentAt = Date().timeIntervalSince1970
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=\(phase)")
        let d: Data
        do { d = try await call(Self.publishJS, args: args, attempts: 1) }
        catch {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=transport-unknown")
            throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
        }
        guard let r = try? JSONDecoder().decode(DYPublishResp.self, from: d) else {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=decode-unknown")
            throw DYCommentUnconfirmed(message: "回执无法识别，可能已发出；先刷新评论区核对")
        }
        // 服务端文案、正文、账号标识与响应全文不入日志。
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=response status=\(r.status) code=\(r.code.map(String.init) ?? "nil") diag=\(r.diagnostic ?? "-")")
        if r.status == -4 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=not-ready-js")
            throw DYError.bad("评论签名页尚未就绪，未发送；草稿已保留")
        }
        if r.code == 8 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=verification-required")
            throw DYLoginExpired()
        }
        if r.status == 200, r.code == 0, let c = r.comment, Self.isServerCommentID(c.id) {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=acknowledged")
            return c
        }
        // 明确业务拒绝不回查为成功，也不重试写请求。
        if let code = r.code, code != 0 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=rejected")
            throw DYError.bad(r.msg?.isEmpty == false ? r.msg! : "评论被拒绝（\(code)），草稿已保留")
        }
        // 回查有总时限：读接口在风控期间可能被安全 SDK 压住十几秒，界面不能一直转圈。
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=reconcile")
        let started = Date()
        let mine = await Self.firstWithin(Self.reconcileTimeout) { [weak self] in
            await self?.findMySentComment(awemeID, text: text, replyID: replyID,
                                          replyToReplyID: replyToReplyID, imageSentAt: sentAt,
                                          identity: identity, hasImage: image != nil)
        }
        if let mine {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=verified")
            return mine
        }
        let waited = Int(Date().timeIntervalSince(started) * 1000)
        // 空回执 + 要求身份验证，且回查确认评论区里没有这条：确定没收下，交给上层弹验证
        if let decision = r.verify, !decision.isEmpty, r.comment == nil {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=needs-verify waitedMs=\(waited)")
            throw DYCommentNeedsVerify(decision: decision)
        }
        // 403 空响应：签名完整仍被拒，属于抖音对这次写入的拦截（常伴随验证要求），引导去网页版处理，不自动重发
        if r.status == 403 {
            DYLiveModel.log("DDSEND comment op=\(operationID) phase=blocked-403 waitedMs=\(waited)")
            throw DYLoginExpired()
        }
        DYLiveModel.log("DDSEND comment op=\(operationID) phase=unknown waitedMs=\(waited)")
        throw DYCommentUnconfirmed(message: "结果未确认，可能已发出；先刷新评论区核对")
    }

    /// 发送后回查的总时限（秒）。超时按「结果未知」处理，不当成功、不重发。
    static var reconcileTimeout: Double = 8

    /// 在时限内取结果：到点直接返回 nil，后台那次读取自己跑完即丢弃（WebView 里的 JS 调用无法取消）。
    static func firstWithin<T>(_ seconds: Double, _ work: @escaping @MainActor () async -> T?) async -> T? {
        let once = DYOnceFlag()
        return await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            Task { @MainActor in
                let v = await work()
                if !once.done { once.done = true; cont.resume(returning: v) }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                if !once.done { once.done = true; cont.resume(returning: nil) }
            }
        }
    }

    private static func isServerCommentID(_ id: String) -> Bool {
        !id.isEmpty && id != "0" && id.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    /// 仅核对本次身份、本次发送时间、精确正文和目标楼层；证据不足就是未知。
    /// 图片本身无法精确比对，纯图不作列表确认。最多只读本次目标楼层，不跨楼搜索。
    private func findMySentComment(_ awemeID: String, text: String, replyID: String?, replyToReplyID: String?,
                                   imageSentAt sentAt: Double, identity: DYUser?, hasImage: Bool) async -> DYComment? {
        guard !text.isEmpty, let me = identity, !me.secUid.isEmpty || !me.uid.isEmpty else { return nil }
        let parent = replyID.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
        let target = replyToReplyID.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
        let items: [DYComment]
        if let parent {
            guard let page = try? await fetchReplies(awemeID, commentID: parent, cursor: 0) else { return nil }
            items = page.items
        } else {
            guard target == nil, let page = try? await fetchComments(awemeID, cursor: 0) else { return nil }
            items = page.items
        }
        let now = Date().timeIntervalSince1970
        let matches = items.filter { c in
            // 若双方都有同类 ID，任何冲突都拒绝；至少要有一组稳定 ID 相等。
            let secMatches = !me.secUid.isEmpty && c.sec?.isEmpty == false && c.sec == me.secUid
            let uidMatches = !me.uid.isEmpty && c.uid?.isEmpty == false && c.uid == me.uid
            if !me.secUid.isEmpty, let sec = c.sec, !sec.isEmpty, sec != me.secUid { return false }
            if !me.uid.isEmpty, let uid = c.uid, !uid.isEmpty, uid != me.uid { return false }
            // 不给时间向前容差；服务端只有秒级时间而无法排除发送前旧评论时，宁可保持未知。
            guard secMatches || uidMatches, Self.isServerCommentID(c.id), c.text == text,
                  c.time >= sentAt, c.time <= now,
                  !hasImage || !(c.images ?? []).isEmpty else { return false }
            let actualParent = c.parent.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
            let actualTarget = c.replyTo.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
            return actualParent == parent && actualTarget == target
        }
        return matches.count == 1 ? matches.first : nil
    }

    /// 发完回复后核对：在那条一级评论的回复里翻前 3 页找这条 id。nil = 读不到，核对不了。
    func replyIsVisible(_ awemeID: String, thread: String, id: String) async -> Bool? {
        var cursor = 0
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)); cursor = 0 }
            for _ in 0..<3 {
                guard let page = try? await fetchReplies(awemeID, commentID: thread, cursor: cursor) else { return nil }
                if page.items.contains(where: { $0.id == id }) { return true }
                guard page.hasMore, !page.items.isEmpty else { break }
                cursor = page.cursor
            }
        }
        return false
    }

    /// 删除评论（自己发的，或自己作品下的）。只在用户确认之后调用，不重试。
    func deleteComment(_ cid: String) async throws -> DYActionResult {
        await ensureWriteReady()
        let d = try await call(Self.deleteCommentJS, args: ["cid": cid], attempts: 1)
        let r = try JSONDecoder().decode(DYPublishResp.self, from: d)
        DYLiveModel.log("DDSEND comment-delete status=\(r.status) code=\(r.code.map(String.init) ?? "nil") msg=\(r.msg ?? "-")")
        return Self.manageResult(DYManageResp(status: r.status, statusCode: r.code, msg: r.msg))
    }

    /// 发视频弹幕（offset 秒 = 出现在视频的哪个时间点）
    func postDanmaku(_ awemeID: String, text: String, offset: Double) async throws -> String {
        let d = try await call(Self.danmakuPostJS, args: ["id": awemeID, "text": text, "offset": String(Int(max(0, offset) * 1000))], attempts: 1)
        let r = try JSONDecoder().decode(DYPublishResp.self, from: d)
        DYLiveModel.log("DDSEND danmaku status=\(r.status) code=\(r.code ?? -1) msg=\(r.msg ?? "-") id=\(r.danmakuID ?? "-")")
        if r.code == 8 { throw DYError.bad("抖音未登录") }
        guard r.status == 200, (r.code ?? 0) == 0 else {
            throw DYError.bad(r.msg?.isEmpty == false ? r.msg! : "发送失败（HTTP \(r.status) / \(r.code ?? -1)）")
        }
        return r.danmakuID ?? UUID().uuidString
    }

    private static let cmap = #"""
    const cmapImg = o => { const u = o && o.url_list && o.url_list[0]; return u ? { u, w: o.width || 0, h: o.height || 0 } : null; };
    const cmapImages = c => (c.image_list || []).map(x => {
      const m = cmapImg(x.medium_url) || cmapImg(x.thumb_url) || cmapImg(x.crop_url) || cmapImg(x.origin_url);
      const o = cmapImg(x.origin_url) || m;
      return m ? { thumb: m.u, full: o.u, w: o.w || m.w, h: o.h || m.h } : null;
    }).filter(Boolean);
    const cmap = c => c ? ({ id: typeof c.cid === 'string' ? c.cid : Number.isSafeInteger(c.cid) ? String(c.cid) : '', text: c.text || '', name: (c.user && c.user.nickname) || '', sec: (c.user && c.user.sec_uid) || null, avatar: c.user && first(c.user.avatar_thumb),
      digg: c.digg_count || 0, time: c.create_time || Math.floor(Date.now() / 1000), replies: 0, ip: c.ip_label || null,
      images: cmapImages(c) }) : null;
    """#

    // 网页版同款：params 放 app_name/enter_from，body 放 aweme_id/text（安全 SDK 会自动补签名头）
    #if DEBUG
    static var capturePublishJS: String { publishJS }
    #endif
    static let publishJS = cmap + #"""
    // 网页版写接口带这几个身份参数（只在 cookie 里）：msToken / webid / verifyFp(=fp=s_v_web_id)
    const ck = n => { const c = (typeof document !== 'undefined' && document.cookie) || ''; const m = c.match(new RegExp('(?:^|;\\s*)' + n + '=([^;]*)')); return m ? decodeURIComponent(m[1]) : ''; };
    const fp = ck('s_v_web_id') || ck('verifyFp');
    const ident = { msToken: ck('msToken'), webid: ck('webid'), verifyFp: fp, fp: fp };
    const haveIdent = Object.keys(ident).filter(k => ident[k]).join(',');
    // 来源页跟 referer 一致：推荐页 recommend，其余（视频页等）video_detail
    const loc = typeof location !== 'undefined' ? location : null;
    const autoFrom = (loc && loc.pathname === '/' && /recommend=1/.test(loc.search)) ? 'recommend' : 'video_detail';
    const from = (typeof enterFrom !== 'undefined' && typeof enterFrom === 'string' && enterFrom) ? enterFrom : autoFrom;
    const P = q(Object.assign({ app_name: 'aweme', enter_from: from, previous_page: from }, ident));
    // 字段与顺序照官方网页客户端：两个耗时报真实毫秒，粘贴标记与排序标记每条都带
    const body = new URLSearchParams({ aweme_id: id, comment_send_celltime: String((typeof sendCell !== 'undefined' && sendCell) || '0'),
                                       comment_video_celltime: String((typeof videoCell !== 'undefined' && videoCell) || '0'),
                                       one_level_comment_rank: '-1', paste_edit_method: 'non_paste', text: text, text_extra: '[]' });
    if (reply && reply !== '0') { body.set('reply_id', reply); body.set('reply_to_reply_id', (replyTo && replyTo !== '0') ? replyTo : '0'); }
    // 带图：网页评论框传完图后往 body 里多放这几个字段；不带图时请求形状不变
    const hasImage = typeof imgUri === 'string' && imgUri !== '';
    if (hasImage) {
      body.set('image_uri_list', imgUri); body.set('image_widths', imgW); body.set('image_heights', imgH); body.set('image_formats', imgFmt);
    }
    // 等安全 SDK 挂钩完成再发；x-secsdk-csrf-token: DOWNGRADE 是网页版写接口的 CSRF 降档标记
    const sdk = typeof sdkReady === 'function' ? await sdkReady(6000) : false;
    if (!sdk) return JSON.stringify({ status: -4, code: null, msg: '评论签名页尚未就绪，未发送；草稿已保留', comment: null, danmakuID: null, diagnostic: 'sdk=false phase=not-ready' });
    const r = await req('POST', '/aweme/v1/web/comment/publish?' + P, body.toString(), { 'x-secsdk-csrf-token': 'DOWNGRADE' });
    const raw = r.t || '', parsed = parse(raw), d = parsed || {};
    const kind = !raw.trim() ? 'empty' : parsed !== null ? 'json' : /^\s*</.test(raw) ? 'html' : 'other';
    // 只记录形状，不记录响应正文、评论内容、cookie 或 token；写操作不自动重试。
    const keys = Object.keys(d).filter(k => /^[a-zA-Z_]+$/.test(k)).slice(0, 12).join(',');
    const signed = /a_bogus=/.test(r.u || '');
    const hooked = (f) => { try { return !/native code/.test(f().toString()); } catch (e) { return 'na'; } };
    const diagnostic = 'kind=' + kind + ' chars=' + raw.length + ' keys=' + keys + ' ident=' + (haveIdent || 'none')
      + ' sdk=' + sdk + ' signed=' + signed + ' img=' + hasImage + ' imgBack=' + ((d.comment && d.comment.image_list) || []).length
      // 只记 id：请求挂在哪条下面、抖音实际挂到哪条下面、评论状态（判断「发出了却看不到」）
      + ' req=' + (typeof reply === 'string' && reply ? reply : '0') + '/' + (typeof replyTo === 'string' && replyTo ? replyTo : '0')
      + ' got=' + (d.comment ? String(d.comment.reply_id ?? '-') + '/' + String(d.comment.reply_to_reply_id ?? '-') + ' st=' + String(d.comment.status ?? '-') : '-')
      // 只记验证相关响应头「有没有」，不记值（官方网页版靠它们弹滑块/短信验证后重发）
      + (() => { const h = String(r.h || '').toLowerCase(); const f = n => h.includes('\n' + n + ':') ? 1 : 0;
          return ' vp=' + f('x-tt-verify-passport-decision') + ' bt=' + f('bdturing-verify') + ' vc=' + f('x-vc-bdturing-parameters')
            + ' tg=' + f('bd-ticket-guard-result') + ' shark=' + ((d.data && d.data.shark_decision_conf) ? 1 : 0)
            + ' tgr=' + (() => { const m = h.match(/\nbd-ticket-guard-result:\s*([^\r\n]*)/); if (!m) return '-'; const v = m[1].trim(); return /^-?\d{1,6}$/.test(v) ? v : 'x'; })(); })()
      + ' xhrHooked=' + hooked(() => XMLHttpRequest.prototype.send)
      + ' fetchHooked=' + hooked(() => window.fetch);
    const fallback = kind === 'empty' ? '抖音返回空响应，未能确认评论是否发送，请勿连续重发'
      : kind === 'html' ? '抖音返回了网页而非评论结果，请在网页版查看是否有验证提示'
      : '未收到有效的评论确认结果，请勿连续重发';
    const msg = d.status_msg || ((!d.comment || d.status_code !== 0 || r.s !== 200) ? fallback : null);
    // 抖音要求身份验证时把头的原值交回 App（只在内存里转给官方验证组件，不进日志）
    const vm = String(r.h || '').match(/\nx-tt-verify-passport-decision:\s*([^\r\n]*)/i);
    const verify = !d.comment && vm && vm[1].trim() ? vm[1].trim() : null;
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg, comment: cmap(d.comment), danmakuID: null, diagnostic, verify });
    """#

    static let deleteCommentJS = #"""
    if (typeof sdkReady === 'function') await sdkReady(6000);
    const r = await req('POST', '/aweme/v1/web/comment/delete?' + q({ cid: cid, channel_id: '0', app_name: 'aweme' }), '');
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: d.status_msg || null, comment: null, danmakuID: null });
    """#

    static let danmakuPostJS = #"""
    if (typeof sdkReady === 'function') await sdkReady(6000);
    const r = await req('POST', '/aweme/v1/web/danmaku/post_v2/?' + q({ item_id: id, offset_time: offset, text: text, user_id: '', enter_from: 'video_detail', previous_page: 'video_detail' }), '');
    const d = parse(r.t) || {};
    const dm = d.danmaku || d.data || {};
    return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: d.status_msg || (r.s === 200 ? null : (r.t || '').slice(0, 80)), comment: null,
      danmakuID: dm.danmaku_id ? String(dm.danmaku_id) : (d.danmaku_id ? String(d.danmaku_id) : null) });
    """#

    // MARK: JS（requestJS 里有 req / base / parse / first / q / mapA）

    private static let listTail = #"""
    const pack = (r, d, arr, cur, more) => JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: d.status_msg || (r.s === 200 ? null : (r.t || '').slice(0, 80)),
      items: (arr || []).filter(a => a && (a.video || a.images) && !a.is_ads).map(mapA), cursor: String(cur ?? 0), hasMore: !!more });
    """#

    private static let userMap = #"""
    const coverOf = raw => {
      if (!raw) return null;
      const item = Array.isArray(raw) ? raw[0] : raw;
      return first(item);
    };
    const umap = u => u ? ({ name: u.nickname || '', avatar: first(u.avatar_larger) || first(u.avatar_thumb), signature: u.signature || '',
      secUid: u.sec_uid || '', uid: u.uid ? String(u.uid) : '', followers: u.follower_count || u.mplatform_followers_count || 0, following: u.following_count || 0,
      likes: u.total_favorited || 0, works: u.aweme_count || 0, ip: u.ip_location || null,
      cover: coverOf(u.cover_url) || coverOf(u.white_cover_url) }) : null;
    """#

    static let selfJS = userMap + #"""
    const r = await req('GET', '/aweme/v1/web/user/profile/self/?' + q({ publish_video_strategy_type: '2', source: 'channel_pc_web', personal_center_strategy: '1' }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, user: umap(d.user), msg: d.status_msg || null, code: typeof d.status_code === 'number' ? d.status_code : null });
    """#

    static let otherJS = userMap + #"""
    const r = await req('GET', '/aweme/v1/web/user/profile/other/?' + q({ sec_user_id: sec, publish_video_strategy_type: '2', personal_center_strategy: '1' }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, user: umap(d.user), msg: d.status_msg || null });
    """#

    static let postJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/aweme/post/?' + qPost({ sec_user_id: sec, max_cursor: cursor, locate_query: 'false', show_live_replay_strategy: '1', need_time_list: '1', time_list_query: '0', whale_cut_token: '', cut_version: '1', count: '18' }));
    const d = parse(r.t) || {};
    // 自己的作品：origin_cover 是全黑占位图，改用 cover
    (d.aweme_list || []).forEach(a => { if (a) a.__ddSelfList = true; });
    // 私密作品单独在「私密作品」栏，这里不再混着显示。
    // status.private_status：0 公开 / 1 私密 / 2 好友可见（网页版枚举）；好友可见仍留在「作品」
    const list = (d.aweme_list || []).filter(a => !(a && a.status && Number(a.status.private_status) === 1));
    return pack(r, d, list, d.max_cursor, d.has_more);
    """#

    /// 私密作品（网页版「私密作品」栏同一接口；只有自己能看）
    static let privateJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/private/aweme/?' + qPost({ max_cursor: cursor, min_cursor: '0', count: '18' }));
    const d = parse(r.t) || {};
    (d.aweme_list || []).forEach(a => { if (a) a.__ddSelfList = true; });
    return pack(r, d, d.aweme_list, d.max_cursor, d.has_more);
    """#

    static let likeJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/aweme/favorite/?' + q({ sec_user_id: sec, max_cursor: cursor, min_cursor: '0', count: '18', cut_version: '1' }));
    const d = parse(r.t) || {};
    return pack(r, d, d.aweme_list, d.max_cursor, d.has_more);
    """#

    static let collectJS = listTail + #"""
    const r = await req('POST', '/aweme/v1/web/aweme/listcollection/?' + q({ cursor: cursor, count: '18' }), 'count=18&cursor=' + cursor);
    const d = parse(r.t) || {};
    return pack(r, d, d.aweme_list, d.cursor, d.has_more);
    """#

    static let historyJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/history/read/?' + q({ max_cursor: cursor, count: '20' }));
    const d = parse(r.t) || {};
    return pack(r, d, d.aweme_list, d.max_cursor, d.has_more);
    """#

    static let laterJS = listTail + #"""
    const r = await req('GET', '/aweme/v1/web/watchlater/list/?' + q({ cursor: cursor, count: '20', offset: cursor }));
    const d = parse(r.t) || {};
    const arr = (d.items || []).map(x => x && (x.aweme || x.aweme_info || x)).filter(Boolean);
    return pack(r, d, arr, (d.offset ?? 0), d.has_more);
    """#

    static let followJS = listTail + #"""
    if (typeof sdkReady === 'function') await sdkReady(6000);
    const r = await req('GET', '/aweme/v1/web/follow/feed/?' + q({ cursor: cursor, level: '1', count: '20', pull_type: cursor === '0' ? '0' : '2' }));
    const d = parse(r.t) || {};
    const arr = (d.data || []).map(x => x && (x.aweme || x.aweme_info)).filter(Boolean);
    return pack(r, d, arr, d.cursor, d.has_more);
    """#

    static let emojiJS = #"""
    const r = await req('GET', '/aweme/v1/web/emoji/list/?' + q({}));
    const d = parse(r.t) || {};
    const arr = (d.emoji_list || []).filter(e => e && e.display_name && !e.hide)
      .map(e => ({ displayName: e.display_name, url: ((e.emoji_url || {}).url_list || [])[0] || null }));
    return JSON.stringify({ status: r.s, items: arr });
    """#

    static let atListJS = #"""
    const r = await req('GET', '/aweme/v1/web/familiar/atlist/?' + q({ count: '20', cursor: cursor, scene: 'comment' }));
    const d = parse(r.t) || {};
    const arr = (d.user_list || []).filter(u => u).map(u => ({
      name: u.nickname || '',
      avatar: first(u.avatar_thumb) || first(u.avatar_168x168) || first(u.avatar_300x300),
      secUid: u.sec_uid || ''
    }));
    return JSON.stringify({ status: r.s, items: arr, cursor: String(d.cursor || 0), hasMore: !!d.has_more });
    """#

    static let searchJS = listTail + #"""
    // 游标「offset|search_id」：第二页起带第一页的 search_id（同网页版翻页），否则抖音回 verify_check
    const [off, sid] = String(cursor || '0').split('|');
    const r = await req('GET', '/aweme/v1/web/search/item/?' + q(Object.assign({ search_channel: 'aweme_video_web', keyword: kw, search_source: 'normal_search',
      query_correct_type: '1', is_filter_search: '0', from_group_id: '', offset: off, count: off === '0' ? '20' : '10',
      need_filter_settings: off === '0' ? '1' : '0', list_type: 'single' }, sid ? { search_id: sid } : {})));
    const d = parse(r.t) || {};
    const arr = (d.data || []).map(x => x && (x.aweme_info || x.aweme)).filter(Boolean);
    const nilT = (d.search_nil_info && (d.search_nil_info.search_nil_type || d.search_nil_info.search_nil_item)) || '';
    if (!arr.length) return JSON.stringify({ status: r.s, code: d.status_code ?? null, msg: 'DIAG nil=' + (nilT || '-') + ' len=' + (r.t || '').length + ' keys=' + Object.keys(d).slice(0, 10).join('|'), items: [], cursor: String(cursor), hasMore: false });
    return pack(r, d, arr, String(d.cursor ?? 0) + '|' + (sid || (d.log_pb && d.log_pb.impr_id) || (d.extra && d.extra.logid) || ''), d.has_more);
    """#

    static let hotJS = #"""
    const r = await req('GET', '/aweme/v1/web/hot/search/list/?' + q({ detail_list: '1', source: '6', board_type: '0', board_sub_type: '' }));
    const d = parse(r.t) || {};
    const wl = ((d.data || {}).word_list) || [];
    return JSON.stringify(wl.filter(w => w && w.word).map(w => ({ word: w.word, hot: w.hot_value || 0, pos: w.position ?? null })));
    """#

    static let sugJS = #"""
    const r = await req('GET', '/aweme/v1/web/search/sug/?' + q({ keyword: kw, source: 'aweme_video_web', from_group_id: '' }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, items: (d.sug_list || []).map(s => ({ word: s.content || '' })).filter(s => s.word) });
    """#

    static let danmakuJS = #"""
    const r = await req('GET', '/aweme/v1/web/danmaku/get_v2/?' + q({ app_name: 'aweme', format: 'json', group_id: id, item_id: id, start_time: '0', end_time: dur, duration: dur }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, items: (d.danmaku_list || []).filter(x => x && x.text).map(x => ({ id: String(x.danmaku_id), text: x.text, offset: (x.offset_time || 0) / 1000 })) });
    """#

    /// 诊断用：同一接口，显式指定 start_time/end_time 窗口
    static let danmakuWindowJS = #"""
    const r = await req('GET', '/aweme/v1/web/danmaku/get_v2/?' + q({ app_name: 'aweme', format: 'json', group_id: id, item_id: id, start_time: from, end_time: to, duration: dur }));
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, items: (d.danmaku_list || []).filter(x => x && x.text).map(x => ({ id: String(x.danmaku_id), text: x.text, offset: (x.offset_time || 0) / 1000 })) });
    """#

    static let replyJS = #"""
    let r = await req('GET', '/aweme/v2/web/comment/list/reply/?' + q({ item_id: id, comment_id: cid, cut_version: '1', cursor: cursor, count: '10', item_type: '0' }));
    let d = parse(r.t);
    if (!d || !Array.isArray(d.comments)) {
      r = await req('GET', '/aweme/v1/web/comment/list/reply/?' + q({ item_id: id, comment_id: cid, cut_version: '1', cursor: cursor, count: '10', item_type: '0' }));
      d = parse(r.t);
    }
    if (!d) {
      r = await req('GET', '/aweme/v1/web/comment/list/reply/?' + q({ item_id: id, comment_id: cid, cursor: cursor, count: '10', item_type: '0', whale_cut_token: '', cut_version: '1', rcFT: '' }));
      d = parse(r.t);
    }
    if (!d) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [], cursor: 0, hasMore: false, msg: '抖音没返回回复（网页接口受限）' });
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
    const items = (d.comments || []).map(c => ({
      id: ddCommentID(c), text: c.text || '', name: (c.user && c.user.nickname) || '', sec: (c.user && c.user.sec_uid) || null, avatar: c.user && first(c.user.avatar_thumb),
      digg: c.digg_count || 0, time: c.create_time || 0, replies: 0, ip: c.ip_label || null,
      images: ddImages(c), sticker: ddSticker(c),
      uid: ddStableID(c.user && c.user.uid),
      parent: ddStableID(c.reply_id),
      replyTo: ddStableID(c.reply_to_reply_id),
      replyToName: c.reply_to_username || null }));
    return JSON.stringify({ status: r.s, items, cursor: d.cursor || 0, hasMore: !!d.has_more, msg: null });
    """#
}
