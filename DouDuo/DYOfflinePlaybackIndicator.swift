import SwiftUI

struct DYOfflinePlaybackIndicator: View {
    let position: Int
    let total: Int

    var body: some View {
        DYPlaybackBadge(title: .offline, detail: "\(position)/\(total)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("离线视频")
            .accessibilityValue("\(position)/\(total)")
            .accessibilityIdentifier("douyin.video.offlineIndicator")
    }
}

struct DYPlaybackBadge: View {
    enum Title {
        case offline
        case speed(String)
    }

    let title: Title
    let detail: String?
    var showsLockInstructions = false

    var body: some View {
        ZStack(alignment: .leading) {
            if !showsLockInstructions {
                VStack(alignment: .leading, spacing: 2) {
                    Self.offlineTitle.font(.caption.weight(.semibold))
                    Text("下滑锁定倍速").font(.dyMeta)
                }
                .hidden()
                .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 2) {
                titleContent.font(.caption.weight(.semibold)).monospacedDigit()
                if let detail {
                    Text(detail).font(.dyMeta).monospacedDigit().opacity(0.85)
                }
            }
        }
        .fixedSize()
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.45), in: .capsule)
    }

    @ViewBuilder private var titleContent: some View {
        switch title {
        case .offline:
            Self.offlineTitle
        case let .speed(rate):
            Text(rate).accessibilityIdentifier("douyin.rateBadge")
        }
    }

    private static var offlineTitle: some View {
        Label("离线视频", systemImage: "airplane")
    }
}

extension View {
    func dyPlaybackHintStyle() -> some View {
        padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .environment(\.colorScheme, .dark)
            .allowsHitTesting(false)
    }
}
