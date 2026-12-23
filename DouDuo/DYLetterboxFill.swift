import SwiftUI
import CoreImage
import UIKit

/// 视频 / 直播没铺满时的黑边：关 = 纯黑；开 = 封面模糊铺底。
/// 每条只处理一次封面小图（预热时就算好），之后一帧都不取，屏幕上是一张静止的图。
/// 跟随画面实时变色的环境光逐帧取图 + 多层合成，播放时发热、掉电快，已去掉。
enum DYLetterboxFill {
    static let key = "douyin_letterbox_blur_v1"
    static let defaultOn = true
    static var on: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? defaultOn }
}

/// 封面一次性处理出来的模糊小图
final class DYCoverArt {
    /// 不压暗：玻璃按钮列压在它上面，太暗就没有东西可折射
    let bright: CGImage
    init(bright: CGImage) { self.bright = bright }

    private static let cache: NSCache<NSURL, DYCoverArt> = { let c = NSCache<NSURL, DYCoverArt>(); c.countLimit = 120; return c }()
    private static let ci = CIContext(options: [.cacheIntermediates: false])

    static func cached(_ url: URL?) -> DYCoverArt? { url.flatMap { cache.object(forKey: $0 as NSURL) } }

    static func load(_ url: URL?) async -> DYCoverArt? {
        guard let url else { return nil }
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let img = await ImageCache.shared.loadThumb(url, maxPixel: 96), let cg = img.cgImage else { return nil }
        let art = await Task.detached(priority: .utility) { make(cg) }.value
        if let art { cache.setObject(art, forKey: url as NSURL) }
        return art
    }

    private static func make(_ cg: CGImage) -> DYCoverArt? {
        // 模糊：48px 宽，σ6，出一张小图，放大铺满（本来就是糊的，放大看不出颗粒）
        let src = CIImage(cgImage: cg)
        let k = 48 / max(src.extent.width, 1)
        let small = src.transformed(by: CGAffineTransform(scaleX: k, y: k))
        let ext = small.extent
        let soft = small.clampedToExtent().applyingGaussianBlur(sigma: 6).cropped(to: ext)
        guard let bright = ci.createCGImage(soft, from: ext) else { return nil }
        return DYCoverArt(bright: bright)
    }
}

/// 黑边静态填充：封面模糊铺底，只处理一次，之后不取帧、不换图
struct DYCoverBackdrop: View {
    let url: URL?
    @State private var art: DYCoverArt?

    init(url: URL?) {
        self.url = url
        _art = State(initialValue: DYCoverArt.cached(url))
    }

    var body: some View {
        GeometryReader { g in
            ZStack {
                Color.black
                if let cg = art?.bright {
                    Image(decorative: cg, scale: 1).resizable().interpolation(.medium).scaledToFill()
                        .frame(width: g.size.width, height: g.size.height).clipped()
                }
            }
        }
        .task(id: url) {
            // 已预热的同步拿到（init 里），没预热的现算；不做淡入，免得划过来还要等一下
            if let hit = DYCoverArt.cached(url) { if hit !== art { art = hit }; return }
            art = nil
            art = await DYCoverArt.load(url)
        }
    }
}
