import SwiftUI
import WebKit

/// 后台私信网页代发文字：自己开一个看不见的 /chat 网页，切到指定会话，把文字写进官方输入框，再点官方发送按钮。
///
/// 私信不能走 imapi 直发（风控会回 KICK 并作废整份登录），只有出自官方网页输入框的消息才安全。
/// 只在主私信网页一直没连上时，替用户刚点的那次发送兜底：不动信息页那张私信网页，也不碰 DYChatOpener 的全局状态。
/// 只发一次，不重试；结果由调用方用只读接口回查确认。
@MainActor
enum DYChatWebSender {
    enum Outcome: Equatable {
        /// 官方输入框已清空（网页已提交发送）
        case submitted
        /// 网页没准备好 / 会话不在网页列表里 / 输入框不可用：确定没发出去
        case notSent(String)
        /// 点了发送但没等到输入框清空：可能发了也可能没发，不许重发
        case unconfirmed(String)
    }

    private static let holder: UIView = {
        let v = UIView(frame: CGRect(x: -4, y: -4, width: 1, height: 1))
        v.isUserInteractionEnabled = false
        v.clipsToBounds = true
        v.alpha = 0.01
        return v
    }()
    private static var busy = false

    /// conversationID 是原始会话 id（不带 `conversation:` 前缀）
    ///
    /// `confirm`：点完发送后、**网页还活着的时候**做回查。输入框清空只说明网页收下了这条，真正发到服务端是网页随后
    /// 异步发的请求；以前这里一清空就 stopLoading + 移除网页，发送请求跟着被掐掉（3.0.4~3.0.5 反馈日志：submitted 之后
    /// 回查全是 missing，没有一条送达）。所以回查必须在拆网页之前做完。
    static func send(_ text: String, conversationID: String,
                     confirm: (() async -> Bool)? = nil) async -> (outcome: Outcome, confirmed: Bool) {
        guard !busy else { return (.notSent("busy"), false) }
        guard let window = keyWindow() else { return (.notSent("no-window"), false) }
        busy = true
        defer { busy = false }
        let t0 = Date()
        // 用信息页同一套私信网页配置（同一份登录、同一套网页脚本），但不让它顶替信息页的那张
        let previous = DouyinWeb.chatWeb
        let model = DouyinWebModel()
        let web = DouyinWebContainer.instantiate(model: model, zoom: 1, start: URL(string: "https://www.douyin.com/chat")!)
        DouyinWeb.chatWeb = previous
        if holder.superview !== window { window.addSubview(holder) }
        web.frame = CGRect(origin: .zero, size: window.bounds.size)
        holder.addSubview(web)
        defer {
            web.stopLoading()
            web.removeFromSuperview()
            _ = model
        }
        let id = "conversation:" + conversationID
        let outcome = await run(web, id: id, text: text)
        DYLiveModel.log("DDCHATWEB send \(label(outcome)) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        // 没发出去就不用等；发出去了（或可能发出去了）要等回查完再拆网页，别把正在路上的发送请求掐掉
        if case .notSent = outcome { return (outcome, false) }
        guard let confirm else { return (outcome, false) }
        let ok = await confirm()
        DYLiveModel.log("DDCHATWEB confirm ok=\(ok) ms=\(Int(Date().timeIntervalSince(t0) * 1000))")
        return (outcome, ok)
    }

    private static func run(_ web: WKWebView, id: String, text: String) async -> Outcome {
        guard await DYChatOpener.waitForIM(web, timeoutMS: 20000) else { return .notSent("im-not-ready") }
        let opened = (try? await web.callAsyncJavaScript(openJS, arguments: ["id": id], contentWorld: .page)) as? String ?? "js-error"
        guard opened == "ok" else { return .notSent("open-\(opened)") }
        let current: String
        do {
            current = try await DYChatComposerBridge.read(web, id: id, height: 56, bottom: 0).text
        } catch {
            return .notSent("editor-unavailable")
        }
        do {
            _ = try await DYChatComposerBridge.edit(web, id: id, previous: current, text: text)
        } catch {
            return .notSent("draft-\((error as? DYChatComposerBridge.EditFailure)?.rawValue ?? "bridge")")
        }
        do {
            let r = try await DYChatComposerBridge.act(web, id: id, action: .send, expected: text,
                                                      selection: NSRange(location: (text as NSString).length, length: 0))
            return r.text.isEmpty ? .submitted : .unconfirmed("draft-left")
        } catch DYChatComposerBridge.EditFailure.sendUnavailable {
            return .notSent("send-unavailable")
        } catch {
            return .unconfirmed("\((error as? DYChatComposerBridge.EditFailure)?.rawValue ?? "bridge")")
        }
    }

    /// 经网页 IM 的会话仓库切到这条会话（与点会话行同一个入口），等官方输入框出来
    static let openJS = #"""
    const store = window.conversationStore;
    const cid = id.startsWith('conversation:') ? id.slice('conversation:'.length) : id;
    let conv = null;
    for (let i = 0; i < 30 && !conv; i++) {
      conv = store && (store.conversationMap?.get?.(cid) || null);
      if (!conv) await new Promise(r => setTimeout(r, 200));
    }
    if (!store || typeof store.setCurConversation !== 'function') return 'no-store';
    if (!conv) return 'not-in-list';
    store.setCurConversation(conv, 'click_conversation');
    const sel = '[class*="messageMsgInputinputRow"] [contenteditable]';
    for (let i = 0; i < 60 && !document.querySelector(sel); i++) await new Promise(r => setTimeout(r, 100));
    if (!document.querySelector(sel)) return 'no-editor';
    window.__ddNativeChatID = id;
    return 'ok';
    """#

    private static func label(_ o: Outcome) -> String {
        switch o {
        case .submitted: "submitted"
        case .notSent(let why): "not-sent why=\(why)"
        case .unconfirmed(let why): "unconfirmed why=\(why)"
        }
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
    }
}
