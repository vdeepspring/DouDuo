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
        // 交还系统时先看「更多」里的方向锁，没锁再按机型给默认集合：iPad 保留倒置竖屏，和 Info.plist 一致
        let target = mask ?? DYOrientationLock.current.mask ?? DYOrientationLock.systemDefault
        // 顺序不能反：先让系统重新询问 supportedInterfaceOrientations，
        // 再请求几何更新。先请求的话会被判成「本页面不允许这个方向」而原地不动。
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            DYLiveModel.log("DDLIVE_ROTATE fail \(error.localizedDescription)")
            guard mask != nil else { return }
            // 内屏展开时系统不许 App 自己转屏。不退回来的话，竖着的屏会按横屏排：评论没了、弹幕横穿画面
            Task { @MainActor in
                guard Self.lock == mask else { return }
                Self.lock = nil
                self.landscape = false
                DYActionHUD.show(mask == .landscape ? "把手机横过来就能横屏看" : "把手机竖过来就能竖屏看", icon: "rotate.right")
            }
        }
        DYLiveModel.log("DDLIVE_ROTATE mask=\(mask.map { String($0.rawValue) } ?? "system")")
    }

    /// 前台活跃的那个 scene；找不到就退到第一个连接的。
    static var keyScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}

/// 「更多」里的横屏锁：竖屏时点一下转成横屏并锁住；解锁回到跟系统自动横竖屏。记在本机，下次打开照旧。
/// （横屏时导航胶囊收起，锁定入口只在竖屏的「更多」里；横屏锁住时右下角常驻一颗解锁按钮）
/// 直播间自己的横竖屏按钮（DYLiveOrientation.lock）优先；离开直播间交还系统时回到这里的设定。
enum DYOrientationLock: String, CaseIterable, Identifiable {
    case auto, landscape
    static let key = "douyin_orientation_lock_v1"
    static let moreIdentifier = "douyin.quick.orientation"
    var id: String { rawValue }

    nonisolated static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
    }
    /// 不锁时的方向集合：与 Info.plist 一致（iPhone 竖屏 + 左右横屏，iPad 全部）
    nonisolated static var systemDefault: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }
    nonisolated var mask: UIInterfaceOrientationMask? {
        switch self { case .auto: nil; case .landscape: .landscape }
    }
    /// 「更多」里点一下：自动 ⇄ 锁横屏
    var next: Self { self == .auto ? .landscape : .auto }
    /// 提示语（切换后弹出）
    var title: String {
        switch self { case .auto: "已解锁 · 自动横竖屏"; case .landscape: "已锁定横屏" }
    }
    var icon: String {
        switch self { case .auto: "rotate.right"; case .landscape: "lock.rotation" }
    }

    /// 存下并立即转过去，弹一句提示
    @MainActor static func set(_ value: Self) {
        UserDefaults.standard.set(value.rawValue, forKey: key)
        apply()
        DYActionHUD.show(value.title, icon: value.icon)
        DYLiveModel.log("DDORIENT lock=\(value.rawValue)")
    }

    /// 让系统重新询问支持的方向，再按设定请求旋转。直播间锁着方向时由直播间说了算，这里不动。
    @MainActor static func apply() {
        guard DYLiveOrientation.lock == nil, let scene = DYLiveOrientation.keyScene else { return }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        // 解锁时转回手机实际朝向（锁横屏时竖着拿，解锁就该回竖屏，不能停在横屏等下一次转动）
        let target = current.mask ?? physicalMask ?? systemDefault
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            DYLiveModel.log("DDORIENT fail \(error.localizedDescription)")
        }
    }

    /// 手机此刻的物理朝向；平放 / 未知时返回 nil
    @MainActor private static var physicalMask: UIInterfaceOrientationMask? {
        let d = UIDevice.current
        if !d.isGeneratingDeviceOrientationNotifications { d.beginGeneratingDeviceOrientationNotifications() }
        switch d.orientation {
        case .portrait: return .portrait
        case .landscapeLeft: return .landscapeRight   // 设备朝向与界面朝向左右相反
        case .landscapeRight: return .landscapeLeft
        default: return nil
        }
    }
}

/// 直播间画面右侧居中贴边的横屏 / 竖屏切换。
/// 按钮本身不决定位置，由直播页按 video 矩形的右边缘和垂直中点摆放，
/// 这样折叠分屏、横竖屏切换后都跟着画面走，不会和顶部主播栏、底部输入框抢位置。
struct DYLiveLandscapeButton: View {
    let tint: Color
    /// 放进玻璃胶囊时不自带圆底，图标跟同一根里的其他按钮一样大
    var bare = false
    /// 页面实际是不是横的。转屏那一刻 scene 报的还是旧方向，图标会停在上一个状态，知道页面宽高就按宽高算
    var pageLandscape: Bool? = nil

    @StateObject private var orientation = DYLiveOrientation.shared

    /// 界面实际是不是横的：自己把手机横过来时方向锁是空的，但界面已经横了。
    /// 系统旋转不会通知 SwiftUI，所以在 body 求值时读一次——页面几何一变就会重算，
    /// 读数不会一直陈旧。
    private var isLandscape: Bool {
        pageLandscape ?? (orientation.landscape || Self.sceneOrientation?.isLandscape ?? false)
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
                .font(bare ? .title3.weight(.medium) : .dyMediaName).dyMediaTypeLimit()
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(Circle().fill(.black.opacity(bare ? 0 : 0.28)))
                .frame(width: bare ? 44 : 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isLandscape ? "退出横屏" : "横屏观看")
        .accessibilityIdentifier("live.room.landscape")
    }
}
