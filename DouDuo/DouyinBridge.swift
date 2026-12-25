// 隐藏签名网页：登录状态、请求签名和各个接口（原来在 DouyinFeedView.swift 里）
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

// MARK: - 签名代理（隐藏网页）

@MainActor
final class DouyinBridge: NSObject, ObservableObject, WKNavigationDelegate {
    @Published private(set) var ready = false
    /// 签名完成：签名页已加载、安全 SDK 已接管 XHR+fetch、本页登录凭证已刷新（/passport/token/beat/web）。
    /// 没完成前不许发评论。
    @Published private(set) var signReady = false
    /// 这一轮签名从什么时候开始（倒计时用）
    @Published private(set) var signStartedAt = Date()
    private var signGen = 0
    private var signPreparing = false
    /// 只在 `reload` 推进。界面用它清掉上一账号的关注直播，不代表登录态本身。
    @Published private(set) var followSession = 0
    @Published private(set) var authorFollowStates: [String: Bool] = [:]

    func rememberFollow(_ author: DYAweme.Author, followed: Bool) {
        if let sec = author.secUid, !sec.isEmpty { authorFollowStates[sec] = followed }
        if let uid = author.uid, !uid.isEmpty { authorFollowStates[uid] = followed }
    }
    let web: WKWebView
    private final class ReadyWait {
        let resume: () -> Void
        var done = false
        init(_ cont: CheckedContinuation<Void, Never>) { resume = { cont.resume() } }
        func finish() {
            guard !done else { return }
            done = true
            resume()
        }
    }
    private var readyWaiters: [ReadyWait] = []
    private var pageFailCount = 0

    private let startURL: URL
    private var liveContext: DouyinBridge?

    override convenience init() {
        self.init(startURL: URL(string: "https://www.douyin.com/jingxuan")!)
    }

    /// 主签名页（App 里第一个按默认地址建的桥）：转发面板的「复制短链」、收藏后的「加入收藏夹」这些没有直接拿到桥的地方用
    static weak var primary: DouyinBridge?

    init(startURL: URL) {
        self.startURL = startURL
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        // 隐藏签名页只要接口，不要视频：⚠️ 不能设 allowsInlineMediaPlayback=false——
        // 抖音页自动播放时会弹系统全屏播放器盖住整个原生界面（UI 测试实测）。改成允许内联 + 脚本禁掉所有媒体播放
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        cfg.allowsInlineMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = false
        cfg.userContentController.addUserScript(WKUserScript(source: Self.noMediaJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        DYTrustLogin.install(in: cfg)   // 签名页上弹「是否保存登录信息？」也默认点「保存」
        DYLogoutBlock.install(in: cfg)  // 后台签名页无人操作，不许它自己调抖音登出
        DYKeyStateProbe.install(in: cfg, tag: "signer")
        DYWriteCapture.install(in: cfg)
        DYIMSendCapture.install(in: cfg)
        cfg.userContentController.addUserScript(WKUserScript(source: Self.beatWatchJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1200, height: 800), configuration: cfg)
        web.customUserAgent = DouyinWeb.userAgent
        super.init()
        web.navigationDelegate = self
        if Self.primary == nil, startURL.host == "www.douyin.com" { Self.primary = self }
        reload()
    }

    func reload() {
        #if DEBUG
        // Layout fixtures must not bootstrap the live website or share its request budget.
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            ready = true
            // UI 测试：DOUDUO_SIGN_DELAY=<秒> 模拟签名还没完成，到点自动完成
            if let d = ProcessInfo.processInfo.environment["DOUDUO_SIGN_DELAY"].flatMap(Double.init), d > 0 {
                signReady = false
                signStartedAt = Date()
                UserDefaults.standard.set(d, forKey: Self.signSecsKey)
                Task { @MainActor in try? await Task.sleep(for: .seconds(d)); self.signReady = true; DYLiveModel.log("DDSIGN ready fixture") }
            } else {
                signReady = true
            }
            return
        }
        #endif
        authorFollowStates = [:]
        // 登录态可能已换成别的账号：自己的 sec_uid 下次用到时重新读
        selfSecCache = nil
        followSessionCache.invalidate()
        followSession = followSessionCache.generation
        ready = false
        pageFailCount = 0
        markSignPending()
        web.load(URLRequest(url: startURL))
        liveContext?.reload()
    }

    /// 直播专区请求在 live.douyin.com 的网页 SDK 中发出，共享真实登录态，避免跨域签名/请求被拒。
    private func callLive(_ body: String, args: [String: Any]) async throws -> Data {
        if liveContext == nil {
            let context = DouyinBridge(startURL: URL(string: "https://live.douyin.com/")!)
            context.web.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
            web.superview?.addSubview(context.web)
            liveContext = context
        }
        guard let context = liveContext, context.web.superview != nil else { throw DYError.notReady }
        return try await context.call(body, args: args, attempts: 1)
    }

    // WebKit 在后台回收页面后可以自行载入新文档，未必经过 reload()。
    // 仅在新文档实际替换旧页面时失效，取消导航不影响仍在使用的页面。
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard startURL.host == "www.douyin.com" else { return }
        ready = false
        markSignPending()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let gen = signGen
        // 安全 SDK 在 load 之后还要初始化一小会儿
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.signGen == gen else { return }
            self.ready = true
            self.pageFailCount = 0
            self.releaseReadyWaiters()
            // 签名 SDK 完全挂好（XHR + fetch 都被接管）后再把整页 DOM 清空：隐藏页面不再持续渲染
            // （真机上 WebContent 曾占约 43% 一个核，手机发烫）。
            // 以前固定 1.2 秒就清：SDK 的 fetch 挂钩还没装上就被清掉，之后评论 POST 一律 200 空回执（发不出去）。
            Task { @MainActor in
                #if DEBUG
                if ProcessInfo.processInfo.environment["DOUDUO_HOOKPROBE"] == "1" {
                    DYLiveModel.log("DDHOOK start \(await self.writeHookState())")
                    if self.startURL.host == "www.douyin.com", !Self.hookProbeStarted {
                        Self.hookProbeStarted = true
                        Task { @MainActor in try? await Task.sleep(nanoseconds: 3_000_000_000); _ = await self.ensureWriteReady() }
                    }
                }
                #endif
                guard gen == self.signGen else { return }
                let hooked = await self.waitWriteHooks(seconds: 10)
                guard gen == self.signGen else { return }
                let state = await self.writeHookState()
                if hooked { await self.finishSigning(gen: gen) }
                guard gen == self.signGen else { return }
                self.web.evaluateJavaScript(Self.quietPageJS) { r, _ in
                    DYLiveModel.log("DDQUIET \(r.map { String(describing: $0) } ?? "nil") hooked=\(hooked) \(state) \(self.startURL.host ?? "")")
                }
                if DDPerfExperiment.on("SIGNFREEZE") {
                    self.web.evaluateJavaScript(DYChatWebSession.freezeJS) { r, _ in
                        DYLiveModel.log("DDPERF signer freeze \(r.map { String(describing: $0) } ?? "nil")")
                    }
                }
                if DDPerfExperiment.on("SIGNTINY") {
                    self.web.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
                    DYLiveModel.log("DDPERF signer tiny")
                }
            }
        }
    }

    #if DEBUG
    private static var hookProbeStarted = false
    #endif

    /// 记下本页登录凭证刷新（/passport/token/beat/web）完成的时间。只读 Resource Timing，不碰 XHR/fetch
    /// （否则会干扰「SDK 是否接管」的判断），不记 URL 参数和内容。
    static let beatWatchJS = #"""
    (() => { try { window.__ddBeatAt = 0;
      const seen = l => { for (const e of l) if (/\/passport\/token\/beat\/web/.test(e.name) && e.responseEnd > 0) window.__ddBeatAt = Date.now(); };
      new PerformanceObserver(x => seen(x.getEntries())).observe({ type: 'resource', buffered: true }); } catch (e) {} })();
    """#

    private func markSignPending() {
        signGen += 1
        signStartedAt = Date()
        if signReady { signReady = false }
    }

    /// 实测的签名耗时（秒，平滑后），给「约 N 秒」用；没有记录时按 12 秒估
    static let signSecsKey = "douduo_sign_secs_v1"
    var signEstimateSecs: Double {
        let v = UserDefaults.standard.double(forKey: Self.signSecsKey)
        return v > 0 ? v : 12
    }
    /// 还要等几秒（至少 1；超过估计时返回 nil = 马上就好）
    func signSecondsLeft(now: Date = Date()) -> Int? {
        let left = signEstimateSecs - now.timeIntervalSince(signStartedAt)
        return left > 0.5 ? Int(left.rounded(.up)) : nil
    }

    /// 签名 SDK 挂好后，再等本页登录凭证刷新完（最多 12 秒，没等到也放行并记日志）
    private func finishSigning(gen: Int) async {
        guard startURL.host == "www.douyin.com", ready, gen == signGen, !signReady else { return }
        let t0 = Date()
        var beat = false
        while Date().timeIntervalSince(t0) < 12, gen == signGen {
            let at = (try? await web.evaluateJavaScript("window.__ddBeatAt || 0")) as? Double ?? 0
            if at > 0 { beat = true; break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        guard gen == signGen else { return }
        if beat { try? await Task.sleep(nanoseconds: 500_000_000) }  // 给 SDK 一点时间把新凭证落盘
        guard gen == signGen, !signReady else { return }
        signReady = true
        #if DEBUG
        // 干跑抓包：签名页就绪后让网页「发」一条评论，但 DRYRUN 拦住不发出去，只记录安全 SDK 加的头
        if DYWriteCapture.dryRun, let aw = ProcessInfo.processInfo.environment["DOUDUO_CAPTURE_PUBLISH"], !aw.isEmpty {
            Task { @MainActor in
                _ = try? await self.call(Self.capturePublishJS, args: ["id": aw, "text": "dryrun", "reply": "0", "replyTo": "0",
                                                                     "imgUri": "", "imgW": "0", "imgH": "0", "imgFmt": ""], attempts: 1)
                // 用网页那条的同一秒时间戳算原生签名，便于逐字节比对
                await DYWriteCapture.logNative(path: "/aweme/v1/web/comment/publish", web: self.web, now: DYWriteCapture.lastWebTimestamp())
                DYLiveModel.log("DDCAPTURE publish dry-run done")
            }
        }
        #endif
        // 记下这次从开页到签名完成用了多久，下次的「约 N 秒」更准（新旧各半，限 3–30 秒）
        let took = min(max(Date().timeIntervalSince(signStartedAt), 3), 30)
        let old = UserDefaults.standard.double(forKey: Self.signSecsKey)
        UserDefaults.standard.set(old > 0 ? (old + took) / 2 : took, forKey: Self.signSecsKey)
        DYLiveModel.log("DDSIGN ready took=\(Int(took))s beat=\(beat ? 1 : 0) waitMs=\(Int(Date().timeIntervalSince(t0) * 1000))")
    }

    /// 用户点发送时签名还没完成：在后台把签名页准备好（挂钩没装上就重开），完成后 signReady 变 true
    func prepareSigning() async {
        guard !signReady, !signPreparing else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" { return }
        #endif
        signPreparing = true
        defer { signPreparing = false }
        if await ensureWriteReady() { await finishSigning(gen: signGen) }
    }

    /// 页面安全 SDK 是否已同时接管 XHR 和 fetch（写接口签名靠它）
    private static let hookStateJS = #"""
    (() => { const n = f => { try { return !/native code/.test(f().toString()) } catch (e) { return false } };
      return 'a' + (typeof window.byted_acrawler !== 'undefined' ? 1 : 0) + 'x' + (n(() => XMLHttpRequest.prototype.send) ? 1 : 0)
        + 'f' + (n(() => window.fetch) ? 1 : 0); })()
    """#

    /// a1x1f1 = SDK 对象在、XHR 与 fetch 都已被接管
    func writeHookState() async -> String {
        ((try? await web.evaluateJavaScript(Self.hookStateJS)) as? String) ?? "?"
    }

    func writeHooksReady() async -> Bool { await writeHookState() == "a1x1f1" }

    @discardableResult
    func waitWriteHooks(seconds: Double) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await writeHooksReady() { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    /// 写操作（发评论）前确认签名页完整：抖音安全 SDK 在 WKWebView 里每次加载不一定把 fetch 挂钩装上，
    /// 没装上的那一轮发评论会被抖音 200 空回执静默丢弃（真机日志：成功的发送全是 fetchHooked=true，失败的全是 false）。
    /// 这里只在发送前检查，没装全就重开签名页再等，最多 3 轮；不会重发已经发出的请求，所以不会重复评论。
    @discardableResult
    func ensureWriteReady() async -> Bool {
        // 原生登录的会话：写接口完全由 App 自己签名，不需要等网页签名页（以前这里会白等约 30 秒）
        if await MainActor.run(body: { DYNativeTicket.hasTicket }) { return true }
        await waitReady()
        if await waitWriteHooks(seconds: 2) { return true }
        for round in 1...3 {
            DYLiveModel.log("DDSEND rearm round=\(round) state=\(await writeHookState())")
            // 只重开签名页本身：不动直播页、不清关注缓存（reload() 会让界面以为换了账号）
            ready = false
            markSignPending()
            web.load(URLRequest(url: startURL))
            await waitReady()
            if await waitWriteHooks(seconds: 8) {
                DYLiveModel.log("DDSEND rearm ok round=\(round)")
                return true
            }
        }
        DYLiveModel.log("DDSEND rearm gave-up state=\(await writeHookState())")
        return false
    }

    /// 写请求被拒（403）后重开签名页一次，等挂钩装好再放行；原生登录的会话不经过签名页，直接放行。
    func rearmWritePage() async -> Bool {
        if await MainActor.run(body: { DYNativeTicket.hasTicket }) { return true }
        ready = false
        markSignPending()
        web.load(URLRequest(url: startURL))
        await waitReady()
        let ok = await waitWriteHooks(seconds: 8)
        DYLiveModel.log("DDSEND rearm-after-403 ok=\(ok)")
        return ok
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let s = action.request.url?.scheme?.lowercased() ?? ""
        decisionHandler(["http", "https", "about", "blob", "data"].contains(s) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        notePageLoadFailed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        notePageLoadFailed(error)
    }

    /// 首屏在权限弹窗期间失败时不要把 `waitReady` 挂死。取消（自己 reload 引起的 -999）忽略。
    private func notePageLoadFailed(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        DYLiveModel.log("DDPAGE fail code=\(ns.code) host=\(startURL.host ?? "")")
        guard !ready else { return }
        pageFailCount += 1
        if pageFailCount >= 3 { releaseReadyWaiters() }
    }

    /// 签名页还没就绪就再载一次。授权回到前台后调用，避免第一次加载失败后一直等不到 ready。
    func reloadIfStalled() {
        guard !ready else { return }
        pageFailCount = 0
        ready = false
        markSignPending()
        web.load(URLRequest(url: startURL))
        DYLiveModel.log("DDPAGE reload stalled host=\(startURL.host ?? "")")
    }

    private func releaseReadyWaiters() {
        let waiting = readyWaiters
        readyWaiters.removeAll()
        waiting.forEach { $0.finish() }
    }

    private func waitReady() async {
        if ready { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let wait = ReadyWait(cont)
            readyWaiters.append(wait)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, !wait.done else { return }
                self.readyWaiters.removeAll { $0 === wait }
                wait.finish()
                DYLiveModel.log("DDPAGE wait-timeout host=\(self.startURL.host ?? "")")
            }
        }
    }

    /// 在抖音页面里发请求（页面 SDK 自动签名），JS 端把大 JSON 裁成精简结构再回传
    func call(_ body: String, args: [String: Any], attempts: Int = 3) async throws -> Data {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" {
            throw DYError.bad("本地标签回归已禁用网络请求")
        }
        #endif
        let isWrite = DYNativeJS.isWrite(body)
        let hasNativeTicket = DYNativeTicket.hasTicket
        // 读脚本和原生登录的写脚本优先在原生引擎里跑；原生票据写失败时绝不回落到 Safari 网页，防止双端环境混用伤登录态
        if DYNative.enabled, let name = DYNativeJS.name(of: body) {
            let started = Date()
            if let s = await DYNativeJS.shared.run(prelude: Self.requestJS, body: body, args: args, name: name),
               let d = s.data(using: .utf8) {
                let blocked = await MainActor.run { DYNative.lastReadCaptcha.map { $0.at >= started } ?? false }
                if !blocked || DYNative.nativeOnly || (isWrite && hasNativeTicket) { return d }
                DYLiveModel.log("DDNATIVEJS captcha-fallback name=\(name) → page")
            } else if DYNative.nativeOnly || (isWrite && hasNativeTicket) {
                throw DYError.bad("原生接口失败：\(name)")
            }
        } else if DYNative.nativeOnly, !DYNativeJS.isPageOnly(body), !isWrite {
            // 这段脚本依赖网页（DOM / 页面 SDK），原生跑不了：只走原生模式下照实报出来
            let tag = DYNativeJS.path(of: body) ?? "页面脚本"
            DYLiveModel.log("DDNATIVEJS needs-page \(tag)")
            throw DYError.bad("这项还没接原生：\(tag)")
        }
        await waitReady()
        let script = Self.requestJS + (isWrite && !DYNativeJS.isPostRead(body) ? Self.bindingJS : "") + body
        var lastErr: Error = DYError.notReady
        for attempt in 0..<attempts {
            do {
                // 大响应（如消息列表 ~150KB）冷网络下求值慢，失败时记录真实错误码便于定位
                let r = try await web.callAsyncJavaScript(script, arguments: args, contentWorld: .page)
                guard let s = r as? String, let d = s.data(using: .utf8) else { throw DYError.bad("返回为空") }
                if s == Self.unboundReply {  // 没发出去，也不用重试：已经等满 10 秒
                    DYLiveModel.log("DDWRITE unsent \(DYNativeJS.path(of: body) ?? "-") state=\(await writeHookState())")
                    lastErr = DYError.bad("抖音网页签名尚未就绪，请稍后重试")
                    break
                }
                return d
            } catch {
                lastErr = error
                #if DEBUG
                DYLiveModel.log("DDCALL err code=\(String(describing: (error as? WKError)?.code)) \(error.localizedDescription) attempt=\(attempt)")
                #endif
                try? await Task.sleep(nanoseconds: UInt64(600_000_000 * (attempt + 1)))
            }
        }
        throw lastErr
    }

    private var refreshIndex = 0

    /// 观看上报：跟网页版一样，起播时报播放(aweme/stats)、登录时写观看历史(history/write)。
    /// 不上报，账号就学不到你在抖多里看了什么，推荐会和 App 越走越远。
    func reportWatch(_ a: DYAweme, preID: String?, preSeen: Bool) async {
        let d = try? await call(Self.watchJS, args: [
            "id": a.id, "type": String(a.awemeType ?? 0), "author": a.author.uid ?? "",
            "pre": preID ?? "", "seen": preSeen ? "1" : "0"], attempts: 1)
        #if DEBUG
        DYLiveModel.log("DDWATCH \(a.id) \(d.flatMap { String(data: $0, encoding: .utf8) } ?? "fail")")
        #endif
    }
    /// 自己的 sec_uid（拉「喜欢」列表要用）
    var selfSecCache: String?

    /// 后台「真人方式」评论页也用同一份：只要评论区，不要视频声音和全屏
    static var composerNoMediaJS: String { noMediaJS }

    private static let noMediaJS = """
    (() => {
      const P = HTMLMediaElement.prototype;
      P.play = function () { try { this.muted = true; this.pause(); } catch (e) {} return Promise.resolve(); };
      const V = HTMLVideoElement.prototype;
      // 签名页绝不能占用原生全屏播放器；部分网站会直接请求全屏而不调用 play()。
      V.webkitEnterFullscreen = V.webkitEnterFullScreen = function () {};
      for (const key of ['requestFullscreen', 'webkitRequestFullscreen', 'webkitRequestFullScreen']) {
        Element.prototype[key] = function () { return Promise.resolve(); };
      }
      const kill = () => document.querySelectorAll('video,audio').forEach(v => { try {
        v.muted = true; v.pause(); v.removeAttribute('autoplay'); v.preload = 'none';
        v.playsInline = true; v.setAttribute('playsinline', ''); v.setAttribute('webkit-playsinline', '');
      } catch (e) {} });
      const observe = () => {
        kill();
        if (document.documentElement) new MutationObserver(kill).observe(document.documentElement, { childList: true, subtree: true });
      };
      document.addEventListener('DOMContentLoaded', observe);
      if (document.documentElement) observe();
    })();
    """

    func fetchFeed() async throws -> (items: [DYAweme], hasMore: Bool) {
        refreshIndex += 1
        #if DEBUG
        // 复现「开 App 时拉推荐失败」：前 N 次直接当网络失败（DOUDUO_FAIL_FEED=N）
        if let n = ProcessInfo.processInfo.environment["DOUDUO_FAIL_FEED"].flatMap(Int.init), refreshIndex <= n {
            DYLiveModel.log("DDFEED idx=\(refreshIndex) tab s=-1 signed=false len=0 more=false msg= (DOUDUO_FAIL_FEED)")
            throw DYError.blocked("HTTP -1")
        }
        #endif
        let args: [String: Any] = ["refresh": String(refreshIndex)]
        let p = try JSONDecoder().decode(DYFeedPage.self, from: try await call(Self.tabFeedJS, args: args))
        DYLiveModel.log("DDFEED idx=\(refreshIndex) \(p.diag ?? "-") more=\(p.hasMore) msg=\(p.msg ?? "-")")
        if let mix = p.mix { DYLiveModel.log("DDFEEDMIX idx=\(refreshIndex) \(mix)") }
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        if p.items.isEmpty, let m = p.msg, !m.isEmpty { throw DYError.blocked(m) }
        return (p.items, p.hasMore)
    }

    /// 真点赞 / 取消喜欢（网页签名 SDK 或原生票据签名，禁止静默吞掉 200 空回执）
    func digg(_ id: String, like: Bool, itemType: Int = 0) async throws -> DYActionResult {
        let nativeWrite = DYNativeTicket.hasTicket
        if !nativeWrite {
            guard await ensureWriteReady() else {
                #if DEBUG
                ddWrite("DDACT digg abort not-ready id=\(id) like=\(like) itemType=\(itemType)")
                #endif
                return .failed("签名页未就绪，点赞未发送")
            }
        }
        let args: [String: Any] = ["id": id, "type": like ? "1" : "0", "itemType": String(itemType)]
        func requestOnce() async throws -> DYDiggOutcome {
            let d = try await call(Self.diggJS, args: args, attempts: 1)
            let r = try JSONDecoder().decode(DYActionResp.self, from: d)
            #if DEBUG
            ddWrite("DDACT digg id=\(id) like=\(like) itemType=\(itemType) status=\(r.status) code=\(r.statusCode ?? -1) hooked=\(r.hooked.map { $0 ? 1 : 0 } ?? -1) bdt=\(r.bdt ?? 0) vp=\(r.verify != nil ? 1 : 0) msg=\(r.msg ?? "-")")
            #endif
            return DYDiggEvaluator.evaluate(r)
        }

        var outcome = try await requestOnce()
        if case .needsRearm(let why) = outcome {
            guard !nativeWrite, await rearmWritePage() else { return .failed(why) }
            outcome = try await requestOnce()
        }
        if case .needsVerify(let decision) = outcome {
            DYLiveModel.log("DDACT digg verify-required id=\(id) like=\(like)")
            switch await DYPassportVerify.run(decision: decision) {
            case .passed:
                if nativeWrite { await DYCookieJar.shared.pullFromWebKit(tag: "digg") }
                outcome = try await requestOnce()
            case .cancelled:
                return .failed("已取消身份验证")
            case .failed(let why):
                return .failed("身份验证没完成（\(why)）")
            }
        }
        switch outcome {
        case .ok: return .ok
        case .notLoggedIn: return .notLoggedIn
        case .needsVerify: return .failed("验证通过了，但抖音仍要求验证，请稍后再试")
        case .needsRearm(let why), .failed(let why): return .failed(why)
        }
    }

    /// 不感兴趣：网页版同一个接口（commit/dislike/item），抖音据此减少同类推荐
    func dislike(_ id: String) async throws -> DYActionResult {
        let d = try await call(Self.dislikeJS, args: ["id": id], attempts: 2)
        let r = try JSONDecoder().decode(DYActionResp.self, from: d)
        #if DEBUG
        ddWrite("DDACT dislike id=\(id) status=\(r.status) code=\(r.statusCode ?? -1) msg=\(r.msg ?? "-")")
        #endif
        return Self.interpret(r)
    }

    /// 统一解读：status_code 8 = 用户未登录；0 = 成功
    private static func interpret(_ r: DYActionResp) -> DYActionResult {
        if r.status == 200, (r.statusCode ?? 0) == 0 { return .ok }
        if r.statusCode == 8 || (r.msg ?? "").contains("未登录") { return .notLoggedIn }
        return .failed(r.msg?.isEmpty == false ? r.msg! : "HTTP \(r.status) / code \(r.statusCode ?? -1)")
    }

    /// 真收藏 / 取消收藏
    func favorite(_ id: String, add: Bool) async throws -> DYActionResult {
        #if DEBUG
        ddWrite("DDACT fav start id=\(id) add=\(add)")
        #endif
        let d = try await call(Self.favJS, args: ["id": id, "action": add ? "1" : "0"])
        #if DEBUG
        ddWrite("DDACT fav raw \(String(data: d, encoding: .utf8)?.prefix(200) ?? "-")")
        #endif
        let r = try JSONDecoder().decode(DYActionResp.self, from: d)
        #if DEBUG
        ddWrite("DDACT fav id=\(id) add=\(add) status=\(r.status) code=\(r.statusCode ?? -1) msg=\(r.msg ?? "-")")
        #endif
        return Self.interpret(r)
    }

    #if DEBUG
    /// 模拟器扫码登录：直接走抖音 SSO 的二维码接口，二维码存 Documents/qr.png，扫完自动跳 redirect 落 cookie
    func debugQRLogin() async {
        await waitReady()
        let getJS = #"""
        const r = await fetch('https://sso.douyin.com/get_qrcode/?service=' + encodeURIComponent('https://www.douyin.com') + '&need_logo=false&need_short_url=false&aid=6383&account_sdk_source=sso&language=zh', { credentials: 'include' });
        const t = await r.text();
        return t;
        """#
        guard let raw = try? await web.callAsyncJavaScript(getJS, arguments: [:], contentWorld: .page) as? String,
              let d = raw.data(using: .utf8),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let data = j["data"] as? [String: Any],
              let b64 = data["qrcode"] as? String, let token = data["token"] as? String,
              let png = Data(base64Encoded: b64) else {
            DYLiveModel.log("DDQR get 失败 \((try? await web.callAsyncJavaScript(getJS, arguments: [:], contentWorld: .page)) as? String ?? "nil")")
            return
        }
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("qr.png")
        try? png.write(to: u)
        DYLiveModel.log("DDQR 二维码已生成 token=\(token.prefix(8))")
        let checkJS = #"""
        const r = await fetch('https://sso.douyin.com/check_qrconnect/?service=' + encodeURIComponent('https://www.douyin.com') + '&token=' + token + '&need_logo=false&aid=6383&account_sdk_source=sso&language=zh', { credentials: 'include' });
        return await r.text();
        """#
        for _ in 0..<100 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let s = try? await web.callAsyncJavaScript(checkJS, arguments: ["token": token], contentWorld: .page) as? String,
                  let cd = s.data(using: .utf8), let cj = try? JSONSerialization.jsonObject(with: cd) as? [String: Any],
                  let dd = cj["data"] as? [String: Any] else { continue }
            let st = "\(dd["status"] ?? "?")"
            DYLiveModel.log("DDQR status=\(st)")
            if let redirect = dd["redirect_url"] as? String, let ru = URL(string: redirect), !redirect.isEmpty {
                DYLiveModel.log("DDQR 已确认，跳转落 cookie")
                web.load(URLRequest(url: ru))
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                reload()
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if let me = try? await selfProfile() { DYLiveModel.log("DDQR 登录成功 \(me.name)") }
                else { DYLiveModel.log("DDQR 跳转后仍未登录") }
                return
            }
            if st == "5" || st == "4" { DYLiveModel.log("DDQR 二维码过期"); return }
        }
    }

    /// 调试：把真机登录态导出 / 导入到模拟器（只在 DEBUG，本机两台设备之间搬，不上传）
    func debugExportCookies() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let cs = await store.allCookies().filter { $0.domain.contains("douyin") }
        let arr: [[String: Any]] = cs.map { c in
            var p: [String: Any] = ["name": c.name, "value": c.value, "domain": c.domain, "path": c.path,
                                    "secure": c.isSecure, "httpOnly": c.isHTTPOnly]
            if let e = c.expiresDate { p["expires"] = e.timeIntervalSince1970 }
            return p
        }
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dd-cookies.json")
        if let d = try? JSONSerialization.data(withJSONObject: arr) { try? d.write(to: u) }
        DYLiveModel.log("DDCK export \(arr.count) sessionid=\(cs.contains { $0.name == "sessionid" })")
    }

    func debugImportCookies() async {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("dd-cookies.json")
        guard let d = try? Data(contentsOf: u), let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else {
            DYLiveModel.log("DDCK import 没有文件"); return
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        var n = 0
        for p in arr {
            var props: [HTTPCookiePropertyKey: Any] = [.name: p["name"] ?? "", .value: p["value"] ?? "",
                                                      .domain: p["domain"] ?? "", .path: p["path"] ?? "/"]
            if (p["secure"] as? Bool) == true { props[.secure] = "TRUE" }
            if (p["httpOnly"] as? Bool) == true { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let e = p["expires"] as? Double { props[.expires] = Date(timeIntervalSince1970: e) }
            if let c = HTTPCookie(properties: props) { await store.setCookie(c); n += 1 }
        }
        try? FileManager.default.removeItem(at: u)
        DYLiveModel.log("DDCK import \(n)")
        reload()
        try? await Task.sleep(nanoseconds: 8_000_000_000)
        if let me = try? await selfProfile() { DYLiveModel.log("DDCK 登录成功 \(me.name)") } else { DYLiveModel.log("DDCK 导入后仍未登录") }
    }

    /// 探针：在签名页里跑一段 JS（可用 req/base/parse/first），返回字符串
    func probe(_ body: String) async -> String {
        (try? await call(body, args: [:])).flatMap { String(data: $0, encoding: .utf8) } ?? "ERR"
    }
    #endif

    /// 是否已登录（登录后推荐流才跟着账号走）
    func isLoggedIn() async -> Bool {
        // 原生开关：直接读共享 cookie 里的登录票据，不用等网页
        if DYNativeSwitch.loginCookie.on {
            let ok = await DYNativeCookies.loggedIn()
            DYLiveModel.log("DDACT login check native -> \(ok)")
            return ok
        }
        let r = try? await web.callAsyncJavaScript(Self.loginJS, arguments: [:], contentWorld: .page)
        let s = (r as? String) ?? ""
        #if DEBUG
        ddWrite("DDACT login check -> \(s)")
        #endif
        return s.contains("sessionid") || s == "1"
    }

    /// insert：要「插到最前」的评论 cid（逗号分隔，一级评论在前、楼中楼在后）。网页从消息点评论跳视频就是这么定位的，
    /// 实测传楼中楼 cid 时会把它的一级评论顶到第一条，并把那条回复放进 reply_comment。
    func fetchComments(_ id: String, cursor: Int, insert: String? = nil) async throws -> (items: [DYComment], cursor: Int, hasMore: Bool, total: Int) {
        // 原生签名直连：不等签名页就绪；拿不到再走网页
        if DYNative.enabled, let p = await DYNative.comments(id, cursor: cursor, insert: insert) { return p }
        if DYNative.nativeOnly { throw DYError.bad("原生接口失败：评论") }
        let d = try await call(Self.commentJS, args: ["id": id, "cursor": String(cursor), "ins": insert ?? ""])
        let p = try JSONDecoder().decode(DYCommentPage.self, from: d)
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        let withImg = p.items.filter { !($0.images ?? []).isEmpty }.count
        let withStk = p.items.filter { $0.sticker != nil }.count
        if withImg + withStk > 0 { DYLiveModel.log("DDCOMMENTIMG aweme=\(id) n=\(p.items.count) images=\(withImg) stickers=\(withStk)") }
        return (p.items, p.cursor, p.hasMore, p.total)
    }

    private var liveMaxTime = "0"
    private var liveOffset = 0
    private var liveCursorGeneration = UUID()

    /// 同一次关注直播请求的分类结果。空列表不会一律当成没人直播。
    /// `ignoreCache` 用于手动刷新。15 秒内的缓存只有主播信息，没有播放地址。
    func followLiveResult(ignoreCache: Bool = false) async -> DYFollowLiveResult {
        let generation = followSessionCache.generation
        if !ignoreCache, let cached = followSessionCache.cachedItems(now: Date()) {
            let rooms = DYFollowLiveIdentity.unique(cached.map { DYLiveRoom($0) }, id: \.id, webRid: \.webRid)
            DYLiveModel.log("DDFOLLOWLIVE outcome=rooms source=cache n=\(rooms.count) listRequests=0 detailRequests=0")
            return DYFollowLiveResult(kind: .rooms, items: rooms, status: 200, stats: nil, fromCache: true)
        }
        let joining = followSessionCache.beginList(generation: generation)
        let epoch = followSessionCache.listEpoch
        if joining, let followLiveTask {
            let result = await followLiveTask.value
            return scopedFollowResult(result, generation: generation, epoch: epoch)
        }
        followLiveTicket += 1
        let ticket = followLiveTicket
        let task = Task { await self.performFollowLive(generation: generation, epoch: epoch) }
        followLiveTask = task
        let result = await task.value
        if followLiveTicket == ticket {
            followLiveTask = nil
            followSessionCache.finishList(generation: generation)
        }
        return scopedFollowResult(result, generation: generation, epoch: epoch)
    }

    /// 只解析当前这一间。已有可播地址时不再请求。同一个 webRid、同一代际的进行中请求会合并。
    func resolveFollowRoom(webRid: String) async -> DYFollowLiveResult {
        let generation = followSessionCache.generation
        let epoch = followSessionCache.listEpoch
        let result: DYFollowLiveResult
        if followSessionCache.beginRoom(webRid: webRid), let current = followRoomTask, current.rid == webRid {
            result = await current.task.value
        } else {
            followRoomTicket += 1
            let ticket = followRoomTicket
            let task = Task { await self.performFollowRoom(webRid) }
            followRoomTask = (webRid, ticket, task)
            result = await task.value
            if followRoomTask?.ticket == ticket {
                followRoomTask = nil
                followSessionCache.finishRoom(webRid: webRid, generation: generation)
            }
        }
        if result.kind == .notLoggedIn {
            followSessionCache.noteNotLoggedIn(generation: generation, epoch: epoch)
        }
        return scopedFollowResult(result, generation: generation, epoch: epoch)
    }

    private var followLiveTask: Task<DYFollowLiveResult, Never>?
    private var followLiveTicket = 0
    private var followSessionCache = DYFollowSessionCache(ttl: 15)
    private var followRoomTask: (rid: String, ticket: Int, task: Task<DYFollowLiveResult, Never>)?
    private var followRoomTicket = 0

    private func scopedFollowResult(_ result: DYFollowLiveResult, generation: Int, epoch: Int) -> DYFollowLiveResult {
        if result.kind == .notLoggedIn, followSessionCache.generation == generation, followSessionCache.listEpoch == epoch {
            var visible = result
            visible.items = []
            visible.stale = false
            return visible
        }
        guard followSessionCache.accepts(generation: generation, epoch: epoch) else {
            var hidden = result
            hidden.items = []
            hidden.stale = true
            return hidden
        }
        return result
    }

    private func performFollowLive(generation: Int, epoch: Int) async -> DYFollowLiveResult {
        let started = ProcessInfo.processInfo.systemUptime
        let data: Data
        do { data = try await call(DYFollowLiveScripts.list, args: [:], attempts: 2) }
        catch {
            DYLiveModel.log("DDFOLLOWLIVE outcome=request_failed listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .requestFailed, items: [], status: -1, stats: nil)
        }
        do {
            let page = try JSONDecoder().decode(DYFollowLivePayload.self, from: data)
            let items = DYFollowLiveIdentity.unique(page.items, id: \.id, webRid: \.webRid)
            let kind = DYFollowLiveClassify.kind(status: page.status, itemCount: items.count, stats: page.stats)
            let stats = page.stats
            if kind == .rooms, !items.isEmpty {
                followSessionCache.store(items: items.map(\.followMetadata), generation: generation, epoch: epoch, now: Date())
            } else if kind == .notLoggedIn {
                followSessionCache.noteNotLoggedIn(generation: generation, epoch: epoch)
            }
            DYLiveModel.log("DDFOLLOWLIVE outcome=\(kind.rawValue) status=\(page.status) http=\(stats?.http ?? -1) code=\(stats?.code.map(String.init) ?? "-") list=\(stats?.list ?? -1) kept=\(items.count) dropped=\(stats?.dropped ?? -1) listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: kind, items: kind == .rooms ? items : [], status: page.status, stats: stats)
        } catch {
            DYLiveModel.log("DDFOLLOWLIVE outcome=decode_failed listRequests=1 detailRequests=0 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .decodeFailed, items: [], status: -1, stats: nil)
        }
    }

    private func performFollowRoom(_ webRid: String) async -> DYFollowLiveResult {
        let started = ProcessInfo.processInfo.systemUptime
        let data: Data
        do { data = try await call(DYFollowLiveScripts.room, args: ["rid": webRid], attempts: 1) }
        catch {
            DYLiveModel.log("DDFOLLOWROOM outcome=request_failed detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .requestFailed, items: [], status: -1, stats: nil)
        }
        do {
            let page = try JSONDecoder().decode(DYFollowLivePayload.self, from: data)
            let decoded = DYFollowLiveClassify.kind(status: page.status, itemCount: page.items.count, stats: page.stats)
            let playable = page.items.filter { !$0.liveStreams.isEmpty }
            let kind: DYFollowLiveKind = decoded == .rooms && playable.isEmpty ? .filtered : decoded
            DYLiveModel.log("DDFOLLOWROOM outcome=\(kind.rawValue) status=\(page.status) detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: kind, items: kind == .rooms ? playable : [], status: page.status, stats: page.stats)
        } catch {
            DYLiveModel.log("DDFOLLOWROOM outcome=decode_failed detailRequests=1 elapsed=\(Self.elapsed(since: started))")
            return DYFollowLiveResult(kind: .decodeFailed, items: [], status: -1, stats: nil)
        }
    }

    private static func elapsed(since started: TimeInterval) -> String {
        String(format: "%.3f", ProcessInfo.processInfo.systemUptime - started)
    }

    func fetchLive(reset: Bool, zone: DYLiveZone? = nil) async throws -> [DYLiveRoom] {
        if reset { liveMaxTime = "0"; liveOffset = 0; liveCursorGeneration = UUID() }
        let generation = liveCursorGeneration
        if let zone {
            let d = try await callLive(Self.zoneJS, args: ["partition": zone.id, "ptype": zone.type, "offset": String(liveOffset)])
            guard liveCursorGeneration == generation else { return [] }
            let p = try JSONDecoder().decode(DYLiveResp.self, from: d)
            guard p.status == 200 else {
                throw DYError.bad("专区连接失败（HTTP \(p.status)），可打开网页版检查或返回推荐直播")
            }
            liveOffset += 15
            return p.items
        }
        let d = try await call(Self.liveJS, args: ["maxtime": liveMaxTime])
        guard liveCursorGeneration == generation else { return [] }
        let p = try JSONDecoder().decode(DYLiveResp.self, from: d)
        guard p.status == 200 else { throw DYError.blocked("HTTP \(p.status)") }
        liveMaxTime = String(Int(Date().timeIntervalSince1970))
        return p.items
    }

    // 直播专区（网页版 live.douyin.com/categorynew/4_103_1_<id> 同一接口）：一页 15 个，按 offset 翻页
    private static let zoneJS = #"""
    const P = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', enter_from: 'page_refresh',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', os_name: 'Mac OS', os_version: '10.15.7',
      count: '15', offset: offset, partition: partition, partition_type: ptype, req_from: '2' };
    const r = await req('GET', 'https://live.douyin.com/webcast/web/partition/detail/room/v2/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    const arr = d && d.data && Array.isArray(d.data.data) ? d.data.data : null;
    if (!arr) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [] });
    const items = arr.filter(it => it && it.room && it.room.stream_url).map(it => {
      const room = it.room, su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id), webRid: String(it.web_rid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || (room.user_count ? String(room.user_count) : ''),
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    }).filter(x => Object.keys(x.hls).length > 0 || Object.keys(x.flv).length > 0);
    return JSON.stringify({ status: r.s, items });
    """#

    // 直播推荐：live.douyin.com/webcast/feed/（跨子域 XHR 同样被页面 SDK 签名，实测 200 / 20 条）
    private static let liveJS = #"""
    const P = { aid: '6383', app_name: 'douyin_web', live_id: '1', device_platform: 'web', language: 'zh-CN', enter_from: 'link_share',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', os_name: 'Mac OS', os_version: '10.15.7', channel: 'channel_pc_web',
      request_tag_from: 'web', need_map: '1', liveid: '1', is_draw: '1', inner_from_drawer: '0', custom_count: '20',
      action: 'load_more', action_type: 'loadmore', enter_source: 'web_homepage_hot_web_live_card',
      source_key: 'web_homepage_hot_web_live_card', is_ssr: 'true', maxtime: maxtime };
    const r = await req('GET', 'https://live.douyin.com/webcast/feed/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    if (!d || !Array.isArray(d.data)) return JSON.stringify({ status: r.s === 200 ? 403 : r.s, items: [] });
    const items = d.data.filter(it => it && it.type === 1 && it.data && it.data.stream_url).map(it => {
      const room = it.data, su = room.stream_url || {}, o = room.owner || {};
      return { id: String(room.id_str || room.id), webRid: String(it.web_rid || o.web_rid || ''), title: room.title || '',
        owner: o.nickname || '', avatar: first(o.avatar_thumb), cover: first(room.cover), ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0,
        viewers: (room.stats && room.stats.user_count_str) || room.user_count_str || '',
        hls: su.hls_pull_url_map || {}, flv: compatibleLiveFLV(su), portrait: su.stream_orientation !== 2, def: su.default_resolution || null };
    }).filter(x => Object.keys(x.hls).length > 0 || Object.keys(x.flv).length > 0);
    return JSON.stringify({ status: r.s, items });
    """#

    private static let diggJS = #"""
    const sdkOk = typeof sdkReady === 'function' ? await sdkReady(6000) : true;
    if (!sdkOk) {
      return JSON.stringify({ status: 403, statusCode: null, msg: '签名模块未就绪', hooked: false, verify: null, bdt: 0 });
    }
    const it = (typeof itemType === 'string' && itemType) ? itemType : '0';
    // 网页版同款：参数在表单里（只放 query、body 为空时会被人机验证 bdturing 拦下）
    const u = '/aweme/v1/web/commit/item/digg/?' + q({});
    const r = await req('POST', u, new URLSearchParams({ aweme_id: id, item_type: it, type: type }).toString());
    const raw = r.t || '';
    const d = parse(raw) || {};
    const statusCode = typeof d.status_code === 'number' ? d.status_code : null;
    const h = String(r.h || '');
    const vm = h.match(/\nx-tt-verify-passport-decision:\s*([^\r\n]*)/i);
    const verify = statusCode !== 0 && vm && vm[1].trim() ? vm[1].trim() : null;
    const bdt = statusCode !== 0 && /\nx-vc-bdturing-parameters:/i.test(h) ? 1 : 0;
    const empty200 = r.s === 200 && statusCode === null && !raw.trim();
    const fallback = empty200 ? '抖音返回空响应，点赞未确认生效' : (r.s === -10 ? '登录签名票据未就绪' : (r.s === 200 ? '' : raw.slice(0, 120)));
    return JSON.stringify({ status: r.s, statusCode, msg: d.status_msg || fallback, hooked: true, verify, bdt });
    """#

    private static let dislikeJS = #"""
    const r = await req('POST', '/aweme/v1/web/commit/dislike/item/?' + q({ aweme_id: id }),
      new URLSearchParams({ aweme_id: id }).toString());
    const d = parse(r.t) || {};
    return JSON.stringify({ status: r.s, statusCode: d.status_code, msg: d.status_msg || (r.s === 200 ? '' : (r.t || '').slice(0, 120)) });
    """#

    private static let favJS = #"""
    const P = Object.assign({}, base, { aweme_id: id, action: action });
    const tries = ['/aweme/v1/web/commit/item/collect/', '/aweme/v1/web/aweme/collect/'];
    let last = { status: -1 };
    for (const u of tries) {
      const r = await req('POST', u + '?' + new URLSearchParams(P).toString(), '');
      const d = parse(r.t) || {};
      if (r.s === 200 && (d.status_code === 0 || d.status_code === undefined)) return JSON.stringify({ status: 200, statusCode: 0 });
      last = { status: r.s, statusCode: d.status_code, msg: (d.status_msg || r.t.slice(0, 120)) };
    }
    return JSON.stringify(last);
    """#

    /// SDK 就绪后清空隐藏页：停媒体、清 body 与样式表，之后新增元素（脚本除外）也移除。
    /// 清空后签名请求照常（热搜、观看上报、作品列表都验证过）。
    private static let quietPageJS = #"""
    (() => { try {
      document.querySelectorAll('video,audio').forEach(v => { try { v.pause(); v.removeAttribute('src'); v.load(); } catch (e) {} });
      if (document.body) {
        document.body.replaceChildren();
        new MutationObserver(ms => ms.forEach(m => m.addedNodes.forEach(n => { if (n.nodeType === 1 && n.tagName !== 'SCRIPT' && n.tagName !== 'IFRAME') n.remove(); })))
          .observe(document.body, { childList: true });
      }
      document.querySelectorAll('style,link[rel=stylesheet]').forEach(e => e.remove());
      return 'quiet';
    } catch (e) { return 'err ' + e; } })()
    """#

    private static let loginJS = #"""
    return (document.cookie || '').includes('sessionid') ? 'sessionid' : '0';
    """#

    // 共用：在页面世界里发 XHR（被抖音 SDK hook，自动加签名）
    static let unboundReply = "ddUnbound"
    /// 加在每个写请求前面：网页给请求带上登录绑定（`bd-ticket-guard-*`、`x-tt-session-dtrait`）之前不许发，
    /// 缺了抖音会回「用户未登录」并作废登录。完整网页显示加载完、`bdms` 就绪后，约 2 秒才装好这两样。
    /// `DTraitSDK` 比它的头早一点出现，所以再等 0.5 秒。移植自 MyDouyin 151a02a9。
    static let bindingJS = #"""
    if (!await (async () => {
      for (const start = Date.now(); ;) {
        const sdk = window.ucSecureConsumerSDK;
        const status = sdk && typeof sdk.getStatus === 'function' && sdk.getStatus();
        if (document.readyState === 'complete' && window.bdms && window.DTraitSDK && (!status || status.state === 'ready')) {
          if (!window.__ddBoundSince) window.__ddBoundSince = Date.now();
          if (Date.now() - window.__ddBoundSince >= 500) return true;
        }
        if (Date.now() - start >= 10000) return false; // 看钟不数次数：隐藏网页的定时器会变慢
        await new Promise(ok => setTimeout(ok, 100));
      }
    })()) return 'ddUnbound';

    """#

    static let requestJS = #"""
    // VLCKit 3 能播 AVC-FLV，但部分 HEVC-FLV 会一直等首帧；先读网页 SDK 明确给出的编码，不能盲试 6 秒。
    const compatibleLiveFLV = su => {
      const raw = su.live_core_sdk_data && su.live_core_sdk_data.pull_data && su.live_core_sdk_data.pull_data.stream_data;
      const sdk = typeof raw === 'string' ? parse(raw) : raw;
      const streams = [];
      for (const [name, group] of Object.entries((sdk && sdk.data) || {})) {
        if (name === 'ao') continue; // ao 是纯音频，不能拿它的 h264 标记判定同路径视频流。
        for (const stream of Object.values(group || {})) {
          if (!stream || !stream.flv || stream.enableEncryption) continue;
          const params = typeof stream.sdk_params === 'string' ? parse(stream.sdk_params) : stream.sdk_params;
          const codec = String((params && params.VCodec) || '').toLowerCase();
          if ((codec === 'h264' || codec === 'avc') && Number(params.vbitrate) > 0) streams.push(stream.flv);
        }
      }
      const urls = new Set(streams);
      const out = Object.fromEntries(Object.entries(su.flv_pull_url || {}).filter(([_, u]) => urls.has(u)));
      // 原画档只出现在 SDK 数据里（flv_pull_url 最高到蓝光）；已有可播的 H.264 FLV 时才补上，免得跳过 H.265 房间的换流
      const origin = sdk && sdk.data && sdk.data.origin && sdk.data.origin.main;
      if (origin && origin.flv && !origin.enableEncryption && Object.keys(out).length && !out.ORIGION) {
        const params = typeof origin.sdk_params === 'string' ? parse(origin.sdk_params) : origin.sdk_params;
        const codec = String((params && params.VCodec) || '').toLowerCase();
        if ((codec === 'h264' || codec === 'avc') && Number(params.vbitrate) > 0) out.ORIGION = origin.flv;
      }
      return out;
    };
    const req = (method, path, body, headers = {}) => new Promise(ok => {
      const x = new XMLHttpRequest();
      let done = false;
      const fin = r => { if (!done) { done = true; ok(r) } };
      x.timeout = 12000;
      x.ontimeout = () => fin({ s: -2, t: '' });
      // 硬超时：页面安全 SDK 会接管 XHR，部分接口它压着不放、x.timeout 也不触发 → Promise 永远挂死
      setTimeout(() => { try { x.abort() } catch (e) {} fin({ s: -3, t: '' }) }, 14000);
      x.open(method, path); x.withCredentials = true;
      const extraHeaders = Object.entries(headers || {});
      const hasHeader = name => extraHeaders.some(([key]) => key.toLowerCase() === name);
      if (!hasHeader('accept')) x.setRequestHeader('Accept', 'application/json, text/plain, */*');
      if (method === 'POST' && !hasHeader('content-type')) x.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded; charset=UTF-8');
      for (const [name, value] of extraHeaders) x.setRequestHeader(name, String(value));
      x.onload = () => { let h = ''; try { h = '\n' + (x.getAllResponseHeaders() || ''); } catch (e) {} fin({ s: x.status, t: x.responseText, u: String(x.responseURL || ''), h }); }; x.onerror = () => fin({ s: -1, t: '' });
      x.send(body || null);
    });
    const base = { device_platform: 'webapp', aid: '6383', channel: 'channel_pc_web', pc_client_type: '1', pc_libra_divert: 'Mac',
      update_version_code: '170400', support_h265: '1', support_dash: '0', version_code: '170400', version_name: '17.4.0',
      cookie_enabled: 'true', screen_width: '1440', screen_height: '900', browser_language: 'zh-CN', browser_platform: 'MacIntel',
      browser_name: 'Safari', browser_version: '26.0', browser_online: 'true', engine_name: 'WebKit', engine_version: '605.1.15',
      os_name: 'Mac OS', os_version: '10.15.7', cpu_core_num: '8', device_memory: '8', platform: 'PC', downlink: '10',
      effective_type: '4g', round_trip_time: '50' };
    const parse = t => { try { return JSON.parse(t) } catch (e) { return null } };
    // 抖音安全 SDK 在 load 之后还要一会儿才接管 XHR；没接管就发写请求会不带 a_bogus 签名，
    // 服务端直接丢弃（200 空 body 或 403），而读接口不受影响。写接口一律先等它就绪。
    const sdkReady = async (ms) => {
      const t0 = Date.now();
      while (Date.now() - t0 < (ms || 6000)) {
        let hooked = false;
        try { hooked = !/native code/.test(XMLHttpRequest.prototype.send.toString()) && !/native code/.test(window.fetch.toString()) } catch (e) {}
        if (typeof window.byted_acrawler !== 'undefined' && hooked) return true;
        await new Promise(r => setTimeout(r, 150));
      }
      return false;
    };
    const first = o => (o && o.url_list && o.url_list[0]) || null;
    const q = s => new URLSearchParams(Object.assign({}, base, s)).toString();
    // 只去掉 os_name 就有作品；主页资料等接口不受影响）→ 主页作品一直「这里还没有内容」
    const qPost = s => { const o = Object.assign({}, base, s); delete o.os_name; return new URLSearchParams(o).toString(); };
    // 直连 CDN（douyinvod）优先：实测首字节 0.27–0.30s；www.douyin.com/aweme/v1/play/ 多跳一次 0.95–1.85s
    const pickPlay = l => (l || []).find(u => !u.includes('/aweme/v1/play/')) || (l && l[0]) || null;
    const pickRedirect = l => (l || []).find(u => u.includes('/aweme/v1/play/')) || null;
    // 清晰度：按「有效码率」挑最高一档（H.265 同码率约等于 H.264 的 1.4 倍），跳过弱网档
    const resOf = r => {
      const pa = r.play_addr || {}, w = pa.width || 0, h = pa.height || 0;
      if (w && h) return Math.min(w, h);
      // 档名两种：normal_540_0（分辨率在中间）/ 540_3_1、1080_1_1（分辨率在开头，多为 H.265）
      const m = /(?:^|_)(\d{3,4})_/.exec(r.gear_name || ''); return m ? +m[1] : 0;
    };
    // format=dash 的档只有画面没有声音（音轨单独给），只能用 format=mp4 的
    // 档名末位 _2 = 字节自研 ByteVC2（文件里是 bvc2），iPhone 解不了 → 有声没画面。
    // 普通视频的 H.265 档末位是 _1（hvc1，能解）。播放地址只从能解的档里挑。
    const decodable = r => !/_2$/.test(r.gear_name || '');
    const withAudio = r => (!r.format || r.format === 'mp4') && decodable(r);
    // 弱网档：档名带 adapt_lowest / lower 且不超过 1080p。
    // 2K / 4K 档也叫 adapt_lowest_1440_1、adapt_lowest_4_1、…_adapt_lower_4_1（H.265，码率不低），不能按名字一起丢掉
    const weakGear = r => /adapt_lowest|lower/i.test(r.gear_name || '') && resOf(r) <= 1080;
    // 帧率：每档自带 FPS（30 / 59 / 60 …）。高帧档只出现在 2K / 4K（2026-12 实测 89 条里 25 条有），多数时候码率也最高、本来就会选中
    const fpsOf = r => +r.FPS || 0;
    const effRate = r => (r.bit_rate || 0) * (r.is_h265 ? 1.4 : 1);
    const bestRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length)
        .filter(r => !weakGear(r));
      rs.sort((a, b) => effRate(b) - effRate(a));
      const top = rs[0] || null;
      if (!top || fpsOf(top) >= 48) return top;
      // 画质相近就要高帧：分辨率不低于最高码率那档，有效码率不低于它的 6 成
      return rs.find(r => fpsOf(r) >= 48 && resOf(r) >= resOf(top) && effRate(r) >= effRate(top) * 0.6) || top;
    };
    const fastRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length && resOf(r) >= 540);
      rs.sort((a, b) => (a.bit_rate || 0) - (b.bit_rate || 0));
      return rs[0] || null;
    };
    // 省流量档：≥540p、非弱网档里码率最低的（H.265 优先，同画质约省一半）
    const saverRate = v => {
      const rs = (v.bit_rate || []).filter(r => r && withAudio(r) && r.play_addr && r.play_addr.url_list && r.play_addr.url_list.length
        && resOf(r) >= 540 && !/adapt_lowest|lower/i.test(r.gear_name || ''));
      rs.sort((a, b) => (a.bit_rate || 0) - (b.bit_rate || 0));
      return rs[0] || null;
    };
    const gearList = v => {
      const best = {};
      for (const r of (v.bit_rate || [])) {
        if (!r || !withAudio(r) || !r.play_addr || !r.play_addr.url_list || !r.play_addr.url_list.length) continue;
        if (weakGear(r)) continue;
        const res = resOf(r);
        if (!res) continue;
        const score = effRate(r);
        if (!best[res] || score > best[res].score) best[res] = { score, url: pickRedirect(r.play_addr.url_list) || pickPlay(r.play_addr.url_list) };
      }
      return Object.keys(best).map(k => ({ res: +k, url: best[k].url })).filter(g => g.url).sort((x, y) => y.res - x.res);
    };
    // 抖音作品 → 精简结构（推荐 / 关注 / 搜索 / 喜欢 / 收藏 / 历史 / 作品 共用）
    // 图文的背景音乐：音乐播放地址优先；部分作品的 play_url 是空的（授权曲目常见），
    // 这时作品自带的视频地址就是一条纯音频音轨，直接拿来当背景音乐。
    const audioURL = o => {
      if (!o) return null;
      const list = Array.isArray(o.url_list) ? o.url_list : [];
      const u = list.find(x => typeof x === 'string' && /^https?:\/\//.test(x));
      if (u) return u;
      return (typeof o.uri === 'string' && /^https?:\/\//.test(o.uri)) ? o.uri : null;
    };
    const galleryMusic = a => {
      const m = audioURL(a && a.music && a.music.play_url);
      if (m) return m;
      if (!(a && a.images && a.images.length)) return null;
      return audioURL(a && a.video && a.video.play_addr);
    };
    // 实况照片：images[i].video 是那张照片配的几秒短视频。与 images 逐张对齐（没有视频的给空串），全无则返回 null；alts 是各自的备用地址
    const liveVideoList = a => {
      const out = [], alts = [];
      for (const i of (a.images || [])) {
        if (!first(i)) continue;
        const pa = i.video && (i.video.play_addr || i.video.play_addr_h264);
        const l = (pa && pa.url_list) || [];
        const main = pickRedirect(l) || pickPlay(l) || '';
        out.push(main);
        alts.push(pickPlay(l.filter(u => u !== main)) || '');
      }
      return out.some(Boolean) ? { out, alts } : null;
    };
    const mapA = a => {
      const v = a.video || {}, urls = (v.play_addr && v.play_addr.url_list) || [];
      const st = a.statistics || {};
      const allURLs = [...urls, ...((v.bit_rate || []).filter(withAudio).flatMap(r => (r.play_addr && r.play_addr.url_list) || []))];
      const def = pickPlay(urls), br = bestRate(v), best = br ? pickPlay(br.play_addr.url_list) : null;
      // 最优档没有重定向地址时，退而求其次找任意一档的重定向地址（直连 CDN 现在 403，不能用来起播）
      const anyRedirect = pickRedirect(br ? br.play_addr.url_list : urls) || pickRedirect(allURLs);
      const primary = anyRedirect || best || def;
      const chosen = br && br.play_addr.url_list.includes(primary) ? br.play_addr.url_list : urls;
      const backup = [...chosen, best, def].find(u => u && u !== primary && /^https?:\/\//.test(u));
      const fr = fastRate(v), fast = fr ? pickPlay(fr.play_addr.url_list) : null;
      const pd = v.play_addr || {}, live = liveVideoList(a);
      return {
        id: String(a.aweme_id), desc: a.desc || '',
        hashtagNames: [...new Set([...(a.text_extra || []).map(t => t.hashtag_name), ...(a.cha_list || []).map(t => t.cha_name)].filter(t => typeof t === 'string' && t.trim()))], width: v.width || 0, height: v.height || 0, duration: (v.duration || 0) / 1000,
        // ⚠️ 播放优先用重定向地址 /aweme/v1/play/：直连 CDN(douyinvod) 现在一律 403
        //（2026-11 实测新拉的数据也是 403），拿它起播会一直等到 AVPlayer 超时（10–30 秒黑屏）。
        // play = 重定向（能播、稳定）；playAlt = 直连 CDN（仅作兜底，下载仍优先用它快速重定向都行）
        play: primary,
        playAlt: backup || null,
        playFast: fast && fast !== (best || def) ? fast : null,
        playSaver: (() => { const r = saverRate(v); return r ? (pickRedirect(r.play_addr.url_list) || pickPlay(r.play_addr.url_list)) : null; })(),
        gears: gearList(v),
        q: (br ? (br.gear_name || '?') + ' ' + resOf(br) + 'p h265=' + (br.is_h265 ? 1 : 0) + ' ' + Math.round((br.bit_rate || 0) / 1000) + 'k' : 'nolist')
          + ' | def ' + (pd.width || 0) + 'x' + (pd.height || 0) + ' | gears ' + (v.bit_rate || []).map(r => (r.gear_name || '?') + ':' + Math.round((r.bit_rate || 0) / 1000) + 'k' + (r.is_h265 ? 'h' : '') + (fpsOf(r) ? '@' + fpsOf(r) : '')).join(','),
        // origin_cover = 原比例首帧（竖屏就是竖的）；cover 是网页推荐用的 4:3 横版裁切，会让竖屏视频先显示成横的
        cover: (a.__ddSelfList ? (first(v.cover) || first(v.origin_cover)) : (first(v.origin_cover) || first(v.cover)))
          || (a.images && a.images[0] && first(a.images[0])) || null,
        images: (a.images || []).map(i => first(i)).filter(Boolean),
        liveVideos: live && live.out,
        liveVideoAlts: live && live.alts,
        author: { name: (a.author && a.author.nickname) || '', avatar: a.author && first(a.author.avatar_thumb), secUid: a.author && a.author.sec_uid, uid: a.author && a.author.uid ? String(a.author.uid) : null, follow: a.author ? (a.author.follow_status || 0) : 0 },
        awemeType: a.aweme_type || 0,
        publishedAt: typeof a.create_time === 'number' && Number.isFinite(a.create_time) && a.create_time > 0 ? a.create_time : null,
        publicationCityCode: typeof a.city === 'string' ? a.city : Number.isSafeInteger(a.city) ? String(a.city) : null,
        publicationCountry: a.region == null ? null : typeof a.region === 'string' ? a.region : '?',
        aiDeclaration: a.risk_infos && typeof a.risk_infos.content === 'string' && /(?:\bAI\b|人工智能)/i.test(a.risk_infos.content) ? (a.risk_infos.content.trim() || null) : null,
        stats: { digg: st.digg_count || 0, comment: st.comment_count || 0, collect: st.collect_count || 0, share: st.share_count || 0, play: st.play_count == null ? null : Number(st.play_count) },
        music: (a.music && a.music.title) || '',
        musicURL: galleryMusic(a),
        musicID: (a.music && (a.music.id_str || (a.music.id != null ? String(a.music.id) : ''))) || null,
        mixID: (a.mix_info && a.mix_info.mix_id) ? String(a.mix_info.mix_id) : null,
        mixName: (a.mix_info && a.mix_info.mix_name) || null,
        userDigged: a.user_digged ? 1 : 0,
        isCollect: (a.is_collect || a.is_collected || (a.collect_stat === 1)) ? 1 : 0,
        product: mapProduct(a)
      };
    };
    // 小黄车：anchor_info.extra 是 JSON 字符串数组，商品项带 product_id + product_detail_schema（ecom.douyin.com 详情页）。
    // anchor_info 也用于地点/游戏/小程序等挂件，只认带商品详情页的那种。
    function mapProduct(a) {
      try {
        const ai = a && a.anchor_info;
        if (!ai || typeof ai.extra !== 'string') return null;
        const list = JSON.parse(ai.extra);
        const p = (Array.isArray(list) ? list : [list]).find(x => x && x.product_id && /^https:\/\/[a-z0-9.-]*(douyin|jinritemai)\.com\//.test(x.product_detail_schema || x.jump_schema || ''));
        if (!p) return null;
        const img = p.elastic_images && p.elastic_images[0] && ((p.elastic_images[0].url_list || [])[0] || p.elastic_images[0].uri);
        return { id: String(p.product_id), promotionId: p.promotion_id ? String(p.promotion_id) : null, title: p.title || p.elastic_title || '商品',
          image: img || null, sales: typeof p.sales === 'number' ? p.sales : null,
          detailURL: p.product_detail_schema || p.jump_schema };
      } catch (e) { return null; }
    }
    """#

    // 网页推荐与 MyDouyin 的 Feed 一致：refresh_index 从 1 递增，pull_type 始终为 0。
    private static let tabFeedJS = #"""
    const r = await req('GET', '/aweme/v1/web/tab/feed/?' + q({ count: '10', refresh_index: refresh,
      video_type_select: '1', aweme_pc_rec_raw_data: '{}', globalwid: '', pull_type: '0' }));
    const d = parse(r.t);
    if (!d) return JSON.stringify({ status: r.s, items: [], hasMore: false, msg: (r.t || '').replace(/[^\u4e00-\u9fa5A-Za-z0-9 ]/g, '').slice(-20),
      diag: 'tab s=' + r.s + ' signed=' + /a_bogus=/.test(r.u || '') + ' len=' + (r.t || '').length });
    const raw = d.aweme_list || [];
    """# + "\n" + feedItemsJS + "\n" + #"""
    // 推荐流成分统计（只读、不改过滤）：被丢的按原因分；保留的里标出带商品 / 直播中 / 软广的。
    // 字段名以网页接口实际为准，未知字段一并按 key 名收集，便于第一次拿到真实样本。
    const mix = { ad: 0, live: 0, noVideo: 0, other: 0, shop: 0, liveAuthor: 0, softAd: 0, keys: {} };
    const hasAny = (o, ks) => ks.some(k => o && o[k] != null && o[k] !== 0 && o[k] !== '' && !(Array.isArray(o[k]) && !o[k].length));
    for (const a of raw) {
      if (!a) continue;
      const isAd = !!(a.is_ads || a.raw_ad_data || a.ad_info);
      const isLive = !!(a.cell_room || a.room_id || (a.aweme_type === 101) || a.live_reason || a.web_rawdata && /room/.test(a.web_rawdata));
      const kept = a.video && !a.is_ads && !a.raw_ad_data;   // 统计口径不变：ad= 仍是广告条数
      if (!kept) {
        if (isAd) mix.ad++; else if (isLive) mix.live++; else if (!a.video) mix.noVideo++; else mix.other++;
        if (!a.video) for (const k of Object.keys(a)) if (/room|live|ad|ecom|shop|product|cell/i.test(k)) mix.keys['drop.' + k] = 1;
        if (isLive && !mix.liveSample) mix.liveSample = JSON.stringify({ t: a.aweme_type, id: a.aweme_id, cell_room: a.cell_room, live_sort_info: a.live_sort_info }).slice(0, 4000);
        continue;
      }
      if (hasAny(a, ['anchor_info', 'product_info', 'products_info', 'commerce_info', 'shop_info', 'promotions', 'simple_promotions', 'ecom_info', 'commodity_info'])
          || (a.commerce_info && (a.commerce_info.head_image_num || a.commerce_info.ad_source || a.commerce_info.ad_auction_type))) mix.shop++;
      if (a.author && (a.author.room_id || a.author.live_status === 1 || a.author.room_data)) mix.liveAuthor++;
      if (a.anchor_info && !mapProduct(a) && (mix.anchorSamples || 0) < 2) { mix.anchorSamples = (mix.anchorSamples || 0) + 1; mix.anchorSample = (mix.anchorSample || '') + ' ## ' + JSON.stringify({ type: a.anchor_info.type, title: a.anchor_info.title, extra: String(a.anchor_info.extra || '').slice(0, 700), sp: a.simple_promotions ? String(a.simple_promotions).slice(0, 500) : null }); }
      if (a.simple_promotions && (mix.spSamples || 0) < 1) { mix.spSamples = 1; mix.anchorSample = (mix.anchorSample || '') + ' ## SP ' + String(typeof a.simple_promotions === 'string' ? a.simple_promotions : JSON.stringify(a.simple_promotions)).slice(0, 1500); }
      if (a.is_ads === false && (a.ad_aweme_source || (a.commerce_config_data && a.commerce_config_data.length))) mix.softAd++;
      for (const k of Object.keys(a)) if (/anchor|product|promotion|commerce|ecom|shop|goods|commodity|cart|room/i.test(k)) mix.keys[k] = (mix.keys[k] || 0) + 1;
    }
    const mixLine = 'ad=' + mix.ad + ' live=' + mix.live + ' noVideo=' + mix.noVideo + ' other=' + mix.other +
      ' | kept shop=' + mix.shop + ' liveAuthor=' + mix.liveAuthor + ' softAd=' + mix.softAd +
      ' | keys=' + Object.keys(mix.keys).sort().join(',') + (mix.liveSample ? ' | LIVESAMPLE ' + mix.liveSample : '') + (mix.anchorSample ? ' | ANCHOR' + mix.anchorSample : '');
    return JSON.stringify({ status: r.s, items, hasMore: !!d.has_more, msg: d.status_msg || null, mix: mixLine,
      diag: 'tab s=' + r.s + ' code=' + d.status_code + ' signed=' + /a_bogus=/.test(r.u || '') + ' raw=' + raw.length + ' kept=' + items.length + ' tall=' + tall + ' follow=' + fol });
    """#

    static let feedItemsJS = #"""
    // 推荐里的直播卡片（cell_room.rawdata 是直播间 JSON）：能拿到拉流地址的才留，按原位置插在视频之间
    const mapLiveCard = a => {
      const rd = a.cell_room && (typeof a.cell_room.rawdata === 'string' ? parse(a.cell_room.rawdata) : a.cell_room.rawdata);
      if (!rd || rd.status !== 2 || !rd.stream_url) return null;
      const su = rd.stream_url, o = rd.owner || {};
      const hls = Object.assign({}, su.hls_pull_url_map || {});
      if (!Object.keys(hls).length && su.hls_pull_url) hls[su.default_resolution || 'HD1'] = su.hls_pull_url;
      const flv = compatibleLiveFLV(su);
      if (!Object.keys(hls).length && !Object.keys(flv).length) return null;
      const portrait = su.stream_orientation !== 2;
      const cover = first(rd.cover) || first(o.avatar_large) || null;
      const viewers = (rd.stats && rd.stats.user_count_str) || rd.user_count_str || (rd.user_count ? String(rd.user_count) : '');
      // 标题：直播间标题为空 / 只是「xx正在直播」时，用卡片自带的文案（a.desc），再不行用「主播名 正在直播」
      const generic = !rd.title || /正在直播$/.test(rd.title);
      const liveTitle = (generic && a.desc) ? a.desc : (rd.title || a.desc || ((o.nickname || '') + ' 正在直播'));
      return { id: 'live_' + String(rd.id_str || rd.id), desc: liveTitle, width: portrait ? 1080 : 1920, height: portrait ? 1920 : 1080, duration: 0,
        play: null, cover, images: [],
        author: { name: o.nickname || '', avatar: first(o.avatar_thumb), secUid: o.sec_uid || null, uid: o.id_str || (o.id ? String(o.id) : null), follow: (o.follow_info && o.follow_info.follow_status) || 0 },
        stats: { digg: 0, comment: 0, collect: 0, share: 0 }, music: '', userDigged: 0, isCollect: 0, awemeType: 101,
        live: { roomID: String(rd.id_str || rd.id), webRid: String(o.web_rid || rd.web_rid || (a.cell_room && a.cell_room.web_rid) || ''), title: liveTitle,
          owner: o.nickname || '', avatar: first(o.avatar_thumb), cover, viewers, hls, flv, portrait, def: su.default_resolution || null, ownerSec: o.sec_uid || null, ownerUID: o.id_str || (o.id ? String(o.id) : null), ownerFollow: (o.follow_info && o.follow_info.follow_status) || 0 } };
    };
    // 广告不再丢：带 isAd 标记交给原生侧，设置里关了「推荐里显示广告」再过滤（以前 a.is_ads / raw_ad_data 直接丢）
    const items = raw.map(a => !a ? null : (a.cell_room ? mapLiveCard(a) : (a.video ? Object.assign(mapA(a), (a.is_ads || a.raw_ad_data) ? { isAd: true } : {}) : null))).filter(Boolean);
    const tall = raw.filter(a => a && a.video && a.video.height > a.video.width * 1.05).length;
    const fol = raw.filter(a => a && a.author && a.author.follow_status).length;
    """#

    private static let watchJS = #"""
    const s = await req('POST', '/aweme/v2/web/aweme/stats/?' + q({}),
      new URLSearchParams({ aweme_type: type, item_id: id, source: '0', play_delta: '1' }).toString());
    const ds = parse(s.t) || {};
    let h = { s: 0 }, dh = {};
    if (author) {
      h = await req('POST', '/aweme/v1/web/history/write/?' + q({}),
        new URLSearchParams({ aweme_id: id, author_id: author, pre_item_seen: seen, pre_item_id: pre }).toString());
      dh = parse(h.t) || {};
    }
    return JSON.stringify({ stats: [s.s, ds.status_code], history: [h.s, dh.status_code] });
    """#

    private static let commentJS = #"""
    const P = Object.assign({}, base, { aweme_id: id, cursor: cursor, count: '20', item_type: '0', whale_cut_token: '', cut_version: '1', rcFT: '' });
    if (ins) P.insert_ids = ins;
    const r = await req('GET', '/aweme/v1/web/comment/list/?' + new URLSearchParams(P).toString());
    const d = parse(r.t);
    if (!d) return JSON.stringify({ status: r.s, items: [], cursor: 0, hasMore: false, total: 0, msg: 'blocked' });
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
    const one = c => ({
      id: ddCommentID(c), text: c.text || '', name: (c.user && c.user.nickname) || '', sec: (c.user && c.user.sec_uid) || null, avatar: c.user && first(c.user.avatar_thumb),
      digg: c.digg_count || 0, time: c.create_time || 0, replies: c.reply_comment_total || 0, ip: c.ip_label || null, userDigged: c.user_digged ? 1 : 0,
      images: ddImages(c), sticker: ddSticker(c),
      parent: ddStableID(c.reply_id),
      uid: ddStableID(c.user && c.user.uid),
      replyTo: ddStableID(c.reply_to_reply_id),
      replyToName: c.reply_to_username || null
    });
    // insert_ids 定位楼中楼时，那条回复挂在一级评论的 reply_comment 里
    const items = (d.comments || []).map(c => Object.assign(one(c), (ins && c.reply_comment && c.reply_comment.length) ? { pinned: c.reply_comment.map(r => Object.assign(one(r), { replies: 0 })) } : {}));
    return JSON.stringify({ status: r.s, items, cursor: d.cursor || 0, hasMore: !!d.has_more, total: d.total || 0, msg: null });
    """#
}

/// 隐藏网页要挂进窗口里，JS 定时器 / 网络才不被系统节流
struct DouyinBridgeHost: UIViewRepresentable {
    let bridge: DouyinBridge
    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.accessibilityElementsHidden = true
        v.alpha = 0.01
        v.clipsToBounds = true
        bridge.web.frame = CGRect(x: 0, y: 0, width: 1200, height: 800)
        if !DDPerfExperiment.off("SIGNWEB") { v.addSubview(bridge.web) }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
