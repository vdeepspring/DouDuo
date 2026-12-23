import SwiftUI

struct DYConversationCell: View {
    let row: DYConversationRow
    /// 对方和我的关注关系（关注了你 / 相互关注），名字后面一枚小标签
    var relation: DYRelationLabel? = nil
    /// 对方关注了我：头像右下角一颗红底爱心
    var followsMe = false

    var body: some View {
        DYConversationLabel(preview: row.preview, time: row.time, badge: row.badge,
                            pinned: row.isPinned == true, muted: row.muted == true) {
            CachedAsyncImage(url: row.avatar.flatMap(URL.init(string:))) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                DYAvatarPlaceholder()
            }
            .frame(width: 48, height: 48).clipShape(.circle)
            .overlay(alignment: .bottomTrailing) {
                if followsMe { DYFollowingHeart().offset(x: 3, y: 3) }
            }
            .accessibilityHidden(!followsMe)
        } title: {
            // 名字优先：放不下时先省关系标签，再省火花
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { name; tag; streak }
                HStack(spacing: 6) { name; streak }
                name
            }
        }
    }

    private var name: some View { Text(row.name).font(.headline).lineLimit(1) }
    @ViewBuilder private var tag: some View { if let relation { DYRelationTag(label: relation) } }
    @ViewBuilder private var streak: some View { if let streak = row.streak { DYStreakBadge(streak: streak) } }
}

/// 会话列表的一行：头像、标题、预览，右边时间和未读。会话和「陌生人消息」共用
private struct DYConversationLabel<Avatar: View, Title: View>: View {
    let preview: String
    let time: String
    let badge: String
    var pinned = false
    var muted = false
    @ViewBuilder let avatar: Avatar
    @ViewBuilder let title: Title

    var body: some View {
        HStack(spacing: 12) {
            avatar
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    title
                    Spacer(minLength: 0)
                    if pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("已置顶") }
                    Text(time).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
                HStack(spacing: 6) {
                    Text(preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    if muted { Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("免打扰") }
                    if !badge.isEmpty {
                        Text(badge).font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(muted ? AnyShapeStyle(.gray) : AnyShapeStyle(.red), in: .capsule)
                            .accessibilityLabel("\(badge) 条未读")
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

private struct DYAvatarPlaceholder: View {
    var body: some View {
        Image(systemName: "person.crop.circle.fill").resizable().scaledToFit().foregroundStyle(.secondary)
    }
}

/// 「陌生人消息」收成的一行
struct DYConversationStrangersLabel: View {
    let latest: DYConversationRow?
    let unread: Int

    var body: some View {
        DYConversationLabel(preview: latest.map { "\($0.name)：\($0.preview)" } ?? "没关注的人发来的消息",
                            time: latest?.time ?? "", badge: unread > 0 ? (unread > 99 ? "99+" : String(unread)) : "") {
            Image(systemName: "person.fill.questionmark").font(.title3).foregroundStyle(.white)
                .frame(width: 48, height: 48).background(.gray, in: .circle)
                .accessibilityHidden(true)
        } title: {
            Text("陌生人消息").font(.headline).lineLimit(1)
        }
    }
}

/// 搜索结果里的朋友
struct DYConversationFriendLabel: View {
    let friend: DYFriend
    var body: some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: friend.avatar.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() } placeholder: { DYAvatarPlaceholder() }
                .frame(width: 40, height: 40).clipShape(.circle).accessibilityHidden(true)
            Text(friend.name).font(.body).lineLimit(1)
        }
    }
}


/// 私信对方与我的关注关系。判定和抖音网页版关注按钮同一套（follow_status / follower_status）。
enum DYRelationLabel: Equatable {
    /// 对方关注了我，我没关注对方（网页按钮文案「回关」，官方 App 列表标签「粉丝」）
    case fan
    /// 互相关注（follow_status == 2，或我关注了对方且对方也关注了我）
    case mutual

    var text: String {
        switch self {
        case .fan: return "粉丝"  // 同官方 App 消息列表的灰色「粉丝」标签
        case .mutual: return "相互关注"
        }
    }

    /// follow：我→对方（0 未关注 / 1 已关注 / 2 互关 / 4 已请求）；follower：对方→我（>0 关注了我）
    static func from(follow: Int?, follower: Int?) -> DYRelationLabel? {
        if follow == 2 { return .mutual }
        guard let follower, follower > 0 else { return nil }
        return follow == 1 ? .mutual : .fan
    }
}

struct DYRelationTag: View {
    let label: DYRelationLabel
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let tint = label == .mutual ? theme.status.danger.color(for: scheme) : Color.secondary
        Text(label.text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 3).fill(tint.opacity(0.12)))
            .fixedSize()
            .accessibilityIdentifier("douyin.conversation.relation")
    }
}

/// 「关注了我」头像角标：红底白心 + 背景色描边
struct DYFollowingHeart: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(theme.media.onMedia.color(for: scheme))
            .frame(width: 18, height: 18)
            .background(Circle().fill(theme.status.danger.color(for: scheme)))
            .overlay(Circle().stroke(Color.ddBackground, lineWidth: 2))
            .accessibilityLabel("关注了你")
            .accessibilityIdentifier("douyin.conversation.followsMe")
    }
}
