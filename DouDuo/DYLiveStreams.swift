// 直播线路和匿名进房接口（原来在 DouyinLiveRoom.swift 里）
import SwiftUI
import UIKit
import Combine
import AVFoundation

struct DYLiveStream: Hashable {
    let url: URL
    let quality: String
    let isFLV: Bool
    /// 水箱开大：弱网下进水管断 1 秒也不至于马上断流。
    /// 代价是延迟多约 1 秒，直播场景换连贯更重要。
    var cacheMS: Int32 { isFLV ? 2000 : 2500 }
}

extension DYLiveRoom {
    /// 优先连续 HTTP-FLV，避免 HLS 播放列表/分片等待；同画质 HLS 保留为兜底。
    var liveStreams: [DYLiveStream] {
        let flv = flv ?? [:]
        let keys = ["HD1", def ?? "", "FULL_HD1", "SD1", "SD2"] + Array(Set(hls.keys).union(flv.keys)).sorted()
        var seen = Set<URL>()
        var result: [DYLiveStream] = []
        #if DEBUG
        let hlsOnly = ProcessInfo.processInfo.environment["DOUDUO_LIVE_HLS"] == "1"
        #else
        let hlsOnly = false
        #endif
        for key in keys where !key.isEmpty {
            for isFLV in [true, false] where !(hlsOnly && isFLV) {
                guard let value = (isFLV ? flv : hls)[key], let url = URL(string: value),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? ""), seen.insert(url).inserted else { continue }
                result.append(DYLiveStream(url: url, quality: key, isFLV: isFLV))
            }
        }
        return result
    }
}

/// 进房接口（webcast/room/web/enter）只用来换 H.264 播放线路：匿名直连，不经过隐藏网页、不带登录 cookie。
/// 2026-11-28 实测：经隐藏网页（带登录 + 页面签名）发出去回 200 空包；只带一个匿名 ttwid 直连则稳定返回，约 0.4 秒。
/// 只拿流地址，不碰账号，所以就算被风控也牵连不到登录。
@MainActor
enum DYLiveEnterClient {
    private static var ttwid: String?
    private static var ttwidTask: Task<String?, Never>?

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 6
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    private static var statsCache: [String: (like: Int?, viewers: String?, total: String?)] = [:]
    /// 进房接口说已经下播的房间（推荐列表是早先拉的，划到时主播可能已经下播）
    private static var endedRooms = Set<String>()
    static func isEnded(webRid: String) -> Bool { !webRid.isEmpty && endedRooms.contains(webRid) }
    static func cachedStats(webRid: String) -> (like: Int?, viewers: String?, total: String?)? { statsCache[webRid] }
    static func stats(webRid: String) async -> (like: Int?, viewers: String?, total: String?)? {
        if let c = statsCache[webRid] { return c }
        guard let s = await streams(webRid: webRid) else { return nil }
        let v = (like: s.likeCount, viewers: s.viewers, total: s.totalViewers)
        statsCache[webRid] = v
        if statsCache.count > 60 { statsCache.removeAll() ; statsCache[webRid] = v }
        return v
    }

    static func streams(webRid: String) async -> DYLiveEnterStreams? {
        guard !webRid.isEmpty else { return nil }
        for attempt in 0..<2 {
            guard let tt = await anonymousTTWID(fresh: attempt > 0) else { return nil }
            var q = URLComponents(string: "https://live.douyin.com/webcast/room/web/enter/")!
            q.queryItems = [("aid", "6383"), ("app_name", "douyin_web"), ("live_id", "1"), ("device_platform", "web"),
                            ("language", "zh-CN"), ("enter_from", "web_live"), ("cookie_enabled", "true"),
                            ("screen_width", "1440"), ("screen_height", "900"), ("browser_language", "zh-CN"),
                            ("browser_platform", "MacIntel"), ("browser_name", "Safari"), ("browser_version", "26.0"),
                            ("channel", "channel_pc_web"), ("enter_source", ""), ("web_rid", webRid)]
                .map { URLQueryItem(name: $0.0, value: $0.1) }
            guard let url = q.url else { return nil }
            var r = URLRequest(url: url)
            r.setValue(DouyinWeb.userAgent, forHTTPHeaderField: "User-Agent")
            r.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            r.setValue("https://live.douyin.com/\(webRid)", forHTTPHeaderField: "Referer")
            r.setValue("ttwid=\(tt)", forHTTPHeaderField: "Cookie")
            guard let (data, resp) = try? await session.data(for: r) else { return nil }
            let http = (resp as? HTTPURLResponse)?.statusCode ?? -1
            if let s = DYLiveEnterStreams.parse(data) { return s }
            let status = DYLiveEnterStreams.roomStatus(data)
            if status == 4 { endedRooms.insert(webRid) }
            DYLiveModel.log("DDLIVE_H264 why=enter-miss http=\(http) bytes=\(data.count) attempt=\(attempt) status=\(status.map(String.init) ?? "-")")
            // 空包多半是这个 ttwid 被限了：换一个再试一次；有内容但不是在播的房间就不用再试
            if !data.isEmpty { return nil }
        }
        return nil
    }

    /// 匿名 ttwid：对直播首页发一次 HEAD 就会下发，进程内复用
    private static func anonymousTTWID(fresh: Bool) async -> String? {
        if fresh { ttwid = nil; ttwidTask = nil }
        if let ttwid { return ttwid }
        if let ttwidTask { return await ttwidTask.value }
        let task = Task<String?, Never> {
            var r = URLRequest(url: URL(string: "https://live.douyin.com/")!)
            r.httpMethod = "HEAD"
            r.setValue(DouyinWeb.userAgent, forHTTPHeaderField: "User-Agent")
            guard let (_, resp) = try? await session.data(for: r), let h = resp as? HTTPURLResponse, let url = h.url else { return nil }
            var fields: [String: String] = [:]
            for (k, v) in h.allHeaderFields { fields["\(k)"] = "\(v)" }
            return HTTPCookie.cookies(withResponseHeaderFields: fields, for: url).first { $0.name == "ttwid" }?.value
        }
        ttwidTask = task
        let value = await task.value
        ttwidTask = nil
        ttwid = value
        if value == nil { DYLiveModel.log("DDLIVE_H264 why=no-ttwid") }
        return value
    }
}
