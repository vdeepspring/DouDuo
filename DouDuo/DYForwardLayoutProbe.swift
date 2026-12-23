#if DEBUG
import SwiftUI

/// An isolated share flow with no player, account context or send implementation.
struct DYForwardLayoutProbe: View {
    @State private var showing = false
    /// 末位 3：不给结果；4：提示失败；其余成功（见 scripts/fixtures/forward_share_page.html）
    @State private var number = 1
    private var item: DYAweme { DYAweme(id: "700000000000000000\(number)", desc: "离线测试视频", width: 720, height: 1280,
        duration: 10, play: nil, cover: nil, images: [], author: .init(name: "本地测试", avatar: nil, secUid: nil),
        stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil) }

    var body: some View {
        sharePage
    }

    private var sharePage: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 24) {
                Image(systemName: "play.rectangle").font(.system(size: 64)).foregroundStyle(.secondary)
                Text("离线分享测试").foregroundStyle(.secondary)
                Button("分享") { showing = true }.accessibilityIdentifier("douyin.share")
                Button("换一条（\(number)）") { number = number % 4 + 1 }
            }
        }
        .modifier(DYShareCardPresentation(isPresented: $showing) {
            DYForwardScreen(item: item, onWatchLater: {}, onDislike: {})
        })
        .modifier(DYForwardFeedbackPresentation(bottomInset: 16))
    }
}
#endif
