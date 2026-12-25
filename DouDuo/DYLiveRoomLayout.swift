// 直播间按钮、双列和键盘的摆放（原来在 DouyinLiveRoom.swift 里）
import SwiftUI
import UIKit
import Combine
import AVFoundation

// MARK: - live-close-placement
enum DYLiveChromePlacement {
    /// 只有完全展开的内屏（regular 且折痕未激活）把关闭按钮放到右下。
    /// 外屏是 compact；半折叠时折痕激活，两者都保持左上。
    static func closeOnBottomTrailing(regularWidth: Bool, foldActive: Bool) -> Bool {
        regularWidth && !foldActive
    }
}
/// 进房后的横滑（官方直播间同款）：右滑一次清屏，清屏后再右滑退出直播间，左滑恢复界面。
enum DYLiveRoomSwipe {
    enum Action: Equatable { case none, clean, leave, restore }
    /// 横向且够长才算（不跟上滑换台抢）
    static let minDistance: CGFloat = 70
    static func isHorizontal(width: CGFloat, height: CGFloat) -> Bool {
        abs(width) > minDistance && abs(width) > abs(height) * 1.2
    }
    static func action(width: CGFloat, clean: Bool) -> Action {
        if width > 0 { return clean ? .leave : .clean }
        return clean ? .restore : .none
    }
}
// MARK: - live-close-placement-end

/// 直播间双击点赞冒出的一颗爱心
struct DYLiveLikeHeart: Identifiable, Equatable {
    let id: UUID
    let x: CGFloat
    let y: CGFloat
    /// 初始歪斜角度（度），让连点的爱心错开
    let tilt: Double
}

struct DYLiveLikeHeartView: View {
    let heart: DYLiveLikeHeart
    let tint: Color
    @State private var shown = false
    var body: some View {
        Image(systemName: "heart.fill")
            .font(.system(size: 64))
            .foregroundStyle(tint)
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
            .rotationEffect(.degrees(heart.tilt))
            .scaleEffect(shown ? 1.0 : 0.3)
            .opacity(shown ? 0 : 1)
            .position(x: heart.x, y: heart.y - (shown ? 90 : 0))
            .onAppear { withAnimation(.easeOut(duration: 0.85)) { shown = true } }
    }
}

// MARK: - live-layout-toggle
enum DYLiveLayoutToggleRole: Equatable {
    case hidden
    case enterImmersive
    case restoreSplit
}

struct DYLiveLayoutTogglePlacement: Equatable {
    var role: DYLiveLayoutToggleRole
    var frame: CGRect
}

enum DYLiveLayoutToggle {
    static let spacing: CGFloat = 12
    static let controlSize = CGSize(width: 72, height: 36)
    static let returnHeight: CGFloat = 40
    static let returnLeading: CGFloat = 18
    static let composerHeight: CGFloat = 44
    static let composerMaxWidth: CGFloat = 420

    /// statusHidden：进直播间后时间 / 信号已隐藏，头部贴到顶上，但不能压进灵动岛 / 刘海的安全区
    /// （外屏右上的摄像头由右边距让开）。safeTop 为 0 时仍保留 16pt 的下限。
    static func returnTopInset(paneMinY: CGFloat, compact: Bool, statusHidden: Bool = false, safeTop: CGFloat = 0) -> CGFloat {
        if paneMinY > 24 { return 12 }
        if statusHidden { return max(16, safeTop + 6) }
        return compact ? 64 : 70
    }

    /// 手动整屏只跟着当时那一种分屏。换成另一种分屏、竖屏或不支持时取消。
    static func manualApplies(active: Bool, anchored: DYLiveAdaptiveLayout, eligible: DYLiveAdaptiveLayout) -> Bool {
        active && anchored == eligible && eligible != .existing
    }

    static func place(
        eligible: DYLiveAdaptiveLayout,
        manual: Bool,
        bounds: CGRect,
        interaction: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        keyboardOverlap: CGFloat,
        entered: Bool
    ) -> DYLiveLayoutTogglePlacement {
        guard eligible == .layoutA || eligible == .layoutB else {
            return DYLiveLayoutTogglePlacement(role: .hidden, frame: .zero)
        }
        if manual {
            return DYLiveLayoutTogglePlacement(
                role: .restoreSplit,
                frame: restoreFrame(bounds: bounds, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing, keyboardOverlap: keyboardOverlap))
        }
        let frame = eligible == .layoutA
            ? layoutAFrame(interaction: interaction, compact: compact, safeTrailing: safeTrailing)
            : layoutBFrame(interaction: interaction, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing, entered: entered)
        return DYLiveLayoutTogglePlacement(role: .enterImmersive, frame: frame)
    }

    private static func trailingInset(compact: Bool, safeTrailing: CGFloat) -> CGFloat {
        max(compact ? 82 : 18, safeTrailing)
    }

    private static func layoutAFrame(interaction: CGRect, compact: Bool, safeTrailing: CGFloat) -> CGRect {
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        return CGRect(
            x: interaction.maxX - trailing - controlSize.width,
            y: interaction.minY + spacing,
            width: controlSize.width,
            height: controlSize.height)
    }

    private static func layoutBFrame(
        interaction: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        entered: Bool
    ) -> CGRect {
        guard entered else {
            return layoutBPreviewFrame(interaction: interaction, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing)
        }
        let top = returnTopInset(paneMinY: interaction.minY, compact: compact)
        return CGRect(
            x: interaction.minX + returnLeading,
            y: interaction.minY + top + returnHeight + spacing,
            width: controlSize.width,
            height: controlSize.height)
    }

    /// 预览还没有进房「返回」。整屏改放右窗格右下，避开进入按钮。
    private static func layoutBPreviewFrame(
        interaction: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat
    ) -> CGRect {
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        let bottom = DYLiveKeyboardLayout.bottomPadding(safeBottom: safeBottom, keyboardOverlap: 0)
        var frame = CGRect(
            x: interaction.maxX - trailing - controlSize.width,
            y: interaction.maxY - bottom - controlSize.height,
            width: controlSize.width,
            height: controlSize.height)
        let entry = previewEntryFrame(interaction: interaction, safeBottom: safeBottom)
        if frame.intersects(entry) {
            frame.origin.y = entry.minY - spacing - controlSize.height
        }
        return frame
    }

    private static func previewEntryFrame(interaction: CGRect, safeBottom: CGFloat) -> CGRect {
        let bottom = max(safeBottom, 12) + 24
        let width = min(168, max(0, interaction.width - 40))
        return CGRect(
            x: interaction.minX + 20,
            y: interaction.maxY - bottom - 44,
            width: width,
            height: 44)
    }

    private static func restoreFrame(
        bounds: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        keyboardOverlap: CGFloat
    ) -> CGRect {
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        let bottom = DYLiveKeyboardLayout.bottomPadding(safeBottom: safeBottom, keyboardOverlap: keyboardOverlap)
        var frame = CGRect(
            x: bounds.maxX - trailing - controlSize.width,
            y: bounds.maxY - bottom - controlSize.height,
            width: controlSize.width,
            height: controlSize.height)
        let composer = composerFrame(bounds: bounds, compact: compact, safeBottom: safeBottom, safeTrailing: safeTrailing, keyboardOverlap: keyboardOverlap)
        if frame.intersects(composer) {
            frame.origin.y = composer.minY - spacing - controlSize.height
        }
        return frame
    }

    private static func composerFrame(
        bounds: CGRect,
        compact: Bool,
        safeBottom: CGFloat,
        safeTrailing: CGFloat,
        keyboardOverlap: CGFloat
    ) -> CGRect {
        let leading = returnLeading
        let trailing = trailingInset(compact: compact, safeTrailing: safeTrailing)
        let bottom = DYLiveKeyboardLayout.bottomPadding(safeBottom: safeBottom, keyboardOverlap: keyboardOverlap)
        let available = max(0, bounds.width - leading - trailing)
        return CGRect(
            x: bounds.minX + leading,
            y: bounds.maxY - bottom - composerHeight,
            width: min(composerMaxWidth, available),
            height: composerHeight)
    }
}
// MARK: - live-layout-toggle-end

// MARK: - live-keyboard-layout
enum DYLiveKeyboardLayout {
    /// 只计算贴住视口底边的键盘。悬浮键盘不顶起分页。
    static func overlap(viewportMinY: CGFloat, viewportMaxY: CGFloat, keyboardMinY: CGFloat, keyboardMaxY: CGFloat) -> CGFloat {
        guard keyboardMaxY >= viewportMaxY - 1 else { return 0 }
        let covered = min(viewportMaxY, keyboardMaxY) - max(viewportMinY, keyboardMinY)
        guard covered > 0 else { return 0 }
        return min(covered, max(0, viewportMaxY - viewportMinY))
    }

    /// 键盘收起时保留原来的底部留白；弹出后评论栏贴在键盘上沿，不再叠加安全区。
    static func bottomPadding(safeBottom: CGFloat, keyboardOverlap: CGFloat) -> CGFloat {
        let resting = max(safeBottom, 12) + 12
        guard keyboardOverlap > 1 else { return resting }
        return keyboardOverlap + 12
    }
}

/// 只在键盘占用期间关掉分页 ScrollView 的自动 inset。收起后恢复系统 inset，避免平时把页面顶进状态栏。
struct DYLivePagingKeyboardLock: UIViewRepresentable {
    var locked: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let locked = locked
        DispatchQueue.main.async { apply(locked, from: uiView) }
    }

    private func apply(_ locked: Bool, from view: UIView) {
        var ancestor = view.superview
        while let current = ancestor {
            if let scroll = current as? UIScrollView {
                let behavior: UIScrollView.ContentInsetAdjustmentBehavior = locked ? .never : .automatic
                if scroll.contentInsetAdjustmentBehavior != behavior {
                    scroll.contentInsetAdjustmentBehavior = behavior
                }
                scroll.automaticallyAdjustsScrollIndicatorInsets = !locked
                return
            }
            ancestor = current.superview
        }
    }
}
// MARK: - live-keyboard-layout-end
