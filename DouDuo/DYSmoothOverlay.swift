import AVFoundation
import UIKit

/// 叠在播放画面上的补帧 / 超分层，外加左侧那块调试用的状态字。没在补的时候整层藏起来，看到的就是原画
final class DYSmoothOverlay: UIView {
    private final class Screen: UIView {
        override static var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }
    private let engine: DYSmoothEngine
    private weak var source: AVPlayerLayer?
    private let screen = Screen()
    private let label = UILabel()
    private var timer: Timer?
    private var running = false
    private var background = false
    private var heldUntil = 0.0
    private var observers: [NSObjectProtocol] = []

    init(engine: DYSmoothEngine, source: AVPlayerLayer) {
        self.engine = engine; self.source = source
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        screen.backgroundColor = .clear
        screen.isHidden = true
        addSubview(screen)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.numberOfLines = 0
        label.textAlignment = .center
        label.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        label.layer.cornerRadius = 10
        label.layer.masksToBounds = true
        label.isHidden = true
        addSubview(label)
        engine.onVisible = { [weak self] _ in self?.refresh() }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.background = true; self?.sync() }
            },
            nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.background = false; self?.sync() }
            },
        ]
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate(); observers.forEach(NotificationCenter.default.removeObserver) }

    override func layoutSubviews() {
        super.layoutSubviews()
        screen.frame = bounds
        placeLabel()
    }
    override func didMoveToWindow() { super.didMoveToWindow(); sync() }

    func setRunning(_ on: Bool) {
        guard running != on else { return }
        running = on
        sync()
    }

    /// 画面大小正在变（转屏、开合、铺满切换）：两层的过渡对不齐，先露原画，变完再盖回来
    func hold() {
        heldUntil = CACurrentMediaTime() + 0.5
        refresh()
    }

    private func sync() {
        let on = running && !background && window != nil
        if on, timer == nil {
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.beat() } }
            RunLoop.main.add(t, forMode: .common)
            timer = t
            beat()
        } else if !on, timer != nil {
            timer?.invalidate(); timer = nil
            engine.stop()
            refresh()
            label.isHidden = true
        }
    }

    private func beat() {
        engine.run(source?.player?.currentItem, renderer: screen.display.sampleBufferRenderer) { screen.display.controlTimebase = $0 }
        refresh()
        guard DYSmoothMotion.showsHUD, DYSmoothMotion.enabled else { label.isHidden = true; return }
        guard engine.attached(source?.player?.currentItem) else {
            label.text = "下一条视频开始生效"
            label.isHidden = false; placeLabel(); return
        }
        engine.snapshot { [weak self] s in
            guard let self, self.timer != nil else { return }
            let doing = [s.mixing ? "补帧" : nil, s.scaling ? "超分" : nil].compactMap { $0 }.joined(separator: " + ")
            var t = s.paused ? "已暂停" + (doing.isEmpty ? "" : "，停在\(doing)画面") : s.running ? "\(doing.isEmpty ? "原画" : doing + "中") \(s.fps) 帧/秒\n原片 \(s.text)" : "放原画\n\(s.text)"
            if s.running, !s.paused {
                for note in s.notes { t += "\n" + note }
                t += String(format: "\n每帧 %.0f 毫秒，最慢 %.0f，限 %.0f\n没赶上 %d 次", s.averageMs, s.worstMs, s.budgetMs, s.late)
                if s.delayMs > 0 { t += "\n画面晚 \(s.delayMs) 毫秒" }
                t += "\n发热 " + ["正常", "微热", "偏热", "过热"][min(3, ProcessInfo.processInfo.thermalState.rawValue)]
            }
            self.label.text = t
            self.label.isHidden = false
            self.placeLabel()
        }
    }

    private func refresh() {
        if let g = source?.videoGravity, screen.display.videoGravity != g { screen.display.videoGravity = g }
        let show = engine.visible && timer != nil && CACurrentMediaTime() >= heldUntil
        if screen.isHidden == show { screen.isHidden = !show }
    }

    private func placeLabel() {
        let s = label.sizeThatFits(CGSize(width: 220, height: 200))
        // 铺满时画面比屏幕宽，按屏幕左边放，不然被裁掉
        // 两侧留边有渐变遮罩，放进去看不见，所以不超出画面本身
        let left = max(window.map { max(0, convert($0.bounds, from: $0).minX) } ?? 0, source?.videoRect.minX ?? 0)
        label.frame = CGRect(x: left + 16, y: (bounds.height - s.height - 12) / 2, width: s.width + 20, height: s.height + 12)
    }
}
