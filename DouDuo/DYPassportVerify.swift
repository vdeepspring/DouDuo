import UIKit
import WebKit

///
/// 真机 12:35–12:36：评论接口回 200 空 body，响应头带 `x-tt-verify-passport-decision`（日志 vp=1）。
/// 官方网页版（client-entry 请求层）遇到这个头：动态加载身份验证 SDK（webpack 块 5747 / 模块 581289），
/// `init({aid:6383, isNewVerifyUI:true})` 后 `verify(JSON.parse(头的值))`，`status` 为真就把同一个请求再发一次。
/// 这里照做：开一个可见的抖音网页（同一份登录、同一个 UA），在里面调官方 SDK 让用户自己完成验证。
/// 验证内容（短信/人脸等）全在抖音自己的页面里，App 不读不存；日志只记阶段和结果。
struct DYCommentNeedsVerify: Error {
    /// 响应头原值，只在内存里转交给官方 SDK，不入日志
    let decision: String
}

@MainActor
enum DYPassportVerify {
    enum Outcome: Equatable { case passed, failed(String), cancelled }

    /// 单元测试目标里没有 DYLiveModel；App 启动时接到 ddlog
    static var log: (String) -> Void = { _ in }

    /// 验证由当前网页持有；桥接只读取进度，不跨导航等待用户完成。
    static let runJS = #"""
    if (location.origin !== 'https://www.douyin.com') return null;
    if (Object.hasOwn(self, key)) return self[key]();
    const sleep = ms => new Promise(r => setTimeout(r, ms));
    const out = (status, stage, msg) => JSON.stringify({ status: !!status, stage, msg: msg || null });
    let snapshot = out(false, 'preparing');
    // 只向所在网页暴露只读查询，验证回执留在闭包内。
    Object.defineProperty(self, key, { value: () => { void task; return snapshot; } });
    const task = (async () => {
      let req = null;
      for (let i = 0; i < 75; i++) {
        const ch = self.webpackChunkdouyin_web;
        if (typeof ch?.push === 'function' && ch.push !== Array.prototype.push) {
          try { ch.push([[Symbol('dd-verify')], {}, r => { req = r; }]); } catch (e) {}
          if (typeof req === 'function' && typeof req.e === 'function') break;
        }
        await sleep(200);
      }
      if (typeof req !== 'function' || typeof req.e !== 'function') return out(false, 'no-require', '抖音网页没加载完');
      let sdk = null;
      try { await req.e('5747'); const m = req(581289); sdk = m && (m.default || m); } catch (e) {}
      if (!sdk || typeof sdk.init !== 'function' || typeof sdk.verify !== 'function') return out(false, 'no-sdk', '抖音网页版本变了，找不到身份验证组件');
      let conf = null;
      try { conf = JSON.parse(decision); } catch (e) { return out(false, 'bad-decision', '抖音给的验证信息无法识别'); }
      try { if (!sdk.isInit) sdk.init({ aid: 6383, isNewVerifyUI: true, newSecondVerificationCall: { reportAppLog() {} } }); } catch (e) { return out(false, 'init-error', '身份验证组件初始化失败'); }
      snapshot = out(false, 'verifying');
      const res = await sdk.verify(conf);
      return out(res && res.status, 'done', res && !res.status ? (res.message || '身份验证未通过') : null);
    })().then(result => { snapshot = result; }, () => {
      snapshot = out(false, 'verify-error', '身份验证出错');
    });
    return snapshot;
    """#

    /// 弹出验证页，等用户完成。期间同一时刻只允许一个。
    static func run(decision: String) async -> Outcome {
        guard current == nil, let top = topController() else { return .failed("当前无法弹出身份验证页") }
        let vc = VerifyController(decision: decision)
        current = vc
        defer { current = nil }
        log("DDVERIFY phase=present")
        let result = await vc.start(on: top)
        switch result {
        case .passed: log("DDVERIFY phase=passed")
        case .cancelled: log("DDVERIFY phase=cancelled")
        case .failed: log("DDVERIFY phase=failed")
        }
        return result
    }

    private static var current: VerifyController?

    #if DEBUG
    /// 模拟器测试：DOUDUO_VERIFY_DEMO=<decision JSON> 启动 4 秒后弹验证页，结果放进一个可读的标签
    static func runDemoIfRequested() {
        guard let dec = ProcessInfo.processInfo.environment["DOUDUO_VERIFY_DEMO"], !dec.isEmpty else { return }
        Task { @MainActor in
            let delay = Double(ProcessInfo.processInfo.environment["DOUDUO_VERIFY_DEMO_DELAY"] ?? "") ?? 4
            try? await Task.sleep(for: .seconds(delay))
            let r = await run(decision: dec)
            let text: String
            switch r { case .passed: text = "passed"; case .cancelled: text = "cancelled"; case .failed(let w): text = "failed:" + w }
            guard let top = topController() else { return }
            let a = UIAlertController(title: "VERIFY_RESULT", message: text, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .default))
            top.present(a, animated: true)
        }
    }
    #endif

    static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    final class VerifyController: UIViewController, WKNavigationDelegate {
        let decision: String
        private var web: WKWebView!
        private var cont: CheckedContinuation<Outcome, Never>?
        private var navigationGeneration = 0
        private var ready = false
        private var provisionalNavigation: WKNavigation?
        private let stateKey = "__ddPassport_\(UUID().uuidString)"
        private let hint = UILabel()
        private var progress: String?
        private var pollTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?
        private let deadline = ContinuousClock.now + .seconds(180)

        init(decision: String) {
            self.decision = decision
            super.init(nibName: nil, bundle: nil)
            modalPresentationStyle = .fullScreen
        }
        required init?(coder: NSCoder) { fatalError() }

        func start(on host: UIViewController) async -> Outcome {
            await withCheckedContinuation { (c: CheckedContinuation<Outcome, Never>) in
                cont = c
                host.present(self, animated: true)
                setProgress("preparing")
                pollTask = Task { await self.runVerify() }
            }
        }

        private func finish(_ o: Outcome) {
            guard let c = cont else { return }
            cont = nil
            pollTask?.cancel()
            timeoutTask?.cancel()
            dismiss(animated: true)
            c.resume(returning: o)
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = .default()
            cfg.allowsInlineMediaPlayback = true
            cfg.mediaTypesRequiringUserActionForPlayback = .all
            cfg.userContentController.addUserScript(WKUserScript(source: DouyinBridge.composerNoMediaJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            DYLogoutBlock.install(in: cfg)
            web = WKWebView(frame: .zero, configuration: cfg)
            // 验证页跟这次登录同一个设备环境（原生扫码登录 = Windows Chrome），换环境做验证抖音不认
            web.customUserAgent = DYNative.userAgent
            web.navigationDelegate = self
            web.translatesAutoresizingMaskIntoConstraints = false

            let title = UILabel()
            title.text = "抖音要求身份验证"
            title.font = .preferredFont(forTextStyle: .headline)
            hint.text = "正在加载抖音验证组件；取消不会重发评论，草稿会保留。"
            hint.font = .preferredFont(forTextStyle: .footnote)
            hint.textColor = .secondaryLabel
            hint.numberOfLines = 0
            let cancel = UIButton(type: .system, primaryAction: UIAction(title: "取消") { [weak self] _ in self?.finish(.cancelled) })
            cancel.accessibilityIdentifier = "douyin.verify.cancel"
            let head = UIStackView(arrangedSubviews: [title, UIView(), cancel])
            head.axis = .horizontal
            let bar = UIStackView(arrangedSubviews: [head, hint])
            bar.axis = .vertical
            bar.spacing = 4
            bar.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bar)
            view.addSubview(web)
            let g = view.safeAreaLayoutGuide
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: g.topAnchor, constant: 8),
                bar.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
                bar.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
                web.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
                web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            web.load(URLRequest(url: URL(string: "https://www.douyin.com/jingxuan")!))
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            navigationGeneration += 1
            provisionalNavigation = navigation
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            if provisionalNavigation === navigation { provisionalNavigation = nil }
            ready = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if provisionalNavigation === navigation { provisionalNavigation = nil }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DYPassportVerify.log("DDVERIFY phase=page-loaded path=\(webView.url?.path ?? "-")")
            ready = webView.url?.scheme == "https" && webView.url?.host == "www.douyin.com"
        }

        private func setProgress(_ stage: String) {
            guard progress != stage else { return }
            progress = stage
            let verifying = stage == "verifying"
            hint.text = verifying
                ? "请按抖音页面提示完成验证，通过后会重发这条评论；取消会保留草稿。"
                : "正在加载抖音验证组件；取消不会重发评论，草稿会保留。"
            DYPassportVerify.log("DDVERIFY phase=\(stage)")
            timeoutTask?.cancel()
            let phaseDeadline = verifying ? deadline : min(deadline, .now + .seconds(20))
            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(until: phaseDeadline, clock: .continuous) } catch { return }
                self?.finish(.failed(verifying ? "未收到抖音的验证结果" : "抖音验证组件加载超时"))
            }
        }

        private func runVerify() async {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard cont != nil else { return }
                guard ready, provisionalNavigation == nil, !web.isLoading else { continue }
                let generation = navigationGeneration
                do {
                    let r = try await web.callAsyncJavaScript(DYPassportVerify.runJS, arguments: ["key": stateKey, "decision": decision], contentWorld: .page)
                    guard cont != nil else { return }
                    guard generation == navigationGeneration, ready,
                          let s = r as? String, let d = s.data(using: .utf8),
                          let result = try JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let stage = result["stage"] as? String else { continue }
                    if stage == "preparing" || stage == "verifying" {
                        setProgress(stage)
                        continue
                    }
                    let passed = stage == "done" && (result["status"] as? Bool) == true
                    DYPassportVerify.log("DDVERIFY phase=result stage=\(stage) status=\(passed ? 1 : 0)")
                    finish(passed ? .passed : .failed(result["msg"] as? String ?? "身份验证未通过"))
                    return
                } catch {
                    guard cont != nil else { return }
                    DYPassportVerify.log("DDVERIFY phase=js-error code=\((error as NSError).code)")
                }
            }
        }
    }
}


/// 读接口被抖音人机验证（滑块，响应头 x-vc-bdturing-parameters + 空包）拦下时：
/// 打开抖音官方对应页面，让用户本人在页面里完成滑块，完成后点「完成」，调用方再重试一次。
/// App 不识别、不代做、不绕过验证；页面内容不读不存，日志只记阶段。
@MainActor
enum DYCaptchaPage {
    private static var current: Controller?
    /// 同一段时间只弹一次：用户刚处理过（或取消）就别连着弹
    private static var lastShown = Date.distantPast

    /// probe：页面打开后每隔几秒试一次原生请求，通了就自动关页面（抖音多数时候只要网页打开过一次就放行，
    /// 不一定出滑块；出了滑块就等用户本人滑完，probe 自然会通）
    static func run(url: URL, reason: String, probe: (@MainActor () async -> Bool)? = nil) async -> Bool {
        guard current == nil, Date().timeIntervalSince(lastShown) > 20,
              let top = DYPassportVerify.topController() else { return false }
        lastShown = Date()
        let vc = Controller(url: url, reason: reason, probe: probe)
        current = vc
        defer { current = nil; lastShown = Date() }
        DYPassportVerify.log("DDCAPTCHA phase=present reason=\(reason)")
        let ok = await vc.start(on: top)
        DYPassportVerify.log("DDCAPTCHA phase=\(ok ? "done" : "cancelled")")
        return ok
    }

    final class Controller: UIViewController {
        let url: URL
        let reason: String
        let probe: (@MainActor () async -> Bool)?
        private var cont: CheckedContinuation<Bool, Never>?
        private var probeTask: Task<Void, Never>?
        init(url: URL, reason: String, probe: (@MainActor () async -> Bool)?) {
            self.url = url; self.reason = reason; self.probe = probe
            super.init(nibName: nil, bundle: nil)
            modalPresentationStyle = .fullScreen
        }
        required init?(coder: NSCoder) { fatalError() }

        func start(on host: UIViewController) async -> Bool {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                cont = c
                host.present(self, animated: true)
            }
        }

        private func finish(_ ok: Bool) {
            guard let c = cont else { return }
            cont = nil
            probeTask?.cancel()
            dismiss(animated: true)
            c.resume(returning: ok)
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = .default()
            cfg.allowsInlineMediaPlayback = true
            cfg.mediaTypesRequiringUserActionForPlayback = .all
            cfg.userContentController.addUserScript(WKUserScript(source: DouyinBridge.composerNoMediaJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            DYLogoutBlock.install(in: cfg)
            let web = WKWebView(frame: .zero, configuration: cfg)
            web.customUserAgent = DYNative.userAgent
            web.translatesAutoresizingMaskIntoConstraints = false

            let title = UILabel()
            title.text = "抖音要求安全验证"
            title.font = .preferredFont(forTextStyle: .headline)
            let hint = UILabel()
            hint.text = "\(reason)被抖音拦下了。通常打开这个页面几秒后就会自动放行并关闭；如果页面里出现滑块等验证，请按提示完成，或点「完成」。"
            hint.font = .preferredFont(forTextStyle: .footnote)
            hint.textColor = .secondaryLabel
            hint.numberOfLines = 0
            let cancel = UIButton(type: .system, primaryAction: UIAction(title: "取消") { [weak self] _ in self?.finish(false) })
            cancel.accessibilityIdentifier = "douyin.captcha.cancel"
            let done = UIButton(type: .system, primaryAction: UIAction(title: "完成") { [weak self] _ in self?.finish(true) })
            done.titleLabel?.font = .preferredFont(forTextStyle: .headline)
            done.accessibilityIdentifier = "douyin.captcha.done"
            let head = UIStackView(arrangedSubviews: [cancel, title, UIView(), done])
            head.axis = .horizontal
            head.spacing = 12
            let bar = UIStackView(arrangedSubviews: [head, hint])
            bar.axis = .vertical
            bar.spacing = 4
            bar.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(bar)
            view.addSubview(web)
            let g = view.safeAreaLayoutGuide
            NSLayoutConstraint.activate([
                bar.topAnchor.constraint(equalTo: g.topAnchor, constant: 8),
                bar.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
                bar.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
                web.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
                web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            web.load(URLRequest(url: url))
            if let probe {
                probeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    for i in 1...40 {
                        guard let self, self.cont != nil, !Task.isCancelled else { return }
                        if await probe() {
                            DYPassportVerify.log("DDCAPTCHA phase=auto-pass try=\(i)")
                            self.finish(true); return
                        }
                        try? await Task.sleep(for: .seconds(3))
                    }
                }
            }
        }
    }
}
