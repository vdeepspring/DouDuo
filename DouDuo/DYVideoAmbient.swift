import Accelerate
import AVFoundation
import SwiftUI
import UIKit

// 环境光：画面没铺满时，留边里放画面的镜像，糊开、往外渐暗，跟着画面变色。
// 省电靠四条，改的时候别丢：
// 1. 向播放器直接要约 96px 宽的小图，不取原画；
// 2. 每秒最多 30 次（跟多数视频一致，少了会一跳一跳），两次之间在这里做平滑，不用系统动画（动画会让整屏一直重合成）；
// 3. 镜像、压暗、接缝渐变算进同一张小图，屏幕上只有留边那几条图层，不挂遮罩；
// 4. 暂停、滑走、画面铺满、画面没变时不算；微热减半，发热或低电量模式停掉，退回封面。

/// 整页小图里每个像素从画面哪一点取色、压多暗、透多少。只跟尺寸有关，尺寸不变就不重算
struct DYAmbientMap {
    /// 盖进画面里多宽。只够藏住小图的锯齿，不拿它遮接缝：
    /// 接缝靠“贴边不糊、越远越糊”接上，宽了就挡画面，还会看出一条带子
    static let band: CGFloat = 3
    /// 整页小图的长边
    static let longSide: CGFloat = 200
    /// 三档模糊（pt），每个像素按离画面多远在相邻两档之间取
    static let blurs: [CGFloat] = [2, 9, 28]
    /// 最外沿的亮度
    static let edgeGain: Float = 0.6

    let width: Int, height: Int
    let sourceWidth: Int, sourceHeight: Int
    let index: [Int32]
    let gain: [Float]
    let alpha: [Float]
    /// 用哪两档模糊：0…2，整数部分是低的那档
    let blur: [Float]
    /// 每 1/12 秒往新画面走多少：贴边跟得紧，远处慢慢来
    let follow: [Float]
    /// 三档模糊的核（奇数）
    let kernels: [UInt32]
    /// 看得见的像素（alpha > 0），算图只算这些
    let live: [Int32]
    /// 屏幕上要贴图的几条（页面坐标），互不重叠
    let strips: [CGRect]

    static func gaps(page: CGSize, video: CGRect) -> UIEdgeInsets {
        func gap(_ v: CGFloat) -> CGFloat { v > 2 ? v : 0 }
        return UIEdgeInsets(top: gap(video.minY), left: gap(video.minX),
                            bottom: gap(page.height - video.maxY), right: gap(page.width - video.maxX))
    }

    init?(page: CGSize, video: CGRect, sourceWidth: Int, sourceHeight: Int) {
        guard page.width > 1, page.height > 1, video.width > 1, video.height > 1, sourceWidth > 1, sourceHeight > 1 else { return nil }
        let gap = Self.gaps(page: page, video: video)
        guard gap != .zero else { return nil }
        let k = Self.longSide / max(page.width, page.height)
        let w = max(2, Int((page.width * k).rounded())), h = max(2, Int((page.height * k).rounded()))
        width = w; height = h
        self.sourceWidth = sourceWidth; self.sourceHeight = sourceHeight
        kernels = Self.blurs.map { UInt32(max(3, Int($0 * k * 4.9))) | 1 }

        /// 一个方向上：取色位置、离画面多远（占留边的比例）、离要化开的边多近
        func axis(_ n: Int, _ length: CGFloat, _ lo: CGFloat, _ size: CGFloat, _ source: Int, _ before: CGFloat, _ after: CGFloat)
            -> [(at: Int, out: CGFloat, far: CGFloat, depth: CGFloat)] {
            (0..<n).map { i in
                let p = (CGFloat(i) + 0.5) * length / CGFloat(n)
                var t = ((p - lo) / size).truncatingRemainder(dividingBy: 2)
                if t < 0 { t += 2 }
                if t > 1 { t = 2 - t }
                let out = p < lo ? (lo - p) / max(before, 1) : p > lo + size ? (p - lo - size) / max(after, 1) : 0
                let depth = min(before > 0 ? p - lo : .infinity, after > 0 ? lo + size - p : .infinity)
                return (min(source - 1, Int(t * CGFloat(source))), min(1, out), max(0, lo - p, p - lo - size), depth)
            }
        }
        let xs = axis(w, page.width, video.minX, video.width, sourceWidth, gap.left, gap.right)
        let ys = axis(h, page.height, video.minY, video.height, sourceHeight, gap.top, gap.bottom)
        func smooth(_ v: CGFloat) -> CGFloat { let c = min(1, max(0, v)); return c * c * (3 - 2 * c) }
        var index = [Int32](), gain = [Float](), alpha = [Float](), blur = [Float](), follow = [Float]()
        index.reserveCapacity(w * h); gain.reserveCapacity(w * h); alpha.reserveCapacity(w * h)
        for y in ys {
            for x in xs {
                index.append(Int32(y.at * sourceWidth + x.at))
                gain.append(1 - (1 - Self.edgeGain) * Float(smooth(max(x.out, y.out))))
                // 画面里头一格还是不透明的：渐变要是从边界上开始，插值会让边界外透出一道暗线
                alpha.append(Float(smooth(1 - (min(x.depth, y.depth) - 1 / k) / Self.band)))
                // 离画面越远越糊：60pt 开外到头
                let want = Self.blurs[0] + max(x.far, y.far) * 0.42
                let level = want < Self.blurs[1] ? (want - Self.blurs[0]) / (Self.blurs[1] - Self.blurs[0])
                    : 1 + min(1, (want - Self.blurs[1]) / (Self.blurs[2] - Self.blurs[1]))
                blur.append(Float(level))
                follow.append(0.9 - 0.45 * Float(level / 2))
            }
        }
        self.index = index; self.gain = gain; self.alpha = alpha; self.blur = blur; self.follow = follow
        live = alpha.indices.filter { alpha[$0] > 0 }.map(Int32.init)

        let b = Self.band + 2 / k   // 多留一格，渐变走完才到图层边
        let top = gap.top > 0 ? video.minY + b : 0, bottom = gap.bottom > 0 ? video.maxY - b : page.height
        let left = gap.left > 0 ? video.minX + b : 0, right = gap.right > 0 ? video.maxX - b : page.width
        strips = [CGRect(x: 0, y: 0, width: page.width, height: top),
                  CGRect(x: 0, y: bottom, width: page.width, height: page.height - bottom),
                  CGRect(x: 0, y: top, width: left, height: bottom - top),
                  CGRect(x: right, y: top, width: page.width - right, height: bottom - top)]
            .filter { $0.width > 0.5 && $0.height > 0.5 }
    }
}

/// 取帧、算图都在自己的后台队列，主线程只换图。每个播放页一个
final class DYAmbientEngine: @unchecked Sendable {
    static let rate: Double = 30
    static let warmRate: Double = 15
    private static let sourceWidth = 96

    private let queue = DispatchQueue(label: "douduo.ambient", qos: .utility)
    // 下面这些只在 queue 上读写
    private var output: AVPlayerItemVideoOutput?
    private var map: DYAmbientMap?
    private var page = CGSize.zero, video = CGRect.zero
    private var cover: CGImage?
    private var target: [Float] = []
    private var shown: [Float] = []
    private var settled = true
    private var hasFrame = false
    private var wanted = false
    private var timer: DispatchSourceTimer?
    private var timerRate: Double = 0
    /// map.follow 换算成现在这个帧率的每次步长：帧率变了，跟随快慢不变
    private var pace: [Float] = []
    private var cutPace: Float = 0.9
    /// 喂图的（直播）：两张图隔一两秒，过渡放慢到差不多一样长
    private var drifts = false
    /// 取来的小图转成 RGB
    private var small: [UInt32] = []
    private var smallSize = (0, 0)
    /// 每个像素在取来的小图里的字节位置
    private var offsets: [Int32] = []
    private var offsetShape: [Int] = []
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private var colorSpace = DYAmbientEngine.sRGB
    /// 主线程上换图；只在主线程设
    @MainActor var onImage: ((CGImage, [CGRect], CGSize, CGRect) -> Void)?

    // 每个 item 挂一个输出，只在主线程读写
    @MainActor private var outputs = NSMapTable<AVPlayerItem, AVPlayerItemVideoOutput>.weakToStrongObjects()

    @MainActor private weak var using: AVPlayerItemVideoOutput?

    deinit { timer?.cancel() }

    // MARK: 主线程入口

    /// 必须在播放器还停着时挂：起播中给 item 加输出会让播放管线重建，画面和声音一起顿一下
    @MainActor func attach(_ item: AVPlayerItem?, aspect: Double) {
        guard let item, outputs.object(forKey: item) == nil, !DDPerfExperiment.off("AMBIENT") else { return }
        let w = Self.sourceWidth, h = aspect > 0 ? max(16, min(256, Int(Double(w) / aspect / 2) * 2)) : 128
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            // 视频原生就是 YUV：要 BGRA 的话系统得先把原尺寸整张转色再缩，占用高一截
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        item.add(out)
        outputs.setObject(out, forKey: item)
    }

    /// 换播放器 / 换 item 后指到现在这一个
    @MainActor func use(_ item: AVPlayerItem?) {
        let out = item.flatMap { outputs.object(forKey: $0) }
        guard out !== using else { return }
        using = out
        queue.async { [self] in output = out; retime() }
    }

    /// 播放器要还给预热池或拆掉
    @MainActor func detach() {
        for case let item as AVPlayerItem in outputs.keyEnumerator().allObjects {
            if let out = outputs.object(forKey: item) { item.remove(out) }
        }
        outputs.removeAllObjects()
        using = nil
        queue.async { [self] in output = nil; hasFrame = false }
    }

    @MainActor func place(page: CGSize, video: CGRect) {
        queue.async { [self] in
            guard page != self.page || video != self.video else { return }
            self.page = page; self.video = video
            map = nil
            rebuild()
        }
    }

    @MainActor func setCover(_ image: CGImage?) {
        queue.async { [self] in
            cover = image
            if !hasFrame { showCover(jump: true) }
        }
    }

    /// 直播：VLC 不给像素，只能隔一会儿截一张小图喂进来。两张之间慢慢过渡，看着是连着变的
    @MainActor func follow(_ image: CGImage) {
        queue.async { [self] in
            guard !hasFrame else { return }
            if !drifts { drifts = true; pace = [] }
            cover = Self.shrunk(image)
            showCover(jump: shown.isEmpty)
            retime()
        }
    }

    /// 缩到 16 格宽：小图比画面晚一两秒，贴边留着清楚的倒影会跟画面对不上，只要色块
    private static func shrunk(_ image: CGImage) -> CGImage {
        let w = 16, h = max(4, 16 * image.height / max(1, image.width))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return image }
        c.interpolationQuality = .high
        c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage() ?? image
    }

    /// 当前页且正在播才取帧
    @MainActor func run(_ on: Bool) {
        queue.async { [self] in
            wanted = on
            retime()
        }
    }

    // MARK: 后台队列

    private func rebuild() {
        let rows = video.height > 0 && video.width > 0 ? max(16, min(256, Int(CGFloat(Self.sourceWidth) * video.height / video.width))) : 0
        map = DYAmbientMap(page: page, video: video, sourceWidth: Self.sourceWidth, sourceHeight: rows)
        shown = []; target = []; pace = []; offsets = []
        let (w, h) = smallSize
        if hasFrame, let map, w > 0, small.count == w * h {
            // 只是换了位置（开合评论、转屏）：拿最近一帧重算，先退回封面会闪一下
            small.withUnsafeBytes { aim($0.baseAddress!, width: w, height: h, rowBytes: w * 4, map: map) }
            shown = target; settled = true
            publish(map)
        } else {
            hasFrame = false
            showCover(jump: true)
        }
        retime()
    }

    private func showCover(jump: Bool) {
        guard let map, let cover else { return }
        colorSpace = Self.sRGB
        let w = map.sourceWidth, h = map.sourceHeight
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        raw.withUnsafeMutableBytes { p in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: Self.sRGB, bitmapInfo: info) else { return }
            c.interpolationQuality = .medium
            let k = max(CGFloat(w) / CGFloat(cover.width), CGFloat(h) / CGFloat(cover.height))
            let s = CGSize(width: CGFloat(cover.width) * k, height: CGFloat(cover.height) * k)
            c.draw(cover, in: CGRect(x: (CGFloat(w) - s.width) / 2, y: (CGFloat(h) - s.height) / 2, width: s.width, height: s.height))
        }
        raw.withUnsafeBytes { aim($0.baseAddress!, width: w, height: h, rowBytes: w * 4, map: map) }
        if jump { shown = target; settled = true; publish(map) } else { settled = false }
    }

    private var allowedRate: Double {
        let info = ProcessInfo.processInfo
        guard wanted, map != nil, output != nil, !info.isLowPowerModeEnabled else { return 0 }
        switch info.thermalState {
        case .nominal: return Self.rate
        case .fair: return Self.warmRate
        default: return 0
        }
    }

    private func retime() {
        var rate = allowedRate
        // 不再取帧了，但上一次还没过渡完：走完再停
        if rate == 0, !settled { rate = Self.warmRate }
        guard rate != timerRate || pace.count != map?.follow.count else { return }
        if rate > 0, let map {
            let e = Float(12 / rate) * (drifts ? 0.12 : 1)
            pace = map.follow.map { 1 - pow(1 - $0, e) }
            cutPace = 1 - pow(0.05, e)
        }
        timer?.cancel(); timer = nil
        timerRate = rate
        guard rate > 0 else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1 / rate, leeway: .milliseconds(3))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        guard let map else { retime(); return }
        if allowedRate > 0 {
            if let output {
                // 这张图要挂到下一次取帧，取中间那一刻的画面，不总慢半拍
                let t = output.itemTime(forHostTime: CACurrentMediaTime() + 0.5 / timerRate)
                if output.hasNewPixelBuffer(forItemTime: t), let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                    take(pb, map: map)
                }
            }
        } else if wanted, hasFrame {
            // 发热或低电量：退回封面，不停在某一帧的颜色上
            hasFrame = false
            showCover(jump: false)
        }
        if !settled { step(map) }
        retime()
    }

    private func take(_ pb: CVPixelBuffer, map: DYAmbientMap) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        #if DEBUG
        if !hasFrame { DYLiveModel.log("DDAMBIENT frame \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) map=\(map.width)x\(map.height)") }
        #endif
        guard CVPixelBufferGetPlaneCount(pb) == 2, let luma = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return }
        let tags = CVBufferCopyAttachments(pb, .shouldPropagate)
        // 普通视频播放器是按 sRGB 数值直接上屏的，照 709 曲线换算会比画面亮一截；广色域 / HDR 才用自带的标记
        let primaries = (tags as? [String: Any])?[kCVImageBufferColorPrimariesKey as String] as? String
        if primaries == kCVImageBufferColorPrimaries_P3_D65 as String || primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String,
           let tags, let space = CVImageBufferCreateColorSpaceFromAttachments(tags)?.takeRetainedValue(), space.model == .rgb {
            colorSpace = space
        } else {
            colorSpace = Self.sRGB
        }
        let matrix = (tags as? [String: Any])?[kCVImageBufferYCbCrMatrixKey as String] as? String
        let (kr, kb): (Float, Float) = matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String ? (0.299, 0.114)
            : matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String ? (0.2627, 0.0593) : (0.2126, 0.0722)
        let kg = 1 - kr - kb
        let rv = 2 * (1 - kr), bu = 2 * (1 - kb), gu = -bu * kb / kg, gv = -rv * kr / kg
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let ly = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), lc = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let ys = luma.assumingMemoryBound(to: UInt8.self), cs = chroma.assumingMemoryBound(to: UInt8.self)
        if small.count != w * h { small = [UInt32](repeating: 0, count: w * h) }
        smallSize = (w, h)
        small.withUnsafeMutableBufferPointer { out in
            func byte(_ v: Float) -> UInt32 { UInt32(max(0, min(255, v + 0.5))) }
            for y in 0..<h {
                for x in 0..<w {
                    let l = Float(ys[y * ly + x]), c = y / 2 * lc + x / 2 * 2
                    let u = Float(cs[c]) - 128, v = Float(cs[c + 1]) - 128
                    out[y * w + x] = 255 << 24 | byte(l + rv * v) << 16 | byte(l + gu * u + gv * v) << 8 | byte(l + bu * u)
                }
            }
        }
        small.withUnsafeBytes { aim($0.baseAddress!, width: w, height: h, rowBytes: w * 4, map: map) }
        hasFrame = true
        settled = false
    }

    /// 按表取色拼出整页，再糊开，写进 target
    private func aim(_ src: UnsafeRawPointer, width sw: Int, height sh: Int, rowBytes: Int, map: DYAmbientMap) {
        let n = map.width * map.height
        var page = [UInt32](repeating: 0, count: n)
        let shape = [sw, sh, rowBytes]
        if offsets.count != n || offsetShape != shape {
            offsetShape = shape
            offsets = map.index.map { at in
                let x = (Int(at) % map.sourceWidth) * sw / map.sourceWidth, y = (Int(at) / map.sourceWidth) * sh / map.sourceHeight
                return Int32(y * rowBytes + x * 4)
            }
        }
        page.withUnsafeMutableBufferPointer { page in offsets.withUnsafeBufferPointer { offsets in
            for i in 0..<n { page[i] = src.load(fromByteOffset: Int(offsets[i]), as: UInt32.self) }
        } }
        let soft = map.kernels.map { kernel -> [UInt32] in
            var out = [UInt32](repeating: 0, count: n)
            page.withUnsafeMutableBytes { a in
                out.withUnsafeMutableBytes { b in
                    var from = vImage_Buffer(data: a.baseAddress, height: vImagePixelCount(map.height), width: vImagePixelCount(map.width), rowBytes: map.width * 4)
                    var to = vImage_Buffer(data: b.baseAddress, height: vImagePixelCount(map.height), width: vImagePixelCount(map.width), rowBytes: map.width * 4)
                    vImageTentConvolve_ARGB8888(&from, &to, nil, 0, 0, kernel, kernel, nil, vImage_Flags(kvImageEdgeExtend))
                }
            }
            return out
        }
        if target.count != n * 3 { target = [Float](repeating: 0, count: n * 3) }
        // 每秒几十次、每次两万多像素：用指针，省掉数组的逐次检查
        target.withUnsafeMutableBufferPointer { out in
            soft[0].withUnsafeBufferPointer { s0 in soft[1].withUnsafeBufferPointer { s1 in soft[2].withUnsafeBufferPointer { s2 in
                map.blur.withUnsafeBufferPointer { blur in map.gain.withUnsafeBufferPointer { gain in map.live.withUnsafeBufferPointer { live in
                    for at in live {
                        let i = Int(at), level = blur[i], g = gain[i]
                        let near = level < 1
                        let p = near ? s0[i] : s1[i], q = near ? s1[i] : s2[i]
                        let f = (near ? level : level - 1) * g, e = g - f
                        out[i * 3] = Float(p & 255) * e + Float(q & 255) * f
                        out[i * 3 + 1] = Float(p >> 8 & 255) * e + Float(q >> 8 & 255) * f
                        out[i * 3 + 2] = Float(p >> 16 & 255) * e + Float(q >> 16 & 255) * f
                    }
                } } }
            } } }
        }
    }

    /// 往目标走一步。切镜头时跟得快，平时慢，防抖
    private func step(_ map: DYAmbientMap) {
        guard shown.count == target.count else { shown = target; settled = true; publish(map); return }
        var sum: Float = 0, peak: Float = 0
        map.live.withUnsafeBufferPointer { live in target.withUnsafeBufferPointer { to in shown.withUnsafeMutableBufferPointer { now in
            for at in live {
                for c in Int(at) * 3..<Int(at) * 3 + 3 { let d = abs(to[c] - now[c]); sum += d; peak = max(peak, d) }
            }
            // 看不出差别就不换图，屏幕不用重画
            guard peak > 1 else { return }
            let cut = sum / Float(max(1, live.count * 3)) > 24
            pace.withUnsafeBufferPointer { pace in
                for at in live {
                    let i = Int(at), k = cut ? cutPace : pace[i]
                    for c in i * 3..<i * 3 + 3 { now[c] += (to[c] - now[c]) * k }
                }
            }
        } } }
        guard peak > 1 else { settled = true; return }
        publish(map)
    }

    private func publish(_ map: DYAmbientMap) {
        let n = map.width * map.height
        guard shown.count == n * 3 else { return }
        var data = Data(count: n * 4)
        data.withUnsafeMutableBytes { raw in
            let px = raw.bindMemory(to: UInt32.self)
            map.live.withUnsafeBufferPointer { live in map.alpha.withUnsafeBufferPointer { alpha in shown.withUnsafeBufferPointer { now in
                for at in live {
                    let i = Int(at), a = alpha[i]
                    let b = UInt32(now[i * 3] * a + 0.5), g = UInt32(now[i * 3 + 1] * a + 0.5), r = UInt32(now[i * 3 + 2] * a + 0.5)
                    px[i] = UInt32(a * 255 + 0.5) << 24 | r << 16 | g << 8 | b
                }
            } } }
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: map.width, height: map.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: map.width * 4,
                                  space: colorSpace, bitmapInfo: info, provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return }
        let strips = map.strips, page = page, video = video
        DispatchQueue.main.async { [weak self] in self?.onImage?(image, strips, page, video) }
    }
}

/// 播放页里放这一个：算画面位置，管封面
struct DYAmbientStage: View {
    let engine: DYAmbientEngine
    let item: AVPlayerItem?
    let cover: URL?
    let videoAspect: Double
    let fills: Bool
    let running: Bool
    /// 评论打开、画面已缩到上方时的那一块（全局坐标）；nil 是平时
    var commentFrame: CGRect? = nil
    @Environment(\.dyHingeClosed) private var closed

    var body: some View {
        GeometryReader { g in
            let lifted = commentFrame.map { Self.liftedRect(g.frame(in: .global), aspect: videoAspect, target: $0) }
            DYAmbientLight(engine: engine, item: item,
                           video: lifted ?? Self.videoRect(g.size, aspect: videoAspect, closed: closed, fills: fills), running: running)
                // 只算评论上方这一块，多留一截垫在面板圆角后面
                .frame(height: lifted.map { min(g.size.height, $0.maxY + DDTheme.sheetCornerRadius) } ?? g.size.height)
                // 只有淡入淡出走动画；高度跟着动会露出一条切边
                .transaction { $0.animation = nil }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: cover) {
            // 已经备好的当场用，划过来就有
            if let hit = DYCoverArt.cached(cover) { engine.setCover(hit.bright); return }
            let art = await DYCoverArt.load(cover)
            if !Task.isCancelled { engine.setCover(art?.bright) }
        }
    }

    /// 缩到评论上方后，画面在整页里的位置
    static func liftedRect(_ page: CGRect, aspect: Double, target: CGRect) -> CGRect {
        let fitted = DYVideoFit.contentSize(container: page.size, videoAspect: aspect, fillWidth: false)
        let place = DYVideoFit.commentPlacement(viewport: page, fitted: fitted, target: target)
        let s = CGSize(width: fitted.width * place.scale, height: fitted.height * place.scale)
        return CGRect(x: page.width / 2 + place.offset.width - s.width / 2, y: page.height / 2 + place.offset.height - s.height / 2,
                      width: s.width, height: s.height)
    }

    /// 画面在整页里的位置（跟 DYClosedPortraitAlignment 同一套几何）
    static func videoRect(_ size: CGSize, aspect: Double, closed: Bool, fills: Bool) -> CGRect {
        guard aspect > 0, size.width > 0, size.height > 0 else { return CGRect(origin: .zero, size: size) }
        let fitted = DYVideoFit.contentSize(container: size, videoAspect: aspect, fillWidth: fills)
        let place = closed && !fills ? DYSideColumn.placement(viewport: size, videoAspect: aspect, column: DYSideColumn.width) : (scale: 1, x: 0)
        let s = CGSize(width: fitted.width * place.scale, height: fitted.height * place.scale)
        let shift = closed ? .zero : DYSideColumn.openShift(viewport: size, videoAspect: aspect, fillWidth: fills)
        return CGRect(x: size.width / 2 + place.x + shift.width - s.width / 2, y: (size.height - s.height) / 2 + shift.height, width: s.width, height: s.height)
    }
}

/// 盖在画面上面、弹幕和按钮下面：只有留边和接缝那几条有图层
struct DYAmbientLight: UIViewRepresentable {
    let engine: DYAmbientEngine
    let item: AVPlayerItem?
    let video: CGRect
    let running: Bool

    func makeUIView(context: Context) -> DYAmbientLightView { DYAmbientLightView(engine: engine) }
    func updateUIView(_ v: DYAmbientLightView, context: Context) {
        engine.use(item)
        v.video = video
        v.running = running
    }
    static func dismantleUIView(_ v: DYAmbientLightView, coordinator: ()) { v.running = false }
}

final class DYAmbientLightView: UIView {
    private let engine: DYAmbientEngine
    private var layers: [CALayer] = []
    private var laidOut: [CGRect] = []
    private var laidPage = CGSize.zero
    private var laidVideo = CGRect.zero
    private var fadesIn = false
    private static func moved(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) > 24 || abs(a.minY - b.minY) > 24 || abs(a.maxX - b.maxX) > 24 || abs(a.maxY - b.maxY) > 24
    }
    private var background = false
    var video = CGRect.zero { didSet { if video != oldValue { setNeedsLayout() } } }
    var running = false { didSet { if running != oldValue { sync() } } }

    init(engine: DYAmbientEngine) {
        self.engine = engine
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        engine.onImage = { [weak self] image, strips, page, video in
            // 画面已经挪走了，后台才算完的旧位置图不要
            guard let self, !Self.moved(video, self.video) else { return }
            self.show(image, strips, page)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(back), name: UIApplication.willEnterForegroundNotification, object: nil)
        // 发热、低电量停下后，恢复正常要有人叫醒
        center.addObserver(self, selector: #selector(powerChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(powerChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func left() { background = true; sync() }
    @objc private func back() { background = false; sync() }
    @objc nonisolated private func powerChanged() { DispatchQueue.main.async { [weak self] in self?.sync() } }
    private func sync() { engine.run(running && !background && window != nil) }

    override func didMoveToWindow() { super.didMoveToWindow(); sync() }
    override func layoutSubviews() {
        super.layoutSubviews()
        // 开合评论时画面换了位置：旧图对不上，先撤掉，新的算好再淡入
        if Self.moved(video, laidVideo), layers.contains(where: { $0.contents != nil }) { show(nil, [], bounds.size); fadesIn = true }
        laidVideo = video
        engine.place(page: bounds.size, video: video)
        if DYAmbientMap.gaps(page: bounds.size, video: video) == .zero { show(nil, [], bounds.size) }
    }

    private func show(_ image: CGImage?, _ strips: [CGRect], _ page: CGSize) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if strips != laidOut || page != laidPage {
            laidOut = strips; laidPage = page
            layers.forEach { $0.removeFromSuperlayer() }
            layers = strips.map { r in
                let l = CALayer()
                l.frame = r
                l.contentsRect = CGRect(x: r.minX / page.width, y: r.minY / page.height, width: r.width / page.width, height: r.height / page.height)
                l.contentsGravity = .resize
                l.magnificationFilter = .linear
                layer.addSublayer(l)
                return l
            }
        }
        for l in layers { l.contents = image }
        CATransaction.commit()
        if fadesIn, image != nil {
            fadesIn = false
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.duration = 0.12
            layer.add(fade, forKey: "settle")
        }
    }
}

/// 直播间整页的留边。取色靠截 96px 宽的小图，每 1.5 秒一次；铺满、滑走、切后台、低电量、发热都不截
struct DYLiveStageLight: View {
    @ObservedObject var model: DYLiveModel
    let cover: URL?
    let video: CGRect
    let running: Bool
    @Environment(\.scenePhase) private var phase

    var body: some View {
        GeometryReader { g in
            let gaps = DYAmbientMap.gaps(page: g.size, video: video) != .zero
            DYAmbientLight(engine: model.ambient, item: nil, video: video, running: running)
                .transaction { $0.animation = nil }
                .task(id: running && gaps && phase == .active ? model.currentID : nil) {
                    guard running, gaps, phase == .active else { return }
                    while !Task.isCancelled {
                        let info = ProcessInfo.processInfo
                        if !info.isLowPowerModeEnabled, info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue,
                           let image = await model.ambientFrame(), !Task.isCancelled {
                            model.ambient.follow(image)
                        }
                        try? await Task.sleep(for: .milliseconds(1500))
                    }
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: cover) {
            if let hit = DYCoverArt.cached(cover) { model.ambient.setCover(hit.bright); return }
            let art = await DYCoverArt.load(cover)
            if !Task.isCancelled { model.ambient.setCover(art?.bright) }
        }
    }
}
