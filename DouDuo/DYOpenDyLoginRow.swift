import SwiftUI

/// App 推荐开关下面的提示，只在需要重新登录一次时显示
struct DYOpenDyLoginRow: View {
    @ObservedObject private var login = DYOpenDyLogin.shared

    var body: some View {
        if login.stale {
            Text("现在的推荐不带账号。退出抖音再登录一次，推荐就会按你的账号来。")
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("settings.feed.opendy.relogin")
        }
    }
}
