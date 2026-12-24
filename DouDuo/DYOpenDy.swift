import Foundation
import JavaScriptCore
import DDOpenDy

/// OpenDy 只读。SDK 保存匿名设备信息；登录只用 DYOpenDyLogin 那份，绝不能碰网页登录，否则真机会掉登录。
@MainActor
enum DYOpenDy {
    static let preferenceKey = "douyin_opendy_feed_v1"
    /// 没动过开关就是开；手动关过的保持关
    static let defaultOn = true
    static var enabled: Bool { UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? defaultOn }
    private static let worker = DispatchQueue(label: "DouDuo.OpenDy", qos: .userInitiated)
    private static var generation = UUID()
    private static var retryAfter = Date.distantPast
    private static var busy = false
    /// 设备资料注册后就固定，换机型要换文件名（机型在 bridge/main.go）。上一份 fold8-2 用过网页登录，不再用。
    private static var profile: String { URL.applicationSupportDirectory.appending(path: "OpenDy/device-fold8-3.json").path }

    static func reset() {
        generation = UUID()
        resume()
    }

    /// 不再等冷却，下一次就请求
    static func resume() { retryAfter = .distantPast }

    enum Action: String { case next, refresh, related, detail }

    /// nil 交给网页接口。串行调用 Go，避免并发翻同一页或让请求在队列里一直等。
    static func read(_ action: Action, id: String = "") async throws -> [DYAweme]? {
        guard enabled, !busy, Date() >= retryAfter else { return nil }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_HASHTAG_FIXTURE"] == "1" { return nil }
        #endif
        busy = true
        defer { busy = false }
        let token = generation
        let uid = DYAccountStore.shared.currentID ?? ""
        let cookies = DYOpenDyLogin.shared.cookies(uid)
        let session = cookies["sessionid"] ?? ""
        let header = header(cookies), path = profile
        let mapper = "(function(payload){\n" + DouyinBridge.requestJS + "\n" + normalizeJS + "\n"
            + DouyinBridge.feedItemsJS + "\nreturn JSON.stringify(items);\n})"
        let result: (items: [DYAweme], restricted: Bool, trace: String) = await withCheckedContinuation { continuation in
            worker.async {
                guard let ptr = DDOpenDyRequest(path, token.uuidString, header, action.rawValue, id) else {
                    continuation.resume(returning: ([], false, takeTrace()))
                    return
                }
                defer { free(ptr) }
                let trace = takeTrace()
                let payload = String(cString: ptr)
                let items = payload.hasPrefix("[") ? decode(payload, mapper: mapper) : []
                continuation.resume(returning: (items, payload == "restricted", trace))
            }
        }
        let hops = (try? JSONDecoder().decode([Hop].self, from: Data(result.trace.utf8))) ?? []
        let changed = hops.flatMap(\.set)
        DYLiveModel.log("DDOPENDY action=\(action.rawValue) n=\(result.items.count) restricted=\(result.restricted) login=\(!session.isEmpty) http=\(hops.map { String($0.status) }.joined(separator: ",")) set=\(changed.map(\.name).joined(separator: ",")) device=fold8-3")
        if !session.isEmpty {
            DYOpenDyLogin.shared.update(uid, session: session, received: changed.reduce(into: [:]) { $0[$1.name] = $1.value })
            DYOpenDyLogin.shared.verify(uid, now: result.restricted || changed.contains { $0.name == "sessionid" })
        }
        try Task.checkCancellation()
        guard token == generation, enabled else { throw CancellationError() }
        if result.restricted { retryAfter = Date().addingTimeInterval(1800) }
        guard !result.items.isEmpty else {
            if !result.restricted, action == .next || action == .refresh {
                retryAfter = Date().addingTimeInterval(30)
            }
            return nil
        }
        return result.items
    }

    /// 问抖音这份登录是谁：`account:<uid>`、`login`（不认）、`status:<码>` 或 `error`
    static func account(_ cookies: [String: String]) async -> String {
        let header = header(cookies), path = profile, token = generation.uuidString
        return await withCheckedContinuation { continuation in
            worker.async {
                defer { _ = takeTrace() }
                guard let ptr = DDOpenDyRequest(path, token, header, "account", "") else { return continuation.resume(returning: "error") }
                defer { free(ptr) }
                continuation.resume(returning: String(cString: ptr))
            }
        }
    }

    private static func header(_ cookies: [String: String]) -> String {
        DYOpenDyLogin.names.compactMap { name in cookies[name].map { name + "=" + $0 } }.joined(separator: "; ")
    }

    private struct Hop: Decodable {
        struct Item: Decodable { let name: String, value: String? }
        let status: Int, set: [Item]
    }

    /// 上次之后每个回包的状态和换发的 Cookie（JSON），见 bridge/trace.go
    nonisolated private static func takeTrace() -> String {
        guard let ptr = DDOpenDyTrace() else { return "[]" }
        defer { free(ptr) }
        return String(cString: ptr)
    }

    nonisolated private static func decode(_ payload: String, mapper: String) -> [DYAweme] {
        guard let context = JSContext(),
              let json = context.evaluateScript(mapper)?.call(withArguments: [payload])?.toString(),
              let items = try? JSONDecoder().decode([DYAweme].self, from: Data(json.utf8)) else { return [] }
        return items.filter { !$0.id.isEmpty && ($0.play != nil || !$0.images.isEmpty || $0.live != nil) }
    }

    // SDK 的结构转为 mapA / mapLiveCard 的输入，沿用同一套清晰度、实况照片和直播兼容规则。
    private static let normalizeJS = #"""
    const valid = list => (list || []).filter(u => typeof u === 'string' && /^https?:\/\//.test(u));
    const address = stream => ({ url_list: valid(stream.urls), width: stream.width, height: stream.height });
    // App 接口把 H.266 图片（路径带 _vvic，iOS 解不了）排在前面，同一张图后面还有 JPEG / WebP；带水印的下载地址垫底。
    const vvic = u => /_vvic/i.test(u.split('?')[0]);
    const photoURLs = p => valid(p.urls).concat(valid(p.download_urls)).filter(u => !vvic(u));
    const raw = JSON.parse(payload).map(post => {
      if (post.live_room) return { cell_room: { rawdata: post.live_room.raw_data }, desc: post.desc };
      if (!post.id) return null;
      const user = post.author || {}, album = post.photo_album || {}, all = album.photos || [];
      const photos = all.filter(p => photoURLs(p).length);
      // 图文一张能看的都没有就不要，否则会被当成视频去放它的配乐
      if (all.length && !photos.length) return null;
      const v = post.video || {}, primary = v.play_addr || {}, photo = photos[0] || {};
      const music = album.music || post.music || {};
      const rates = (v.streams || []).map(s => ({ ...s, play_addr: address(s) }));
      const image = url => ({ url_list: valid([url]) });
      return {
        aweme_id: post.id, desc: post.desc, create_time: post.create_time, aweme_type: post.aweme_type,
        is_ads: post.is_ad, user_digged: post.digged, is_collect: post.collected, statistics: post.stats,
        author: { ...user, avatar_thumb: image(user.avatar_url) }, mix_info: post.mix,
        text_extra: (post.text_extra || []).map(e => ({ hashtag_name: e.hashtag })),
        music: { title: music.title, play_url: { url_list: valid(music.play_urls) } },
        images: photos.map(p => ({ url_list: photoURLs(p),
          video: p.live_video && { play_addr: address(p.live_video.play_addr || {}) } })),
        video: { width: photo.width || v.width || primary.width, height: photo.height || v.height || primary.height,
          duration: photos.length ? 0 : (v.duration || post.duration), play_addr: address(primary),
          bit_rate: rates, cover: image(v.cover_url), origin_cover: image(v.origin_cover_url) }
      };
    });
    """#
}

extension DouyinBridge {
    func fetchRecommendations(refresh: Bool, relatedTo id: String?, webOnly: Bool) async throws -> [DYAweme] {
        if !webOnly {
            let action: DYOpenDy.Action = id != nil ? .related : refresh ? .refresh : .next
            if let items = try await DYOpenDy.read(action, id: id ?? "") { return items }
        }
        try Task.checkCancellation()
        return try await fetchFeed().items
    }
}
