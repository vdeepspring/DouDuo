import QuartzCore
import Foundation

/// 抖多自己驱动的逐帧动画（划视频松手后的收尾滑动、自动连播上滑）的帧率。
/// 系统开着低电量模式时最多 60 帧，平时跟屏幕走（ProMotion 上 120）。
enum DDFrameRateCap {
    static func apply(to link: CADisplayLink) {
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        }
    }

    /// 诊断探针用：只量间隔、不画东西，没必要把屏幕拉到 120Hz
    static let probe = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
}
