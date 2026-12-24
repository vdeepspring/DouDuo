import Foundation
import JavaScriptCore
import DDOpenDy

/// OpenDy 只读。SDK 保存匿名设备信息，登录态取自当前账号，仅在单次请求中使用。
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
    #if DEBUG
    /// 每次登录只问一次「App 接口认不认得这个账号」
    private static var accountChecked: UUID?
    #endif

    static func reset() {
        generation = UUID()
        retryAfter = .distantPast
    }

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
        let cookies = await DYNativeCookies.load(maxAge: 0).map
        try Task.checkCancellation()
        guard token == generation, enabled else { throw CancellationError() }
        // 与 SDK 的 authCookieNames 一致。真机登录被作废的问题与传几项无关，原因未明，见 docs/opendy-login-revoked.md
        let login = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard", "uid_tt", "uid_tt_ss",
                     "passport_csrf_token", "passport_csrf_token_default", "odin_tt", "ttwid",
                     "passport_fe_beating_status", "store-region", "store-region-src"]
            .compactMap { key in cookies[key].map { key + "=" + $0 } }
        let loggedIn = !(cookies["sessionid"] ?? "").isEmpty
        let header = loggedIn ? login.joined(separator: "; ") : ""
        // 设备资料注册后就固定，换机型要换文件名（机型在 bridge/main.go）
        let path = URL.applicationSupportDirectory.appending(path: "OpenDy/device-fold8-2.json").path
        let mapper = "(function(payload){\n" + DouyinBridge.requestJS + "\n" + normalizeJS + "\n"
            + DouyinBridge.feedItemsJS + "\nreturn JSON.stringify(items);\n})"
        let result: (items: [DYAweme], restricted: Bool) = await withCheckedContinuation { continuation in
            worker.async {
                guard let ptr = DDOpenDyRequest(path, token.uuidString, header, action.rawValue, id) else {
                    continuation.resume(returning: ([], false))
                    return
                }
                defer { free(ptr) }
                let payload = String(cString: ptr)
                let items = payload.hasPrefix("[") ? decode(payload, mapper: mapper) : []
                continuation.resume(returning: (items, payload == "restricted"))
            }
        }
        try Task.checkCancellation()
        guard token == generation, enabled else { throw CancellationError() }
        DYLiveModel.log("DDOPENDY action=\(action.rawValue) n=\(result.items.count) restricted=\(result.restricted) login=\(loggedIn) fields=\(loggedIn ? login.count : 0) device=fold8-2")
        if result.restricted { retryAfter = Date().addingTimeInterval(1800) }
        #if DEBUG
        if !header.isEmpty, accountChecked != token {
            accountChecked = token
            worker.async {
                guard let ptr = DDOpenDyRequest(path, token.uuidString, header, "account", "") else { return }
                defer { free(ptr) }
                let answer = String(cString: ptr)
                Task { @MainActor in
                    // 只记认没认出，不记账号
                    let verdict = !answer.hasPrefix("account:") ? answer
                        : answer == "account:" + (DYAccountStore.shared.currentID ?? "") ? "same" : "other"
                    DYLiveModel.log("DDOPENDY account=\(verdict)")
                }
            }
        }
        #endif
        guard !result.items.isEmpty else {
            if !result.restricted, action == .next || action == .refresh {
                retryAfter = Date().addingTimeInterval(30)
            }
            return nil
        }
        return result.items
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
