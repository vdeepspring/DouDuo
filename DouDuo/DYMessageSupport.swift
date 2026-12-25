// 聊天里的视频播放、媒体停播和转发搜索框（原来在 DouyinMessages.swift 里）
import SwiftUI
import WebKit
import CryptoKit

struct DYMessagePlay: Identifiable {
    let id = UUID()
    let item: DYAweme
    var focus: DYCommentFocus? = nil
    var items: [DYAweme] = []
    var start: Int = 0
}

struct DYChatWorkPlayer: View {
    let bridge: DouyinBridge
    let play: DYMessagePlay
    @ObservedObject var chat: DYNativeChatModel
    @State private var playback: DYListPlayback
    @State private var resolved: Set<String>
    @State private var failed: Set<String> = []

    init(bridge: DouyinBridge, play: DYMessagePlay, chat: DYNativeChatModel) {
        self.bridge = bridge
        self.play = play
        self.chat = chat
        _playback = State(initialValue: DYListPlayback(items: play.items, start: play.start))
        _resolved = State(initialValue: Set(play.items.filter { $0.play != nil || !$0.images.isEmpty }.map(\.id)))
    }

    var body: some View {
        ZStack(alignment: .top) {
            DYListPlayer(bridge: bridge, title: "聊天视频", playback: playback,
                         loadOlder: { await loadOlderCards() },
                         onAuthor: { _ in }, hardStopOnDismiss: true, presentsAuthor: true)
            // 解析不出来的那条是一片黑，提示一直留着，不是闪两秒就没
            if let id = playback.currentID, failed.contains(id) {
                Label("视频不可用", systemImage: "video.slash")
                    .font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.62)))
                    .padding(.bottom, DYSideColumn.noticeBottom)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(.container)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: playback.currentID) { _, new in
            if let new {
                // 预先解析时没成的，真划到了再试一次（可能只是当时网断了一下）
                if failed.contains(new) { failed.remove(new) }
                resolveAround(new)
            }
        }
        .onAppear { if let id = playback.currentID { resolveAround(id) } }
    }

    @MainActor private func resolveAround(_ id: String) {
        guard let i = playback.items.firstIndex(where: { $0.id == id }) else { return }
        for j in max(0, i - 1)...min(playback.items.count - 1, i + 1) {
            resolve(playback.items[j].id)
        }
    }

    @MainActor private func resolve(_ id: String) {
        guard !resolved.contains(id), !failed.contains(id) else { return }
        resolved.insert(id)
        Task {
            do {
                let item = try await bridge.awemeDetail(id)
                if let i = playback.items.firstIndex(where: { $0.id == id }) { playback.items[i] = item }
            } catch {
                resolved.remove(id)
                failed.insert(id)
                DYLiveModel.log("DDMSGVIDEO resolve fail \(id): \(error.localizedDescription)")
            }
        }
    }

    @MainActor private func loadOlderCards() async -> [DYAweme] {
        let known = Set(playback.items.map(\.id))
        await chat.loadOlder()
        return chat.sharedWorkCards.filter { !known.contains($0.id) }
    }
}

extension DYMessagesScreen {
    /// 顶栏红点用的未读合计。700 有数用 700，否则加总。
    static func badge(_ groups: [DYNoticeCount]) -> Int {
        if let all = groups.first(where: { $0.group == DYNoticeGroup.all.rawValue }) { return all.count }
        return groups.reduce(0) { $0 + $1.count }
    }
}

/// 诊断：从首页点「消息」到信息页出现在屏幕上用了多久（DDMSGOPEN tap→appear）
@MainActor enum DYMessageOpenProbe {
    private static var tapAt: CFTimeInterval = 0
    private static var builtAt: CFTimeInterval = 0
    static func tapped() { tapAt = CACurrentMediaTime(); builtAt = 0 }
    /// body 第一次被算的时刻（在动画开始前）：tap→built 就是我们自己的准备成本
    static func built() { if tapAt > 0, builtAt == 0 { builtAt = CACurrentMediaTime() } }
    static func appeared() {
        guard tapAt > 0 else { return }
        let b = builtAt > 0 ? Int((builtAt - tapAt) * 1000) : -1
        DYLiveModel.log("DDMSGOPEN tap→built=\(b)ms tap→appear=\(Int((CACurrentMediaTime() - tapAt) * 1000))ms")
        tapAt = 0
    }
}

/// 常驻聊天网页里的视频、语音：离开会话或关掉信息页时一律停掉（网页自己放的视频不归原生播放器管）。
@MainActor enum DYChatMedia {
    static let pauseJS = "document.querySelectorAll('video,audio').forEach(m=>{try{m.pause()}catch(e){}});true"
    static func silence(_ web: WKWebView?, reason: String) {
        guard let web else { return }
        web.pauseAllMediaPlayback { }
        web.evaluateJavaScript(pauseJS) { _, _ in }
        DYLiveModel.log("DDCHATMEDIA pause reason=\(reason)")
    }
}

/// 当前窗口是否处于分屏（窗口比整块屏幕窄）。只用来决定信息/我的页侧栏放哪边。
enum DYWindowSplit {
    @MainActor static var isSplit: Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return false }
        return window.bounds.width < scene.screen.bounds.width - 1
    }
}

/// 分享「更多」里的搜索框：UIKit UITextField，出现后主动 becomeFirstResponder（弹键盘），点它也一定能编辑。
/// 每一步都记日志（DDFWDSEARCH），万一还不出键盘能看出卡在哪。
struct DYForwardSearchField: UIViewRepresentable {
    @Binding var text: String
    var autoFocus = false
    var placeholder = "搜索"

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> UITextField {
        let f = UITextField()
        f.placeholder = placeholder
        f.borderStyle = .none
        f.clearButtonMode = .never
        f.returnKeyType = .search
        f.autocapitalizationType = .none
        f.autocorrectionType = .no
        f.font = .preferredFont(forTextStyle: .body)
        f.delegate = context.coordinator
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if autoFocus {
            // 弹窗动画结束后再要焦点，过早要会被系统拒绝
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak f] in
                guard let f else { return }
                let ok = f.becomeFirstResponder()
                DYLiveModel.log("DDFWDSEARCH auto-focus ok=\(ok) window=\(f.window != nil)")
            }
        }
        return f
    }

    func updateUIView(_ f: UITextField, context: Context) {
        if f.text != text { f.text = text }
    }

    /// 页面关掉/点了「发送」：允许收键盘
    static func dismantleUIView(_ f: UITextField, coordinator: Coordinator) {
        coordinator.allowEnd = true
        f.resignFirstResponder()
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        @objc func changed(_ f: UITextField) {
            guard f.markedTextRange == nil else { return }
            text.wrappedValue = f.text ?? ""
        }
        /// 只有用户自己收键盘（点键盘上的搜索/回车、点「发送」、关页）才放焦点。
        /// 真机日志：焦点给上后 1 秒内就被别处抢走、反复如此（后台还挂着官方分享网页、推荐流在刷），键盘根本出不来。
        var allowEnd = false
        func textFieldDidBeginEditing(_ f: UITextField) { allowEnd = false; DYLiveModel.log("DDFWDSEARCH begin-editing") }
        func textFieldShouldEndEditing(_ f: UITextField) -> Bool {
            if allowEnd || f.window == nil { return true }
            // 被别处抢焦点：拒绝，并记下是谁想抢
            DispatchQueue.main.async {
                let thief = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows).compactMap { $0.dyFirstResponderName }.first ?? "-"
                DYLiveModel.log("DDFWDSEARCH refused-steal by=\(thief)")
            }
            return false
        }
        func textFieldDidEndEditing(_ f: UITextField) { DYLiveModel.log("DDFWDSEARCH end-editing") }
        func textFieldShouldReturn(_ f: UITextField) -> Bool { allowEnd = true; f.resignFirstResponder(); return true }
    }
}

extension UIView {
    /// 当前第一响应者的类名（排查谁抢了焦点）
    var dyFirstResponderName: String? {
        if isFirstResponder { return String(describing: type(of: self)) }
        for sub in subviews { if let n = sub.dyFirstResponderName { return n } }
        return nil
    }
}
