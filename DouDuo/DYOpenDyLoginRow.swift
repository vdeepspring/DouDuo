import SwiftUI
import WebKit

/// 设置 › 实验功能里的「App 推荐登录」
struct DYOpenDyLoginRow: View {
    @ObservedObject private var login = DYOpenDyLogin.shared
    @ObservedObject private var accounts = DYAccountStore.shared
    @State private var showLogin = false
    @State private var confirmSignOut = false

    var body: some View {
        let state = login.state(accounts.currentID)
        Button {
            if state == .ready { confirmSignOut = true } else { showLogin = true }
        } label: {
            LabeledContent {
                switch state {
                case .ready: Text("已登录")
                case .lost: Text("已失效，重新登录")
                case .none: Text(accounts.currentID == nil ? "先登录抖音" : "未登录")
                }
            } label: { Text("App 推荐登录").foregroundStyle(accounts.currentID == nil ? Color.secondary : .primary) }
        }
        .disabled(accounts.currentID == nil)
        .accessibilityIdentifier("settings.feed.opendy.login")
        .sheet(isPresented: $showLogin) { DYOpenDyLoginScreen() }
        .confirmationDialog("退出 App 推荐的登录？", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("退出", role: .destructive) { if let id = accounts.currentID { login.clear(id) } }
        } message: { Text("推荐会改为不带账号，抖音登录不受影响。") }
    }
}

/// 「App 推荐」的登录页：直接显示抖音网页，拿到登录就存下并关掉。
/// 移植自 MyDouyin 的 WebLoginViewController（Apache-2.0，Copyright 2026 margbug01），改为只管抖音、只存进 DYOpenDyLogin。
private struct DYOpenDyLoginScreen: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UINavigationController {
        UINavigationController(rootViewController: DYOpenDyLoginController())
    }
    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
}

private final class DYOpenDyLoginController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
    private static let page = URL(string: "https://www.douyin.com/user/self")!

    private var web: WKWebView!
    private var popups: [WKWebView] = []
    private let progress = UIProgressView(progressViewStyle: .bar)
    private var progressObservation: NSKeyValueObservation?
    private var importing = false
    private var cookieStore: WKHTTPCookieStore { web.configuration.websiteDataStore.httpCookieStore }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "登录 App 推荐"
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "完成", primaryAction: UIAction { [weak self] _ in
            Task { await self?.importIfSignedIn(manual: true) }
        })
        progress.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progress)
        NSLayoutConstraint.activate([
            progress.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        start()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || navigationController?.isBeingDismissed == true else { return }
        close()
    }

    /// 每次都从空白的网页数据开始，不碰主登录
    private func start() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        web = show(WKWebView(frame: .zero, configuration: configuration))
        progressObservation = web.observe(\.estimatedProgress) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                let done = Float(self.web.estimatedProgress)
                self.progress.setProgress(done, animated: true)
                self.progress.isHidden = done >= 1
            }
        }
        cookieStore.add(self)
        web.load(URLRequest(url: Self.page))
    }

    private func close() {
        cookieStore.remove(self)
        for view in popups + [web!] {
            view.navigationDelegate = nil
            view.uiDelegate = nil
            view.removeFromSuperview()
        }
        popups = []
    }

    private func show(_ page: WKWebView) -> WKWebView {
        page.customUserAgent = DYOpenDyLogin.userAgent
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
        return page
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
        let popup = show(WKWebView(frame: webView.bounds, configuration: configuration))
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
        let jar = await cookieStore.allCookies()
        guard !importing else { return }
        guard !(DYOpenDyLogin.pick(jar)["sessionid"] ?? "").isEmpty else {
            if manual { tell("还没有检测到登录，请先在页面里完成登录") }
            return
        }
        importing = true
        let failure = await DYOpenDyLogin.shared.adopt(jar)
        DYLiveModel.log("DDOPENDY login page adopted=\(failure == nil) path=\(web.url?.path ?? "-")")
        guard let failure else { return dismiss(animated: true) }
        close()
        start()
        importing = false
        tell(failure)
    }

    private func tell(_ message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}
