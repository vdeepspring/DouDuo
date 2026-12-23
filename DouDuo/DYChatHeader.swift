import SwiftUI

/// 聊天页标题：头像 + 名字，点了看对方主页。放在系统导航栏正中
struct DYChatHeader: View {
    let row: DYConversationRow
    let onProfile: (() -> Void)?

    var body: some View {
        Group {
            if let onProfile {
                Button(action: onProfile) { label }.buttonStyle(.plain)
                    .accessibilityLabel("\(row.name)，好友主页")
            } else {
                label.accessibilityElement(children: .combine)
            }
        }
        .accessibilityIdentifier("douyin.messages.chat.header")
    }

    private var label: some View {
        HStack(spacing: 8) {
            CachedAsyncImage(url: row.avatar.flatMap(URL.init(string:))) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
            }
            .frame(width: 36, height: 36).clipShape(.circle)   // 跟消息头像一样大
            .accessibilityHidden(true)
            Text(row.name).font(.headline).lineLimit(1)
            if let streak = row.streak { DYStreakBadge(streak: streak) }
        }
        .contentShape(.rect)
    }
}
