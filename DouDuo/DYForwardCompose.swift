import SwiftUI

/// 选人只是草稿。「发送」的外观是原生的，真正接手指的是盖在上面的抖音网页按钮（surface）。
struct DYForwardCompose: View {
    let contact: DYForwardContact
    let item: DYAweme
    @Binding var note: String
    let state: SendState
    /// 网页按钮；没准备好时不接触摸
    var surface: AnyView? = nil
    var onRetry: () -> Void = {}
    enum SendState: Equatable {
        case preparing, ready
        case blocked(String), failed(String)
    }
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("发送给 \(contact.name)")
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            HStack(alignment: .top, spacing: 16) {
                TextField("捎句话", text: $note, axis: .vertical)
                    .font(.body)
                    .lineLimit(3...5)
                    .focused($focused)
                    .accessibilityIdentifier("douyin.forward.note")
                CachedAsyncImage(url: item.cover.flatMap(URL.init(string:))) {
                    $0.resizable().scaledToFill()
                } placeholder: {
                    RoundedRectangle(cornerRadius: 8).fill(.white.opacity(0.08))
                        .overlay { Image(systemName: "play.rectangle").foregroundStyle(.secondary) }
                }
                .frame(width: 64, height: 84)
                .clipShape(.rect(cornerRadius: 8))
                .accessibilityLabel("待分享作品")
            }
            sendRow
        }
        .foregroundStyle(.themeTextPrimary)
        .tint(Color(red: 1, green: 0.17, blue: 0.33))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.forward.compose")
    }

    @ViewBuilder private var sendRow: some View {
        switch state {
        case .preparing, .ready:
            HStack(spacing: 8) {
                if state == .ready { Image(systemName: "paperplane.fill") } else { ProgressView().tint(.white) }
                Text(state == .ready ? "发送" : "准备中…").fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 48, maxHeight: 48)
            .foregroundStyle(.white)
            .background(Color(red: 1, green: 0.17, blue: 0.33).opacity(state == .ready ? 1 : 0.45), in: .rect(cornerRadius: 12))
            .accessibilityHidden(state == .ready)   // 就绪后旁白直接读网页按钮「发送给某某」
            .overlay { surface }
            .animation(.easeOut(duration: 0.15), value: state)
            .accessibilityIdentifier("douyin.forward.send")
        case .blocked(let why):
            Text(why)
                .font(.subheadline)
                .foregroundStyle(.themeTextSecondary)
                .frame(maxWidth: .infinity, minHeight: 48)
                .accessibilityIdentifier("douyin.forward.blocked")
        case .failed(let why):
            HStack(spacing: 12) {
                Text(why).font(.subheadline).foregroundStyle(.themeTextSecondary)
                Spacer(minLength: 0)
                Button("重新加载", action: onRetry).buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
            .frame(minHeight: 48)
            .accessibilityIdentifier("douyin.forward.retry")
        }
    }
}
