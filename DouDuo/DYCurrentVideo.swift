import Foundation

/// 当前屏幕上正在播的那条视频的作者（推荐 / 关注都会登记）。
@MainActor
enum DYCurrentVideo {
    /// 当前条换了就发 `changed`：内屏右侧作者栏跟着切到新视频的作者
    static var author: DYAweme.Author? {
        didSet { NotificationCenter.default.post(name: changed, object: nil) }
    }
    static let changed = Notification.Name("DYCurrentVideo.changed")
}
