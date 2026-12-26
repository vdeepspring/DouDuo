import SwiftUI
import WebKit

/// App 推荐（OpenDy）开关下面的专用账号控制区，与主 App 登录完全隔离
struct DYOpenDyLoginRow: View {
    @ObservedObject private var login = DYOpenDyLogin.shared
    @State private var showLogin = false
    @State private var confirmSignOut = false

    var body: some View {
        Group {
            if login.signedIn {
                HStack {
                    Text("专用账号")
                    Spacer()
                    Text(login.uid.isEmpty ? "已登录" : "已登录（\(login.uid)）")
                        .foregroundStyle(.secondary)
                }
                Button("重新登录专用账号") { showLogin = true }
                    .accessibilityIdentifier("settings.feed.opendy.relogin")
                Button("退出专用登录", role: .destructive) { confirmSignOut = true }
                    .accessibilityIdentifier("settings.feed.opendy.signout")
            } else {
                Button("登录 App 推荐专用账号") { showLogin = true }
                    .accessibilityIdentifier("settings.feed.opendy.login")
                Text("当前未登录专用账号，推荐为访客内容。独立登录与主账号的关注、私信、评论完全隔离。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.feed.opendy.guest")
            }
        }
        .sheet(isPresented: $showLogin) {
            DYOpenDyLoginScreen()
        }
        .confirmationDialog("退出 App 推荐专用登录？", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("退出专用登录", role: .destructive) { login.signOut() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅退出 App 推荐专用账号，不影响主账号的关注、私信和评论。")
        }
    }
}

/// 独立隔离的 OpenDy 专用登录页：使用 nonPersistent 的 WebKit 数据存储，绝不读写主 App 的共享 Cookie
private struct DYOpenDyLoginScreen: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        DYOpenDyLoginHost { dismiss() }
            .ignoresSafeArea()
    }
}

private struct DYOpenDyLoginHost: UIViewControllerRepresentable {
    let close: () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        UINavigationController(rootViewController: DYOpenDyLoginController(close: close))
    }
    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
    static func dismantleUIViewController(_ controller: UINavigationController, coordinator: ()) {
        (controller.viewControllers.first as? DYOpenDyLoginController)?.stop()
    }
}

private final class DYOpenDyLoginController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
    private static let page = URL(string: "https://www.douyin.com/user/self")!

    private let close: () -> Void
    private let web: WKWebView
    private var popups: [WKWebView] = []
    private let progress = UIProgressView(progressViewStyle: .bar)
    private var progressObservation: NSKeyValueObservation?
    private var importing = false
    private var cookieStore: WKHTTPCookieStore { web.configuration.websiteDataStore.httpCookieStore }

    init(close: @escaping () -> Void) {
        self.close = close
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: .zero, configuration: configuration)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "登录 App 推荐专用账号"
        view.backgroundColor = .systemBackground
        let cancel = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.close() })
        cancel.accessibilityIdentifier = "opendy.login.close"
        navigationItem.leftBarButtonItem = cancel
        let done = UIBarButtonItem(title: "完成", primaryAction: UIAction { [weak self] _ in
            Task { await self?.importIfSignedIn(manual: true) }
        })
        done.accessibilityIdentifier = "opendy.login.done"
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
        cookieStore.add(self)
        web.load(URLRequest(url: Self.page))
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
        let session = cookies["sessionid"] ?? ""
        guard !session.isEmpty else {
            if manual { tell("还没有检测到登录，请先在页面里完成登录") }
            return
        }
        importing = true
        let answer = await DYNative.account(cookies)
        DYLiveModel.log("DDOPENDY dedicated-login confirm known=\(answer.hasPrefix("account:"))")
        guard answer != "login" else {
            importing = false
            if manual { tell("抖音没有认可这次登录，请在页面里重新登录") }
            return
        }
        let uid = answer.hasPrefix("account:") ? String(answer.dropFirst("account:".count)) : ""
        DYOpenDyLogin.shared.save(cookies: cookies, uid: uid)
        close()
    }

    private func tell(_ message: String) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}
