import UIKit

/// 找当前的窗口和场景，各处共用。
@MainActor
enum DYWindow {
    private static var scenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }

    /// 前台活跃的那个 scene；找不到就退到第一个连接的。
    static var scene: UIWindowScene? {
        scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    static var key: UIWindow? { scenes.flatMap(\.windows).first { $0.isKeyWindow } }
}
