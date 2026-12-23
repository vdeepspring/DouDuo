import SwiftUI

private struct DYForwardOpenChatKey: EnvironmentKey {
    static let defaultValue: ((DYForwardReceipt) -> Void)? = nil
}

extension EnvironmentValues {
    var dyForwardOpenChat: ((DYForwardReceipt) -> Void)? {
        get { self[DYForwardOpenChatKey.self] }
        set { self[DYForwardOpenChatKey.self] = newValue }
    }
}

/// Lives on the video page, so dismissing the share panel preserves the receipt.
struct DYForwardFeedbackPresentation: ViewModifier {
    @Environment(\.dyForwardOpenChat) private var openChat
    let bottomInset: CGFloat
    var isCurrent = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @ObservedObject private var results = DYForwardResults.shared
    @State private var chat: DYForwardReceipt?

    private var entry: DYForwardResults.Entry? { isCurrent ? results.entry : nil }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let entry {
                    DYForwardSuccessBanner(entry: entry, onOpen: {
                        if let openChat { openChat(entry.receipt) } else { chat = entry.receipt }
                        results.entry = nil
                    }, onClose: { results.entry = nil })
                    .frame(maxWidth: 560)
                    .padding(.horizontal, 16)
                    .padding(.bottom, max(16, bottomInset + 12))
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.25), value: entry?.id)
            .sensoryFeedback(.warning, trigger: entry?.id) { _, next in next != nil }
            .task(id: entry?.id) {
                guard let id = entry?.id, !voiceOverEnabled else { return }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                if results.entry?.id == id { results.entry = nil }
            }
            .fullScreenCover(item: $chat) { receipt in
                DYForwardChatScreen(receipt: receipt)
            }
    }
}

struct DYForwardSuccessBanner: View {
    let entry: DYForwardResults.Entry
    private var receipt: DYForwardReceipt { entry.receipt }
    let onOpen: () -> Void
    let onClose: () -> Void


    var body: some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: receipt.contact.avatar.flatMap(URL.init(string:))) {
                $0.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: receipt.contact.kind == 2 ? "person.2.circle.fill" : "person.crop.circle.fill")
                    .resizable().foregroundStyle(.secondary)
            }
            .frame(width: 36, height: 36).clipShape(.circle).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Label(entry.title, systemImage: entry.detail == nil ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.headline)
                Text(entry.detail ?? "已私信给 \(receipt.contact.name)")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onOpen) {
                HStack(spacing: 4) { Text("去看看"); Image(systemName: "chevron.forward") }
                    .font(.headline)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(red: 1, green: 0.17, blue: 0.33))
            .accessibilityLabel("去聊天框看看")
            .accessibilityIdentifier("douyin.forward.success.open")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .foregroundStyle(.primary)
        .background {
            RoundedRectangle(cornerRadius: 18).fill(Color(uiColor: .secondarySystemBackground))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.success")
        .accessibilityAction(.escape, onClose)
    }

}

private struct DYForwardChatScreen: View {
    let receipt: DYForwardReceipt
    @Environment(\.dismiss) private var dismiss
    @StateObject private var bridge: DouyinBridge

    init(receipt: DYForwardReceipt) {
        self.receipt = receipt
        #if DEBUG
        _bridge = StateObject(wrappedValue: DYMessageFixture.enabled
            ? DouyinBridge(startURL: URL(string: "about:blank")!) : DouyinBridge())
        #else
        _bridge = StateObject(wrappedValue: DouyinBridge())
        #endif
    }

    var body: some View {
        DYMessagesScreen(bridge: bridge, onClose: { dismiss() }, onWeb: { _ in }, forwardedShare: receipt)
            .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
            .onDisappear { DDPlayback.shared.releaseCover() }
    }
}
