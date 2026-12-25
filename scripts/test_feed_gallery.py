#!/usr/bin/env python3
"""推荐流里的图文：只留多图、有人赞的；起点要杂；隔几条插一条，不动当前条和已备好的两条。"""
from source_files import read_source
from pathlib import Path
import re, subprocess, tempfile

ROOT = Path(__file__).resolve().parents[1] / "DouDuo"
FEED = read_source(ROOT / "DouyinFeedView.swift")
HOST = (ROOT / "DYRecommendFeedHost.swift").read_text()
LIFE = (ROOT / "DYFeedLifecycle.swift").read_text()
API = (ROOT / "DouyinBridge+Gallery.swift").read_text()
SETTINGS = (ROOT / "DYSettingsScreen.swift").read_text()

# --- 接线 ---
assert "host.topUpGalleries()" in LIFE, "定时器补图文"
top = HOST[HOST.index("func topUpGalleries()"):HOST.index("func openSearch()")]
for need in ("appIsActive", "coverHold", "tab == .recommend", "!feed.offlinePlayback", "!refreshing"):
    assert need in top, f"补图文缺条件: {need}"
grew = HOST[HOST.index("func feedGrew()"):HOST.index("func offlineCandidates")]
assert grew.index(".weave(") < grew.index("preloader.update"), "先插图文再预热"
assert "noteFinished(old)" in HOST[HOST.index("func reportWatch(old"):HOST.index("func saveSession()")], "看完的才当起点"
relogin = HOST[HOST.index("func reloadRecommendationsAfterLogin()"):HOST.index("@MainActor func refreshRecommendations")]
assert "DYFeedGallery.shared.reset()" in relogin, "换账号清掉旧存货"
assert "/aweme/v1/web/related/recommend/" in API and "attempts: 1" in API, "用相似推荐接口，失败不连着重试"
assert "DYFeedGallery" not in SETTINGS, "默认就有，不加设置开关"

# --- 运行真实代码 ---
model = FEED[FEED.index("struct DYAweme:"):FEED.index("/// 点赞/收藏的结果")]
feed = FEED[FEED.index("@MainActor\nfinal class DYFeedModel"):FEED.index("private struct DYFeedHostFrameKey")]
harness = r"""
enum DYLiveModel { static func log(_ text: String) {} }
enum DYGalleryError: Error { case verify }
struct Boom: Error {}
@MainActor final class DouyinBridge {
    var asked: [String] = []
    var answer: (String) throws -> [DYAweme] = { _ in [] }
    func fetchRecommendations(refresh: Bool, relatedTo id: String?, webOnly: Bool) async throws -> [DYAweme] { [] }
    func relatedGalleries(_ id: String) async throws -> [DYAweme] { asked.append(id); return try answer(id) }
}
@main struct Verify {
    @MainActor static func main() async {
        var bad = 0
        func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { bad += 1 } }
        func item(_ id: String, pics: Int = 0, digg: Int = 500, by: String? = nil, tags: [String]? = nil, ad: Bool? = nil) -> DYAweme {
            var a = DYAweme(id: id, desc: "", width: 1080, height: 1920, duration: 30,
                play: pics > 0 ? nil : "https://example.com/" + id, cover: nil, images: (0..<pics).map { "https://example.com/\(id)/\($0)" },
                author: .init(name: "测试", avatar: nil, secUid: by ?? "au-" + id, uid: nil),
                stats: .init(digg: digg, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil, hashtagNames: tags)
            a.isAd = ad
            return a
        }
        func videos(_ n: Int, _ p: String = "v") -> [DYAweme] { (0..<n).map { item("\(p)\($0)") } }
        let name = "DouDuoFeedGallery." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        func model(_ items: [DYAweme]) -> DYFeedModel { let m = DYFeedModel(defaults: defaults); m.items = items; return m }
        func gaps(_ items: [DYAweme]) -> [Int] {
            let at = items.indices.filter { !items[$0].images.isEmpty }
            return zip(at, at.dropFirst()).map { $1 - $0 - 1 }
        }

        // 筛选
        check(!DYFeedGallery.wanted(item("a", pics: 1)) && DYFeedGallery.wanted(item("a", pics: 2)), "单张图不要，两张起要")
        check(!DYFeedGallery.wanted(item("a", pics: 3, digg: 99)) && DYFeedGallery.wanted(item("a", pics: 3, digg: 100)), "点赞不到 100 不要")
        check(!DYFeedGallery.wanted(item("a")) && !DYFeedGallery.wanted(item("a", pics: 3, ad: true)), "视频和广告不要")

        // 存货
        var g = DYFeedGallery(); var m = model(videos(12) + [item("dup", pics: 3)])
        let n = g.accept([item("one", pics: 1), item("dup", pics: 3), item("p1", pics: 3, by: "x"), item("p2", pics: 3, by: "x"),
                          item("p3", pics: 3), item("p4", pics: 3)], seed: m.items[0], feed: m)
        check(n == 2 && g.stock.map(\.id) == ["p1", "p3"], "每个起点最多两条、同作者只留一条、列表里有的不要 \(g.stock.map(\.id))")
        DYFeedModel.isSeen = { $0 == "seen" }
        g = DYFeedGallery(); _ = g.accept([item("seen", pics: 3), item("new", pics: 3)], seed: m.items[0], feed: m)
        check(g.stock.map(\.id) == ["new"], "看过的不要")
        DYFeedModel.isSeen = { _ in false }

        // 起点
        g = DYFeedGallery()
        var list = videos(8); list[5] = item("ad", ad: true); list[6] = item("pic", pics: 4); list[7] = item("same", by: "au-v4")
        g.noteFinished("v0")
        let seeds = g.pickSeeds(list, current: 3, liked: ["v2"], limit: 10).map(\.id)
        check(seeds == ["v2", "v4", "v0"], "看完/点赞的和没刷到的交替；划走的、广告、图文、同作者不选 \(seeds)")
        _ = g.accept([], seed: list[2], feed: m)
        check(!g.pickSeeds(list, current: 3, liked: ["v2"], limit: 10).map(\.id).contains("v2"), "问过的不再问")

        // 插入
        check(DYFeedGallery.slot(in: videos(4), current: 0) == nil, "条数不够不插")
        g = DYFeedGallery(); m = model(videos(40))
        for i in 0..<6 { _ = g.accept([item("g\(i)", pics: 3)], seed: item("s\(i)"), feed: m) }
        let placed = g.weave(into: m, current: 0)
        check(placed == 4 && gaps(m.items).allSatisfy { $0 == 9 }, "每 10 条一条 placed=\(placed) gaps=\(gaps(m.items))")
        check(m.items.filter { $0.images.isEmpty }.map(\.id) == videos(40).map(\.id), "视频顺序不变、一条不少")
        check(g.weave(into: m, current: 0) == 0, "插过了不重复插")
        g = DYFeedGallery(); m = model(videos(30)); _ = g.accept([item("g", pics: 3)], seed: item("s"), feed: m)
        _ = g.weave(into: m, current: 20)
        check(m.items.firstIndex { $0.id == "g" } == 23, "当前条和紧跟的两条不动")
        g = DYFeedGallery(); m = model(videos(12)); m.items[7] = item("own", pics: 3); _ = g.accept([item("g", pics: 3)], seed: item("s"), feed: m)
        check(g.weave(into: m, current: 0) == 0, "推荐自己带了图文就不挤着插")
        g = DYFeedGallery(); m = model(videos(8)); _ = g.accept([item("g", pics: 3, by: "au-v5")], seed: item("s"), feed: m)
        check(g.weave(into: m, current: 0) == 0 && g.stock.count == 1, "同作者刚出现过就先留着")
        g = DYFeedGallery(); m = model(videos(20)); m.items[0] = item("cat", pics: 3, tags: ["猫"])
        _ = g.accept([item("cat2", pics: 3, tags: ["猫"]), item("trip", pics: 3, tags: ["旅行"])], seed: item("s"), feed: m)
        _ = g.weave(into: m, current: 0)
        check(m.items.first { ["cat2", "trip"].contains($0.id) }?.id == "trip", "同话题不连着出")
        // 横屏只放横屏视频时、离线时不插
        g = DYFeedGallery(); m = model(videos(20)); _ = g.accept([item("g", pics: 3)], seed: item("s"), feed: m)
        defaults.set(60, forKey: "douyin_short_only_v1"); m.screenWide = true
        check(g.weave(into: m, current: 0) == 0, "只放横屏时不插"); m.screenWide = false
        m.offlinePlayback = true; check(g.weave(into: m, current: 0) == 0, "离线不插"); m.offlinePlayback = false
        check(g.weave(into: m, current: 0) == 1, "恢复后照插")
        defaults.removeObject(forKey: "douyin_short_only_v1")

        // 请求
        let b = DouyinBridge()
        g = DYFeedGallery(); m = model(videos(10)); b.answer = { [item("r-" + $0, pics: 3), item("q-" + $0, pics: 3)] }
        await g.topUp(b, feed: m, current: 0)
        check(b.asked.count == 1 && g.stock.count == 2, "够了就停 asked=\(b.asked.count)")
        await g.topUp(b, feed: m, current: 0); check(b.asked.count == 1, "有存货不再要")
        g = DYFeedGallery(); b.asked = []; m.pool = [item("left", pics: 3)]
        await g.topUp(b, feed: m, current: 0); check(b.asked.isEmpty, "推荐自己带的图文还有剩，不再去要"); m.pool = []
        g = DYFeedGallery(); b.asked = []; b.answer = { _ in throw DYGalleryError.verify }
        await g.topUp(b, feed: m, current: 0); let wait = g.nextRound.timeIntervalSinceNow
        check(b.asked.count == 1 && wait > 1700, "遇到验证立刻停、停半小时")
        await g.topUp(b, feed: m, current: 0); check(b.asked.count == 1, "停的时候不再发")
        g = DYFeedGallery(); b.answer = { _ in throw Boom() }
        await g.topUp(b, feed: m, current: 0); check((200...300).contains(g.nextRound.timeIntervalSinceNow), "其他错误停 5 分钟")
        g = DYFeedGallery(); let t = Date(timeIntervalSince1970: 0); var w: [Double] = []
        for _ in 0..<6 { g.noteRound(added: 0, now: t); w.append(g.nextRound.timeIntervalSince(t)) }
        check(w == [30, 60, 120, 240, 300, 300], "没收获逐次拉长 \(w)")
        g.reset(); check(g.nextRound == .distantPast && g.stock.isEmpty, "换账号重来")
        exit(bad == 0 ? 0 : 1)
    }
}
"""
with tempfile.TemporaryDirectory(prefix="douduo-feed-gallery-") as d:
    d = Path(d)
    gallery = (ROOT / "DYFeedGallery.swift").read_text().replace("enum DYGalleryError: Error { case verify }", "")
    (d / "Verify.swift").write_text("import Foundation\nimport SwiftUI\nimport Combine\n" + model + feed + gallery + harness)
    subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(d / "m"), str(ROOT / "DYVideoFit.swift"),
                    str(ROOT / "DYHashtag.swift"), str(ROOT / "DYHashtagFilter.swift"), str(d / "Verify.swift"), "-o", str(d / "v")], check=True)
    subprocess.run([str(d / "v")], check=True)
print("PASS feed gallery")
