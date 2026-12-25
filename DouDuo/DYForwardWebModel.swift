// 转发用的官网分享网页（登录敏感，发送只能由人点网页自己的按钮）（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

/// 由官网已加载的分享组件处理选人、登录、签名与视频卡片协议；不拼造私信请求。
@MainActor final class DYForwardWebModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let cachedNative = DYForwardWebModel(nativeOnly: true)
    @Published private(set) var accountScope = ""
    @Published var message = "正在打开抖音官方分享面板…"
    @Published var loading = true
    @Published var fullPage = false
    @Published var contacts: [DYForwardContact] = []
    @Published var loginRequired = false
    @Published private(set) var unconfirmedShares = Set<String>()
    /// 选中的人能不能发（见 DYForwardTapSend）
    @Published private(set) var aim = Aim.idle
    private var aimed: DYForwardContact?
    private var aimSession = ""
    private var aimTask: Task<Void, Never>?
    private var aimStartedAt = Date()
    private var shareItem: DYAweme?
    private var shareNote = ""
    /// 人已经点了网页按钮、还在等抖音结果的那一条。同时只有一条
    struct Pick {
        let id = UUID()
        let contact: DYForwardContact
        let item: DYAweme
        let note: String
        let session: String
        let scope: String
    }
    @Published private(set) var pick: Pick?
    /// 视频没发成（或没确认）时，捎的话留到下次打开同一条作品的卡片
    private(set) var keptNote: (work: String, text: String)?
    /// 点到网页按钮后收起卡片
    var onTapped: (() -> Void)?
    private var baseRequested = false
    private var switching: Task<Void, Never>?
    let nativeOnly: Bool
    let layoutFixture: Bool
    var expectedID = ""
    weak var web: WKWebView?
    var retainedWeb: WKWebView?
    private var readyForSend = false
    private var bridgeFailed = false
    private var navigationGeneration = UUID()
    private var lastRemoteRefresh: Date?
    private var opening: Task<Void, Never>?
    /// 转发面板正开着：后台预热不许换页（会把正在用的朋友列表换掉）
    var presented = false
    /// 不用时网页停在这里（主窗口里一个看不见的 1×1 小格子）：不在窗口里的 WKWebView 脚本会被限速、名单会被清空
    private static let parking: UIView = {
        let v = UIView(frame: CGRect(x: -4, y: -4, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        v.alpha = 0.01
        return v
    }()
    static func park(_ web: WKWebView) {
        guard let window = web.window ?? keyWindow() else { return }
        if parking.superview !== window { window.addSubview(parking) }
        guard web.superview !== parking else { return }
        web.isUserInteractionEnabled = false
        // 直接换父视图，中间不经过「没有窗口」的状态
        parking.addSubview(web)
        web.frame = CGRect(x: 0, y: 0, width: max(web.frame.width, 320, window.bounds.width), height: 640)
    }
    /// 整个扔掉：换账号、结果没确认（迟到的提示不能算到下一次头上）、系统内存紧张
    private func dropWeb(_ why: String) {
        opening?.cancel(); opening = nil; switching?.cancel(); switching = nil
        guard let w = retainedWeb ?? web else { return }
        w.stopLoading()
        w.navigationDelegate = nil; w.uiDelegate = nil
        w.removeFromSuperview()
        retainedWeb = nil; web = nil
        readyForSend = false; bridgeFailed = false; expectedID = ""; navigationGeneration = UUID()
        DYLiveModel.log("DDFORWARD web-drop \(why)")
    }
    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }
    init(nativeOnly: Bool = false) {
        self.nativeOnly = nativeOnly
        #if DEBUG && targetEnvironment(simulator)
        self.layoutFixture = nativeOnly && ProcessInfo.processInfo.environment["DOUDUO_FORWARD_LAYOUT_FIXTURE"] == "1"
        #else
        self.layoutFixture = false
        #endif
        super.init()
        if nativeOnly {
            NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.presented, self.pick == nil else { return }
                    self.dropWeb("memory")
                }
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        if layoutFixture {
            contacts = (1...9).map { .init(id: "layout-fixture-\($0)", name: "合成测试\($0)", avatar: nil, kind: $0 == 9 ? 2 : 1) }
            if DYMessageFixture.enabled {
                contacts = [.init(id: "1|fixture-user-a", name: ProcessInfo.processInfo.environment["DOUDUO_FORWARD_LONG_NAMES"] == "1" ? "用于验证动态字体与两行截断的长联系人名称" : "青禾", avatar: nil, kind: 1),
                    .init(id: "2|fixture-group", name: "一起去看海", avatar: nil, kind: 2)]
                accountScope = DYMessageFixture.scope
            }
            loading = false; message = "合成布局测试（不会发送消息）"
        }
        #endif
    }

    private func activate(scope: String) {
        dropWeb("account")
        navigationGeneration = UUID(); accountScope = scope
        readyForSend = false; bridgeFailed = false; loginRequired = false; lastRemoteRefresh = nil; expectedID = ""
        pick = nil; keptNote = nil; unconfirmedShares.removeAll(); nativeConversationIDs = [:]
    }
    func restorePeople(scope: String) {
        if accountScope != scope {
            activate(scope: scope)
        }
        let cache = DYPeopleCache.shared
        cache.activate(scope: scope)
        if contacts != cache.contacts { contacts = cache.contacts }
        loading = !cache.hasContactsSnapshot
        message = cache.hasContactsSnapshot ? "已恢复朋友缓存，后台同步变化" : "正在加载分享联系人…"
        DYLiveModel.log("DDPEOPLE restore contacts=\(contacts.count) warm=\(retainedWeb != nil)")
        if nativeOnly, DYNativeChat.enabled, !layoutFixture {
            // 先用私信页手上的会话按最近聊天时间排一遍（秒排），网络刷新回来再校准
            let recent = Self.recentOrder(Array(DYNativeIM.shared.conversations.values))
            if cache.reorderContacts(recent: recent, scope: scope) { contacts = cache.contacts }
            refreshNativeContacts(scope: scope)
            return
        }
        if let web {
            // 官网没有好友变更游标：温上下文仅本地差异扫描，最多每5分钟后台校准一次来源快照。
            if lastRemoteRefresh.map({ Date().timeIntervalSince($0) >= 300 }) ?? true { web.reload() }
            else { openPanel() }
        }
    }
    private struct Snapshot: Decodable {
        let state: String; let items: [DYForwardContact]
        let isDelta: Bool?; let removed: [String]?; let revision: String?
    }
    /// 会话按最后一条消息时间倒序，转成转发联系人 id（单聊 "1|对方uid"，群聊 "2|会话id"）
    static func recentOrder(_ convs: [DYIMConversation]) -> [String] {
        convs.filter { !$0.hiddenInMainList && ($0.type == 1 || $0.type == 2) && !$0.onlySystem }
            .sorted { ($0.last?.createdMS ?? 0) > ($1.last?.createdMS ?? 0) }
            .map { "\($0.type)|" + ($0.type == 1 ? String($0.peerUID) : $0.id) }
    }
    private var nativeLoad: Task<Void, Never>?
    private var nativeConversationIDs: [String: String] = [:]
    private func refreshNativeContacts(scope: String) {
        nativeLoad?.cancel()
        nativeLoad = Task { [weak self] in
            let t0 = Date()
            do {
                let all = try await DYNativeIM.shared.loadConversations(maxPages: 10)
                guard let self, !Task.isCancelled, self.accountScope == scope else { return }
                let list = all.filter { !$0.hiddenInMainList && ($0.type == 1 || $0.type == 2) && !$0.onlySystem }
                    .sorted { ($0.last?.createdMS ?? 0) > ($1.last?.createdMS ?? 0) }
                var users: [String: DYIMUser] = [:]
                if let bridge = DouyinBridge.primary {
                    users = await DYNativeIM.shared.users(list.filter { $0.type == 1 }.map { ($0.peerUID, $0.peerSec) }, bridge: bridge)
                } else {
                    for c in list where c.type == 1 { if let u = DYNativeIM.shared.cachedUser(uid: c.peerUID) { users[String(c.peerUID)] = u } }
                }
                guard !Task.isCancelled, self.accountScope == scope else { return }
                var ids: [String: String] = [:]
                let rows: [DYForwardContact] = list.compactMap { c in
                    let u = users[String(c.peerUID)]
                    let name = c.type == 1 ? (u?.name ?? "") : (c.name.isEmpty ? "群聊" : c.name)
                    guard !name.isEmpty else { return nil }
                    let id = "\(c.type)|" + (c.type == 1 ? String(c.peerUID) : c.id)
                    ids[id] = c.id
                    return DYForwardContact(id: id, name: name, avatar: c.type == 1 ? u?.avatar : (c.avatar.isEmpty ? nil : c.avatar),
                                            kind: c.type, secUid: c.type == 1 ? (c.peerSec.isEmpty ? u?.sec : c.peerSec) : nil)
                }
                self.nativeConversationIDs = ids
                let cache = DYPeopleCache.shared
                cache.mergeContacts(rows, scope: scope, complete: false)
                // 合并会保留缓存旧顺序，这里按最近聊天时间重排：刚聊过的排最前
                cache.reorderContacts(recent: rows.map(\.id), scope: scope)
                self.contacts = cache.contacts
                self.loading = false; self.loginRequired = false
                self.message = self.contacts.isEmpty ? "还没有可转发的私信朋友" : "选择朋友转发当前作品"
                DYLiveModel.log("DDFORWARD native-list n=\(rows.count) groups=\(rows.filter { $0.kind == 2 }.count) convs=\(all.count) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
            } catch {
                guard let self, !Task.isCancelled, self.accountScope == scope else { return }
                self.loading = false
                if case DYIMError.noLogin = error {
                    self.loginRequired = true
                    self.message = "请先登录抖音，再选择朋友"
                } else {
                    self.message = self.contacts.isEmpty ? "朋友列表加载失败，请稍后重试" : "已显示朋友缓存"
                }
                DYLiveModel.log("DDFORWARD native-list fail \(error.localizedDescription)")
            }
        }
    }
    // MARK: 准备网页

    /// 启动后空闲时加载一次，停在后台。之后换视频都在网页内切换，不再整页加载；刷视频时什么也不做
    func loadBase(_ item: DYAweme) async {
        guard nativeOnly, !layoutFixture, !baseRequested, web == nil, !presented, item.id.allSatisfy(\.isNumber) else { return }
        baseRequested = true
        guard await DYNativeCookies.loggedIn() else { DYLiveModel.log("DDFORWARD base skip=no-login"); return }
        await DYMessageCache.shared.prepare()
        let scope = DYMessageCache.shared.accountScope
        guard !scope.isEmpty, web == nil, !presented else { return }
        if accountScope != scope { activate(scope: scope) }
        DYPeopleCache.shared.activate(scope: scope)
        DYLiveModel.log("DDFORWARD base load")
        fullLoad(item.webURL)
    }

    /// 卡片打开：把网页换到这条作品。人选好友的这一两秒里通常就换好了
    func prepareShare(_ item: DYAweme) {
        shareItem = item
        // 上一条还没出结果，不能动它的网页；等结果回来再换
        guard pick == nil, !accountScope.isEmpty, !layoutFixture || Self.pickerFixture else { return }
        let url = item.webURL, target = url.lastPathComponent
        if let web, expectedID == target, !bridgeFailed, !loginRequired {
            if !readyForSend, !web.isLoading, switching == nil { openPanel() }
            return
        }
        if let web, readyForSend, !bridgeFailed, !loginRequired, web.url?.host() == "www.douyin.com" {
            switchWork(web, to: target, url: url)
        } else {
            fullLoad(url)
        }
    }
    func retry(_ item: DYAweme) {
        // 人主动点的重试，允许再弹一次验证。网页其实已经好了（比如刚过完验证）就不重新加载
        captchaAsked = false
        if bridgeFailed || !readyForSend { bridgeFailed = false; expectedID = ""; readyForSend = false }
        prepareShare(item)
        if let aimed { select(aimed, item: item, note: shareNote) }
    }
    private func fullLoad(_ url: URL) {
        switching?.cancel(); switching = nil
        let w = retainedWeb ?? DYForwardWebContainer.makeWeb(model: self)
        retainedWeb = w; web = w
        w.navigationDelegate = self; w.uiDelegate = self
        if w.window == nil { Self.park(w) }
        readyForSend = false; bridgeFailed = false; loginRequired = false; expectedID = url.lastPathComponent
        DYLiveModel.log("DDFORWARD load work=\(expectedID.suffix(6))")
        #if DEBUG && targetEnvironment(simulator)
        if Self.pickerFixture, let path = ProcessInfo.processInfo.environment["DOUDUO_PICKER_FIXTURE_FILE"],
           let html = try? String(contentsOfFile: path, encoding: .utf8) {
            w.loadHTMLString(html, baseURL: url)
            return
        }
        #endif
        w.load(URLRequest(url: url))
    }
    /// 网页内换作品：改地址后让抖音网页自己的路由换过去（模拟器实测约 0.7 秒，整页加载要 2.5～15 秒）。
    /// 4 秒还没换过来就整页加载一次。只读，不碰任何按钮
    private func switchWork(_ web: WKWebView, to target: String, url: URL) {
        opening?.cancel(); switching?.cancel()
        expectedID = target; readyForSend = false
        DYLiveModel.log("DDFORWARD switch to=\(target.suffix(6))")
        switching = Task { [weak self, weak web] in
            guard let web else { return }
            let js = "history.pushState(null, '', '/video/' + id); window.dispatchEvent(new PopStateEvent('popstate', {state: null})); return location.pathname;"
            _ = try? await web.callAsyncJavaScript(js, arguments: ["id": target], contentWorld: .page)
            guard !Task.isCancelled, let self, self.expectedID == target else { return }
            self.openPanel()
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, self.expectedID == target, self.web === web, self.pick == nil else { return }
            self.switching = nil
            guard !self.readyForSend, !self.loginRequired, !self.captchaAsked else { return }   // 正在过验证时不能刷新
            DYLiveModel.log("DDFORWARD switch-fallback")
            self.fullLoad(url)
        }
    }

    // MARK: 选人与发送位置

    /// 选中（或取消）一个人：找到他在网页里的官方按钮，铺到「发送」位置。这一步不发送
    func select(_ contact: DYForwardContact?, item: DYAweme, note: String) {
        aimTask?.cancel(); aimTask = nil
        aimed = contact; shareItem = item; shareNote = note
        aimSession = UUID().uuidString
        guard let contact else { aim = .idle; clearAim(); return }
        aim = .preparing; aimStartedAt = Date()
        let session = aimSession, work = item.webURL.lastPathComponent
        aimTask = Task { [weak self] in
            var steady = false
            while !Task.isCancelled {
                guard let self, self.aimSession == session else { return }
                var state = "wait"
                if self.pick == nil, let web = self.web, self.readyForSend, self.expectedID == work {
                    let cfg: [String: Any] = ["work": work, "session": session, "uid": String(contact.id.dropFirst(2)),
                                              "h": 48, "w": Double(max(self.surfaceWidth, 60)), "label": "发送给 \(contact.name)"]
                    state = (try? await web.callAsyncJavaScript("return window.__ddAim ? window.__ddAim.set(cfg) : 'wait';",
                                                                arguments: ["cfg": cfg], contentWorld: .page) as? String) ?? "wait"
                    guard !Task.isCancelled, self.aimSession == session else { return }
                }
                self.applyAim(state)
                steady = state == "ready"
                if self.aim == .missing { return }
                if self.loginRequired { return }
                if self.bridgeFailed || (!steady && self.pick == nil && Date().timeIntervalSince(self.aimStartedAt) > 30) {
                    self.aim = .failed("分享网页没加载出来")
                    DYLiveModel.log("DDFORWARD aim fail bridge=\(self.bridgeFailed)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(steady ? 500 : 150))
            }
        }
    }
    func updateNote(_ note: String) { shareNote = note }
    func takeKeptNote(_ item: DYAweme) -> String? {
        guard let kept = keptNote, kept.work == item.id else { return nil }
        keptNote = nil
        return kept.text
    }
    private func applyAim(_ state: String) {
        let next: Aim = switch state {
        case "ready": .ready
        case "missing": .missing
        default: .preparing
        }
        guard next != aim else { return }
        if next != .preparing {
            DYLiveModel.log("DDFORWARD aim=\(state) wait_ms=\(Int(Date().timeIntervalSince(aimStartedAt) * 1000))")
        } else { aimStartedAt = Date() }
        aim = next
        surfaceHost?.subviews.first?.isUserInteractionEnabled = next == .ready
    }
    private func clearAim() {
        web?.evaluateJavaScript("window.__ddAim && window.__ddAim.clear()")
    }
    private weak var surfaceHost: UIView?
    private var surfaceWidth: CGFloat { surfaceHost?.bounds.width ?? 300 }
    /// 网页准备好、选中的人也在同一条作品上时，才把网页放进卡片
    var surfaceVisible: Bool { aimed != nil && pick == nil && web != nil && aim == .ready }
    func attach(to host: UIView) {
        surfaceHost = host
        guard let web, pick == nil else { return }
        if web.superview !== host { host.addSubview(web); host.setNeedsLayout() }
        web.isUserInteractionEnabled = aim == .ready
    }
    /// 卡片收起：网页回到后台停着，不加载也不释放
    func closePanel() {
        presented = false; onTapped = nil
        aimTask?.cancel(); aimTask = nil; aimed = nil; aim = .idle
        if pick == nil { clearAim() }
        if let web { Self.park(web) }
    }

    // MARK: 结果

    private func tapped(uid: String) {
        guard pick == nil, let contact = aimed, contact.id.dropFirst(2) == uid, let item = shareItem,
              item.webURL.lastPathComponent == expectedID else { return }
        let next = Pick(contact: contact, item: item, note: shareNote.trimmingCharacters(in: .whitespacesAndNewlines),
                        session: aimSession, scope: accountScope)
        pick = next
        // 卡片马上收起：连选中的人也清掉，否则结果回来得快时按钮会在收起动画里重新就位，连点会多发一条
        aimTask?.cancel(); aimTask = nil; aim = .idle; aimed = nil; presented = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let web { Self.park(web) }
        onTapped?()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard let self, self.pick?.id == next.id else { return }
            DYLiveModel.log("DDPICK result=timeout")
            self.unconfirmedShares.insert(next.scope + "|" + next.item.id + "|" + next.contact.id)
            self.pick = nil
            if !next.note.isEmpty { self.keptNote = (next.item.id, next.note) }
            self.dropWeb("unconfirmed")
            DYActionHUD.show("发送结果没确认，请到消息里核对，别重复发", icon: "exclamationmark.circle.fill", duration: 3.5)
            self.resumeAfterResult()
        }
    }
    private func finish(_ done: Pick, ok: Bool, text: String) {
        pick = nil
        DYLiveModel.log("DDPICK result=\(ok ? "sent" : "fail")")
        if ok {
            DYActionHUD.show("已发送给 \(done.contact.name)", icon: "paperplane.fill", duration: 2.5)
            if !done.note.isEmpty { sendNote(done) }
        } else {
            if !done.note.isEmpty { keptNote = (done.item.id, done.note) }
            DYActionHUD.show("抖音提示：\(text)", icon: "exclamationmark.circle.fill", duration: 3.5)
        }
        resumeAfterResult()
    }
    /// 等结果期间人又打开了卡片：现在才把网页换过去
    private func resumeAfterResult() {
        guard presented, let shareItem else { return }
        prepareShare(shareItem)
        if let aimed { select(aimed, item: shareItem, note: shareNote) }
    }
    /// 视频确认发成功后，捎的话从私信网页的聊天输入框发出（跟平时在聊天里发文字同一条路）。只发一次
    private func sendNote(_ done: Pick) {
        let conversation = nativeConversationIDs[done.contact.id]
            ?? DYNativeIM.shared.conversations.values.first { "\($0.type)|" + ($0.type == 1 ? String($0.peerUID) : $0.id) == done.contact.id }?.id
        Task { [weak self] in
            var outcome = DYChatSendOutcome.failed
            if self?.layoutFixture == true {
                if ProcessInfo.processInfo.environment["DOUDUO_NOTE_FAIL"] != "1" { outcome = .sent }
            } else if let conversation {
                outcome = await DYMessagesScreen.detachedChatSend(conversation, done.note)
            }
            DYLiveModel.log("DDFORWARD note=\(outcome) conv=\(conversation != nil)")
            guard outcome != .sent, let self, self.accountScope == done.scope,
                  let receipt = DYForwardReceipt(state: "sent", source: "callback", contact: done.contact,
                                                 workID: done.item.id, accountScope: done.scope) else { return }
            if outcome == .failed, let conversation {
                DYChatComposerModel.handoff[done.scope + "|conversation:" + conversation] = done.note
            }
            DYForwardResults.shared.entry = .init(receipt: receipt, title: outcome == .failed ? "视频已发送，捎的话没发出" : "视频已发送，捎的话没确认",
                                                  detail: outcome != .failed ? "先到聊天里看看有没有发出"
                                                      : conversation == nil ? "没找到聊天，内容：\(done.note)" : "点“去看看”自己发给 \(done.contact.name)")
        }
    }

    func requiresVerification(_ contact: DYForwardContact, itemURL: URL) -> Bool {
        unconfirmedShares.contains(accountScope + "|" + itemURL.lastPathComponent + "|" + contact.id)
    }

    func stop() { opening?.cancel(); opening = nil; web?.stopLoading() }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationGeneration = UUID(); readyForSend = false; bridgeFailed = false; opening?.cancel()
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard nativeOnly else { return }
        dropWeb("process")
        // 后台被系统清掉就算了，等下次分享再加载；卡片正开着才马上重来
        if presented, pick == nil, let shareItem { prepareShare(shareItem) }
    }
    static var pickerFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["DOUDUO_PICKER_FIXTURE"] == "1"
        #else
        false
        #endif
    }
    private struct PickEvent: Decodable { let k: String; let session: String?; let uid: String?; let text: String?; let trusted: Bool? }
    func pickEvent(_ raw: String) {
        guard let e = raw.data(using: .utf8).flatMap({ try? JSONDecoder().decode(PickEvent.self, from: $0) }) else { return }
        switch e.k {
        case "state":
            guard e.session == aimSession, pick == nil, aim == .ready || aim == .preparing, e.text != "missing" else { return }
            applyAim(e.text ?? "")
        case "blocked":
            DYLiveModel.log("DDPICK blocked=\(e.text ?? "")")
        case "tap":
            DYLiveModel.log("DDPICK tap trusted=\(e.trusted ?? false) kind=\(aimed?.kind ?? 0)")
            guard e.trusted == true, e.session == aimSession else { return }
            tapped(uid: e.uid ?? "")
        case "text":
            guard let pick, e.session == pick.session, let text = e.text, let ok = Self.result(of: text) else { return }
            finish(pick, ok: ok, text: text)
        default: break
        }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.lastPathComponent == expectedID else {
            DYLiveModel.log("DDFORWARD finish-mismatch url=\(webView.url?.path ?? "-") expected=\(expectedID.suffix(6))")
            return
        }
        lastRemoteRefresh = Date(); openPanel()
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { fail() }
    }
    private func fail() {
        DYLiveModel.log("DDFORWARD web-fail url=\(web?.url?.path ?? "-")")
        readyForSend = false; bridgeFailed = true; loading = false
        message = contacts.isEmpty ? "官网加载失败，请关闭后重试" : "已显示朋友缓存，后台同步暂时失败"
    }
    func toggleFullPage() {
        fullPage.toggle()
        if fullPage {
            opening?.cancel()
            web?.evaluateJavaScript("document.getElementById('dd-forward-focus')?.remove()")
            message = "抖音官网：请核对朋友后再发送"
            loading = false
        } else { openPanel() }
    }
    private var captchaAsked = false
    private func onCaptchaPage() async -> Bool {
        guard let web else { return false }
        let title = (try? await web.evaluateJavaScript("document.title") as? String) ?? ""
        return title.contains("验证码")
    }
    private func passCaptcha(generation: UUID, account: String, work: String) async {
        guard let url = web?.url, !captchaAsked else {
            loading = false; readyForSend = false; bridgeFailed = true
            message = "抖音要求安全验证，请稍后再试"
            DYLiveModel.log("DDFORWARD captcha skip asked=\(captchaAsked)")
            return
        }
        captchaAsked = true
        message = "抖音要求先完成安全验证"
        DYLiveModel.log("DDFORWARD captcha present")
        var lastReload = Date()
        let ok = await DYCaptchaPage.run(url: url, reason: "读取转发朋友", probe: { [weak self] in
            guard let self, let web = self.web else { return false }
            if await self.onCaptchaPage() {
                if !web.isLoading, Date().timeIntervalSince(lastReload) > 8 { lastReload = Date(); web.reload() }
                return false
            }
            let n = (try? await web.evaluateJavaScript("document.querySelectorAll('[data-e2e]').length") as? Int) ?? 0
            return n > 0
        })
        DYLiveModel.log("DDFORWARD captcha ok=\(ok)")
        guard navigationGeneration == generation, accountScope == account, expectedID == work else { return }
        if ok {
            if await onCaptchaPage() { web?.reload() }
            openPanel()
        } else {
            loading = false; readyForSend = false; bridgeFailed = true
            message = "需要先完成抖音安全验证才能读取朋友"
        }
    }
    private func openPanel() {
        opening?.cancel()
        guard !fullPage else { return }
        loading = nativeOnly ? !DYPeopleCache.shared.hasContactsSnapshot : true
        loginRequired = false; bridgeFailed = false
        message = nativeOnly && !contacts.isEmpty ? "已显示朋友缓存，后台同步变化" : nativeOnly ? "正在加载分享联系人…" : "正在打开抖音官方分享面板…"
        let generation = navigationGeneration, account = accountScope, work = expectedID
        DYLiveModel.log("DDFORWARD open-start work=\(work.suffix(6)) web=\(web != nil) inWindow=\(web?.window != nil) url=\(web?.url?.path ?? "-") scope=\(account.isEmpty ? "empty" : "ok") cache=\(DYPeopleCache.shared.scope == account)")
        opening = Task { [weak self] in
            var lastState = ""
            for round in 0..<80 {
                guard !Task.isCancelled, let self, let web = self.web,
                      self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else {
                    DYLiveModel.log("DDFORWARD open-abort round=\(round) cancelled=\(Task.isCancelled) web=\(self?.web != nil) gen=\(self?.navigationGeneration == generation) scope=\(self?.accountScope == account) work=\(self?.expectedID == work)")
                    return
                }
                let t0 = CACurrentMediaTime()
                let raw = try? await web.evaluateJavaScript(Self.openPanelJS) as? String
                let ms = Int((CACurrentMediaTime() - t0) * 1000)
                let state = raw.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }?["state"] ?? "nil"
                if state != lastState || ms > 1500 {
                    DYLiveModel.log("DDFORWARD open-state round=\(round) state=\(state) jsMs=\(ms) url=\(web.url?.path ?? "-") inWindow=\(web.window != nil)")
                    lastState = state
                }
                if state != "ready", state != "login", round % 3 == 2, await self.onCaptchaPage() {
                    guard self.presented else {
                        // 后台预热撞上安全验证：不弹验证页打扰，等用户真点开转发时再走验证
                        self.readyForSend = false; self.loading = false; self.expectedID = ""
                        DYLiveModel.log("DDFORWARD preload captcha-defer")
                        return
                    }
                    await self.passCaptcha(generation: generation, account: account, work: work)
                    return
                }
                if let raw,
                   let data = raw.data(using: .utf8),
                   let response = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                   let state = response["state"], state == "ready" || state == "login" {
                    guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
                    if self.nativeOnly {
                        guard web.url?.lastPathComponent == work else { return }
                        if state == "login" {
                            DYLiveModel.log("DDFORWARD native login-required")
                            self.readyForSend = false; self.loginRequired = true; self.loading = false
                            self.message = self.contacts.isEmpty ? "登录抖音后显示可转发的朋友" : "已显示朋友缓存，登录抖音后可转发"
                            return
                        }
                        let json = try? await web.callAsyncJavaScript("return JSON.stringify(window.__ddNativeForward.read(expected, true));", arguments: ["expected": work], contentWorld: .page) as? String
                        let parsed = json.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
                        if parsed?.state != lastState {
                            DYLiveModel.log("DDFORWARD read state=\(parsed?.state ?? (json == nil ? "js-nil" : "decode-fail")) items=\(parsed?.items.count ?? -1)")
                            lastState = parsed?.state ?? "nil"
                        }
                        if let snapshot = parsed,
                           snapshot.state == "ready" || snapshot.state == "empty" {
                            guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
                            #if DEBUG && targetEnvironment(simulator)
                            // 合成名单不进真实缓存
                            if self.layoutFixture { self.loading = false; self.readyForSend = true; return }
                            #endif
                            let cache = DYPeopleCache.shared
                            guard cache.scope == account else { DYLiveModel.log("DDFORWARD drop scope-mismatch"); return }
                            if snapshot.isDelta == true, let removed = snapshot.removed, !removed.isEmpty {
                                let deleted = Set(removed)
                                cache.mergeContacts(cache.contacts.filter { !deleted.contains($0.id) } + snapshot.items, scope: account, complete: true)
                            } else {
                                cache.mergeContacts(snapshot.items, scope: account, complete: snapshot.isDelta != true && !self.nativeOnly)
                            }
                            if self.contacts != cache.contacts { self.contacts = cache.contacts }
                            self.loginRequired = false; self.loading = false; self.readyForSend = true
                            self.message = self.contacts.isEmpty ? "官网暂无可读取的分享联系人" : "选择朋友转发当前作品"
                            if let revision = snapshot.revision {
                                _ = try? await web.callAsyncJavaScript("return window.__ddNativeForward.ack(revision);", arguments: ["revision": revision], contentWorld: .page)
                            }
                            guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
                            self.captchaAsked = false
                            DYLiveModel.log("DDFORWARD native-contacts=\(self.contacts.count) groups=\(self.contacts.filter { $0.kind == 2 }.count) changed=\(snapshot.items.count) webGroups=\(snapshot.items.filter { $0.kind == 2 }.count) removed=\(snapshot.removed?.count ?? 0)")
                            return
                        }
                    } else {
                        self.loading = false
                        self.message = state == "login" ? "请先在下方登录抖音，再选择朋友" : "使用抖音官方分享面板；请核对朋友后再发送"
                        DYLiveModel.log("DDFORWARD panel=\(state)")
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard !Task.isCancelled, let self, self.navigationGeneration == generation, self.accountScope == account, self.expectedID == work else { return }
            if let diag2 = try? await self.web?.evaluateJavaScript("JSON.stringify({ready:document.readyState,title:document.title.slice(0,30),n:document.querySelectorAll('[data-e2e]').length,scripts:document.scripts.length,bodyLen:document.body?document.body.innerHTML.length:-1,text:document.body?document.body.innerText.slice(0,120):'',vw:innerWidth,vh:innerHeight,vis:document.visibilityState})") as? String {
                DYLiveModel.log("DDFORWARD page=\(diag2) webFrame=\(Int(self.web?.frame.width ?? -1))x\(Int(self.web?.frame.height ?? -1)) inWindow=\(self.web?.window != nil) loading=\(self.web?.isLoading ?? false)")
            }
            if let diag = try? await self.web?.evaluateJavaScript("JSON.stringify({path:location.pathname,entries:[...document.querySelectorAll('[data-e2e]')].map(e=>e.getAttribute('data-e2e')).filter(s=>/share/.test(s)),props:(()=>{const e=document.querySelector('[data-e2e=video-player-share]');const k=e&&Object.keys(e).find(k=>k.startsWith('__reactProps'));return k?Object.keys(e[k]):[]})(),panel:!!document.querySelector('[data-e2e=video-share-container]')})") as? String {
                DYLiveModel.log("DDFORWARD diag=\(diag)")
            }
            guard !Task.isCancelled, self.navigationGeneration == generation, self.accountScope == account else { return }
            self.loading = false; self.readyForSend = false; self.bridgeFailed = true
            self.message = self.nativeOnly ? (self.contacts.isEmpty ? "朋友同步暂未就绪，请稍后重试" : "已显示朋友缓存，后台同步暂未完成") : "暂未打开官网分享面板，可点“完整官网”手动打开"
            DYLiveModel.log("DDFORWARD panel=unavailable")
        }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, ["http", "https", "about", "blob", "data"].contains(url.scheme?.lowercased() ?? "") else {
            decisionHandler(.cancel); return
        }
        decisionHandler(WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") { webView.load(URLRequest(url: url)) }
        return nil
    }

    /// Discover the same loaded adapter and text builder used by the website.
    /// Module identifiers change between deployments; ambiguous shapes fail closed.
    static let officialRuntimeJS = #"""
    (() => {
      if (window.__ddOfficialIM) return;
      let runtime;
      window.__ddOfficialIM = () => {
        try {
          if (!runtime) {
            const chunks = window.webpackChunkdouyin_web;
            if (!Array.isArray(chunks)) return null;
            chunks.push([['dd-forward-' + Date.now()], {}, loader => { runtime = loader; }]);
          }
          if (!runtime?.m) return null;
          const modules = Object.entries(runtime.m);
          const adapterModules = modules.filter(([, factory]) => {
            const source = String(factory);
            return source.includes('"getConversationByIdWithOnlineAsync"') && source.includes('"sendMessage"') && source.includes('"openConversation"');
          });
          if (adapterModules.length !== 1) return null;
          const adapter = Object.values(runtime(adapterModules[0][0])).find(value =>
            typeof value?.sendMessage === 'function' && typeof value?.openConversation === 'function' &&
            typeof value?.getConversationByIdWithOnlineAsync === 'function');
          if (!adapter) return null;
          const builderModules = modules.filter(([, factory]) => {
            const source = String(factory);
            return source.includes('mention_users') && source.includes('textExtra') && source.includes('AWEME_TEXT') && source.includes('referenceHint');
          });
          const builders = builderModules.flatMap(([id]) => Object.values(runtime(id))).filter(value =>
            typeof value === 'function' && String(value).includes('mention_users') && String(value).includes('textExtra') && String(value).includes('AWEME_TEXT'));
          return {adapter, buildText: builders.length === 1 ? builders[0] : null};
        } catch (_) { return null; }
      };
    })();
    """#

    /// 只读：官网分享组件里的联系人和它绑定的作品。没有发送能力（发送只能是人点网页按钮，见 DYForwardTapSend）
    static let nativeBridgeJS = officialRuntimeJS + #"""
    (() => {
      const identifier = value => {
        if (typeof value === 'number' && !Number.isSafeInteger(value)) return null;
        if (typeof value === 'string' || typeof value === 'number' || typeof value === 'bigint') return String(value);
        return null;
      };
      const kind = user => user.type === 2 || user.type === 'group' ? 2 : 1;
      const key = user => { const id = identifier(user.uid); return id ? kind(user) + '|' + id : null; };
      function scan() {
        const panel = document.querySelector('[data-e2e="video-share-container"]');
        if (!panel) return {panel: null, store: null, list: null};
        const fiberKey = Object.keys(panel).find(k => k.startsWith('__reactFiber') || k.startsWith('__reactInternalInstance'));
        let root = fiberKey && panel[fiberKey];
        if (root) {
          let top = root, depth = 0;
          while (top.return && depth++ < 100) top = top.return;
          if (top.stateNode?.current && top.stateNode.current !== top && root.alternate) root = root.alternate;
        }
        const stack = root ? [root] : [], seen = new Set();
        let store = null, list = null;
        while (stack.length && seen.size < 5000) {
          const node = stack.pop(); if (!node || seen.has(node)) continue; seen.add(node);
          const p = node.memoizedProps || {};
          if (p.shareStore && p.shareStore.awemeInfo) store = p.shareStore;
          if (Array.isArray(p.value?.mixedList)) list = p.value.mixedList;
          if (node.child) stack.push(node.child);
          if (node !== root && node.sibling) stack.push(node.sibling);
        }
        return {panel, store, list};
      }
      function inspect(expected) {
        if (location.hostname !== 'www.douyin.com' || !['/video/' + expected, '/note/' + expected].includes(location.pathname.replace(/\/$/, ''))) return {state: 'wrong-work'};
        const {panel, store, list} = scan();
        if (!panel) return {state: 'not-ready'};
        if (/登录后分享|扫码登录|登录其他账号/.test(panel.textContent || '')) return {state: 'login'};
        if (!store || !list) return {state: 'not-ready'};
        if (identifier(store.awemeInfo.awemeId) !== expected) return {state: 'wrong-work'};
        return {state: list.length ? 'ready' : 'empty', store, list};
      }
      let peopleBaseline = new Map(), peopleHasBaseline = false, peopleSequence = 0, peoplePending = null;
      const peopleNonce = Date.now() + '-' + Math.random();
      window.__ddNativeForward = {
        read(expected, incremental = false) {
          const snapshot = inspect(expected), items = [], seen = new Set();
          for (const user of snapshot.list || []) {
            const id = key(user), name = user.remark_name || user.nickname;
            if (!id || seen.has(id) || typeof name !== 'string' || !name.trim()) continue;
            seen.add(id);
            const avatar = user.avatar_thumb?.url_list?.[0];
            items.push({id, name, avatar: typeof avatar === 'string' ? avatar : null, kind: kind(user), secUid: typeof user.sec_uid === 'string' ? user.sec_uid : null});
          }
          if (!incremental || !['ready','empty'].includes(snapshot.state)) return {state: snapshot.state, items};
          const current = new Map(items.map(row => [row.id, JSON.stringify(row)]));
          const changed = peopleHasBaseline ? items.filter(row => peopleBaseline.get(row.id) !== current.get(row.id)) : items;
          const removed = peopleHasBaseline ? [...peopleBaseline.keys()].filter(id => !current.has(id)) : [];
          const revision = peopleNonce + ':' + (++peopleSequence);
          peoplePending = {revision, rows: current};
          return {state: snapshot.state, items: changed, removed, isDelta: peopleHasBaseline, revision};
        },
        ack(revision) {
          if (!peoplePending || peoplePending.revision !== revision) return false;
          peopleBaseline = peoplePending.rows; peopleHasBaseline = true; peoplePending = null;
          return true;
        },
        /// 分享组件此刻真正会发出去的是哪条作品
        boundWork() { const {store} = scan(); return store ? identifier(store.awemeInfo.awemeId) : null; }
      };
    })()
    """#

    /// 仅触发官网分享入口的 hover，不点击朋友或发送按钮，也不把打开面板当成发送成功。
    static let openPanelJS = #"""
    (() => {
      const result = state => JSON.stringify({state});
      if (location.hostname !== 'www.douyin.com' || !/^\/(video|note)\/\d+\/?$/.test(location.pathname)) return result('wrong-page');
      const entry = document.querySelector('[data-e2e="video-share-icon-container"]') || document.querySelector('[data-e2e="video-player-share"]');
      if (!entry) return result('loading');
      let panel = document.querySelector('[data-e2e="video-share-container"]');
      if (!panel || !panel.textContent.trim()) {
        for (let node = entry, depth = 0; node && depth < 5; node = node.parentElement, depth++) {
          const key = Object.keys(node).find(k => k.startsWith('__reactProps'));
          const hover = key && node[key] && node[key].onMouseEnter;
          if (typeof hover !== 'function') continue;
          hover({currentTarget: node, target: entry, preventDefault(){}, stopPropagation(){}});
          return result('loading');
        }
        return result('loading');
      }
      if (!document.getElementById('dd-forward-focus')) {
        const style = document.createElement('style'); style.id = 'dd-forward-focus';
        style.textContent = `
          body { margin: 0 !important; overflow: hidden !important; }
          body * { visibility: hidden !important; }
          [data-dd-forward-ancestor] { transform: none !important; filter: none !important; overflow: visible !important; contain: none !important; }
          [data-e2e="video-share-container"], [data-e2e="video-share-container"] * { visibility: visible !important; }
          [data-e2e="video-share-container"] { position: fixed !important; inset: 0 !important; width: 100vw !important; height: 100vh !important; z-index: 2147483000 !important; overflow: auto !important; }
          [data-e2e="video-share-container"] > div { display: flex !important; width: 100% !important; max-width: 100% !important; min-width: 0 !important; min-height: 100% !important; box-sizing: border-box !important; }
        `;
        document.head.appendChild(style);
        for (let n = panel.parentElement; n && n !== document.body; n = n.parentElement) {
          n.setAttribute('data-dd-forward-ancestor', '');
        }
      }
      const text = panel.textContent || '';
      return result(/登录后分享|扫码登录|登录其他账号/.test(text) ? 'login' : 'ready');
    })()
    """#
}

private final class DYForwardPickProxy: NSObject, WKScriptMessageHandler {
    weak var model: DYForwardWebModel?
    init(model: DYForwardWebModel) { self.model = model }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String, body.count < 2000 else { return }
        Task { @MainActor [weak self] in self?.model?.pickEvent(body) }
    }
}

struct DYForwardWebContainer: UIViewRepresentable {
    @ObservedObject var model: DYForwardWebModel
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let web = Self.makeWeb(model: model)
        model.expectedID = url.lastPathComponent
        web.load(URLRequest(url: url))
        model.retainedWeb = web
        return web
    }
    /// 建一个转发用的只读官网 WKWebView（面板和后台预热共用同一套脚本）
    static func makeWeb(model: DYForwardWebModel) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.addUserScript(WKUserScript(source: DYForwardWebModel.nativeBridgeJS,
                                                               injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.addUserScript(WKUserScript(source: #"""
        (() => {
          const media = HTMLMediaElement.prototype;
          media.play = function(){ this.muted = true; try { this.pause() } catch(e){} return Promise.resolve() };
          const fix = () => {
            let meta = document.querySelector('meta[name=viewport]');
            if (!meta && document.head) { meta = document.createElement('meta'); meta.name = 'viewport'; document.head.appendChild(meta) }
            if (meta) meta.content = 'width=device-width,initial-scale=1,maximum-scale=1,viewport-fit=cover';
          };
          document.addEventListener('DOMContentLoaded', fix); fix();
        })()
        """#, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        DYLogoutBlock.install(in: config)
        DYKeyStateProbe.install(in: config, tag: "forward")
        config.userContentController.addUserScript(WKUserScript(source: DYForwardWebModel.aimJS,
                                                               injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        config.userContentController.add(DYForwardPickProxy(model: model), name: "ddPick")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.customUserAgent = DouyinWeb.userAgent
        web.navigationDelegate = model; web.uiDelegate = model; model.web = web
        #if DEBUG
        web.isInspectable = true
        #endif
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.url?.lastPathComponent != url.lastPathComponent, model.expectedID != url.lastPathComponent {
            model.expectedID = url.lastPathComponent
            uiView.load(URLRequest(url: url))
        }
    }
}
