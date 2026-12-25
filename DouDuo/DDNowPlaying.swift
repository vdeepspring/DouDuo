// 屏幕常亮登记和当前播放进度（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

/// 播放时保持屏幕常亮：短视频 / 直播正在出画时登记，暂停、切后台、离开页面时撤销。
/// 没有任何登记者（或 App 不在前台）就交还给系统自动锁定。
@MainActor enum DDScreenAwake {
    private static var holders: Set<UUID> = []
    private static var observing = false
    private static var releasing = false

    static func set(_ owner: UUID, awake: Bool) {
        install()
        if awake { holders.insert(owner) } else { holders.remove(owner) }
        apply()
    }

    private static func install() {
        guard !observing else { return }
        observing = true
        let nc = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification,
                     UIApplication.didEnterBackgroundNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { apply() }
            }
        }
    }

    private static func apply(confirmed: Bool = false) {
        let want = !holders.isEmpty && UIApplication.shared.applicationState == .active
        guard UIApplication.shared.isIdleTimerDisabled != want else { return }
        // 换条时旧页先撤、新页随后登记：在前台撤销先等一下再确认，免得一关一开两次系统调用卡住换条那一帧
        guard want || confirmed || UIApplication.shared.applicationState != .active else {
            guard !releasing else { return }
            releasing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                releasing = false
                apply(confirmed: true)
            }
            return
        }
        UIApplication.shared.isIdleTimerDisabled = want
    }
}

/// 当前在播视频的进度（PlayerPage 周期性写入；发弹幕时取）
@MainActor enum DDNowPlaying {
    static var id = ""
    static var time: Double = 0
    /// 正在写进度的播放器实例；滑走 / 页面消失时清空并记下时刻
    private static var owner: UUID?
    private static var releasedAt = Date.distantPast

    static func note(_ id: String, _ time: Double, owner: UUID) {
        self.id = id; self.time = time; self.owner = owner
    }

    /// 播完过一遍、还没划走的。单条循环时进度每遍归零，划走那一刻的进度看不出「看完过」
    private static var finished: [String] = []
    static func finish(_ id: String) {
        guard !finished.contains(id) else { return }
        finished = finished.suffix(19) + [id]
    }
    /// 划走时取一次：取走就清掉，下次再划到重新算
    static func takeFinished(_ id: String) -> Bool {
        guard let i = finished.firstIndex(of: id) else { return false }
        finished.remove(at: i)
        return true
    }

    /// whilePlaying = 当前页还在前台就被拆掉（视图重建）；滑走只清空，不算可接手
    static func release(_ owner: UUID, whilePlaying: Bool) {
        guard self.owner == owner else { return }
        self.owner = nil
        if whilePlaying { releasedAt = Date() }
    }

    /// 同一条视频的播放器被 SwiftUI 重建
    /// 新实例建好时外层的 resume 还是旧值（旧实例 onDisappear 才回写），直接接旧实例的实时进度，否则从头播。
    static func handoff(_ id: String, to instance: UUID) -> Double? {
        guard self.id == id, time.isFinite, time > 0 else { return nil }
        let liveElsewhere = owner != nil && owner != instance
        guard liveElsewhere || Date().timeIntervalSince(releasedAt) < 1.5 else { return nil }
        return time
    }
}
