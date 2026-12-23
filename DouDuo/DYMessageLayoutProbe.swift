#if DEBUG
import SwiftUI

/// Direct, silent launch of the real message UI; fixtures use an isolated cache.
struct DYMessageLayoutProbe: View {
    private let bridge = DouyinBridge()

    var body: some View {
        Group {
            DYMessagesScreen(bridge: bridge, onClose: {}, onMine: {}, onWeb: { _ in })
        }
        .overlay(alignment: .bottom) {
            if ProcessInfo.processInfo.environment["DOUDUO_HIDE_FIXTURE"] == "1" {
                Button("模拟新消息") {
                    Task { _ = try? await DYMessageCache.shared.chatModel.web?.evaluateJavaScript("people[0].text = '新的离线消息'; renderRows();") }
                }
                .accessibilityIdentifier("fixture.receive")
            }
        }
    }

}
#endif
