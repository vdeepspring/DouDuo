#if DEBUG
import SwiftUI

/// An isolated share flow with no player, account context or send implementation.
struct DYForwardLayoutProbe: View {
    @State private var showing = false
    private let item = DYAweme(id: "fixture-video", desc: "离线测试视频", width: 720, height: 1280,
        duration: 10, play: nil, cover: nil, images: [], author: .init(name: "本地测试", avatar: nil, secUid: nil),
        stats: .init(digg: 0, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil)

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
            }
        }
        .fullScreenCover(isPresented: $showing) {
            DYForwardScreen(item: item).presentationBackground(.clear)
        }
        .modifier(DYForwardFeedbackPresentation(bottomInset: 16))
        .preferredColorScheme(.dark)
    }
}
#endif
