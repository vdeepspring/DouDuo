import SwiftUI
import UIKit

/// 直播间「横屏观看」：真旋转窗口，不是把画面 rotationEffect 假转 90°。
///
/// 为什么不假转：假转只转画面，状态栏、键盘、弹窗、安全区全都留在竖屏坐标系里，
/// 弹幕和输入框一碰键盘就错位，退出时还得反向补一次；系统级旋转由 UIKit 统一处理这些。
///
/// 方向锁定的出口只有一个：`DouDuoAppDelegate.application(_:supportedInterfaceOrientationsFor:)`
/// 读这里的 `lock`。它不是全局开关，谁打开谁负责关——离开直播间必须 `followSystem()`，
/// 否则整个 App 会被留在横屏，推荐页也会横着显示。
@MainActor
final class DYLiveOrientation: ObservableObject {
    static let shared = DYLiveOrientation()

    /// AppDelegate 在非隔离回调里读它，所以标 nonisolated(unsafe)。
    /// 只有本类型（全部入口都在主线程）会写。
    private(set) nonisolated(unsafe) static var lock: UIInterfaceOrientationMask?

    /// 给按钮用的镜像状态。系统的旋转回调不会回头通知 SwiftUI，所以这里自己记。
    @Published private(set) var landscape = false

    /// 进横屏并锁住
    func enter() { apply(.landscape) }
    /// 回竖屏并锁住（松手后不会又跟着设备转回去）
    func exit() { apply(.portrait) }
    /// 交还系统（离开直播间时调用）
    func followSystem() { apply(nil) }

    func toggle() { landscape ? exit() : enter() }

    /// 按「界面实际朝向」切换，而不是只看方向锁：
    /// 用户自己把手机横过来时锁是空的，但界面已经是横的，这时点按钮应该是回竖屏。
    func switchFrom(_ currentlyLandscape: Bool) {
        currentlyLandscape ? exit() : enter()
    }

    private func apply(_ mask: UIInterfaceOrientationMask?) {
        Self.lock = mask
        landscape = (mask == UIInterfaceOrientationMask.landscape)
        guard let scene = Self.keyScene else { return }
        // 交还系统时按机型给默认集合：iPad 保留倒置竖屏，和 Info.plist 一致
        let target = mask ?? (UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown)
        // 顺序不能反：先让系统重新询问 supportedInterfaceOrientations，
        // 再请求几何更新。先请求的话会被判成「本页面不允许这个方向」而原地不动。
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            DYLiveModel.log("DDLIVE_ROTATE fail \(error.localizedDescription)")
        }
        DYLiveModel.log("DDLIVE_ROTATE mask=\(mask.map { String($0.rawValue) } ?? "system")")
    }

    /// 前台活跃的那个 scene；找不到就退到第一个连接的。
    private static var keyScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// 直播间画面右侧居中贴边的横屏 / 竖屏切换。
/// 按钮本身不决定位置，由直播页按 video 矩形的右边缘和垂直中点摆放，
/// 这样折叠分屏、横竖屏切换后都跟着画面走，不会和顶部主播栏、底部输入框抢位置。
struct DYLiveLandscapeButton: View {
    let tint: Color

    @StateObject private var orientation = DYLiveOrientation.shared

    /// 界面实际是不是横的：自己把手机横过来时方向锁是空的，但界面已经横了。
    /// 系统旋转不会通知 SwiftUI，所以在 body 求值时读一次——页面几何一变就会重算，
    /// 读数不会一直陈旧。
    private var isLandscape: Bool {
        orientation.landscape || (Self.sceneOrientation?.isLandscape ?? false)
    }

    private static var sceneOrientation: UIInterfaceOrientation? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.interfaceOrientation
    }

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { orientation.switchFrom(isLandscape) }
        } label: {
            Image(systemName: isLandscape ? "rectangle.portrait.arrowtriangle.2.inward"
                                          : "rectangle.landscape.rotate")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(Circle().fill(.black.opacity(0.28)))
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isLandscape ? "退出横屏" : "横屏观看")
        .accessibilityIdentifier("live.room.landscape")
    }
}
