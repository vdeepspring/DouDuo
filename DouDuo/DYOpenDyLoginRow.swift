import SwiftUI

/// 设置 › 实验功能里的「App 推荐登录」
struct DYOpenDyLoginRow: View {
    @ObservedObject private var login = DYOpenDyLogin.shared
    @ObservedObject private var accounts = DYAccountStore.shared
    @State private var showLogin = false
    @State private var confirmSignOut = false

    var body: some View {
        let state = login.state(accounts.currentID)
        Button {
            if state == .ready { confirmSignOut = true } else { showLogin = true }
        } label: {
            LabeledContent {
                switch state {
                case .ready: Text("已登录")
                case .lost: Text("已失效，重新登录")
                case .none: Text(accounts.currentID == nil ? "先登录抖音" : "未登录")
                }
            } label: { Text("App 推荐登录").foregroundStyle(accounts.currentID == nil ? Color.secondary : .primary) }
        }
        .disabled(accounts.currentID == nil)
        .accessibilityIdentifier("settings.feed.opendy.login")
        .sheet(isPresented: $showLogin) { DYAppLoginScreen(target: .openDy) }
        .confirmationDialog("退出 App 推荐的登录？", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("退出", role: .destructive) { if let id = accounts.currentID { login.clear(id) } }
        } message: { Text("推荐会改为不带账号，抖音登录不受影响。") }
    }
}
