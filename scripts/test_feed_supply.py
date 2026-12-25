#!/usr/bin/env python3
"""推荐流供货与反馈：循环看完算看完、后台补货会退避、不感兴趣清同作者、重排后预热跟着换。"""
from source_files import read_source
from pathlib import Path
import subprocess, tempfile

ROOT = Path(__file__).resolve().parents[1] / "DouDuo"
FEED = read_source(ROOT / "DouyinFeedView.swift")
EXTRAS = read_source(ROOT / "DouyinExtras.swift")
HOST = (ROOT / "DYRecommendFeedHost.swift").read_text()
LIFE = (ROOT / "DYFeedLifecycle.swift").read_text()
PLAYER = (ROOT / "ShortVideoPlayer.swift").read_text()

# --- 接线 ---
note = PLAYER[PLAYER.index("private func noteSavedPlayback(completed: Bool)"):]
assert note.index("DDNowPlaying.finish(id)") < note.index("guard offlineContext"), "在线视频播完也要记（放在离线判断前面）"
assert PLAYER.count("noteSavedPlayback(completed: true)") == 3, "三条播放链路播完都要走到"
watch = HOST[HOST.index("func reportWatch(old"):HOST.index("func saveSession()")]
assert watch.index("DDNowPlaying.takeFinished") < watch.index(">= 0.95"), "先看播完过没有，再看进度"
assert 'host.refillIfStuck(reason: "timer"); host.topUp()' in LIFE, "定时器触发后台补货"
top = HOST[HOST.index("func topUp()"):HOST.index("func openSearch()")]
for need in ("appIsActive", "coverHold", "tab == .recommend", "feed.nextTopUp", "background: true", "noteTopUp"):
    assert need in top, f"后台补货缺条件: {need}"
focus = HOST[HOST.index("func focusCurrent()"):HOST.index("func refillIfStuck")]
assert focus.count("focusCurrent()") == 1, "补完不再自己递归（没收获时会没完没了地翻页）"
dislike = HOST[HOST.index("func dislike(_ id: String)"):HOST.index("func feedGrew()")]
assert dislike.index("dropUpcoming(sameAuthorAs") < dislike.index("let next ="), "先清同作者再定下一条"

# --- 运行真实代码 ---
model = FEED[FEED.index("struct DYAweme:"):FEED.index("/// 点赞/收藏的结果")]
feed = FEED[FEED.index("@MainActor\nfinal class DYFeedModel"):FEED.index("private struct DYFeedHostFrameKey")]
playing = EXTRAS[EXTRAS.index("@MainActor enum DDNowPlaying"):EXTRAS.index("// MARK: - 弹幕调度策略")]
skip = FEED[FEED.index("        if let last, last.index == index, last.items.count"):]
skip = skip[:skip.index("        let th = ")]
harness = r"""
@MainActor final class DouyinBridge {
    var calls = 0
    var pages: [[DYAweme]] = []
    var related: [String] = []
    var refreshes = 0
    var web: [Bool] = []
    var webPages: [[DYAweme]] = []
    var beforeResponse: (() -> Void)?
    func fetchRecommendations(refresh: Bool, relatedTo id: String?, webOnly: Bool) async throws -> [DYAweme] {
        calls += 1
        if refresh { refreshes += 1 }
        web.append(webOnly)
        if webOnly, !webPages.isEmpty { return webPages.removeFirst() }
        if let id { related.append(id) }
        beforeResponse?()
        return pages.isEmpty ? [] : pages.removeFirst()
    }
}
enum DYLiveModel { static func log(_ text: String) {} }
private extension Double { func clamped(_ lo: Double, _ hi: Double) -> Double { min(max(self, lo), hi) } }
@MainActor final class Warm {
    static let maxPlayers = 5
    var last: (items: [DYAweme], index: Int, localOnly: Bool)?
    var runs = 0
    func update(_ items: [DYAweme], current index: Int, localOnly: Bool = false) {
__SKIP__
        last = (items, index, localOnly); runs += 1
    }
}
@main struct Verify {
    @MainActor static func main() async {
        var bad = 0
        func check(_ ok: Bool, _ s: String) { print((ok ? "PASS " : "FAIL ") + s); if !ok { bad += 1 } }
        func item(_ id: String, sec: String? = nil, uid: String? = nil, tall: Bool = true, pics: Int = 0, digg: Int = 0) -> DYAweme {
            DYAweme(id: id, desc: "", width: tall ? 1080 : 1920, height: tall ? 1920 : 1080, duration: 30,
                play: pics > 0 ? nil : "https://example.com/" + id, cover: nil, images: (0..<pics).map { "https://example.com/\(id)/\($0)" },
                author: .init(name: "测试", avatar: nil, secUid: sec, uid: uid),
                stats: .init(digg: digg, comment: 0, collect: 0, share: 0), music: "", userDigged: nil, isCollect: nil, hashtagNames: nil)
        }
        // 看完
        let me = UUID()
        DDNowPlaying.note("a", 29, owner: me); DDNowPlaying.finish("a"); DDNowPlaying.note("a", 3, owner: me)
        check(DDNowPlaying.takeFinished("a"), "循环到第二遍开头划走也算看完")
        check(!DDNowPlaying.takeFinished("a"), "取走就清，下次重新算")
        check(!DDNowPlaying.takeFinished("b"), "没播完的不算")
        for i in 0..<50 { DDNowPlaying.finish("x\(i)") }
        check(!DDNowPlaying.takeFinished("x0") && DDNowPlaying.takeFinished("x49"), "只留最近 20 条")
        // 不感兴趣
        let name = "DouDuoFeedSupply." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let m = DYFeedModel(defaults: defaults)
        m.items = [item("0", sec: "S"), item("1", sec: "S"), item("2", sec: "S"), item("3", sec: "T"), item("4", uid: "9")]
        m.pool = [item("5", sec: "S"), item("6", uid: "0"), item("7")]
        check(Set(m.dropUpcoming(sameAuthorAs: m.items[1], after: 1)) == ["2", "5"], "后面和候选池里同作者的拿掉")
        check(m.items.map(\.id) == ["0", "1", "3", "4"] && m.pool.map(\.id) == ["6", "7"], "看过的和别人的不动")
        check(m.dropUpcoming(sameAuthorAs: item("z", uid: "0"), after: 0).isEmpty && m.dropUpcoming(sameAuthorAs: item("z"), after: 0).isEmpty, "作者信息缺失时不误删")
        check(m.dropUpcoming(sameAuthorAs: m.items[3], after: 3).isEmpty, "最后一条不越界")
        // 退避
        let t = Date(timeIntervalSince1970: 1000)
        var waits: [Double] = []
        for _ in 0..<6 { m.noteTopUp(added: 0, now: t); waits.append(m.nextTopUp.timeIntervalSince(t)) }
        check(waits == [10, 20, 40, 60, 60, 60], "没收获逐次拉长 \(waits)")
        m.noteTopUp(added: 2, now: t); check(m.nextTopUp == t, "有收获立刻恢复")
        m.noteTopUp(added: 0, now: t); m.remix(after: 0); check(m.nextTopUp == .distantPast, "换筛选后马上能补")
        for delay in [2.0, 4, 8, 16, 30, 30] {
            m.noteRefill(added: 0, now: t)
            check(m.nextRefill.timeIntervalSince(t) == delay, "到尾空页重试间隔 \(delay) 秒")
        }
        m.noteRefill(added: 1, now: t)
        check(m.nextRefill == t, "到尾补到视频后清除退避")
        // 后台补货
        defaults.set(true, forKey: "douyin_portrait_only_v1")
        check(m.upcomingTarget == 20, "只放竖屏多备")
        let bridge = DouyinBridge(); var shortage = 0
        m.items = [item("p")]; m.pool = []; m.onPortraitShortage = { shortage += 1 }
        bridge.pages = (0..<30).map { [item("w\($0)", tall: false)] }
        let none = await m.loadMore(bridge, background: true)
        check(none == 0 && bridge.calls == 3 && shortage == 0, "后台最多翻 3 页、不弹提示")
        _ = await m.loadMore(bridge)
        check(bridge.calls == 19 && shortage == 1, "划动触发的照旧最多 16 页、有提示")
        bridge.pages = [[item("t1"), item("t2")]]
        let two = await m.loadMore(bridge, background: true)
        check(two == 2 && m.items.map(\.id) == ["p", "t1", "t2"], "补到几条报几条")
        // 空页不能锁住已经有视频的列表；再次调用必须能真的取到下一页。
        let refill = DouyinBridge()
        m.items = [item("a")]; m.pool = []; m.handoffCurrentID = "a"
        let empty = await m.loadMore(refill)
        check(empty == 0 && refill.calls == 3 && !m.loading, "连续空页只试三次并释放加载锁")
        check(refill.related == ["a"], "仅在末尾连续两页无新条目时请求一次相关推荐")
        refill.pages = [[item("a"), item("b"), item("b")]]
        let continued = await m.loadMore(refill, background: true)
        check(continued == 1 && m.items.map(\.id) == ["a","b"], "空页后自动恢复，并在同一页内去重")
        m.reset()
        refill.pages = [[item("a")], [item("a"), item("b"), item("c")]]
        let refreshed = await m.loadMore(refill, excluding: ["a", "b"], refresh: true)
        check(refreshed == 1 && refill.refreshes == 1 && m.items.map(\.id) == ["c"], "刷新首批重复时接着翻，只有首个请求是刷新")
        refill.pages = [[item("late")]]
        refill.beforeResponse = { m.reset() }
        let stale = await m.loadMore(refill)
        check(stale == 0 && m.items.isEmpty && !m.loading, "切换账号后丢弃上一轮响应")
        // 多轮快速翻页，周期性插入三张空页、跨页重复和同页重复。
        let long = DouyinBridge()
        for batch in 0..<40 {
            if batch % 4 == 0 { long.pages += [[], [], []] }
            let page = (0..<6).map { item("v\(batch * 6 + $0)") }
            long.pages.append(page + [page[0], item("v0")])
        }
        for _ in 0..<60 {
            m.handoffCurrentID = m.items.last?.id
            await m.loadMore(long, background: true)
            if long.pages.isEmpty { break }
        }
        check(m.items.map(\.id) == (0..<240).map { "v\($0)" } && m.pool.isEmpty,
              "连续 240 条，10 轮空页后均恢复，顺序不乱且不重复")
        // App 推荐里图文过半：限量、去单图，视频不够用网页推荐补
        defaults.removeObject(forKey: "douyin_portrait_only_v1")
        let app = DouyinBridge(); m.reset()
        for b in 0..<30 {   // 每页 1 多图 + 2 单图 + 1 低赞 + 2 视频
            app.pages.append([item("g\(b)", pics: 3, digg: 500), item("s\(b)a", pics: 1, digg: 9999), item("x\(b)", tall: b % 2 == 0),
                              item("s\(b)b", pics: 1, digg: 9999), item("low\(b)", pics: 3, digg: 99), item("y\(b)")])
            app.webPages.append((0..<6).map { item("w\(b)-\($0)") })
        }
        for _ in 0..<12 { await m.loadMore(app) }
        let at = m.items.indices.filter { !m.items[$0].images.isEmpty }
        let apart = zip(at, at.dropFirst()).map { $1 - $0 - 1 }
        check(m.items.count >= 60 && at.count >= 5 && apart.allSatisfy { $0 >= 9 }, "图文每 10 条最多 1 条 n=\(m.items.count) at=\(at)")
        check(at.allSatisfy { m.items[$0].id.hasPrefix("g") }, "单图和点赞不到 100 的都不出")
        check(app.web.first == false && app.web.contains(true) && zip(app.web, app.web.dropFirst()).allSatisfy { !($0 && $1) },
              "图文过半的下一页改问网页，之后仍先问 App 推荐")
        check(m.pool.filter { !$0.images.isEmpty }.count <= DYFeedModel.galleryStockCap, "图文存货有上限")
        // 已经排得很密的，重排后也按规矩来；当前这条不动
        m.reset(); m.items = (0..<20).map { item("d\($0)", pics: $0 % 2 == 0 ? 3 : 0, digg: 500) }
        m.remix(after: 0)
        check(m.items.first?.id == "d0" && m.items.dropFirst().prefix(9).allSatisfy { $0.images.isEmpty }, "重排后不再连着出图文")
        // 预热
        let w = Warm(); let base = (0..<9).map { item("i\($0)") }
        w.update(base, current: 1); w.update(base, current: 1); check(w.runs == 1, "没变化不重算")
        var far = base; far[8] = item("far"); w.update(far, current: 1); check(w.runs == 1, "预热范围外变了不重算")
        var near = base; near[2] = item("near"); w.update(near, current: 1); check(w.runs == 2, "条数不变、下一条换了要重算")
        w.update(near, current: 8); check(w.runs == 3, "最后一条不越界")
        exit(bad == 0 ? 0 : 1)
    }
}
""".replace("__SKIP__", skip)
with tempfile.TemporaryDirectory(prefix="douduo-feed-supply-") as d:
    d = Path(d)
    (d / "Verify.swift").write_text("import Foundation\nimport SwiftUI\nimport Combine\n" + model + feed + playing + harness)
    subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(d / "m"), str(ROOT / "DYVideoFit.swift"),
                    str(ROOT / "DYHashtag.swift"), str(ROOT / "DYHashtagFilter.swift"), str(d / "Verify.swift"), "-o", str(d / "v")], check=True)
    subprocess.run([str(d / "v")], check=True)
print("PASS feed supply")
