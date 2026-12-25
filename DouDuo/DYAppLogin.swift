import SwiftUI
import WebKit

/// 抖音登录页，全 App 只有这一份登录：消息、关注、点赞和 App 推荐共用。
/// 直接显示抖音网页，用户在网页里登录；出现新的 sessionid 就核对并关掉。
/// 移植自 MyDouyin 的 WebLoginViewController（Apache-2.0，Copyright 2026 margbug01），改为只管抖音。
struct DYAppLoginScreen: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DYLoginHost { dismiss() }
            .ignoresSafeArea()
            // 登录页里换 cookie 是预期内的，登录守护别弹
            .onAppear { DYSessionWatch.shared.loginScreenOpen = true }
            .onDisappear { DYSessionWatch.shared.loginScreenOpen = false }
    }
}

/// 登录态只看共享 cookie 里有没有 sessionid：不依赖签名页有没有加载好
enum DYLoginState {
    @MainActor static func sessionValue() async -> String? {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return cookies.first { $0.name == "sessionid" && $0.domain.hasSuffix("douyin.com") && !$0.value.isEmpty }?.value
    }
    @MainActor static func hasSession() async -> Bool { await sessionValue() != nil }
}

private struct DYLoginHost: UIViewControllerRepresentable {
    let close: () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        UINavigationController(rootViewController: DYLoginController(close: close))
    }
    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
    static func dismantleUIViewController(_ controller: UINavigationController, coordinator: ()) {
        (controller.viewControllers.first as? DYLoginController)?.stop()
    }
}

private final class DYLoginController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
    private static let page = URL(string: "https://www.douyin.com/user/self")!

    private let close: () -> Void
    private let web: WKWebView
    private var popups: [WKWebView] = []
    private let progress = UIProgressView(progressViewStyle: .bar)
    private var progressObservation: NSKeyValueObservation?
    /// 打开时已有的 sessionid：过期的旧 cookie 不会自己消失，只认换了新的才算登录成功
    private var initial: String?
    private var importing = false
    private var cookieStore: WKHTTPCookieStore { web.configuration.websiteDataStore.httpCookieStore }

    init(close: @escaping () -> Void) {
        self.close = close
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()   // 跟签名页 / 网页版共用登录态
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "登录抖音"
        view.backgroundColor = .systemBackground
        let cancel = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.close() })
        cancel.accessibilityIdentifier = "douyin.login.close"
        navigationItem.leftBarButtonItem = cancel
        let done = UIBarButtonItem(title: "完成", primaryAction: UIAction { [weak self] _ in
            Task { await self?.importIfSignedIn(manual: true) }
        })
        done.accessibilityIdentifier = "douyin.login.done"
        navigationItem.rightBarButtonItem = done
        progress.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progress)
        NSLayoutConstraint.activate([
            progress.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        show(web)
        progressObservation = web.observe(\.estimatedProgress) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                let done = Float(self.web.estimatedProgress)
                self.progress.setProgress(done, animated: true)
                self.progress.isHidden = done >= 1
            }
        }
        Task {
            initial = await DYLoginState.sessionValue()
            DYLiveModel.log("DDAPPLOGIN open sessionid=\(initial == nil ? "none" : "old")")
            cookieStore.add(self)
            web.load(URLRequest(url: Self.page))
        }
    }

    func stop() {
        cookieStore.remove(self)
        for page in popups + [web] {
            page.stopLoading()
            page.navigationDelegate = nil
            page.uiDelegate = nil
            page.removeFromSuperview()
        }
        popups = []
    }

    private func show(_ page: WKWebView) {
        page.customUserAgent = DouyinWeb.userAgent
        page.navigationDelegate = self
        page.uiDelegate = self
        page.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(page, belowSubview: progress)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            page.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in await self.importIfSignedIn(manual: false) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { await importIfSignedIn(manual: false) }
    }

    /// 主页面只留在抖音，验证码之类的内嵌页面可以来自别处
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if scheme == "about" { return .allow }
        guard scheme == "https" else { return .cancel }
        guard action.targetFrame?.isMainFrame ?? true else { return .allow }
        return Self.isDouyin(url) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard action.targetFrame == nil else { return nil }
        if let url = action.request.url, let scheme = url.scheme?.lowercased(), scheme != "about", !Self.isDouyin(url) { return nil }
        let popup = WKWebView(frame: webView.bounds, configuration: configuration)
        show(popup)
        popups.append(popup)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        guard let i = popups.firstIndex(of: webView) else { return }
        popups.remove(at: i)
        webView.removeFromSuperview()
        Task { await importIfSignedIn(manual: false) }
    }

    private static func isDouyin(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return url.scheme?.lowercased() == "https" && (url.port ?? 443) == 443 && url.user == nil && url.password == nil
            && (host == "douyin.com" || host.hasSuffix(".douyin.com"))
    }

    private func importIfSignedIn(manual: Bool) async {
        guard !importing else { return }
        let cookies = DYOpenDyLogin.pick(await cookieStore.allCookies())
        guard !importing else { return }
        let session = cookies["sessionid"] ?? "", fresh = session != (initial ?? "")
        guard !session.isEmpty, fresh || manual else {
            if manual { tell("还没有检测到登录，请先在页面里完成登录") }
            return
        }
        importing = true
        let answer = await DYNative.account(cookies)
        DYLiveModel.log("DDAPPLOGIN confirm newSession=\(fresh) known=\(answer.hasPrefix("account:")) path=\(web.url?.path ?? "-")")
        // 没问到（网络不好）照样算登录，之后各处自己会核对
        guard answer != "login" else {
            importing = false
            if manual { tell("抖音没有认可这次登录，请在页面里重新登录") }
            return
        }
        // 只有在这个页面上新登录的才交给 App 推荐
        if fresh { DYOpenDyLogin.shared.approve(session) }
        // 之前原生扫码留下的会话必须作废，后续请求才会按这次网页登录的 cookie / 签名走
        if session != DYCookieJar.shared.value("sessionid") { DYCookieJar.dropNativeSession(reason: "web-login") }
        if fresh { DYNativeIM.shared.resetForAccountChange() }   // 可能换了个人登录
        DYNativeCookies.invalidate()
        DYAccountStore.sessionDidChange()
        // 登录成功当场存一份快照，之后 cookie 被清才恢复得了
        Task { @MainActor in
            if let me = try? await DouyinBridge.primary?.selfProfile() {
                await DYAccountStore.shared.remember(me, session: session)
            } else {
                DYLiveModel.log("DDAPPLOGIN remember skipped: profile unavailable")
            }
        }
        close()
    }

    private func tell(_ message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}
