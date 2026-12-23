import SwiftUI

/// 概念模式：交互沿用经典（系统 Tab、左右滑切频道、经典评论/分享面板），只换首页外壳——
/// 顶栏同经典（关注 / 推荐 / 直播 / 搜索）；右缘：上面一列互动按钮（只有图标，没有底板、没有头像），
/// 下面是导航胶囊（浅黑玻璃：信息 / 我的 / 更多）。概念简洁的导航胶囊仍是 推荐 / 直播 / 信息 / 我的 / 更多。
/// 手指按住导航胶囊：胶囊放大，指下那一格弹出放大镜 + 文字，滑动跟手，松手落在哪格就去哪格。
enum DYConceptMetrics {
    /// 概念简洁转发对话框的显示比例：原尺寸的 0.9
    static let forwardBubbleScale: CGFloat = 0.9
    /// 两根胶囊同宽，与简洁模式的按钮胶囊一致
    static let width: CGFloat = 48
    /// 离屏幕右缘、底缘：底边要高过屏幕右下角圆弧，否则胶囊下端被圆角切掉
    static let edge: CGFloat = 6
    static let bottom: CGFloat = 34
    /// 作者头像与按钮胶囊顶端圆弧同心：头像直径 = 胶囊宽 - 2 × 这个边距
    static let avatarInset: CGFloat = 4
    static var avatarDiameter: CGFloat { width - avatarInset * 2 }
    /// 单列侧栏只有三格，放得下苹果要求的 44pt
    static let navItemHeight: CGFloat = 44
    static let navPadding: CGFloat = 4
    static let railSpacing: CGFloat = 2
    /// 「更多」面板每格宽度
    static let moreTile: CGFloat = 70
    /// 对话框尖角伸出的长度，以及尖角中心离面板底边的距离
    static let bubbleTail: CGFloat = 12
    static let bubbleTailBottom: CGFloat = 34
    /// 按钮图标默认为简洁模式的 80%（实际尺寸见 DYConceptRailLayout，按屏幕高度在 95%～60% 之间取）
    static let railGlyphScale: CGFloat = 0.8
    /// 两根胶囊之间的缝
    static let gap: CGFloat = 14
    /// 导航胶囊高度：概念简洁 5 格（推荐/直播/信息/我的/更多）；概念 3 格（信息/我的/更多，频道回到顶栏）
    static func navHeight(items: Int) -> CGFloat { navItemHeight * CGFloat(items) + navPadding * 2 }
    /// 按钮列底边离屏幕底缘：坐在导航胶囊正上方
    static func railBottom(items: Int) -> CGFloat { bottom + navHeight(items: items) + gap }
    /// 概念模式按钮列底边离屏幕底缘：列中心对齐屏幕中心；放不下时坐在导航胶囊（5 格）正上方，绝不压住它
    static func centeredRailBottom(screenHeight h: CGFloat, railHeight: CGFloat, items: Int = 5) -> CGFloat {
        max(railBottom(items: items), (h - railHeight) / 2)
    }
    /// 简介文字、进度条给右侧这一列让出的宽度
    static var trailingReserve: CGFloat { width + edge + 8 }
}

extension EnvironmentValues {
    /// 概念简洁：按钮列的尺寸（外壳按屏幕高度算好传给视频页里画按钮的地方）
    @Entry var dyConceptRailLayout = DYConceptRailLayout.at(0, avatar: false)
}

/// 「更多」面板的一格：isOn 为 nil 是普通动作，非 nil 是开关（开着时用主题色高亮）
struct DYConceptMoreItem: Identifiable {
    let id: String
    let title: String
    let icon: String
    var isOn: Bool? = nil
    /// 点完收起面板（跳页类动作收；开关类留着方便连着调）
    var closes = true
    let action: () -> Void
    /// 自己会弹提示的格子（倍速报档位、屏幕方向报锁定状态），不再补一句「已开启 / 已关闭」
    static let selfAnnouncing: Set<String> = ["douyin.concept.speed", "douyin.quick.speed", DYOrientationLock.moreIdentifier]
}

/// 「更多」面板 + 沉浸退出键。看视频时长按画面中间打开，从右下角展开；直播 / 信息 / 我的从顶上的「···」下面展开
struct DYMorePanel: View {
    /// 当前频道；不在首页时为 nil
    let channel: DYTab?
    var immersive = false
    var onImmersive: () -> Void = {}
    /// 面板里的格子（由首页提供：关注、搜索、沉浸、各开关、设置）
    let items: [DYConceptMoreItem]
    /// 靠屏幕左缘显示（跟着系统竖栏那一侧）
    var onLeft = false
    /// 面板从顶上的「更多」按钮下面展开
    var panelTop = false
    /// 三个标签页各挂一份面板，只有当前页那份响应「打开更多」
    var panelActive = true
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @State private var moreOpen = false

    /// 关注 / 搜索已经在顶上的频道栏里，首页面板不重复
    private var panelItems: [DYConceptMoreItem] {
        items.filter { channel == nil || ($0.id != "douyin.concept.follow" && $0.id != "douyin.concept.search") }
    }

    var body: some View {
        ZStack(alignment: panelTop ? (onLeft ? .topLeading : .topTrailing) : onLeft ? .bottomLeading : .bottomTrailing) {
            if moreOpen {
                // 点面板外任意处收起；轻压暗让面板浮起来
                Color.black.opacity(0.18)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { setMore(false) }
                    .transition(.opacity)
                    .accessibilityHidden(true)
            }
            Group {
                if immersive {
                    DYImmersiveExitButton(tint: theme.media.onMedia.color(for: scheme), action: onImmersive)
                } else {
                    // 让开边上那一列（时间 / 按钮 / 标签栏）
                    morePanelBubble
                        .padding(onLeft ? .leading : .trailing, DYConceptMetrics.width + 4)
                }
            }
            .padding(onLeft ? .leading : .trailing, DYConceptMetrics.edge)
            // 内屏竖拿：信息 / 我的页的「更多」在标题那一行，面板跟着往下；首页面板抬到底部标签栏上面
            .padding(panelTop ? .top : .bottom, panelTop ? (DYSideColumn.shared.barAtBottom && channel == nil ? 136 : 56)
                                                         : DYSideColumn.shared.barAtBottom ? 90 : DYConceptMetrics.bottom)
        }
        .onChange(of: panelActive) { _, on in if !on { moreOpen = false } }
        .onChange(of: immersive) { _, on in if on { moreOpen = false } }
        .onChange(of: DYSideColumn.shared.moreTick) { _, _ in if panelActive, !immersive { setMore(true) } }
        .onChange(of: channel) { _, _ in moreOpen = false }
        .sensoryFeedback(trigger: moreOpen) { _, open in open ? .impact(weight: .medium, intensity: 0.8) : .impact(weight: .light, intensity: 0.5) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.conceptDock")
    }

    private func setMore(_ open: Bool) {
        guard open != moreOpen else { return }
        // 弹出用低阻尼弹簧（会冲过头再回来，像「咚」一下）；收回用短促的缓入，不拖泥带水
        withAnimation(open ? .spring(response: 0.34, dampingFraction: 0.55) : .easeIn(duration: 0.16)) { moreOpen = open }
    }

    /// 展开的「更多」面板（含弹出 / 收回动画）
    @ViewBuilder private var morePanelBubble: some View {
        if moreOpen {
            morePanel
                .padding(.bottom, panelTop ? 0 : DYConceptMetrics.navPadding + DYConceptMetrics.navItemHeight / 2
                         - DYConceptMetrics.bubbleTailBottom)
                // 弹出：从「更多」那格「咚」地蹦出来（过冲回弹）；收回：快速缩回那格
                .transition(.asymmetric(
                    insertion: .scale(scale: 0.1, anchor: panelAnchor).combined(with: .opacity),
                    removal: .scale(scale: 0.3, anchor: panelAnchor).combined(with: .opacity)))
        }
    }

    private var panelAnchor: UnitPoint {
        panelTop ? (onLeft ? .topLeading : .topTrailing) : onLeft ? .bottomLeading : .bottomTrailing
    }

    /// 「更多」玻璃对话框：三列图标格
    private var morePanel: some View {
        let columns = Array(repeating: GridItem(.fixed(DYConceptMetrics.moreTile), spacing: 6), count: 3)
        return VStack(alignment: .trailing, spacing: 10) {
            HStack {
                Text("更多").font(.headline).foregroundStyle(theme.media.onMedia.color(for: scheme))
                Spacer()
                Button { setMore(false) } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                        .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                        .frame(width: 30, height: 30).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起")
                .accessibilityIdentifier("douyin.concept.more.close")
            }
            .padding(.leading, 6)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(panelItems) { item in moreTile(item) }
            }
        }
        .padding(14)
        .frame(width: DYConceptMetrics.moreTile * 3 + 6 * 2 + 28)
        .glassEffect(.regular.tint(Color.black.opacity(0.6)), in: .rect(cornerRadius: 26))
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.concept.morePanel")
    }

    private func moreTile(_ item: DYConceptMoreItem) -> some View {
        let on = item.isOn == true
        let accent = theme.accent.color(for: scheme)
        return Button {
            if item.closes { setMore(false) }
            item.action()
            // 开关类：面板里的高亮不够显眼，再给一句提示（新状态 = 原状态取反）
            if let was = item.isOn, !DYConceptMoreItem.selfAnnouncing.contains(item.id) { DYActionHUD.toggled(item.title, !was) }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: item.icon)
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .foregroundStyle(on ? accent : theme.media.onMedia.color(for: scheme))
                    .frame(width: 46, height: 46)
                    .background(Circle().fill(on ? accent.opacity(0.22) : Color.white.opacity(0.1)))
                Text(item.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(theme.media.onMedia.color(for: scheme).opacity(on ? 1 : 0.85))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(width: DYConceptMetrics.moreTile, height: 74)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: item.isOn)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.isOn.map { $0 ? "开" : "关" } ?? "")
        .accessibilityIdentifier(item.id)
    }
}

/// 漫画对话框：圆角矩形 + 一缘一个弯弯的尖角（尖角指向「更多」那一格）
struct DYSpeechBubble: Shape {
    var radius: CGFloat
    var tail: CGFloat
    /// 尖角中心离底边的距离
    var tailBottom: CGFloat
    /// 尖角在左边（胶囊靠左时面板长在胶囊右侧，尖角朝左指向胶囊）
    var tailOnLeading = false

    func path(in rect: CGRect) -> Path {
        let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width - tail, height: rect.height)
        let r = min(radius, body.height / 2, body.width / 2)
        let cy = min(max(rect.maxY - tailBottom, body.minY + r + 10), body.maxY - r - 10)
        let half: CGFloat = 10
        var p = Path()
        p.move(to: CGPoint(x: body.minX + r, y: body.minY))
        p.addLine(to: CGPoint(x: body.maxX - r, y: body.minY))
        p.addArc(center: CGPoint(x: body.maxX - r, y: body.minY + r), radius: r,
                 startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: body.maxX, y: cy - half))
        // 尖角：上沿微凹、下沿微凸，像手画的对话框
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: cy + 3), control: CGPoint(x: body.maxX + tail * 0.45, y: cy - 2))
        p.addQuadCurve(to: CGPoint(x: body.maxX, y: cy + half), control: CGPoint(x: body.maxX + tail * 0.35, y: cy + half - 1))
        p.addLine(to: CGPoint(x: body.maxX, y: body.maxY - r))
        p.addArc(center: CGPoint(x: body.maxX - r, y: body.maxY - r), radius: r,
                 startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: body.minX + r, y: body.maxY))
        p.addArc(center: CGPoint(x: body.minX + r, y: body.maxY - r), radius: r,
                 startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: body.minX, y: body.minY + r))
        p.addArc(center: CGPoint(x: body.minX + r, y: body.minY + r), radius: r,
                 startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        guard tailOnLeading else { return p }
        // 左右镜像：尖角换到左缘，圆角矩形位置不变
        return p.applying(CGAffineTransform(scaleX: -1, y: 1)
            .concatenating(CGAffineTransform(translationX: rect.width, y: 0)))
    }
}

/// 概念按钮胶囊里的一格：实心图标（简洁模式的 80%）+ 下面的数字
struct DYConceptRailLabel: View {
    let icon: String
    let text: String
    let tint: Color
    var scale: CGFloat = DYConceptMetrics.railGlyphScale
    var number: CGFloat = 10
    /// 宽图标（两个人、眼睛）按点赞心形的宽度收一点，视觉上一样大
    var iconScale: CGFloat = 1
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let k = scale
        VStack(spacing: 1) {
            Group {
                if icon.hasPrefix("dy.") {
                    // 自己画的图标：画板 24 格、四周已留好边，大小统一，不用逐个缩放
                    Image(icon).resizable().scaledToFit().frame(width: 32 * k, height: 32 * k)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: theme.media.actionGlyphSize * k * iconScale, weight: .regular, design: .rounded))
                }
            }
                .foregroundStyle(tint)
                .frame(width: 34 * k, height: 34 * k)
            Text(text).font(.system(size: number, weight: .medium)).monospacedDigit()
                .foregroundStyle(theme.media.onMedia.color(for: scheme))
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(width: DYConceptMetrics.width, height: 50 * k, alignment: .top)
        .contentShape(Rectangle())
    }
}

struct DYConceptRailButton: View {
    let icon: String
    let text: String
    let tint: Color
    let id: String
    let name: String
    var scale: CGFloat = DYConceptMetrics.railGlyphScale
    var number: CGFloat = 10
    var iconScale: CGFloat = 1
    var blocksTap: () -> Bool = { false }
    let action: () -> Void
    var body: some View {
        Button(action: { if !blocksTap() { action() } }) {
            DYConceptRailLabel(icon: icon, text: text, tint: tint, scale: scale, number: number, iconScale: iconScale)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name + "，" + text)
        .accessibilityIdentifier(id)
    }
}

/// 玻璃边彩虹反光进度：很细、很淡的角向彩虹（低饱和，缓慢流转）+ 一层极淡的柔光；
/// 底下一圈几乎看不见的白色描边当玻璃边。从胶囊顶端正中出发，顺时针绕一圈。
final class DYRainbowCapsuleView: UIView {
    private let track = CAShapeLayer()
    private let lineBox = CALayer(), lineGradient = CAGradientLayer(), lineMask = CAShapeLayer()
    private let glowBox = CALayer(), glowGradient = CAGradientLayer(), glowMask = CAShapeLayer()
    private var last: Double = -1
    private var lineWidth: CGFloat = 1.2
    // 仅加粗已播放的彩线，底轨和柔光保持原宽，避免跟深色胶囊的描边混在一起。
    private var progressScale: CGFloat = 1.5

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        backgroundColor = .clear
        track.fillColor = UIColor.clear.cgColor
        track.strokeColor = UIColor.white.withAlphaComponent(0.07).cgColor
        layer.addSublayer(track)
        // 彩虹：饱和但不刺眼，首尾同色让角向渐变接缝看不出来
        let hues: [CGFloat] = [0.0, 0.08, 0.15, 0.33, 0.5, 0.6, 0.75, 0.88, 1.0]
        let colors = hues.map { UIColor(hue: $0.truncatingRemainder(dividingBy: 1), saturation: 0.45, brightness: 1, alpha: 1).cgColor }
        for (box, gradient, mask) in [(glowBox, glowGradient, glowMask), (lineBox, lineGradient, lineMask)] {
            gradient.type = .conic
            gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradient.endPoint = CGPoint(x: 0.5, y: 0)
            gradient.colors = colors
            box.addSublayer(gradient)
            mask.fillColor = UIColor.clear.cgColor
            mask.strokeColor = UIColor.black.cgColor
            mask.lineCap = .round
            mask.strokeStart = 0
            mask.strokeEnd = 0
            box.mask = mask
            layer.addSublayer(box)
        }
        lineBox.opacity = lineOpacity
        glowBox.opacity = glowOpacity
    }
    required init?(coder: NSCoder) { fatalError() }
    private var lineOpacity: Float = 0.42
    private var glowOpacity: Float = 0.12
    private var baseWidth: CGFloat = 1.2

    /// 灵动岛外圈用：更粗、更亮（导航胶囊外圈保持默认的淡反光）
    func setStyle(width: CGFloat, line: Float, glow: Float, track trackAlpha: CGFloat) {
        progressScale = 1
        baseWidth = width; lineWidth = width
        lineOpacity = line; glowOpacity = glow
        lineBox.opacity = line; glowBox.opacity = glow
        track.strokeColor = UIColor.white.withAlphaComponent(trackAlpha).cgColor
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        spin()
    }

    /// 彩虹缓慢转圈：进度头的颜色一直在变，像流光。开了「减弱动态效果」就不转。
    private func spin() {
        guard window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        for g in [lineGradient, glowGradient] where g.animation(forKey: "spin") == nil {
            let a = CABasicAnimation(keyPath: "transform.rotation.z")
            a.fromValue = 0
            a.toValue = 2 * Double.pi
            a.duration = 8
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false
            g.add(a, forKey: "spin")
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let progressWidth = lineWidth * progressScale
        let path = Self.capsulePath(bounds.insetBy(dx: progressWidth / 2, dy: progressWidth / 2))
        // 渐变层做成覆盖整块的正方形，转起来不露角
        let side = hypot(bounds.width, bounds.height) + 24
        let square = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
        track.frame = bounds; track.path = path; track.lineWidth = lineWidth
        for (box, gradient, mask, width) in [(lineBox, lineGradient, lineMask, progressWidth), (glowBox, glowGradient, glowMask, lineWidth * 3.5)] {
            box.frame = bounds
            gradient.frame = square
            mask.frame = bounds
            mask.path = path
            mask.lineWidth = width
        }
        CATransaction.commit()
        spin()
    }

    /// 胶囊：顶端正中出发，顺时针一圈（横着的灵动岛走横胶囊；方形即圆）
    static func capsulePath(_ r: CGRect) -> CGPath {
        let radius = min(r.width, r.height) / 2
        let p = UIBezierPath()
        p.move(to: CGPoint(x: r.midX, y: r.minY))
        if r.width > r.height {
            p.addLine(to: CGPoint(x: r.maxX - radius, y: r.minY))
            p.addArc(withCenter: CGPoint(x: r.maxX - radius, y: r.midY), radius: radius,
                     startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: true)
            p.addLine(to: CGPoint(x: r.minX + radius, y: r.maxY))
            p.addArc(withCenter: CGPoint(x: r.minX + radius, y: r.midY), radius: radius,
                     startAngle: .pi / 2, endAngle: 1.5 * .pi, clockwise: true)
            p.close()
            return p.cgPath
        }
        p.addArc(withCenter: CGPoint(x: r.midX, y: r.minY + radius), radius: radius,
                 startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - radius))
        p.addArc(withCenter: CGPoint(x: r.midX, y: r.maxY - radius), radius: radius,
                 startAngle: 0, endAngle: .pi, clockwise: true)
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + radius))
        p.addArc(withCenter: CGPoint(x: r.midX, y: r.minY + radius), radius: radius,
                 startAngle: .pi, endAngle: 1.5 * .pi, clockwise: true)
        return p.cgPath
    }

    /// 拖动进度时稍粗稍亮，方便看清位置；松手回到淡淡的反光
    func setSeeking(_ on: Bool) {
        let w: CGFloat = on ? max(2.5, baseWidth + 1) : baseWidth
        guard w != lineWidth else { return }
        lineWidth = w
        lineBox.opacity = on ? max(0.9, lineOpacity) : lineOpacity
        glowBox.opacity = on ? max(0.35, glowOpacity) : glowOpacity
        setNeedsLayout()
    }

    func set(_ f: Double) {
        let v = CGFloat(max(0, min(1, f)))
        guard Double(v) != last else { return }
        // 往回跳（换条 / 拖动 / 循环）直接到位；往前走 0.25s 线性补间（跟进度更新间隔一致）
        let back = last >= 0 && Double(v) < last
        last = Double(v)
        CATransaction.begin()
        if back { CATransaction.setDisableActions(true) }
        else { CATransaction.setAnimationDuration(0.25); CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear)) }
        lineMask.strokeEnd = v
        glowMask.strokeEnd = v
        CATransaction.commit()
    }
}

/// 概念模式按钮列（头像 + 点赞 / 评论 / 收藏 / 分享）的尺寸：按「导航胶囊上方到屏幕顶」的空间自动收。
/// 竖屏空间足，用满尺寸（图标为简洁模式的 95%、行距 8）；外屏横放等矮屏先收行距、再一起缩图标和头像，
/// 直到整列塞进导航胶囊上方。不用 scaleEffect 整体缩，点按区域、阴影、数字都按真实尺寸排。
struct DYConceptRailLayout: Equatable {
    /// 图标相对简洁模式的比例
    var glyph: CGFloat
    /// 行与行之间的缝
    var spacing: CGFloat
    /// 头像直径
    var avatar: CGFloat
    /// 数字字号
    var number: CGFloat
    /// 概念简洁不放头像（作者在左下）
    var showsAvatar = true

    /// 满尺寸
    static var full: DYConceptRailLayout {
        DYConceptRailLayout(glyph: 0.95, spacing: 12, avatar: DYConceptMetrics.avatarDiameter, number: 12)
    }
    /// 再小就点不准了：图标 60%（约 16pt 字形、30pt 行高），头像 26pt
    static let minimum = DYConceptRailLayout(glyph: 0.6, spacing: 0, avatar: 26, number: 11)

    /// 一格的高度（图标 + 数字）
    var rowHeight: CGFloat { 50 * glyph }
    /// 头像下沿给关注加号留的位置
    var avatarGap: CGFloat { max(5, 8 * avatar / DYConceptMetrics.avatarDiameter) }
    static var verticalPadding: CGFloat { 12 }
    /// 整列高度（与 conceptRail / conceptColumn 的 VStack 一一对应：[头像 + 加号位 + 缝] + 4 格 + 3 道缝 + 上下边距）
    var height: CGFloat {
        Self.verticalPadding * 2 + rowHeight * 4 + spacing * 3 + (showsAvatar ? avatar + avatarGap + spacing : 0)
    }

    /// 在 t∈[0,1] 之间插值：0 = 满尺寸，1 = 最小。行距收得最快（前半程就收完），图标和头像匀速收
    static func at(_ t: CGFloat, avatar shows: Bool = true) -> DYConceptRailLayout {
        let t = min(1, max(0, t))
        func lerp(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat) -> CGFloat { a + (b - a) * x }
        return DYConceptRailLayout(glyph: lerp(full.glyph, minimum.glyph, t),
                                   spacing: lerp(full.spacing, minimum.spacing, min(1, t * 2)),
                                   avatar: lerp(full.avatar, minimum.avatar, t),
                                   number: lerp(full.number, minimum.number, t).rounded(),
                                   showsAvatar: shows)
    }

    /// 给定可用高度，取放得下的最大尺寸（二分找 t）
    static func fitting(_ room: CGFloat, avatar shows: Bool = true) -> DYConceptRailLayout {
        if at(0, avatar: shows).height <= room { return at(0, avatar: shows) }
        if at(1, avatar: shows).height >= room { return at(1, avatar: shows) }
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<16 {
            let mid = (lo + hi) / 2
            if at(mid, avatar: shows).height <= room { hi = mid } else { lo = mid }
        }
        return at(hi, avatar: shows)
    }

    /// 屏幕高 h：导航胶囊（5 格）上方到屏幕顶（留 12pt）的空间
    static func forScreen(height h: CGFloat, avatar shows: Bool = true, items: Int = 5) -> DYConceptRailLayout {
        guard h > 0 else { return at(0, avatar: shows) }
        return fitting(h - DYConceptMetrics.railBottom(items: items) - 12, avatar: shows)
    }
}


/// 概念简洁：从转发键弹出的漫画对话框（直播间用）。样式、比例和视频的转发对话框一致：尖角指着转发键，点外面或再点转发键收回
struct DYConceptShareBubble: View {
    let anchor: CGRect
    let title: String
    let url: URL
    let text: String
    let onClose: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        GeometryReader { geo in
            let g = geo.frame(in: .global)
            let a = anchor.offsetBy(dx: -g.minX, dy: -g.minY)
            let tail = DYConceptMetrics.bubbleTail
            let tailBottom = DYConceptMetrics.bubbleTailBottom
            let onLeft = a.midX < geo.size.width / 2
            ZStack(alignment: onLeft ? .bottomLeading : .bottomTrailing) {
                Color.black.opacity(0.18)
                    .contentShape(Rectangle())
                    .onTapGesture { DYLiveModel.log("DDFORWARD live bubble close src=outside"); onClose() }
                    .accessibilityHidden(true)
                panel
                    .padding(onLeft ? .leading : .trailing, tail)
                    .glassEffect(.regular.tint(Color.black.opacity(0.6)),
                                 in: DYSpeechBubble(radius: 26, tail: tail, tailBottom: tailBottom, tailOnLeading: onLeft))
                    .environment(\.colorScheme, .dark)
                    .scaleEffect(DYConceptMetrics.forwardBubbleScale, anchor: UnitPoint(x: onLeft ? 0 : 1, y: 1))
                    .padding(onLeft ? .leading : .trailing, max(0, (onLeft ? a.maxX : geo.size.width - a.minX) + 2))
                    .padding(.bottom, max(8, geo.size.height - (a.midY + tailBottom)))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .accessibilityIdentifier("douyin.feed.live.shareBubble")
    }

    private var panel: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        return VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline).foregroundStyle(fg)
            HStack(spacing: 18) {
                Button {
                    UIPasteboard.general.string = text + " " + url.absoluteString
                    DYActionHUD.show("已复制直播间链接", icon: "link")
                    onClose()
                } label: { tile("link", "复制链接", fg) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.feed.live.share.copy")
                ShareLink(item: url, subject: Text(title), message: Text(text)) { tile("square.and.arrow.up", "其他分享", fg) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("douyin.feed.live.share.other")
            }
        }
        .padding(20)
        .fixedSize()
    }

    private func tile(_ icon: String, _ label: String, _ fg: Color) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundStyle(fg)
                .frame(width: 52, height: 52).glassEffect(.clear, in: .circle)
            Text(label).font(.caption).foregroundStyle(fg.opacity(0.9))
        }
    }
}


extension View {
    /// 右侧按钮列的底：跟系统标签栏同一种玻璃
    func ddConceptRailBackground() -> some View { modifier(DYSideColumnGlass()) }
}

/// 右缘胶囊与系统状态列（时间/电池）同一中线，和简洁/极简的按钮列同一套算法：
/// 列中线离窗口右缘 = 右侧安全区宽度 / 2 + 光学偏移。概念的两根胶囊本身贴窗口右缘
/// （中线离右缘 edge + 胶囊宽 / 2），差多少就往左挪多少。没有右侧状态列时不动。
struct DYStatusColumnAlign: ViewModifier {
    let enabled: Bool
    let tag: String
    /// 系统竖栏在左边（外屏横放）：两根胶囊对齐左侧那一列
    var onLeft = false
    @Environment(\.appTheme) private var theme
    @State private var lastProbe = ""

    func body(content: Content) -> some View {
        let column = onLeft ? DYDuoMetrics.windowLeftInset : DYDuoMetrics.windowRightInset
        // 内屏竖拿没有系统竖栏可对：按钮列在圆角屏的右下角，离边多让 4，不贴着弧
        let corner: CGFloat = enabled && DYSideColumn.shared.barAtBottom ? 4 : 0
        let shift = max(corner, Self.shift(enabled: enabled, column: column, optical: theme.media.expandedRailOpticalInset))
        return content
            .padding(onLeft ? .leading : .trailing, shift)
            .onAppear { log(column, shift) }
            .onChange(of: shift) { _, v in log(column, v) }
    }

    static func shift(enabled: Bool, column: CGFloat, optical: CGFloat) -> CGFloat {
        guard enabled, column > 20 else { return 0 }
        let target = column / 2 + optical
        let current = DYConceptMetrics.edge + DYConceptMetrics.width / 2
        return min(max(0, target - current), 120)
    }

    private func log(_ column: CGFloat, _ shift: CGFloat) {
        let probe = "\(tag) on=\(enabled) column=\(Int(column)) shift=\(Int(shift))"
        guard probe != lastProbe else { return }
        lastProbe = probe
        DYLiveModel.log("DDRAILALIGN " + probe)
    }
}
