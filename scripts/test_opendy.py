#!/usr/bin/env python3
"""Run the actual Swift OpenDy adapter and JavaScriptCore mapper with a local C stub."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1] / "DouDuo"
feed = (root / "DouyinFeedView.swift").read_text()
adapter = (root / "DYOpenDy.swift").read_text().replace("import DDOpenDy", "")
# The SDK keeps these cookies; dropping some of them gets the login revoked on a phone.
auth = (root.parent / "Vendor/OpenDy/sdk/auth.go").read_text()
wanted = set(re.findall(r'^\t"([\w-]+)":\s+true,', auth, re.M))
sent = adapter[adapter.index("let login = ["):]
assert wanted and wanted == set(re.findall(r'"([\w-]+)"', sent[:sent.index("]\n")])), "cookie list differs from the SDK"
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
enum DYNativeCookies {
    static func load(maxAge: TimeInterval) async -> (header: String, map: [String: String]) {
        ("", ["sessionid":"sample", "ttwid":"visitor", "odin_tt":"odin", "unrelated":"ignore"])
    }
}
enum DYLiveModel { static func log(_ message: String) {} }

func DDOpenDyRequest(_ path: String, _ generation: String, _ header: String, _ action: String,
                     _ id: String) -> UnsafeMutablePointer<CChar>? {
    precondition(header == "sessionid=sample; odin_tt=odin; ttwid=visitor")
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
    }
}
'''
with tempfile.TemporaryDirectory(prefix="douduo-opendy-") as tmp:
    out = Path(tmp)
    src = out / "Check.swift"
    src.write_text("import SwiftUI\n" + model + adapter + fixture)
    subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(out / "cache"),
                    str(root / "DYVideoFit.swift"), str(root / "DYHashtag.swift"), str(src),
                    "-o", str(out / "OpenDyFixture")], check=True)
    subprocess.run([str(out / "OpenDyFixture")], check=True)
