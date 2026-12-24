#!/usr/bin/env python3
"""Read-only menu checks + execute the real Swift feed policy in isolation.

No network, UIKit, simulator, account writes or send callbacks are executed.
SwiftUI wrappers and DYAweme below are test adapters, not API responses.
"""
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
FEED = (ROOT / "DouDuo/DouyinFeedView.swift").read_text()
UPSTREAM_ROOT = FEED[FEED.index("struct DYUpstreamFeedScreen:"):FEED.index("enum DDAppVersion")]
UPSTREAM_PAGE = FEED[FEED.index("struct DYUpstreamVideoPage:"):FEED.index("enum DYFormat {")]
EXTRAS = (ROOT / "DouDuo/DouyinExtras.swift").read_text()


def block(source, marker):
    start = source.index(marker)
    opening = source.index("{", start)
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[start:end]


def menu_content(source, title):
    for match in re.finditer(r"\bMenu \{", source):
        candidate = block(source[match.start():], "Menu")
        tail = source[match.start() + len(candidate):]
        if re.match(r'\s*label:\s*\{\s*Label\("' + re.escape(title) + r'",', tail):
            return candidate
    raise AssertionError("Menu not found: " + title)


class MenuPolicyTests(unittest.TestCase):
    def test_legacy_direction_state_removed(self):
        for token in ("douyin_portrait_ratio_v1", "douyin_portrait_only_v2",
                      "portraitRatio", "mixLabel", "竖屏占比", "douyin.mix",
                      "douyin_short_ratio_portrait_v1", "douyin_short_ratio_landscape_v1",
                      "shortRatio", "isShort(", "wantedShort"):
            self.assertNotIn(token, FEED)

    def test_live_module_menu_actions_follow_the_selected_module(self):
        live = block(FEED, "private var liveMoreItems: [DYMoreAction]")
        self.assertIn("publishLiveModule(.followedLive)", live)
        self.assertIn("publishLiveModule(.discover)", live)
        room = (ROOT / "DouDuo/DouyinLiveRoom.swift").read_text()
        preview = room.split("if !model.entered", 1)[1].split("if placement.role", 1)[0]
        self.assertIn("previewChrome(in: geo, pane: shown.interaction)", preview)
        self.assertNotIn("DYRailReservedNudge", preview)
        chrome = block(room, "private func previewChrome")
        self.assertIn("containedInsets", chrome)
        self.assertIn("avatarStripInsets", chrome)
        self.assertIn("case .followedLive:", room)
        self.assertNotIn("case .followed:", room)
        followed = room.split("case .followedLive:", 1)[1].split("case .discover:", 1)[0]
        self.assertIn("followStripExpanded = true", followed)
        self.assertNotIn("showFollowLive = true", followed)
        self.assertIn("showDiscover = false", followed)
        discover = room.split("case .discover:", 1)[1].split(".onChange(of: classicPreviewChrome)", 1)[0]
        self.assertIn("followStripExpanded = false", discover)
        self.assertIn("showDiscover = true", discover)
        self.assertIn("live.follow.strip.close", room)
        self.assertIn("DYFollowLiveSheet(bridge: bridge)", room)
        self.assertIn("DYRailReservedNudge()", room.split("private struct DYLiveRoomPage", 1)[1])
        self.assertIn("followStrip", preview)
        self.assertLess(preview.index("railFollowDismiss"), preview.index("followStrip(scrollTail:"))
        strip = preview.split("followStrip(scrollTail:", 1)[1]
        self.assertLess(strip.index(".padding(.top, 8)"), strip.index("if showDiscover"))
        dismiss = block(room, "private var railFollowDismiss")
        self.assertIn("DYLivePreviewChrome.minTapHeight", dismiss)
        self.assertNotIn("ddGlassCapsule", dismiss)
        panel = block(room, "private var discoverPanel")
        self.assertIn("live.discover.close", panel)
        self.assertNotIn("发现更多", panel)
        pick = block(room, "private func pickCategory")
        self.assertIn("showDiscover = false", pick)
        self.assertIn("func dismissPreviewOverlays()", room)

    def test_current_item_menu(self):
        # 长按视频和半折叠「更多」都是系统菜单，共用一份内容
        self.assertIn("Menu { DYMoreMenuContent(items: moreItems) }", block(UPSTREAM_PAGE, "private func moreMenu"))
        self.assertIn("contextMenu: immersed ? nil : { moreItems }", UPSTREAM_PAGE)
        gesture = (ROOT / "DouDuo/PlayerGestureView.swift").read_text()
        self.assertIn("UIContextMenuInteraction(delegate: c)", gesture)
        self.assertIn("(0.3...0.7).contains(x)", gesture)
        items = block(UPSTREAM_PAGE, "private var moreItems: [DYMoreAction]")
        self.assertEqual(items.count('"不感兴趣"'), 1)
        for token in ('"douyin.quick.speed"', "muted.toggle()", "bgPlay.toggle()", "autoNext.toggle()",
                      '"douyin.quick.autonext"', '"发弹幕"', "dm.showInput = true", "danmakuFocused = true",
                      "DYVideoFit.moreIdentifier", '"下载"', '"稍后再看"', '"设置"'):
            self.assertIn(token, items)
        self.assertLess(items.index('"发弹幕"'), items.index('"设置"'))
        every = "".join(p.read_text() for p in (ROOT / "DouDuo").glob("*.swift"))
        for gone in ("DYMorePanel", "DYMoreBubble", "DYConceptMoreItem", "minimalModuleButton", "layoutAModuleButton"):
            self.assertNotIn(gone, every)
        # 按钮列：全屏（铺满）键换成转发
        rail = block(UPSTREAM_PAGE, "private func railSlots")
        self.assertNotIn("DYRailSlot.fit", rail)
        self.assertIn('id: "douyin.share"', rail)

    def test_danmaku_settings_only_in_settings_screen(self):
        self.assertNotIn("struct DYDanmakuOptions", EXTRAS)
        screen = (ROOT / "DouDuo/DYSettingsScreen.swift").read_text()
        for token in ('Toggle("显示弹幕"', 'Picker("弹幕密度"'):
            self.assertIn(token, screen)

    def test_settings_paths_and_duration_preferences(self):
        screen = (ROOT / "DouDuo/DYSettingsScreen.swift").read_text()
        order = ['Text("播放")', 'Text("推荐")', 'Text("私信")', 'Text("储存")', 'Text("帮助")']
        self.assertNotIn("刷新推荐", screen)
        for section in order:
            self.assertIn(section, screen)
        idx = [screen.index(t) for t in order]
        self.assertEqual(idx, sorted(idx), "设置分组顺序")
        # 短视频占比删除
        for gone in ('"douyin_autoplay_v1"', '"douyin_muted_v1"', '"douyin_autofit_v1"', '"douyin_bg_play_v1"',
                     "short_ratio", "短视频占比", "ratioChoices", 'Toggle("静音"', 'Toggle("自动连播"', 'Toggle("铺满宽度',
                     'Toggle("听书模式', "$autoNext", "$muted", "$autoFit", "$backgroundPlay"):
            self.assertNotIn(gone, screen)
        for token in (
                      "DYHashtagFilterScreen(currentTags: [], embedded: true)",
                      '"douyin_danmaku_v1"', "DYDanmakuPolicy.densityKey",
                      "DYStorageScreen(", "DYOfflineDownloadScreen(candidateSource:", "DDUpdateChecker.repoURL",
                      "DDAppVersion.display"):
            self.assertIn(token, screen)
        self.assertEqual(FEED.count(".environment(\\.dyOpenSettings, { showSettings = true })"), 1)
        self.assertEqual(FEED.count("DYSettingsScreen(onCacheCleared: { focusCurrent() },"), 1)
        load = block(FEED, "func loadMore(_ bridge:")
        self.assertIn("added += fill(want - added)", load)

    def test_web_feed_uses_recommend_endpoint_only(self):
        fetch = block(FEED, "func fetchFeed()")
        self.assertIn("Self.tabFeedJS", fetch)
        self.assertNotIn("feedJS,", fetch.replace("tabFeedJS", ""))
        self.assertIn("/aweme/v1/web/tab/feed/", FEED)
        self.assertNotIn("private static let feedJS", FEED)
        self.assertNotIn("DYFeedSource", FEED)

    def test_execute_extracted_swift_model(self):
        # Compile production properties + policy/fill/pick/remix/trim, excluding all network code.
        model = FEED[FEED.index("final class DYFeedModel:"):FEED.index("    /// background = 停在一条上时的后台补货")]
        model += "}\n"
        adapters = r'''
import Foundation
protocol ObservableObject {}
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value
}
let suiteName = "DouDuo.MenuPolicyRegression." + UUID().uuidString
let preferences = UserDefaults(suiteName: suiteName)!
@propertyWrapper struct AppStorage<Value> {
    let key: String
    let fallback: Value
    init(wrappedValue: Value, _ key: String) { self.key = key; fallback = wrappedValue }
    var wrappedValue: Value {
        get { preferences.object(forKey: key) as? Value ?? fallback }
        nonmutating set { preferences.set(newValue, forKey: key) }
    }
}
enum DYLiveModel { static func log(_ text: String) {} }
// Explicit in-memory policy fixtures, not captured or synthesized platform responses.
struct DYAweme {
    let id: String
    var desc: String = ""
    var hashtagNames: [String]? = nil
    var images: [String] = []
    var isTallFrame: Bool = false
    var duration: Double = 60
    var live: Int? = nil  // 推荐直播条目（只用来判空，见 withoutDisabledLive）
    var isAd: Bool? = nil  // 推荐广告标记（withoutDisabledLive 按「推荐里显示广告」过滤）
    struct Stats { var digg = 0 }
    var stats = Stats()  // 图文按点赞数筛（galleryWanted）
}
'''
        checks = r'''
defer { preferences.removePersistentDomain(forName: suiteName) }
// 1) 默认：竖着看、横着看都按推荐原顺序
for wide in [false, true] {
    preferences.removePersistentDomain(forName: suiteName)
    let feed = DYFeedModel(defaults: preferences)
    feed.screenWide = wide
    feed.pool = (0..<10).map { DYAweme(id: "p\($0)", isTallFrame: $0 % 5 == 0) }
    precondition(!feed.landscapeOnlyActive && !feed.portraitOnlyActive)
    precondition(feed.fill(6) == 6 && feed.items.map(\.id) == (0..<6).map { "p\($0)" }, "keep recommended order")
}
// 2) 只刷短视频 + 横着看：只取横屏，保持原顺序，竖屏留在候选池
preferences.set(180, forKey: "douyin_short_only_v1")
let wide = DYFeedModel(defaults: preferences)
wide.screenWide = true
wide.pool = (0..<20).map { DYAweme(id: "w\($0)", isTallFrame: $0 % 2 == 0) }
precondition(wide.landscapeOnlyActive && wide.fill(20) == 10)
precondition(wide.items.map(\.id) == (0..<20).filter { $0 % 2 == 1 }.map { "w\($0)" })
precondition(wide.pool.allSatisfy(DYFeedModel.isPortrait) && wide.pool.count == 10)
// 3) 转回竖着看，池里留着的竖屏按原顺序接着放
wide.screenWide = false
precondition(wide.fill(3) == 3 && wide.items.suffix(3).map(\.id) == ["w0", "w2", "w4"])
// 4) 竖屏时只放竖屏视频：横屏留在池里，图文算竖屏，但要隔够条数才放
preferences.set(true, forKey: "douyin_portrait_only_v1")
let tall = DYFeedModel(defaults: preferences)
tall.pool = [DYAweme(id: "wide"), DYAweme(id: "gallery", images: ["fixture"]), DYAweme(id: "tall", isTallFrame: true)]
precondition(tall.portraitOnlyActive && tall.fill(9) == 1 && tall.items.map(\.id) == ["tall"] && tall.pool.map(\.id) == ["wide", "gallery"])
tall.pool += (0..<4).map { DYAweme(id: "t\($0)", isTallFrame: true) }
precondition(tall.fill(9) == 5 && tall.items.last?.id == "gallery" && tall.pool.map(\.id) == ["wide"])
// 5) remix：当前条不动，后面的按当前规则重排
let remix = DYFeedModel(defaults: preferences)
remix.items = [DYAweme(id: "current", isTallFrame: true), DYAweme(id: "upcoming-tall", isTallFrame: true), DYAweme(id: "upcoming-wide")]
remix.screenWide = true
remix.remix(after: 0)
precondition(remix.items.map(\.id) == ["current", "upcoming-wide"] && remix.pool.map(\.id) == ["upcoming-tall"])
remix.screenWide = false
remix.remix(after: 0)
precondition(remix.items.map(\.id) == ["current", "upcoming-tall"] && remix.pool.map(\.id) == ["upcoming-wide"])
print("PASS recommended order; landscape-only when short+wide; portrait-only; pool kept across rotation; remix; gallery classification")
'''
        scratch = Path(tempfile.gettempdir())
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="menu-policy-", dir=scratch) as folder:
            source = Path(folder) / "Policy.swift"
            hashtags = (ROOT / "DouDuo/DYHashtag.swift").read_text()
            filters = (ROOT / "DouDuo/DYHashtagFilter.swift").read_text()
            fit = (ROOT / "DouDuo/DYVideoFit.swift").read_text()
            source.write_text(fit + adapters + hashtags + filters + model + checks)
            result = subprocess.run(["swift", str(source)], text=True, capture_output=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        print(result.stdout.strip())


if __name__ == "__main__":
    unittest.main(verbosity=2)
