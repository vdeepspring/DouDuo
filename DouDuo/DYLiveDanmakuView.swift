import SwiftUI
import UIKit
import QuartzCore

/// 直播横屏弹幕层：只播评论文字，不显示昵称、徽章，也不播礼物 / 进场 / 点赞。
///
/// 位置交给 CoreAnimation 做线性动画（GPU 合成，主线程不逐帧参与），
/// SwiftUI 只在有新消息时喂一次数据，刷新连贯、不丢帧。
/// 本视图的 frame 由外层设为「播放画面的上三分之一」，弹幕从画面右边缘外进入，
/// 一直飞到左边缘外，不会越到画面之外。
struct DYLiveDanmakuView: UIViewRepresentable {
    let events: [DYLiveIMEvent]
    let fontSize: CGFloat
    var lanes: Int = 5
    var speed: CGFloat = 88        // pt/s，恒定速度，长屏也不拖慢
    /// 飘屏弹幕：正文前带发言人昵称（「昵称：内容」，昵称用评论列表同款蓝）
    var showsName = false
    /// 右边挨着时间和按钮那一列时渐隐进来，不一刀切断（跟视频弹幕一样）
    var fadesTrailing = false

    func makeUIView(context: Context) -> DYLiveDanmakuUIView { DYLiveDanmakuUIView() }

    func updateUIView(_ v: DYLiveDanmakuUIView, context: Context) {
        v.showsName = showsName
        v.fadesTrailing = fadesTrailing
        v.configure(fontSize: fontSize, lanes: lanes, speed: speed)
        v.feed(events)
    }

    static func dismantleUIView(_ v: DYLiveDanmakuUIView, coordinator: ()) { v.stopAll() }
}

/// 只留几 pt 给文字阴影呼吸，不再画胶囊底色：横屏弹幕就是一行纯文字飞过去。
private final class DYPaddedLabel: UILabel {
    var insets = UIEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
    /// 黑色描边层（只描边不填充）。先画它再画白字，黑边只留在字外沿。
    /// 不用 NSAttributedString 的「描边+填充」一次画法：可变字体的笔画有重叠轮廓，
    /// 那样会把黑线画进白字里面，看起来黑边断断续续、字很怪。
    var outlineText: NSAttributedString?
    override func drawText(in rect: CGRect) {
        let box = rect.inset(by: insets)
        guard let outline = outlineText, let fill = attributedText, let ctx = UIGraphicsGetCurrentContext() else {
            super.drawText(in: box)
            return
        }
        let opts: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        ctx.saveGState()
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        outline.draw(with: box, options: opts, context: nil)
        ctx.restoreGState()
        fill.draw(with: box, options: opts, context: nil)
    }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + insets.left + insets.right,
                      height: s.height + insets.top + insets.bottom)
    }
}

final class DYLiveDanmakuUIView: UIView {
    var showsName = false
    var fadesTrailing = false { didSet { if fadesTrailing != oldValue { setNeedsLayout() } } }
    private let edgeFade = CAGradientLayer()
    private static let fadeWidth: CGFloat = 28
    private var fontSize: CGFloat = 16
    private var laneCount = 5
    private var speed: CGFloat = 88
    private var seen = Set<String>()
    private var laneFreeAt: [CFTimeInterval] = []
    /// 每条轨道上最后一条整条飞出左边的时刻
    private var laneClearAt: [CFTimeInterval] = []
    private var flying: [DYPaddedLabel] = []
    private var lastWidth: CGFloat = 0
    /// 还没排版（宽度是 0）时收到的评论，有了宽度再播
    private var waiting: [DYLiveIMEvent] = []
    /// 轨道都占着、要等这么久以上的就不播了：热门直播间一秒几十条，全排队会越来越跟不上画面
    private static let maxWait: CFTimeInterval = 1.5

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 旋转 / 布局变化导致画面宽度大幅变化：清掉旧弹幕，按新画面重排
        if lastWidth > 0, abs(bounds.width - lastWidth) > 40 { stopAll() }
        lastWidth = bounds.width
        layoutFade()
        if bounds.width > 40, !waiting.isEmpty {
            let held = waiting
            waiting = []
            feed(held)
        }
    }

    private func layoutFade() {
        guard fadesTrailing, bounds.width > Self.fadeWidth * 2 else { layer.mask = nil; return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        edgeFade.startPoint = CGPoint(x: 0, y: 0.5); edgeFade.endPoint = CGPoint(x: 1, y: 0.5)
        edgeFade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        edgeFade.locations = [0, NSNumber(value: 1 - Self.fadeWidth / bounds.width), 1]
        edgeFade.frame = bounds
        if layer.mask == nil { layer.mask = edgeFade }
        CATransaction.commit()
    }

    func configure(fontSize fs: CGFloat, lanes l: Int, speed s: CGFloat) {
        if fs != fontSize {
            fontSize = fs
            stopAll()
        }
        laneCount = max(1, l)
        speed = max(30, s)
        if laneFreeAt.count != laneCount {
            laneFreeAt = [CFTimeInterval](repeating: 0, count: laneCount)
            laneClearAt = laneFreeAt
        }
    }

    func feed(_ events: [DYLiveIMEvent]) {
        guard bounds.width > 40 else { waiting = events; return }
        // 剔除礼物 / 进场 / 点赞等特效，只播纯评论（含表情）
        let fresh = events.filter { ($0.kind == .chat || $0.kind == .emoji) && !$0.text.isEmpty && !seen.contains($0.id) }
        guard !fresh.isEmpty else { return }
        // 首次进入横屏 / 刚打开飘屏：积攒的旧评论全部记成播过，只放最后几条，不一股脑倒出来
        let first = seen.isEmpty
        for e in fresh { seen.insert(e.id) }
        for e in fresh.suffix(first ? 4 : laneCount * 2) { spawn(e) }
        if seen.count > 800 { seen = Set(events.suffix(200).map(\.id)) }
    }

    func stopAll() {
        for v in flying {
            v.layer.removeAllAnimations()
            v.removeFromSuperview()
        }
        flying.removeAll()
        laneFreeAt = [CFTimeInterval](repeating: 0, count: laneCount)
        laneClearAt = laneFreeAt
    }

    private func spawn(_ e: DYLiveIMEvent) {
        let w = bounds.width
        guard w > 40 else { return }

        let text = attributed(e)
        let label = DYPaddedLabel()
        label.numberOfLines = 1
        // 绝不省略号：宽度按整段文字量出来，长的就让它整条飞过去。
        label.lineBreakMode = .byClipping
        label.attributedText = text
        label.outlineText = outlined(text)
        // 纯文字滚动：不画底色、不画圆角、不裁切（裁切会把文字阴影切掉）。
        // 亮画面上的可读性交给 NSShadow，见 attributed(_:)。
        label.backgroundColor = .clear
        label.layer.cornerRadius = 0
        label.layer.masksToBounds = false

        // sizeToFit() 在刚 init、bounds 还是 0 时会被 lineBreakMode 压出省略号，
        // 改成直接用 NSAttributedString 的无上限排版结果定宽，长评论不再变「……」。
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let measured = text.boundingRect(with: unbounded, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let lw = ceil(measured.width) + label.insets.left + label.insets.right
        let lh = ceil(measured.height) + label.insets.top + label.insets.bottom
        let rowH = lh + 8
        // 上三分之一区域可能只放得下 3~4 条，按实际高度裁轨道，避免溢出画面
        let usable = max(1, Int((bounds.height - 6) / max(rowH, 1)))
        let laneMax = min(laneCount, usable) - 1

        let now = CACurrentMediaTime()
        var lane = 0
        var wait: CFTimeInterval = 0
        for i in 0...max(0, laneMax) {
            let w0 = max(0, laneFreeAt[i] - now)
            if i == 0 || w0 < wait { lane = i; wait = w0 }
        }
        guard wait <= Self.maxWait else { return }
        let begin = now + wait
        // 特别长的评论按整条飞，速度不低于「12 秒走完全程」，否则要在屏幕上挂半分钟。
        // 但不能快到追上同一行前面那条：前一条飞出左边之前，这条的头还没到左边。
        var actualSpeed = max(speed, (w + lw) / 12)
        let ahead = laneClearAt[lane] - begin
        if ahead > 0 { actualSpeed = max(speed, min(actualSpeed, w / CGFloat(ahead))) }
        laneFreeAt[lane] = begin + CFTimeInterval((lw + 22) / actualSpeed)

        label.frame = CGRect(x: w, y: 6 + CGFloat(lane) * rowH, width: lw, height: lh)
        addSubview(label)
        flying.append(label)

        let travel = CFTimeInterval((w + lw) / actualSpeed)
        laneClearAt[lane] = begin + travel
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = w + lw / 2          // 右边缘外，整条在画面外
        anim.toValue = -lw / 2 - 4           // 左边缘外，整条完全离屏
        anim.duration = travel
        anim.beginTime = begin
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        label.layer.add(anim, forKey: "fly")

        let until = begin - CACurrentMediaTime() + travel + 0.15
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, until)) { [weak self, weak label] in
            guard let self, let label else { return }
            label.layer.removeAnimation(forKey: "fly")
            label.removeFromSuperview()
            self.flying.removeAll { $0 === label }
        }
    }

    /// 描边层：同一段文字，只描边（正的 strokeWidth = 不填充），表情图保持原样。
    private func outlined(_ text: NSAttributedString) -> NSAttributedString {
        let out = NSMutableAttributedString(attributedString: text)
        let all = NSRange(location: 0, length: out.length)
        out.addAttributes([.strokeColor: UIColor.black, .strokeWidth: 10], range: all)
        return out
    }

    /// 只拼正文：[表情] 用官方表情图，不加昵称/徽章
    private func attributed(_ e: DYLiveIMEvent) -> NSAttributedString {
        let imgs = MainActor.assumeIsolated { DYEmojiStore.shared.images }
        // 正文只填白字；黑描边另画一层，见 DYPaddedLabel.drawText。不画阴影：模糊暗影叠在深色画面上会发灰发脏。
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: UIColor.white,
        ]
        let out = NSMutableAttributedString()
        if showsName, !e.user.isEmpty {
            out.append(NSAttributedString(string: e.user + "：", attributes: attrs.merging(
                [.foregroundColor: UIColor(DYLiveChatOverlay.nameColor)]) { _, new in new }))
        }
        let s = e.text
        var buf = ""
        func flush() {
            guard !buf.isEmpty else { return }
            out.append(NSAttributedString(string: buf, attributes: attrs))
            buf = ""
        }
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "[", let close = s[i...].firstIndex(of: "]"), s.distance(from: i, to: close) <= 14 {
                let name = String(s[i...close])
                if let img = imgs[name] {
                    flush()
                    let att = NSTextAttachment()
                    let scaled = DYEmojiStore.scaled(img, toSide: fontSize + 4)
                    att.image = scaled
                    att.bounds = CGRect(x: 0, y: -3, width: scaled.size.width, height: scaled.size.height)
                    out.append(NSAttributedString(attachment: att))
                    i = s.index(after: close)
                    continue
                }
            }
            buf.append(s[i])
            i = s.index(after: i)
        }
        flush()
        return out
    }
}


/// 直播间飘屏弹幕：位置与视频弹幕一致（避开顶栏，到屏幕上三分之一为止）
enum DYLiveFloatDanmaku {
    static let key = "douduo_live_float_danmaku_v1"
    static func region(size: CGSize, topInset: CGFloat) -> CGRect {
        let top = max(0, topInset) + 100
        let bottom = max(top + 64, size.height / 3)
        return CGRect(x: 0, y: top, width: size.width, height: bottom - top)
    }
}
