import CoreMedia
import Foundation
import VideoToolbox

/// 超分：用系统的低延迟超分模型把一帧放大 1.5 倍（1080p → 2880×1620），实验功能，默认关。
///
/// 模型最长边只收 1280，1080p 沿长边切成两块分别放大，中间多取一段重叠，再从正中间拼起来。
enum DYVideoUpscale {
    static let key = "douduo_upscale_v1"
    static let fastKey = "douduo_upscale_fast_v1"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) && DYFrameUpscaler.supported }
    /// 50 / 60 帧的视频也超分
    static var includesFast: Bool { UserDefaults.standard.bool(forKey: fastKey) }

    struct Plan: Equatable {
        /// 送进去的整帧尺寸（四的倍数，放大 1.5 倍后仍是偶数）
        var width: Int, height: Int
        /// 每块的尺寸；只有一块时等于整帧
        var tileWidth: Int, tileHeight: Int
        var split: Bool
        var outWidth: Int { width * 3 / 2 }
        var outHeight: Int { height * 3 / 2 }
    }

    static func plan(width: Int, height: Int) -> Plan {
        let w = width & ~3, h = height & ~3
        guard max(w, h) > 1280 else { return Plan(width: w, height: h, tileWidth: w, tileHeight: h, split: false) }
        let half = (max(w, h) / 2 + 32 + 3) & ~3
        return w >= h ? Plan(width: w, height: h, tileWidth: half, tileHeight: h, split: true)
            : Plan(width: w, height: h, tileWidth: w, tileHeight: half, split: true)
    }
}

/// 一帧 → 放大 1.5 倍的一帧。只在补帧引擎的队列上调
final class DYFrameUpscaler: @unchecked Sendable {
    let plan: DYVideoUpscale.Plan
    private let tilePool: CVPixelBufferPool, bigTilePool: CVPixelBufferPool, wholePool: CVPixelBufferPool, resultPool: CVPixelBufferPool
    private var transfer: VTPixelTransferSession?
    private static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private static let stitcher = DispatchQueue(label: "douduo.upscale.stitch", qos: .userInteractive)

    #if targetEnvironment(simulator)
    // 模拟器没有超分模型。调试时用普通放大顶替，只为验证链路和开关
    static var supported: Bool { ProcessInfo.processInfo.environment["DOUDUO_SMOOTH_FAKE"] != nil }
    #else
    static let supported = VTLowLatencySuperResolutionScalerConfiguration.isSupported
    private let processor = VTFrameProcessor()
    #endif

    /// 要加载模型，别在主线程建
    init?(width: Int, height: Int) {
        let plan = DYVideoUpscale.plan(width: width, height: height)
        self.plan = plan
        #if targetEnvironment(simulator)
        let source: [String: Any] = [:], result: [String: Any] = [:]
        #else
        guard VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(frameWidth: plan.tileWidth, frameHeight: plan.tileHeight).contains(1.5)
        else { return nil }
        let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: plan.tileWidth, frameHeight: plan.tileHeight, scaleFactor: 1.5)
        guard config.supportedPixelFormats.contains(Self.format) else { return nil }
        let source = config.sourcePixelBufferAttributes, result = config.destinationPixelBufferAttributes
        #endif
        func pool(_ base: [String: Any], _ w: Int, _ h: Int) -> CVPixelBufferPool? {
            var a = base
            a[kCVPixelBufferPixelFormatTypeKey as String] = Self.format
            a[kCVPixelBufferWidthKey as String] = w
            a[kCVPixelBufferHeightKey as String] = h
            if a[kCVPixelBufferIOSurfacePropertiesKey as String] == nil { a[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]() }
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &p)
            return p
        }
        guard let t = pool(source, plan.tileWidth, plan.tileHeight), let b = pool(result, plan.tileWidth * 3 / 2, plan.tileHeight * 3 / 2),
              let w = pool([:], plan.width, plan.height), let r = pool([:], plan.outWidth, plan.outHeight) else { return nil }
        tilePool = t; bigTilePool = b; wholePool = w; resultPool = r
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

    func fits(width: Int, height: Int) -> Bool { DYVideoUpscale.plan(width: width, height: height) == plan }

    private static func make(_ pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        return out
    }

    func enlarge(_ pb: CVPixelBuffer, _ time: CMTime, done: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        guard let transfer, let out = Self.make(resultPool) else { done(nil); return }
        #if targetEnvironment(simulator)
        guard VTPixelTransferSessionTransferImage(transfer, from: pb, to: out) == noErr else { done(nil); return }
        CVBufferPropagateAttachments(pb, out)
        done(out)
        #else
        var whole = pb
        if CVPixelBufferGetWidth(pb) != plan.width || CVPixelBufferGetHeight(pb) != plan.height || CVPixelBufferGetPixelFormatType(pb) != Self.format {
            guard let w = Self.make(wholePool), VTPixelTransferSessionTransferImage(transfer, from: pb, to: w) == noErr else { done(nil); return }
            whole = w
        }
        let plan = plan, wide = plan.width >= plan.height
        let shift = !plan.split ? 0 : wide ? plan.width - plan.tileWidth : plan.height - plan.tileHeight
        var parts: [(offset: Int, small: CVPixelBuffer, big: CVPixelBuffer)] = []
        for offset in plan.split ? [0, shift] : [0] {
            guard let small = Self.make(tilePool), let big = Self.make(bigTilePool) else { done(nil); return }
            Self.copy(whole, x: wide ? offset : 0, y: wide ? 0 : offset, to: small, x: 0, y: 0, width: plan.tileWidth, height: plan.tileHeight)
            CVBufferPropagateAttachments(pb, small)
            parts.append((offset, small, big))
        }
        let group = DispatchGroup(), failed = Flag()
        for part in parts {
            guard let from = VTFrameProcessorFrame(buffer: part.small, presentationTimeStamp: time),
                  let to = VTFrameProcessorFrame(buffer: part.big, presentationTimeStamp: time) else { failed.raise(); continue }
            group.enter()
            processor.process(parameters: VTLowLatencySuperResolutionScalerParameters(sourceFrame: from, destinationFrame: to)) { _, error in
                if error != nil { failed.raise() }
                group.leave()
            }
        }
        group.notify(queue: Self.stitcher) {
            guard !failed.isRaised else { done(nil); return }
            // 第一块盖前半，第二块盖后半，接缝落在重叠段正中间，两边都离自己的边缘有一段
            let half = (wide ? plan.outWidth : plan.outHeight) / 2 & ~1
            for (i, part) in parts.enumerated() {
                let start = i == 0 ? 0 : half
                let end = plan.split && i == 0 ? half : (wide ? plan.outWidth : plan.outHeight)
                let inside = start - part.offset * 3 / 2
                Self.copy(part.big, x: wide ? inside : 0, y: wide ? 0 : inside, to: out, x: wide ? start : 0, y: wide ? 0 : start,
                          width: wide ? end - start : plan.outWidth, height: wide ? plan.outHeight : end - start)
            }
            CVBufferPropagateAttachments(pb, out)
            done(out)
        }
        #endif
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        func raise() { lock.lock(); on = true; lock.unlock() }
        var isRaised: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }

    /// 两个平面逐行拷一块。坐标都是偶数
    static func copy(_ src: CVPixelBuffer, x sx: Int, y sy: Int, to dst: CVPixelBuffer, x dx: Int, y dy: Int, width: Int, height: Int) {
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferGetPlaneCount(src) == 2, CVPixelBufferGetPlaneCount(dst) == 2 else { return }
        for plane in 0..<2 {
            guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane), let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane) else { continue }
            let sr = CVPixelBufferGetBytesPerRowOfPlane(src, plane), dr = CVPixelBufferGetBytesPerRowOfPlane(dst, plane), k = plane + 1
            // 色度行数减半；两个分量交错，每行字节数和亮度一样
            for y in 0..<(height / k) { memcpy(d + (dy / k + y) * dr + dx, s + (sy / k + y) * sr + sx, width) }
        }
    }
}
