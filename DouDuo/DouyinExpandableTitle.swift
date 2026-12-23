import SwiftUI
import UIKit

extension EnvironmentValues {
    @Entry var dyExpandedCaptionID: String? = nil
}

private enum DYCaptionText {
    static let basePointSize = 15.0
    static let actionURL = URL(string: "douduo://expand-caption?action=toggle")!
    static let expandSuffix = "\u{2060}…\u{00a0}展\u{2060}开"

    static func styled(_ text: String, hashtags: [String], foreground: Color,
                       canSearch: Bool) -> AttributedString {
        var caption = AttributedString(text)
        for tag in DYHashtag.matches(in: text, knownNames: hashtags) {
            guard let range = Range(tag.range, in: caption) else { continue }
            caption[range].foregroundColor = foreground
            caption[range].link = canSearch ? DYHashtag.searchURL(for: tag.name) : nil
        }
        return caption
    }

    /// Wrap with the same system font as the rendered text, reserving space for the inline action.
    static func truncated(_ text: String, hashtags: [String], width: CGFloat, pointSize: CGFloat, maxLines: Int = 3) -> String? {
        guard width > 0 else { return nil }
        let font = UIFont.systemFont(ofSize: pointSize)
        let tags = DYHashtag.matches(in: text, knownNames: hashtags)
        let styled = NSMutableAttributedString(string: text, attributes: [.font: font])

        func fits(_ value: NSAttributedString) -> Bool {
            let storage = NSTextStorage(attributedString: value)
            let manager = NSLayoutManager()
            let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
            container.lineFragmentPadding = 0
            container.maximumNumberOfLines = 4
            storage.addLayoutManager(manager)
            manager.addTextContainer(container)
            let glyphs = manager.glyphRange(for: container)
            var lines = 0
            manager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, _, _ in lines += 1 }
            return lines <= maxLines && NSMaxRange(glyphs) == manager.numberOfGlyphs
        }

        guard !fits(styled) else { return nil }
        let suffix = NSAttributedString(string: expandSuffix, attributes: [.font: font])
        let boundaries = Array(text.indices)
        var lower = 0
        var upper = boundaries.count - 1
        var best = text.startIndex
        while lower <= upper {
            let middle = (lower + upper) / 2
            let boundary = boundaries[middle]
            let length = text[..<boundary].utf16.count
            let candidate = NSMutableAttributedString(attributedString: styled.attributedSubstring(from: NSRange(location: 0, length: length)))
            candidate.append(suffix)
            if fits(candidate) {
                best = boundary
                lower = middle + 1
            } else {
                upper = middle - 1
            }
        }
        if let tag = tags.first(where: { $0.range.lowerBound < best && best < $0.range.upperBound }) {
            best = tag.range.lowerBound
        }
        return text[..<best].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 视频左下角的文案：收起时最多两行，放不下就在末尾接「…展开」；话题可点，点正文任意处也能展开 / 收起
struct DYExpandableTitle: View {
    let text: String
    let foreground: Color
    let secondary: Color
    var hashtagNames: [String] = []
    /// 跟下面的日期行共用：展开时日期也显示完整
    @Binding var expanded: Bool

    @Environment(\.dySearchHashtag) private var searchHashtag
    @ScaledMetric(relativeTo: .subheadline) private var pointSize = DYCaptionText.basePointSize
    @State private var containerWidth: CGFloat = 0
    @State private var truncatedText: String?

    private struct PreviewLayout: Equatable {
        let text: String
        let hashtags: [String]
        let width: CGFloat
        let pointSize: CGFloat
    }

    private var maxWidth: CGFloat { Self.inlineMaxWidth(container: containerWidth) }
    private var previewLayout: PreviewLayout {
        PreviewLayout(text: text, hashtags: hashtagNames, width: containerWidth > 0 ? maxWidth : 0, pointSize: pointSize)
    }
    /// 两行放得下就没有「展开」
    private var canExpand: Bool { truncatedText != nil }

    private var caption: AttributedString {
        var caption = DYCaptionText.styled(expanded ? text : truncatedText ?? text, hashtags: hashtagNames,
                                           foreground: foreground, canSearch: searchHashtag != nil)
        if canExpand {
            var action = AttributedString(expanded ? "  收起" : DYCaptionText.expandSuffix)
            action.foregroundColor = secondary
            action.link = DYCaptionText.actionURL
            caption += action
        }
        return caption
    }

    var body: some View {
        Text(caption)
            .font(.system(size: pointSize))
            .foregroundStyle(foreground)
            .tint(foreground)
            .lineLimit(expanded ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Rectangle())
            .onTapGesture { if canExpand { withAnimation(.snappy) { expanded.toggle() } } }
            .accessibilityIdentifier("douyin.description")
            .frame(maxWidth: maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
            .environment(\.openURL, OpenURLAction { url in
                if url == DYCaptionText.actionURL {
                    withAnimation(.snappy) { expanded.toggle() }
                    return .handled
                }
                guard let name = DYHashtag.searchName(from: url), let searchHashtag else { return .discarded }
                searchHashtag(name)
                return .handled
            })
            .onChange(of: previewLayout, initial: true) { old, layout in
                if old.text != layout.text { expanded = false }
                truncatedText = DYCaptionText.truncated(layout.text, hashtags: layout.hashtags,
                                                        width: layout.width, pointSize: layout.pointSize, maxLines: 2)
            }
    }

    /// 文案最宽多少：手机竖屏整栏都给它；宽屏（Duo 内屏、横屏）给到栏宽的 62%，一行不会拉得太长
    static func inlineMaxWidth(container: CGFloat) -> CGFloat {
        guard container > 0 else { return .infinity }
        return min(container, max(minInlineWidth, container * 0.62))
    }
    static let minInlineWidth: CGFloat = 400
}

struct DYVideoCaptionHeader: View {
    @ObservedObject var bridge: DouyinBridge
    let aweme: DYAweme
    let onClose: (() -> Void)?
    var authorTrailingInset: CGFloat = 0
    var closeAtLeading = false
    var stacksAuthorInfo = false

    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dySearchHashtag) private var searchHashtag
    @ScaledMetric(relativeTo: .subheadline) private var pointSize = DYCaptionText.basePointSize
    @State private var following = false
    @State private var followError: String?

    private var isFollowed: Bool {
        let author = aweme.author
        return author.secUid.flatMap { bridge.authorFollowStates[$0] }
            ?? author.uid.flatMap { bridge.authorFollowStates[$0] }
            ?? ((author.follow ?? 0) > 0)
    }

    @ViewBuilder
    private var closeButton: some View {
        if let onClose {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭简介")
            .accessibilityIdentifier("douyin.description.close")
        }
    }

    private var authorName: some View {
        Text(aweme.author.name)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .accessibilityIdentifier("douyin.description.author")
    }

    @ViewBuilder
    private var followButton: some View {
        if aweme.author.uid?.isEmpty == false || aweme.author.secUid?.isEmpty == false {
            Button { Task { await follow() } } label: {
                Text(isFollowed ? "已关注" : "关注")
                    .font(stacksAuthorInfo ? .caption.weight(.semibold) : .subheadline.bold())
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: stacksAuthorInfo ? 44 : nil, minHeight: stacksAuthorInfo ? 28 : 44,
                           alignment: .leading)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(isFollowed ? Color.themeTextSecondary : theme.accent.color(for: scheme))
            .buttonStyle(.plain)
            .disabled(isFollowed || following)
            .accessibilityIdentifier("douyin.description.follow")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if closeAtLeading { closeButton }
                CachedAsyncImage(url: aweme.author.avatar.flatMap(URL.init(string:))) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 30)).foregroundStyle(.themeTextSecondary)
                }
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .accessibilityHidden(true)
                if stacksAuthorInfo {
                    VStack(alignment: .leading, spacing: 0) {
                        authorName
                        followButton
                    }
                    .layoutPriority(1)
                } else {
                    authorName
                    followButton
                }
                Spacer(minLength: 0)
                if !closeAtLeading { closeButton }
            }
            .padding(.trailing, authorTrailingInset)
            if let followError {
                Text(followError).font(.caption).foregroundStyle(theme.status.danger.color(for: scheme))
            }
            Text(DYCaptionText.styled(aweme.desc, hashtags: aweme.hashtagNames ?? [],
                                     foreground: theme.accent.color(for: scheme),
                                     canSearch: searchHashtag != nil))
                .font(.system(size: pointSize))
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("douyin.description.expanded")
                .environment(\.openURL, OpenURLAction { url in
                    guard let name = DYHashtag.searchName(from: url), let searchHashtag else { return .discarded }
                    searchHashtag(name)
                    return .handled
                })
            DYWorkMetadataText(item: aweme, active: true)
                .font(.caption).foregroundStyle(.themeTextSecondary)
        }
        .foregroundStyle(.themeTextPrimary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func follow() async {
        guard !following, !isFollowed else { return }
        following = true
        followError = nil
        defer { following = false }
        do {
            followError = try await bridge.followVideoAuthor(aweme.author)
        } catch {
            followError = "关注失败：" + error.localizedDescription
        }
    }
}
