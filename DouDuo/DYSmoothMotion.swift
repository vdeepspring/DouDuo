import AVFoundation
import CoreMedia
import QuartzCore
import VideoToolbox

/// 补帧：两帧之间用系统的低延迟补帧模型算一帧，30 帧的视频看起来接近 60 帧（实验功能，默认关）。
///
/// 超分（DYVideoUpscale）走同一条链路：两个开关互不影响，都开就又补又放大。
/// 播放器照常播、声音完全不动。这里提前一点把后面的帧取出来，补好后放进叠在播放画面上的 AVSampleBufferDisplayLayer，
/// 它的时钟挂在播放器的时钟上，暂停、变速、卡顿都跟着走。任何一步不行就把这层藏起来，底下就是原画。
enum DYSmoothMotion {
    static let key = "douduo_smooth_motion_v1"
    static let hudKey = "douduo_smooth_hud_v1"
    static var mixEnabled: Bool { UserDefaults.standard.bool(forKey: key) && DYFrameMixer.supported }
    /// 补帧和超分任何一个开着，就要取帧、叠层
    static var enabled: Bool { mixEnabled || DYVideoUpscale.enabled }
    static var showsHUD: Bool { UserDefaults.standard.bool(forKey: hudKey) }

    /// 只补 20–34 帧的：更低的多半是定格 / 幻灯片，48 以上本来就顺
    static func shouldMix(gap: Double, rate: Double) -> Bool {
        rate > 0.9 && rate <= 1.3 && gap >= 1.0 / 34 && gap <= 1.0 / 20
    }

    /// 模型最大只收 1080p。2K / 4K 缩小了补会变糊，保清晰，补帧和超分都不做（1924×1080 这种略大一点的照补）
    static func tooSharp(width: Int, height: Int) -> Bool { min(width, height) > 1200 || max(width, height) > 2200 }

    /// 亮度抽样的平均差（0–255）。转场那一对帧不补，否则两个镜头会揉在一起
    static func isCut(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return true }
        var sum = 0
        for i in a.indices { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count) > 28
    }

    /// 模型收的尺寸：正好 1080p，或者 190 万像素以内的任意尺寸（1920×1076 这种两头不靠的会直接报错）。
    /// 超了就等比缩到放得下，宽高取偶数
    static func fit(width: Int, height: Int, maxSide: Int, maxPixels: Int) -> (Int, Int) {
        let full = max(width, height) * 1080 == min(width, height) * 1920 && maxPixels >= 1920 * 1080 && maxSide >= 1920
        let maxPixels = full ? maxPixels : min(maxPixels, 1_850_000)
        let k = min(1, Double(maxSide) / Double(max(width, height)), (Double(maxPixels) / Double(width * height)).squareRoot())
        return k >= 1 ? (width & ~1, height & ~1) : (Int(Double(width) * k) & ~1, Int(Double(height) * k) & ~1)
    }
}

/// 一对相邻帧 → 正中间那一帧。同一时间只算一对
final class DYFrameMixer: @unchecked Sendable {
    let width: Int, height: Int
    private let sourcePool: CVPixelBufferPool
    private let resultPool: CVPixelBufferPool
    private var transfer: VTPixelTransferSession?

    #if targetEnvironment(simulator)
    // 模拟器没有补帧模型。调试时用上一帧顶替中间帧，只为验证取帧、对时、叠层和开关这条链路
    static var supported: Bool { ProcessInfo.processInfo.environment["DOUDUO_SMOOTH_FAKE"] != nil }
    static let maxSide = 1920, maxPixels = 1920 * 1080
    #else
    static let supported = VTLowLatencyFrameInterpolationConfiguration.isSupported
    static let maxSide = limits.0, maxPixels = limits.1
    private static let limits: (Int, Int) = {
        if let side = VTLowLatencyFrameInterpolationConfiguration.maximumDimension(forSpatialScaleFactor: 1),
           let pixels = VTLowLatencyFrameInterpolationConfiguration.maximumPixelCount(forSpatialScaleFactor: 1), side > 0, pixels > 0 {
            // 再大手机也算不过来，屏幕也看不出差别
            return (min(side, 1920), min(pixels, 1920 * 1080))
        }
        return (1920, 1920 * 1080)
    }()
    private let processor = VTFrameProcessor()
    #endif

    /// 要加载模型，可能要几百毫秒，别在主线程建
    init?(width: Int, height: Int) {
        self.width = width; self.height = height
        var format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        #if targetEnvironment(simulator)
        let source: [String: Any] = [:], result: [String: Any] = [:]
        #else
        guard let config = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1),
              let first = config.supportedPixelFormats.first else { return nil }
        if !config.supportedPixelFormats.contains(format) { format = first }
        let source = config.sourcePixelBufferAttributes, result = config.destinationPixelBufferAttributes
        #endif
        func pool(_ base: [String: Any]) -> CVPixelBufferPool? {
            var a = base
            a[kCVPixelBufferPixelFormatTypeKey as String] = format
            a[kCVPixelBufferWidthKey as String] = width
            a[kCVPixelBufferHeightKey as String] = height
            if a[kCVPixelBufferIOSurfacePropertiesKey as String] == nil { a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]() }
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &p)
            return p
        }
        guard let s = pool(source), let r = pool(result) else { return nil }
        sourcePool = s; resultPool = r
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        guard transfer != nil else { return nil }
        #if !targetEnvironment(simulator)
        do { try processor.startSession(configuration: config) } catch { return nil }
        #endif
    }

    deinit {
        #if !targetEnvironment(simulator)
        processor.endSession()
        #endif
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    }

    /// 转成模型要的格式和尺寸（硬件做，不占多少时间）
    func prepare(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        guard let transfer, CVPixelBufferPoolCreatePixelBuffer(nil, sourcePool, &out) == kCVReturnSuccess, let out,
              VTPixelTransferSessionTransferImage(transfer, from: pb, to: out) == noErr else { return nil }
        CVBufferPropagateAttachments(pb, out)
        return out
    }

    func mix(_ a: CVPixelBuffer, _ ta: CMTime, _ b: CVPixelBuffer, _ tb: CMTime, done: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        #if targetEnvironment(simulator)
        done(a)
        #else
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, resultPool, &out)
        guard let out, let fa = VTFrameProcessorFrame(buffer: a, presentationTimeStamp: ta),
              let fb = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: tb),
              let fo = VTFrameProcessorFrame(buffer: out, presentationTimeStamp: CMTimeMultiplyByRatio(ta + tb, multiplier: 1, divisor: 2)),
              let job = VTLowLatencyFrameInterpolationParameters(sourceFrame: fb, previousFrame: fa, interpolationPhase: [0.5], destinationFrames: [fo])
        else { done(nil); return }
        processor.process(parameters: job) { _, error in
            guard error == nil else { done(nil); return }
            CVBufferPropagateAttachments(b, out)   // 颜色标记不带过去，补的帧会偏色
            Self.patchEdges(out, from: b)
            done(out)
        }
        #endif
    }

    /// 1080 不是 16 的倍数，模型补出来的最后两行（竖屏是最后两列）是坏的，会闪一条绿线：拿真实帧的边盖回去
    static func patchEdges(_ out: CVPixelBuffer, from src: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []); CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferGetPlaneCount(out) == 2, CVPixelBufferGetPlaneCount(src) == 2 else { return }
        for plane in 0..<2 {
            guard let d = CVPixelBufferGetBaseAddressOfPlane(out, plane), let s = CVPixelBufferGetBaseAddressOfPlane(src, plane) else { continue }
            let dr = CVPixelBufferGetBytesPerRowOfPlane(out, plane), sr = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
            let h = CVPixelBufferGetHeightOfPlane(out, plane)
            let bytes = CVPixelBufferGetWidthOfPlane(out, plane) * (plane + 1)   // 色度两个分量交错放
            let rows = plane == 0 ? 4 : 2
            guard h > rows, bytes > 4 else { continue }
            for y in 0..<(h - rows) { memcpy(d + y * dr + bytes - 4, s + y * sr + bytes - 4, 4) }
            for y in (h - rows)..<h { memcpy(d + y * dr, s + y * sr, bytes) }
        }
    }

    /// 24×24 的亮度抽样
    static func luma(_ pb: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) == 2, let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return [] }
        let p = base.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), n = 24
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        var out = [UInt8](); out.reserveCapacity(n * n)
        for y in 0..<n { for x in 0..<n { out.append(p[(y * 2 + 1) * h / (n * 2) * row + (x * 2 + 1) * w / (n * 2)]) } }
        return out
    }
}

/// 每个播放页一个。取帧和补帧都在自己的队列，主线程只管显示与否
final class DYSmoothEngine: @unchecked Sendable {
    struct Status: Equatable {
        var text = "等待画面"
        /// 开了却没做的那一项，说明原因
        var notes: [String] = []
        var running = false, mixing = false, scaling = false, paused = false
        var budgetMs = 0.0
        var fps = 0
        var averageMs = 0.0
        var worstMs = 0.0
        var late = 0
        var delayMs = 0
    }

    struct Options: Equatable {
        var mix = false, scale = false, fast = false
        static var current: Options { Options(mix: DYSmoothMotion.mixEnabled, scale: DYVideoUpscale.enabled, fast: DYVideoUpscale.includesFast) }
    }
    /// 一帧新画面要做的事：中间帧（可能没有）和它自己，都做完才一起显示。只在 queue 上读写
    private final class Job: @unchecked Sendable {
        var mid: CVPixelBuffer?, next: CVPixelBuffer
        let middle: CMTime?, time: CMTime, started = CACurrentMediaTime()
        var pending = 0, worked = true
        init(next: CVPixelBuffer, time: CMTime, middle: CMTime?) { self.next = next; self.time = time; self.middle = middle }
    }

    private struct Frame { let raw: CVPixelBuffer; let ready: CVPixelBuffer; let time: CMTime; let luma: [UInt8] }

    /// 同一时间只有当前页在补，建一次模型要几百毫秒，按尺寸留着给下一条用
    private static let queue = DispatchQueue(label: "douduo.smooth", qos: .userInteractive)
    private static let loader = DispatchQueue(label: "douduo.smooth.load", qos: .userInitiated)
    private static var spare: DYFrameMixer?
    private static var spareScaler: DYFrameUpscaler?
    private var queue: DispatchQueue { Self.queue }

    // 主线程
    @MainActor private var outputs = NSMapTable<AVPlayerItem, AVPlayerItemVideoOutput>.weakToStrongObjects()
    @MainActor private weak var boundItem: AVPlayerItem?
    @MainActor private var boundOn = false
    @MainActor private var boundOptions = Options()
    /// 该不该把补帧层亮出来
    @MainActor var onVisible: ((Bool) -> Void)?
    @MainActor private(set) var visible = false

    // 下面只在 queue 上读写
    private var output: AVPlayerItemVideoOutput?
    private var clock: CMTimebase?
    private var layerClock: CMTimebase?
    private var renderer: AVSampleBufferVideoRenderer?
    private var timer: DispatchSourceTimer?
    private var mixer: DYFrameMixer?
    private var scaler: DYFrameUpscaler?
    private var loading = false, loadingScaler = false
    private var options = Options()
    private var nominal = 0.0
    private var highRate = false
    private var hdr = false
    private var mixBroken: String?, scaleBroken: String?
    private var last: Frame?
    /// 正在做的帧，按先后显示。最多两帧搭着做：上一帧的中间画面在放大，下一帧就能先准备
    private var jobs: [Job] = []
    private var mixingNow = false
    private var busy: Bool { mixingNow || jobs.count >= 2 }
    private var lastDone = 0.0
    private var generation = 0
    private var lastNow = -1.0
    private var emptySince = 0.0
    private var queued = 0
    private var shown = false
    /// 算不及时就整体往后挪一点（画面比声音晚，最多 80ms，耳朵分辨不出）
    private var delay = 0.0
    private var refused: String?
    private var costs: [Double] = []
    private var late = 0, recentLate = 0, recentTotal = 0
    private var presented: [Double] = []
    private var status = Status()

    // MARK: 主线程入口

    /// 必须在播放器还停着时挂：起播中加输出会让播放管线重建，画面和声音一起顿一下
    @MainActor func attach(_ item: AVPlayerItem?) {
        guard let item, DYSmoothMotion.enabled, outputs.object(forKey: item) == nil else { return }
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        item.add(out)
        outputs.setObject(out, forKey: item)
    }

    @MainActor func attached(_ item: AVPlayerItem?) -> Bool { item.map { outputs.object(forKey: $0) != nil } ?? false }

    @MainActor func detach() {
        for case let item as AVPlayerItem in outputs.keyEnumerator().allObjects {
            if let out = outputs.object(forKey: item) { item.remove(out) }
        }
        outputs.removeAllObjects()
        stop()
    }

    @MainActor func stop() {
        boundItem = nil; boundOn = false
        setVisible(false)
        queue.async { [self] in halt() }
    }

    /// 当前页在播时反复调也没关系；换了 item 或刚就绪才真的重来
    @MainActor func run(_ item: AVPlayerItem?, renderer: AVSampleBufferVideoRenderer, bind: (CMTimebase) -> Void) {
        guard let item, let out = outputs.object(forKey: item), item.status == .readyToPlay, let clock = item.timebase else {
            if boundOn { stop() }
            return
        }
        let wanted = Options.current
        if boundOn, boundItem === item {
            guard boundOptions != wanted else { return }
            // 播着的时候拨开关：当前这条马上按新的来，方便对比
            boundOptions = wanted
            queue.async { [self] in
                reset(); clearStats()
                refused = hdr ? "HDR 视频不处理" : nil
                options = wanted
            }
            return
        }
        boundItem = item; boundOn = true; boundOptions = wanted
        setVisible(false)
        var mine: CMTimebase?
        CMTimebaseCreateWithSourceTimebase(allocator: nil, sourceTimebase: clock, timebaseOut: &mine)
        guard let mine else { return }
        CMTimebaseSetTime(mine, time: CMTimebaseGetTime(clock)); CMTimebaseSetRate(mine, rate: 1)
        bind(mine)
        let hdr = Self.isHDR(item), nominal = Self.frameRate(item)
        queue.async { [self] in
            halt()
            options = wanted; self.hdr = hdr; self.nominal = nominal; highRate = nominal >= 40
            refused = hdr ? "HDR 视频不处理" : nil
            sourceGap = nominal > 1 ? 1 / nominal : 1.0 / 30
            output = out; self.clock = clock; layerClock = mine; self.renderer = renderer
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            let t = DispatchSource.makeTimerSource(queue: Self.queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(6), leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    func snapshot(_ done: @escaping @MainActor (Status) -> Void) {
        queue.async { [self] in
            var s = status
            s.averageMs = costs.isEmpty ? 0 : costs.reduce(0, +) / Double(costs.count)
            s.worstMs = costs.max() ?? 0
            s.late = late; s.delayMs = Int(delay * 1000)
            let now = CACurrentMediaTime()
            presented.removeAll { $0 < now - 1 }
            s.fps = presented.count
            DispatchQueue.main.async { done(s) }
        }
    }

    @MainActor private func setVisible(_ on: Bool) {
        guard visible != on else { return }
        visible = on
        onVisible?(on)
    }

    @MainActor private static func isHDR(_ item: AVPlayerItem) -> Bool {
        item.tracks.contains { t in
            guard let track = t.assetTrack, track.mediaType == .video else { return false }
            return track.hasMediaCharacteristic(.containsHDRVideo)
        }
    }

    @MainActor private static func frameRate(_ item: AVPlayerItem) -> Double {
        for t in item.tracks { if let track = t.assetTrack, track.mediaType == .video { return Double(track.nominalFrameRate) } }
        return 0
    }

    // MARK: 后台队列

    private func halt() {
        timer?.cancel(); timer = nil
        output = nil; clock = nil; layerClock = nil; refused = nil
        reset()
        renderer?.flush(removingDisplayedImage: true, completionHandler: nil)
        renderer = nil
        if let mixer { Self.spare = mixer }
        mixer = nil
        if let scaler { Self.spareScaler = scaler }
        scaler = nil
        lastNow = -1; presented = []; highRate = false; nominal = 0
        clearStats()
    }
    private func clearStats() {
        costs = []; mixFailures = 0; scaleFailures = 0; late = 0; recentLate = 0; recentTotal = 0; delay = 0
        mixBroken = nil; scaleBroken = nil
        status = Status()
    }

    private var mixing: Bool { options.mix && !highRate && mixBroken == nil }
    private var scaling: Bool { options.scale && (!highRate || options.fast) && scaleBroken == nil }
    /// 开了但这条没做的，逐项说原因
    private var notes: [String] {
        var out: [String] = []
        let fps = Int((nominal >= 40 ? nominal : 1 / max(gap ?? sourceGap, 0.001)).rounded())
        if options.mix, !mixing { out.append(mixBroken ?? "没补帧：原片已有 \(fps) 帧") }
        if options.scale, !scaling { out.append(scaleBroken ?? "没超分：原片 \(fps) 帧，高帧率超分没开") }
        if scaling, scaler == nil { out.append("载入超分模型") }
        return out
    }

    /// 进度跳了 / 暂停 / 不该补了：清掉排队的帧，露出底下的原画
    private func reset() {
        generation += 1
        last = nil; jobs = []; mixingNow = false; queued = 0; emptySince = 0
        if shown {
            shown = false
            let g = generation
            DispatchQueue.main.async { [weak self] in self?.hide(g) }
        }
        renderer?.flush()
    }
    @MainActor private func hide(_ g: Int) { setVisible(false) }

    private func refuse(_ text: String) {
        status.text = text; status.running = false; status.mixing = false; status.scaling = false; status.notes = []
        if last != nil || shown || queued > 0 { reset() }
    }

    private func tick() {
        guard let clock, let output else { return }
        let now = CMTimebaseGetTime(clock).seconds, rate = CMTimebaseGetRate(clock)
        guard now.isFinite else { return }
        defer { lastNow = now }
        if let refused { refuse(refused); return }
        guard mixing || scaling else { refuse(notes.isEmpty ? "已关闭" : notes.joined(separator: "\n")); return }
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { refuse("低电量模式，已停"); return }
        if info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { refuse("手机发热，已停"); return }
        guard rate > 0 else {
            // 暂停：停在当前画面；暂停着拖进度就露出原画
            if abs(now - lastNow) > 0.05 { refuse("暂停") } else { status.paused = true }
            return
        }
        status.paused = false
        guard rate <= 1.3 else { refuse("倍速播放，放原画"); return }
        if lastNow >= 0, now < lastNow - 0.005 || now > lastNow + 0.25 { reset() }
        guard !busy else { return }

        // 一帧一帧往后取：最多提前 0.15 秒，系统手上有多少拿多少
        let at = max(now, last.map { $0.time.seconds + (gap ?? sourceGap) + 0.002 } ?? now)
        guard at <= now + 0.15 else { return }
        var t = CMTime(seconds: at, preferredTimescale: 90000)
        // 刚开始先跳到前面一点，手上有余量，后面才不会一直追着播放跑
        let ahead = CMTime(seconds: now + 0.12, preferredTimescale: 90000)
        if last == nil, output.hasNewPixelBuffer(forItemTime: ahead) { t = ahead }
        guard output.hasNewPixelBuffer(forItemTime: t) else { return }
        var due = CMTime.invalid
        guard let raw = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: &due) else { return }
        if !due.isValid { due = t }
        take(raw, due, now: now, rate: rate)
    }

    /// 最近几帧的间隔里最小的那个，当作片源的帧间隔
    private var gap: Double? { gaps.min() }
    private var gaps: [Double] = []
    private var sourceGap = 1.0 / 30
    private var mixFailures = 0, scaleFailures = 0

    private func take(_ raw: CVPixelBuffer, _ time: CMTime, now: Double, rate: Double) {
        let rw = CVPixelBufferGetWidth(raw), rh = CVPixelBufferGetHeight(raw)
        if DYSmoothMotion.tooSharp(width: rw, height: rh) { refused = "原片 \(rw)×\(rh)，保清晰不处理"; return }
        let mixing = mixing
        var w = rw, h = rh, shown = raw, ready = raw, luma: [UInt8] = []
        if mixing {
            (w, h) = DYSmoothMotion.fit(width: rw, height: rh, maxSide: DYFrameMixer.maxSide, maxPixels: DYFrameMixer.maxPixels)
            guard w >= 64, h >= 64 else { mixBroken = "没补帧：尺寸不支持"; return }
            guard let mixer, mixer.width == w, mixer.height == h else { load(w, h); return }
            guard let r = mixer.prepare(raw) else { mixBroken = "没补帧：取帧失败"; return }
            ready = r; luma = DYFrameMixer.luma(r)
            if w != rw || h != rh { shown = r }
        }
        var big: DYFrameUpscaler?
        if scaling {
            if let scaler, scaler.fits(width: w, height: h) { big = scaler } else {
                loadScaler(w, h)
                if !mixing { return }   // 只开超分时没有别的可显示，等模型好了再盖上去
            }
        }
        let frame = Frame(raw: shown, ready: ready, time: time, luma: luma)
        guard let prev = last else { last = frame; gaps = []; show(frame.raw, time); return }
        let d = (time - prev.time).seconds
        guard d > 0.001 else { return }
        last = frame
        gaps.append(d); if gaps.count > 12 { gaps.removeFirst() }
        if !highRate, gaps.count >= 8, let g = gap, g < 1.0 / 40 { highRate = true; return }
        status.running = true
        status.mixing = mixing; status.scaling = big != nil
        status.budgetMs = (gap ?? d) / rate * 1000
        status.text = "\(Int((1 / max(gap ?? d, 0.001)).rounded())) 帧 · \(rw)×\(rh)" + (big.map { "\n超分到 \($0.plan.outWidth)×\($0.plan.outHeight)" } ?? "")
        status.notes = notes

        let mixNow = mixing && DYSmoothMotion.shouldMix(gap: d, rate: rate) && !DYSmoothMotion.isCut(prev.luma, frame.luma)
        guard mixNow || big != nil || !jobs.isEmpty else { show(frame.raw, time); return }
        let g = generation
        let job = Job(next: frame.raw, time: time, middle: mixNow ? CMTimeMultiplyByRatio(prev.time + time, multiplier: 1, divisor: 2) : nil)
        job.pending = (mixNow ? 1 : 0) + (big != nil ? 1 : 0)
        job.worked = job.pending > 0   // 转场那一帧什么都不用做，但要排在前一帧后面显示
        jobs.append(job); mixingNow = mixNow
        // 这一帧在放大的同时，中间那帧在补，补好再放大：比一个接一个快
        big?.enlarge(frame.raw, time) { [weak self] out in
            Self.queue.async {
                guard let self, self.generation == g else { return }
                self.scaled(out)
                if let out { job.next = out }
                self.step(job)
            }
        }
        guard mixNow, let mixer, let middle = job.middle else { return }
        mixer.mix(prev.ready, prev.time, frame.ready, time) { [weak self] out in
            Self.queue.async {
                guard let self, self.generation == g else { return }
                self.mixingNow = false
                self.mixFailures = out == nil ? self.mixFailures + 1 : 0
                if self.mixFailures >= 5 { self.mixBroken = "补帧出错，已停" }
                job.mid = out
                // 已经赶不上的中间帧不用再放大
                if let out, let big, let clock = self.clock, middle.seconds + self.delay > CMTimebaseGetTime(clock).seconds {
                    big.enlarge(out, middle) { [weak self] bigger in
                        Self.queue.async {
                            guard let self, self.generation == g else { return }
                            self.scaled(bigger)
                            if let bigger { job.mid = bigger }
                            self.step(job)
                        }
                    }
                    self.tick()
                } else { self.step(job) }
            }
        }
    }

    private func scaled(_ out: CVPixelBuffer?) {
        scaleFailures = out == nil ? scaleFailures + 1 : 0
        if scaleFailures >= 5 { scaleBroken = "超分出错，已停" }
    }

    private func step(_ job: Job) {
        job.pending -= 1
        while let first = jobs.first, first.pending == 0 { jobs.removeFirst(); finish(first) }
        tick()   // 别等下一次定时，算得紧的时候差的就是这几毫秒
    }

    private func finish(_ job: Job) {
        guard let clock else { return }
        // 两帧搭着做，只算这一帧多占的时间，才能和帧间隔比
        let done = CACurrentMediaTime()
        if job.worked { costs.append((done - max(job.started, lastDone)) * 1000) }
        if costs.count > 60 { costs.removeFirst() }
        lastDone = done
        let onTime = (job.middle ?? job.time).seconds + delay - CMTimebaseGetTime(clock).seconds > -0.004
        recentTotal += 1
        if !onTime { late += 1; recentLate += 1 }
        if onTime, let mid = job.mid, let middle = job.middle { show(mid, middle) }
        show(job.next, job.time)
        guard recentTotal >= 20 else { return }
        if recentLate >= 4 {
            if delay < 0.079 { delay += 0.02 } else if recentLate >= 12 {
                let ms = costs.reduce(0, +) / Double(costs.count)
                refused = String(format: "算不过来，已放原画\n每帧 %.0f 毫秒，只有 %.0f 可用", ms, status.budgetMs)
            }
        }
        recentTotal = 0; recentLate = 0
    }

    private func show(_ pb: CVPixelBuffer, _ time: CMTime) {
        guard let renderer else { return }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time + CMTime(seconds: delay, preferredTimescale: 90000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard let format, CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: format,
                                                                   sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        renderer.enqueue(sample)
        presented.append(CACurrentMediaTime())
        queued += 1
        if !shown, queued >= 6 {
            shown = true
            let g = generation
            DispatchQueue.main.async { [weak self] in self?.reveal(g) }
        }
    }
    @MainActor private func reveal(_ g: Int) {
        guard boundOn else { return }
        queue.async { [self] in
            let ok = generation == g && shown
            DispatchQueue.main.async { if ok, self.boundOn { self.setVisible(true) } }
        }
    }

    private func load(_ w: Int, _ h: Int) {
        if let s = Self.spare, s.width == w, s.height == h { mixer = s; Self.spare = nil; return }
        guard !loading else { return }
        loading = true
        status.text = "载入补帧模型"
        let g = generation
        Self.loader.async { [weak self] in
            let made = DYFrameMixer(width: w, height: h)
            Self.queue.async {
                guard let self else { return }
                self.loading = false
                guard self.output != nil, self.generation == g || self.mixer == nil else { Self.spare = made; return }
                if let made { self.mixer = made } else { self.mixBroken = "没补帧：不支持 \(w)×\(h)" }
            }
        }
    }

    private func loadScaler(_ w: Int, _ h: Int) {
        if let s = Self.spareScaler, s.fits(width: w, height: h) { scaler = s; Self.spareScaler = nil; return }
        guard !loadingScaler else { return }
        loadingScaler = true
        status.text = "载入超分模型"
        let g = generation
        Self.loader.async { [weak self] in
            let made = DYFrameUpscaler(width: w, height: h)
            Self.queue.async {
                guard let self else { return }
                self.loadingScaler = false
                guard self.output != nil, self.generation == g || self.scaler == nil else { Self.spareScaler = made; return }
                if let made { self.scaler = made } else { self.scaleBroken = "没超分：不支持 \(w)×\(h)" }
            }
        }
    }
}
