import SwiftUI
import UIKit

/// 抖音分享链接：复制出去用抖音 App 同款口令格式；回到本 App 时从剪贴板认出抖音链接直接打开。
extension DYShareLink {
    /// 复制给别人的文字：跟抖音 App「复制链接」同一种格式（标题 + 链接 + 提示语），
    /// 对方粘到抖音或我们 App 都能认出来。链接用网页长链接（短链生成接口要签名，见 PR 说明）。
    static func shareText(for item: DYAweme) -> String {
        let title = item.desc.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        let head = title.isEmpty ? "" : (title.count > 60 ? String(title.prefix(60)) + "…" : title) + " "
        return "\(head)\(item.webURL.absoluteString) 复制此链接，打开抖音搜索，直接观看视频！"
    }

    /// 短链跟随跳转拿最终地址（只读 Location，不加载页面），认出作品或主页
    static func resolve(_ url: URL) async -> Target? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let final = response.url else { return nil }
        return landing(final)
    }
}

/// 回到前台时看一眼剪贴板：是没处理过的抖音视频 / 主页链接就交给推荐页打开。
/// 先用 detectPatterns 判断有没有链接（不读内容、不弹系统「允许粘贴」提示），有链接才真正读。
@MainActor
final class DYClipboardLinkWatcher: ObservableObject {
    static let shared = DYClipboardLinkWatcher()
    /// 推荐页监听：要打开的作品 ID
    @Published var pendingVideoID: String?
    /// 要打开的主页 sec_uid
    @Published var pendingUserSec: String?
    /// 剪贴板里认出的链接：先弹框问要不要打开，不直接播（同一条只问一次，靠 handledText 去重）
    @Published var askTarget: DYShareLink.Target?
    private var lastChangeCount = -1
    private var handledText: String?

    /// App 内直接打开某人主页（关于页「去关注」用）
    func openUser(sec: String) { pendingUserSec = sec }

    /// App 内点到的抖音链接（更新说明里的视频 / 主页）：认得出就在抖多里打开，返回 true
    func openLink(_ url: URL) -> Bool {
        guard let target = DYShareLink.target(for: url) else { return false }
        switch target {
        case .short(let u):
            Task {
                guard let landed = await DYShareLink.resolve(u) else { return }
                open(landed, short: true)
            }
        default:
            open(target, short: false)
        }
        return true
    }

    func check() {
        #if DEBUG
        // 模拟器的 SpringBoard 弹不出「允许粘贴」（系统读剪贴板必被拒），测试直接把文字交进来
        if let text = ProcessInfo.processInfo.environment["DOUDUO_SHARE_TEXT"], handledText == nil { handle(text); return }
        #endif
        // 只在前台活跃时读：启动过程中（inactive）读剪贴板会被系统直接拒绝，也不弹「允许粘贴」
        guard UIApplication.shared.applicationState == .active else { return }
        // 自动翻页做性能对照时不读剪贴板：调试工具会往剪贴板塞东西，弹出的「允许粘贴」会把翻页卡住
        guard ProcessInfo.processInfo.environment["DOUDUO_AUTOSWIPE"] == nil else { return }
        let board = UIPasteboard.general
        guard board.changeCount != lastChangeCount else { return }
        lastChangeCount = board.changeCount
        guard board.hasStrings || board.hasURLs else { return }
        // 先用 detectPatterns 判断有没有链接（不读内容、不弹提示）；有链接才真正读，这时系统会弹「允许粘贴」
        board.detectPatterns(for: [\.probableWebURL]) { result in
            guard case .success(let found) = result, found.contains(\.probableWebURL) else { return }
            Task { @MainActor in
                // 刚变成前台那一刻读会被系统直接拒绝（不弹提示），等窗口就绪再读
                try? await Task.sleep(for: .milliseconds(600))
                guard UIApplication.shared.applicationState == .active else { return }
                // 读剪贴板是同步跨进程调用，系统弹「允许粘贴」期间会一直等：放到后台读，主线程不卡
                let text = await Task.detached(priority: .userInitiated) {
                    UIPasteboard.general.string ?? UIPasteboard.general.url?.absoluteString
                }.value
                guard UIApplication.shared.applicationState == .active else { return }
                DYLiveModel.log("DDSHARELINK read ok=\(text != nil)")
                if let text { self.handle(text) }
            }
        }
    }

    private func handle(_ text: String) {
        guard text != handledText, let target = DYShareLink.target(in: text) else { return }
        handledText = text
        switch target {
        case .short(let url):
            Task {
                guard let landed = await DYShareLink.resolve(url) else {
                    DYLiveModel.log("DDSHARELINK short unresolved"); return
                }
                self.ask(landed, short: true)
            }
        default:
            ask(target, short: false)
        }
    }

    private func ask(_ target: DYShareLink.Target, short: Bool) {
        DYLiveModel.log("DDSHARELINK ask\(short ? " (short)" : "")")
        askTarget = target
    }

    /// 用户在确认框里点了「打开」
    func confirm(_ target: DYShareLink.Target) { open(target, short: false) }

    private func open(_ target: DYShareLink.Target, short: Bool) {
        switch target {
        case .video(let id):
            DYLiveModel.log("DDSHARELINK open id=\(id)\(short ? " (short)" : "")")
            pendingVideoID = id
        case .user(let sec):
            DYLiveModel.log("DDSHARELINK open user len=\(sec.count)\(short ? " (short)" : "")")
            pendingUserSec = sec
        case .short:
            break
        }
    }
}

/// 复制链接统一走这里：写抖音口令格式。App 里自己复制的链接回到 App 时同样会打开
enum DYCopyVideoLink {
    @MainActor static func copy(_ item: DYAweme) {
        UIPasteboard.general.string = DYShareLink.shareText(for: item)
    }
}

/// 剪贴板里认出抖音视频后，用单条播放页打开。
/// 从当前最上层的页面弹出：回到 App 时上面可能盖着信息 / 我的等全屏页，挂在推荐页上的 fullScreenCover 会被吞掉
struct DYSharedLinkOpener: ViewModifier {
    let bridge: DouyinBridge
    @ObservedObject private var watcher = DYClipboardLinkWatcher.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appTheme) private var theme

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase) { _, phase in if phase == .active { watcher.check() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in watcher.check() }
            .onChange(of: watcher.pendingVideoID) { _, id in
                guard let id else { return }
                watcher.pendingVideoID = nil
                Task { await open(id) }
            }
            .onChange(of: watcher.askTarget) { _, target in
                guard let target else { return }
                watcher.askTarget = nil
                presentConfirm(target)
            }
            .onChange(of: watcher.pendingUserSec) { _, sec in
                guard let sec else { return }
                watcher.pendingUserSec = nil
                openUser(sec)
            }
    }

    /// 主页链接：原生作者主页（带关注），右上角「网页版」照常可用
    private func openUser(_ sec: String) {
        let author = DYAweme.Author(name: "", avatar: nil, secUid: sec)
        present(slides: true) { close in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: author, onClose: close)
            }
        }
        DYLiveModel.log("DDSHARELINK presented user")
    }

    private func open(_ id: String) async {
        do {
            let item = try await bridge.awemeDetail(id)
            let title = item.desc.isEmpty ? "分享的视频" : item.desc
            let playback = DYListTarget(title: title, items: [item], start: 0, model: nil).playback
            present { _ in
                // 关掉时彻底停（同私信分享）：不硬停的话播放器和系统音量监听会留在后台越积越多
                DYListPlayer(bridge: bridge, title: title, playback: playback,
                             onAuthor: { _ in }, hardStopOnDismiss: true, presentsAuthor: true)
            }
            DYLiveModel.log("DDSHARELINK presented id=\(id)")
        } catch {
            DYLiveModel.log("DDSHARELINK detail err \(error.localizedDescription)")
            presentAlert(error.localizedDescription)
        }
    }

    private func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    private func present<V: View>(slides: Bool = false, _ make: (@escaping () -> Void) -> V) {
        guard let top = topController() else { return }
        weak var host: UIViewController?
        // 只带主题，合页状态由 DYHingeStateRoot 自己算；不整份复制环境（会把推荐页的 dismiss 带进来，返回键失效）
        let view = make { if let slide = host as? DYSlideHost { slide.close() } else { host?.dismiss(animated: true) } }
            .environment(\.appTheme, theme)
            .modifier(DYHingeStateRoot())
        let controller = slides ? DYSlideHost(page: AnyView(view)) : UIHostingController(rootView: AnyView(view))
        controller.modalPresentationStyle = .fullScreen
        host = controller
        top.present(controller, animated: true)
    }

    /// 确认框放在独立的顶层窗口里弹：挂在页面控制器上会被启动时 SwiftUI 的弹页 / 收页顺手带走（实测 1 秒内自己消失）。
    /// 回前台那一刻场景可能还没激活：等激活了再弹，最多等约 8 秒。
    private func presentConfirm(_ target: DYShareLink.Target, attempt: Int = 0) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        guard let scene else {
            guard attempt < 16 else { DYLiveModel.log("DDSHARELINK ask dropped"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { presentConfirm(target, attempt: attempt + 1) }
            return
        }
        let isUser: Bool
        if case .user = target { isUser = true } else { isUser = false }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.backgroundColor = .clear
        window.rootViewController = UIViewController()
        window.rootViewController?.view.backgroundColor = .clear
        DYShareAskWindow.current = window   // 窗口要有人持有，否则一出作用域就消失
        window.makeKeyAndVisible()
        let finish = {
            window.isHidden = true
            if DYShareAskWindow.current === window { DYShareAskWindow.current = nil }
        }
        let alert = UIAlertController(title: isUser ? "打开复制的主页？" : "播放复制的视频？",
                                      message: "剪贴板里有一条抖音链接", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "不用", style: .cancel) { _ in
            finish()
            DYLiveModel.log("DDSHARELINK ask declined")
        })
        alert.addAction(UIAlertAction(title: isUser ? "打开" : "播放", style: .default) { _ in
            finish()
            DYLiveModel.log("DDSHARELINK ask accepted")
            watcher.confirm(target)
        })
        window.rootViewController?.present(alert, animated: true) { DYLiveModel.log("DDSHARELINK ask shown") }
    }

    private func presentAlert(_ message: String) {
        guard let top = topController() else { return }
        let alert = UIAlertController(title: "打不开这条链接", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .cancel))
        top.present(alert, animated: true)
    }
}

/// 剪贴板确认框所在的顶层窗口（同时只有一个）
@MainActor enum DYShareAskWindow {
    static var current: UIWindow?
}
