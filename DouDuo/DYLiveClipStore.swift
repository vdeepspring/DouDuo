import CryptoKit
import Foundation

/// 图文里的动态图（实况照片配的几秒短视频）：提前整段下到本地，划到就播。
/// 每段只有几秒，整段下比边下边播简单，看过的翻回来也不用再联网。
/// 下载同时最多两段；排队的只留最近几段，划得快时前面的直接作废。
@MainActor
final class DYLiveClipStore {
    static let shared = DYLiveClipStore()

    /// 一段动态图的几个地址，前面的下不动就换下一个
    struct Clip: Equatable, Sendable {
        let urls: [URL]
        var key: String { DYLiveClipStore.key(urls[0]) }
    }

    nonisolated static let directoryName = "dd-live-clips"
    nonisolated static let sizeLimit: Int64 = 200 << 20
    static let maxRunning = 2
    static let maxWaiting = 6

    private let directory: URL
    private let session: URLSession
    private var running: [String: Task<URL?, Never>] = [:]
    private var waiting: [Clip] = []
    /// 都下不下来的，过一会儿再试，免得每次翻页都白请求一遍
    private var failedAt: [String: Date] = [:]

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(DYLiveClipStore.directoryName, isDirectory: true)) {
        self.directory = directory
        let c = URLSessionConfiguration.default
        c.urlCache = nil   // 文件自己存，不再往系统缓存里放一份
        session = URLSession(configuration: c)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        Task.detached(priority: .utility) { Self.trim(directory, keep: Self.sizeLimit) }
    }

    // MARK: 选哪几段（纯函数，脚本测试直接跑）

    /// 与图片逐张对齐的动态图；普通照片是 nil
    nonisolated static func clips(_ main: [String]?, alts: [String]?) -> [Clip?] {
        (main ?? []).enumerated().map { i, s in
            let alt = alts.flatMap { $0.indices.contains(i) ? $0[i] : nil }
            var urls: [URL] = []
            for t in [s, alt ?? ""] where !t.isEmpty {
                if let u = URL(string: t), !urls.contains(u) { urls.append(u) }
            }
            return urls.isEmpty ? nil : Clip(urls: urls)
        }
    }

    /// 正在看第 page 张：Wi-Fi 备后面三段，用流量只备紧挨着的那一张
    nonisolated static func following(_ clips: [Clip?], page: Int, cellular: Bool) -> [Clip] {
        let rest = clips.dropFirst(page + 1)
        return cellular ? rest.prefix(1).compactMap { $0 } : Array(rest.compactMap { $0 }.prefix(3))
    }

    /// 还没划到的图文：Wi-Fi 下一条备两段、再后面的备一段；用流量只备下一条的第一张
    nonisolated static func upcoming(_ clips: [Clip?], next: Bool, cellular: Bool) -> [Clip] {
        if cellular { return next ? clips.prefix(1).compactMap { $0 } : [] }
        return Array(clips.compactMap { $0 }.prefix(next ? 2 : 1))
    }

    /// 文件名。跳转地址按 video_id 认（签名每次都变，视频是同一个），其余按去掉参数的地址
    nonisolated static func key(_ url: URL) -> String {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let id = parts?.queryItems?.first { $0.name == "video_id" }?.value ?? ""
        let name = id.isEmpty ? (url.host ?? "") + url.path : "video_id=" + id
        return SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: 取

    private func file(_ key: String) -> URL { directory.appendingPathComponent(key + ".mp4") }

    func local(_ clip: Clip) -> URL? {
        let f = file(clip.key)
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }

    func isLoading(_ clip: Clip) -> Bool { running[clip.key] != nil }

    /// 等正在下的那一份；没在下就返回 nil
    func pending(_ clip: Clip) async -> URL? { await running[clip.key]?.value }

    func prefetch(_ clips: [Clip]) {
        for clip in clips {
            let key = clip.key
            guard running[key] == nil, local(clip) == nil else { continue }
            if let t = failedAt[key], Date().timeIntervalSince(t) < 60 { continue }
            waiting.removeAll { $0.key == key }
            waiting.append(clip)
        }
        if waiting.count > Self.maxWaiting { waiting.removeFirst(waiting.count - Self.maxWaiting) }
        pump()
    }

    /// 已经在线播了：还在排队的那份不用再下
    func unqueue(_ clip: Clip) { waiting.removeAll { $0.key == clip.key } }

    /// 文件放不出来：删掉，下次重新下
    func discard(_ clip: Clip) { try? FileManager.default.removeItem(at: file(clip.key)) }

    /// 储存空间页「清理缓存」、缓存超限时都走这里
    func clear() async -> Bool {
        waiting = []
        for t in running.values { t.cancel() }
        for t in running.values { _ = await t.value }
        failedAt = [:]
        let directory = directory
        return await Task.detached(priority: .utility) { DYStorageFiles.resetCacheDirectory(directory) }.value
    }

    private func pump() {
        while running.count < Self.maxRunning, !waiting.isEmpty {
            let clip = waiting.removeFirst(), key = clip.key, target = file(key)
            let session = session
            running[key] = Task { [weak self] in
                let started = CFAbsoluteTimeGetCurrent()
                let done = await Self.download(clip.urls, to: target, session: session)
                let ms = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
                DYLiveModel.log("DDLIVECLIP 提前下载 \(key.prefix(6)) ok=\(done != nil) bytes=\(done?.bytes ?? 0) try=\(done?.tries ?? clip.urls.count) ms=\(ms)")
                self?.finished(key, ok: done != nil || Task.isCancelled)
                return done == nil ? nil : target
            }
        }
    }

    private func finished(_ key: String, ok: Bool) {
        running[key] = nil
        failedAt[key] = ok ? nil : Date()
        pump()
    }

    /// 每个地址先限时试，都不行再回到第一个慢慢等
    nonisolated private static func download(_ urls: [URL], to target: URL, session: URLSession) async -> (bytes: Int, tries: Int)? {
        let attempts = urls.map { ($0, 4.0) } + [(urls[0], 15.0)]
        for (n, (url, timeout)) in attempts.enumerated() {
            guard !Task.isCancelled else { return nil }
            var r = URLRequest(url: url, timeoutInterval: timeout)
            for (k, v) in DYMedia.headers { r.setValue(v, forHTTPHeaderField: k) }
            guard let (temp, response) = try? await session.download(for: r) else { continue }
            defer { try? FileManager.default.removeItem(at: temp) }
            let bytes = (try? temp.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard (response as? HTTPURLResponse)?.statusCode == 200, bytes > 0, looksLikeVideo(temp) else { continue }
            let fm = FileManager.default
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            guard (try? fm.moveItem(at: temp, to: target)) != nil else { return nil }
            return (bytes, n + 1)
        }
        return nil
    }

    /// 被拒绝时可能回 200 加一段网页或 JSON；mp4 第 5–8 字节一定是 ftyp
    nonisolated private static func looksLikeVideo(_ file: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? h.close() }
        guard let head = try? h.read(upToCount: 8), head.count == 8 else { return false }
        return head.suffix(4) == Data("ftyp".utf8)
    }

    /// 超过上限就从最旧的删起，留到八成
    nonisolated static func trim(_ directory: URL, keep limit: Int64) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var rows = files.compactMap { f -> (url: URL, size: Int64, date: Date)? in
            guard let v = try? f.resourceValues(forKeys: keys), let size = v.fileSize else { return nil }
            return (f, Int64(size), v.contentModificationDate ?? .distantPast)
        }
        var total = rows.reduce(0) { $0 + $1.size }
        guard total > limit else { return }
        rows.sort { $0.date < $1.date }
        for row in rows where total > limit * 4 / 5 {
            if (try? FileManager.default.removeItem(at: row.url)) != nil { total -= row.size }
        }
    }
}
