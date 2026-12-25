// 视频页和评论区共用的小部件（原来在 DouyinFeedView.swift 里）
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

/// 铺满/还原：两枚对角框，统一圆头笔画，不使用粗箭头。
struct DYFitCornerGlyph: Shape {
    var inward: Bool
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let a = rect.width * 0.17, b = rect.width * 0.83
        let leg = rect.width * 0.29
        if inward {
            p.move(to: CGPoint(x: a, y: a + leg)); p.addLine(to: CGPoint(x: a + leg, y: a + leg)); p.addLine(to: CGPoint(x: a + leg, y: a))
            p.move(to: CGPoint(x: b, y: b - leg)); p.addLine(to: CGPoint(x: b - leg, y: b - leg)); p.addLine(to: CGPoint(x: b - leg, y: b))
        } else {
            p.move(to: CGPoint(x: a, y: a + leg)); p.addLine(to: CGPoint(x: a, y: a)); p.addLine(to: CGPoint(x: a + leg, y: a))
            p.move(to: CGPoint(x: b - leg, y: b)); p.addLine(to: CGPoint(x: b, y: b)); p.addLine(to: CGPoint(x: b, y: b - leg))
        }
        return p
    }
}

/// 评论区位置记忆（内存里，按视频 id，最多记 20 条视频）。
/// 关掉评论区再打开：不重新加载，评论、展开的楼中楼、点赞状态原样恢复，并滚回上次看到的那条。
@MainActor
final class DYCommentMemory {
    static let shared = DYCommentMemory()
    struct Entry {
        var items: [DYComment]; var cursor: Int; var hasMore: Bool; var total: Int
        var replies: [String: [DYComment]]; var replyCursor: [String: Int]; var replyMore: [String: Bool]
        var digged: Set<String>; var diggShown: [String: Int]
        var topID: String?
    }
    private var store: [String: Entry] = [:]
    private var order: [String] = []
    private let limit = 20

    func put(_ id: String, _ e: Entry) {
        store[id] = e
        order.removeAll { $0 == id }; order.append(id)
        while order.count > limit { store[order.removeFirst()] = nil }
    }
    /// 取出不删：同一条视频反复开关都能恢复
    func take(_ id: String) -> Entry? { store[id] }
}

/// 跟踪评论列表里「当前最上面那条」一级评论
struct DYCommentTopTracker: ViewModifier {
    let ids: [String]
    @Binding var top: String?
    /// 正在滚回记忆位置时暂停记录（否则刚打开那一帧会把「第一条」写进去，覆盖掉记忆）
    var paused = false
    func body(content: Content) -> some View {
        content.onScrollTargetVisibilityChange(idType: String.self, threshold: 0.01) { visible in
            guard !paused else { return }
            // 可见集合按列表顺序取第一个，就是屏幕最上面那条
            let set = Set(visible)
            if let first = ids.first(where: { set.contains($0) }) { top = first }
        }
    }
}

/// 签名未完成时的提示：带倒计时，让用户知道大概还要等几秒
struct DYSignWaitHint: View {
    @ObservedObject var bridge: DouyinBridge
    let color: Color
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text(Self.text(left: bridge.signSecondsLeft(now: ctx.date)))
                    .font(.caption).foregroundStyle(color)
                    .monospacedDigit()
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func text(left: Int?) -> String {
        if let left { return "等待签名完成才可以发送评论，约 \(left) 秒后再点发送" }
        return "等待签名完成才可以发送评论，马上就好"
    }
}

/// 左下信息区底下的暗色渐变：白色画面上白字也看得清。不挡触摸
struct DYInfoScrim: View {
    let height: CGFloat
    var body: some View {
        LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.28), location: 0.45),
                               .init(color: .black.opacity(0.5), location: 1)], startPoint: .top, endPoint: .bottom)
            .frame(height: max(height, 1))
            .frame(maxHeight: .infinity, alignment: .bottom)
            .opacity(height > 0 ? 1 : 0)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.15), value: height)
    }
}
