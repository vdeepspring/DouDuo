#if DEBUG
import SwiftUI

/// Direct, silent launch of the real message UI; fixtures use an isolated cache.
struct DYMessageLayoutProbe: View {
    private let bridge = DouyinBridge()

    var body: some View {
        Group {
            if ProcessInfo.processInfo.environment["DOUDUO_MESSAGE_TABS"] == "1" {
                // 跟正式界面一样放在标签栏里，看进聊天后标签栏收没收
                TabView(selection: .constant(1)) {
                    Tab("首页", image: "dy.home", value: 0) { Color.black }
                    Tab("信息", image: "dy.message.fill", value: 1) { DYMessagesScreen(bridge: bridge, onWeb: { _ in }) }
                    Tab("我的", image: "dy.person", value: 2) { Color.black }
                }
                .tint(.primary)
            } else {
                DYMessagesScreen(bridge: bridge, onClose: {}, onWeb: { _ in })
            }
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
