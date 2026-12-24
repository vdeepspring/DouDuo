#!/usr/bin/env python3
"""Run the actual Swift OpenDy adapter and JavaScriptCore mapper with a local C stub."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1] / "DouDuo"
feed = (root / "DouyinFeedView.swift").read_text()
adapter = (root / "DYOpenDy.swift").read_text().replace("import DDOpenDy", "")
login = (root / "DYOpenDyLogin.swift").read_text()
# The SDK drops any cookie outside its own list, so ours must match it.
auth = (root.parent / "Vendor/OpenDy/sdk/auth.go").read_text()
wanted = set(re.findall(r'^\t"([\w-]+)":\s+true,', auth, re.M))
names = login[login.index("static let names = ["):]
assert wanted and wanted == set(re.findall(r'"([\w-]+)"', names[:names.index("]\n")])), "cookie list differs from the SDK"
# A phone loses whatever login OpenDy gets, so the web login must never reach it.
assert not re.search(r"DYNativeCookies|WKWebsiteDataStore|DYLoginState|httpCookieStore|DYNative\.", adapter), "OpenDy must not read the web login"
model = feed[feed.index("struct DYAweme:"):feed.index("/// 点赞/收藏的结果")]

def js(name):
    start = feed.index("    static let " + name + ' = #"""')
    return feed[start:feed.index('"""#', start) + 4]

fixture = r'''
@MainActor final class DouyinBridge {
    var calls = 0
    func fetchFeed() async throws -> (items: [DYAweme], hasMore: Bool) {
        calls += 1
        return ([], false)
    }
''' + js("requestJS") + "\n" + js("feedItemsJS") + r'''
}
enum DYLiveModel { static func log(_ message: String) {} }
enum DYNative {
    @MainActor static func account(_ cookies: [String: String], userAgent: String) async -> String {
        asked.append(cookies)
        return answer
    }
}
enum DYLoginState { @MainActor static func sessionValue() async -> String? { "web" } }
@MainActor final class DYAccountStore {
    static let shared = DYAccountStore()
    var currentID: String? = "777"
    static var chain: [String: Data] = [:]
    static func keychainGet(account: String, quiet: Bool = false) -> Data? { chain[account] }
    static func keychainSet(_ data: Data, account: String) { chain[account] = data }
    static func keychainDelete(account: String) { chain[account] = nil }
}
nonisolated(unsafe) var headers: [String] = []
nonisolated(unsafe) var answer = "account:777"
nonisolated(unsafe) var asked: [[String: String]] = []
nonisolated(unsafe) var hops = "[]"
func DDOpenDyTrace() -> UnsafeMutablePointer<CChar>? { strdup(hops) }

func DDOpenDyRequest(_ path: String, _ generation: String, _ header: String, _ action: String,
                     _ id: String) -> UnsafeMutablePointer<CChar>? {
    headers.append(action + " " + header)
    if action == "related" { return strdup("restricted") }
    if action == "refresh" { return strdup("[]") }
    return strdup(#"""
    [
      {"id":"7711000000000000123","desc":"#旅行","digged":true,"collected":true,"is_ad":true,
       "author":{"nickname":"作者","sec_uid":"sec","uid":"777","follow_status":1},
       "video":{"width":720,"height":1280,"duration":24000,"origin_cover_url":"https://example.org/cover",
         "play_addr":{"urls":["","file:///bad","https://example.org/main","https://example.org/alt"]},
         "streams":[{"format":"dash","urls":["https://example.org/silent"]}]},
       "text_extra":[{"hashtag":"旅行"}],"stats":{"digg_count":2,"play_count":7}},
      {"id":"22","photo_album":{"photos":[{"urls":["https://example.org/photo"],"width":1080,"height":1920},
        {"urls":["https://example.org/photo2"],"live_video":{"play_addr":{"urls":["https://example.org/clip"]}}}]}},
      {"id":"33","video":{"play_addr":{"urls":[]}}},
      {"id":"66","photo_album":{"photos":[
        {"urls":["https://p3.example.org/a_vvic~tplv-x-origin.image?s=1","https://p9.example.org/a_vvic~tplv-x-origin.image?s=2","https://p3.example.org/a~tplv-rs-v1:1440:2492:q80.jpeg?s=3"],
         "download_urls":["https://p3.example.org/a~water:q80.webp"]},
        {"urls":["https://p3.example.org/b_vvic~tplv-x-origin.image"]},
        {"urls":["https://p3.example.org/c~tplv-sr:q84.webp?from=_vvic"],"live_video":{"play_addr":{"urls":["https://example.org/clip2"]}}}]}},
      {"id":"77","video":{"play_addr":{"urls":["https://example.org/bgm"]}},
       "photo_album":{"photos":[{"urls":["https://p3.example.org/d_vvic~tplv-x-origin.image"]}]}},
      {"id":"44","live_room":{"raw_data":"{\"status\":2,\"id_str\":\"55\",\"stream_url\":{\"hls_pull_url\":\"https://example.org/live\"}}"}}
    ]
    """#)
}

@main struct Run {
    @MainActor static func main() async throws {
        let b = DouyinBridge()
        let defaults = UserDefaults.standard
        defer { defaults.removeObject(forKey: DYOpenDy.preferenceKey) }
        func get(refresh: Bool = false, seed: String? = nil, web: Bool = false) async throws -> [DYAweme] {
            try await b.fetchRecommendations(refresh: refresh, relatedTo: seed, webOnly: web)
        }
        defaults.removeObject(forKey: DYOpenDy.preferenceKey)
        precondition(DYOpenDy.enabled, "on unless the user turned it off")
        defaults.set(false, forKey: DYOpenDy.preferenceKey)
        _ = try await get()
        precondition(b.calls == 1)
        defaults.set(true, forKey: DYOpenDy.preferenceKey)
        let rows = try await get()
        precondition(rows.map(\.id) == ["7711000000000000123", "22", "66", "live_55"], "H.266-only gallery must not become a video")
        let v = rows[0]
        precondition(v.play == "https://example.org/main" && v.playAlt == "https://example.org/alt")
        precondition(v.duration == 24 && v.author.secUid == "sec" && v.userDigged == 1 && v.isCollect == 1)
        precondition(v.hashtagNames == ["旅行"] && v.stats.digg == 2 && v.isAd == true)
        precondition(rows[1].images.count == 2 && rows[1].liveVideos == ["", "https://example.org/clip"])
        precondition(rows[2].images == ["https://p3.example.org/a~tplv-rs-v1:1440:2492:q80.jpeg?s=3",
                                        "https://p3.example.org/c~tplv-sr:q84.webp?from=_vvic"], "skip H.266 images, prefer unwatermarked")
        precondition(rows[2].liveVideos == ["", "https://example.org/clip2"], "live clips stay aligned after dropping a photo")
        precondition(rows[3].live?.roomID == "55")
        precondition(headers == ["next "], "without its own login OpenDy asks as a guest")
        _ = try await get(seed: "22")
        _ = try await get()
        precondition(b.calls == 3, "restricted response must pause SDK and return to web")
        DYOpenDy.reset()
        _ = try await get()
        precondition(b.calls == 3)
        _ = try await get(web: true)
        _ = try await get(refresh: true)
        _ = try await get()
        precondition(b.calls == 6, "empty page must fall back without repeated SDK requests")
        print("PASS OpenDy video, live, gallery, filtering, fallback and cooldown")

        let own = DYOpenDyLogin.shared
        func jar(_ session: String) -> [HTTPCookie] {
            [("sessionid", session, ".douyin.com"), ("ttwid", "root", ".douyin.com"), ("ttwid", "www", "www.douyin.com"),
             ("odin_tt", "o1", ".douyin.com"), ("unrelated", "x", ".douyin.com")].map {
                HTTPCookie(properties: [.name: $0.0, .value: $0.1, .domain: $0.2, .path: "/"])!
            }
        }
        precondition(own.state("777") == .none)
        let web1 = await own.adopt(jar("web"))
        precondition(web1 != nil && own.state("777") == .none, "the web login itself must be refused")
        answer = "account:888"
        let other = await own.adopt(jar("own"))
        precondition(other != nil && own.state("777") == .none, "another account must be refused")
        answer = "account:777"
        let saved = await own.adopt(jar("own"))
        precondition(saved == nil && own.state("777") == .ready && own.state("888") == .none, "kept per account")

        precondition(asked.last?["unrelated"] == "x", "the login check sends the whole jar, as the page would")

        // The login goes out as it was signed in, whatever an answer sets, and only with the SDK's cookies.
        headers = []; hops = #"[{"status":200,"set":[{"name":"odin_tt","value":"o2"},{"name":"ttreq","value":"g"},{"name":"sid_tt"}]}]"#
        _ = try await get()
        hops = "[]"
        _ = try await get()
        let feed = headers.filter { $0.hasPrefix("next") }
        precondition(feed == ["next sessionid=own; odin_tt=o1; ttwid=root", "next sessionid=own; odin_tt=o1; ttwid=root"], "\(feed)")

        // Another account on the phone never sees this login.
        DYAccountStore.shared.currentID = "888"
        headers = []
        _ = try await get()
        precondition(headers == ["next "])
        DYAccountStore.shared.currentID = "777"

        // Douyin stops recognizing it: say so once, drop it, go on as a guest.
        var told = 0
        let watch = own.expired.sink { told += 1 }
        answer = "error"; own.verify("777", now: true)
        try await Task.sleep(for: .milliseconds(200))
        precondition(own.state("777") == .ready, "a network error is not a lost login")
        answer = "login"; own.verify("777", now: true)
        try await Task.sleep(for: .milliseconds(2600))
        precondition(own.state("777") == .lost && told == 1)
        headers = []
        _ = try await get()
        try await Task.sleep(for: .milliseconds(100))
        precondition(headers == ["next "], "a lost login must not be sent again")
        answer = "account:777"
        let again = await own.adopt(jar("own2"))
        precondition(again == nil && own.state("777") == .ready)
        own.clear("777")
        precondition(own.state("777") == .none && own.cookies("777").isEmpty)
        watch.cancel()
        print("PASS OpenDy keeps to its own login")
    }
}
'''
with tempfile.TemporaryDirectory(prefix="douduo-opendy-") as tmp:
    out = Path(tmp)
    src = out / "Check.swift"
    src.write_text("import SwiftUI\n" + model + adapter + login + fixture)
    subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(out / "cache"),
                    str(root / "DYVideoFit.swift"), str(root / "DYHashtag.swift"), str(src),
                    "-o", str(out / "OpenDyFixture")], check=True)
    subprocess.run([str(out / "OpenDyFixture")], check=True)
