import SwiftUI
import WebKit

/// Reads the currently available official controls rather than inventing a menu.
struct DYChatOptionsPopover: View {
    let web: WKWebView
    let conversationID: String
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options: [DYChatOption] = []
    @State private var loading = true
    @State private var working: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if loading {
                ProgressView().frame(maxWidth: .infinity).padding(24)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(options) { option in
                            Group {
                                if let checked = option.checked {
                                    Toggle(isOn: Binding(get: { checked }, set: { _ in Task { await perform(option) } })) { label(option) }
                                } else {
                                    Button { Task { await perform(option) } } label: {
                                        HStack {
                                            label(option)
                                            Spacer(minLength: 16)
                                            if working == option.id { ProgressView() }
                                        }
                                        .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .frame(minHeight: 48)
                            .padding(.horizontal, 16)
                            .disabled(working != nil || option.disabled)
                        }
                        if let error {
                            Text(error).font(.footnote).foregroundStyle(.secondary).padding(16)
                            Button("重试") { Task { await reload() } }.padding(.bottom, 16)
                        }
                    }
                }
                .frame(maxHeight: 400)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(idealWidth: 300, maxWidth: 320)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.messages.options")
        .task { await reload() }
    }

    private func label(_ option: DYChatOption) -> some View {
        Label { Text(option.title) } icon: { Image(systemName: symbol(for: option.title)).foregroundStyle(.secondary) }
    }

    private func symbol(for title: String) -> String {
        if title.contains("免打扰") { return "bell.slash" }
        if title.contains("置顶") { return "pin" }
        if title.contains("举报") { return "flag" }
        if title.contains("退出") { return "rectangle.portrait.and.arrow.right" }
        return "ellipsis.circle"
    }

    private var nativeID: String? {
        guard DYNativeSwitch.conversationSetting.on, conversationID.hasPrefix("conversation:") else { return nil }
        return String(conversationID.dropFirst("conversation:".count))
    }

    private func reload() async {
        loading = true
        error = nil
        defer { loading = false }
        // 原生：置顶 / 免打扰直接读会话设置（不到 1 秒）；网页里其余选项随后补上
        if let id = nativeID {
            do {
                let c = try await DYNativeIM.shared.freshConversation(id)
                let native = [DYChatOption(id: "native:pin", title: "置顶聊天", checked: c.pinned, disabled: false),
                              DYChatOption(id: "native:mute", title: "消息免打扰", checked: c.muted, disabled: false)]
                options = native
                loading = false
                DYLiveModel.log("DDCHATOPT native pin=\(c.pinned) mute=\(c.muted)")
                if let rest = try? await DYChatWebBridge.options(web, id: conversationID) {
                    let skip = ["置顶", "免打扰"]
                    // 等网页这会儿可能已经拨过开关，置顶 / 免打扰以界面上现在的为准
                    options = options.filter { $0.id.hasPrefix("native:") } + rest.filter { o in !skip.contains { o.title.contains($0) } }
                }
                return
            } catch {
                DYLiveModel.log("DDCHATOPT native fail \(error) fallback=web")
            }
        }
        do {
            options = try await DYChatWebBridge.options(web, id: conversationID)
            if options.isEmpty { error = "暂时无法读取聊天设置，请重试。" }
        } catch {
            self.error = "暂时无法读取聊天设置，请重试。"
        }
    }

    private func perform(_ option: DYChatOption) async {
        guard working == nil else { return }
        working = option.id
        error = nil
        defer { working = nil }
        do {
            if option.id.hasPrefix("native:"), let id = nativeID {
                let next = !(option.checked ?? false)
                // 先拨过去再等结果，不然开关会弹回来又跳过去；没成再拨回
                setChecked(option, next)
                try await DYNativeIM.shared.setConversationSetting(id, pin: option.id == "native:pin" ? next : nil,
                                                                   mute: option.id == "native:mute" ? next : nil)
                onChange()
                return
            }
            try await DYChatWebBridge.performOption(option, web: web, id: conversationID)
            onChange()
            if option.checked == nil { dismiss() } else { await reload() }
        } catch {
            if option.id.hasPrefix("native:") { setChecked(option, option.checked ?? false) }
            self.error = "操作未完成，请稍后重试。"
        }
    }

    private func setChecked(_ option: DYChatOption, _ on: Bool) {
        guard let i = options.firstIndex(where: { $0.id == option.id }) else { return }
        options[i] = DYChatOption(id: option.id, title: option.title, checked: on, disabled: false)
    }
}
