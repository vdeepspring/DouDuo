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
UPSTREAM_ROOT = FEED[FEED.index("struct DYUpstreamFeedScreen:"):FEED.index("enum DDChromeMode:")]
UPSTREAM_PAGE = FEED[FEED.index("struct DYUpstreamVideoPage:"):FEED.index("struct DYClassicVideoPage:")]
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

    def test_module_menu_has_messages_and_mine_entries(self):
        menu = block(FEED, "private func minimalModuleButton")
        tail = menu.split('minimalMenuRow("搜索"', 1)[1]
        self.assertIn('minimalMenuRow("信息"', tail)
        self.assertIn('"douyin.module.messages"', tail)
        self.assertIn('minimalMenuRow("我的"', tail)
        info = tail.split('minimalMenuRow("信息"', 1)[1].split('minimalMenuRow("我的"', 1)[0]
        self.assertIn("messagesStartOnMine = false; showMessages = true", info)
        self.assertIn("noticeUnread > 0", info)

    def test_live_module_menu_actions_follow_the_selected_module(self):
        menu = block(FEED, "private func minimalModuleButton")
        live = menu.split("if tab == .live", 1)[1]
        self.assertLess(live.index("我的关注"), live.index('minimalMenuRow("搜索"'))
        self.assertLess(live.index("发现更多"), live.index('minimalMenuRow("搜索"'))
        self.assertIn("douyin.module.live.follow", live)
        self.assertIn("douyin.module.live.discover", live)
        self.assertIn("queueLiveModule(.followedLive)", live)
        self.assertIn("queueLiveModule(.discover)", live)
        after_live = live.split('minimalMenuRow("搜索"', 1)[1]
        self.assertNotIn("我的关注", after_live)
        self.assertNotIn("发现更多", after_live)
        self.assertIn("publishQueuedLiveModule()", menu)
        self.assertNotIn("NotificationCenter", menu)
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
        self.assertIn("if classicPreviewChrome", preview)
        self.assertIn("discoverBar", preview)
        self.assertIn("followStrip", preview)
        self.assertLess(preview.index("railFollowDismiss"), preview.index("followStrip(scrollTail:"))
        strip = preview.split("followStrip(scrollTail:", 1)[1]
        self.assertLess(strip.index(".padding(.top, 10)"), strip.index("if showDiscover"))
        dismiss = block(room, "private var railFollowDismiss")
        self.assertIn("DYLivePreviewChrome.minTapHeight", dismiss)
        self.assertNotIn("ddGlassCapsule", dismiss)
        self.assertNotIn("discoverBar", preview.split("} else if followStripExpanded", 1)[1].split("if followStripExpanded", 1)[0])
        self.assertIn("classicPreviewChrome: !chromeMode.usesRail", FEED)
        panel = block(room, "private var discoverPanel")
        self.assertIn("live.discover.close", panel)
        self.assertIn("!classicPreviewChrome", panel)
        self.assertNotIn("发现更多", panel)
        pick = block(room, "private func pickCategory")
        self.assertIn("if !classicPreviewChrome", pick)
        self.assertIn("showDiscover = false", pick)
        self.assertIn("func dismissPreviewOverlays()", room)

    def test_top_bar_icons_and_hit_targets(self):
        tabsRow = block(UPSTREAM_ROOT, "private func topBarRow")
        self.assertIn("ForEach(DYTab.allCases", tabsRow)
        # 自改：「信息」和头像从顶栏挪到右侧竖栏（DYRailAccountCapsule，点赞胶囊上面），顶栏只剩页签
        self.assertNotIn('showMessages = true', tabsRow)
        self.assertNotIn('showMine = true', tabsRow)
        self.assertIn("max(topNudge, DYDuoMetrics.windowRightInset)", UPSTREAM_ROOT)
        self.assertIn("openMessages: { showMessages = true }, openMine: { showMine = true }", UPSTREAM_ROOT)
        self.assertIn("noticeUnread > 0", UPSTREAM_ROOT)
        rail = (ROOT / "DouDuo/DYRailCapsule.swift").read_text()
        top = rail[rail.index("struct DYRailAccountCapsule"):rail.index("struct DYRailCapsule: View")]
        self.assertIn('"douyin.messages.rail"', top)
        self.assertIn('"douyin.mine.rail"', top)
        self.assertIn("account.unread", top)
        self.assertIn("DYRailAccountCapsule(account: railAccount)", UPSTREAM_PAGE)
        self.assertIn("theme.status.danger", top)
        # 头像在上、信息在下
        self.assertLess(top.index('"douyin.mine.rail"'), top.index('"douyin.messages.rail"'))

    def test_xhs_style_share_and_comments(self):
        """自改（小红书式）：分享面板贴底、关闭在左「分享至」居中、所有界面有下载；评论区竖屏视频也缩到上方、实底、标题靠左。"""
        panel = (ROOT / "DouDuo/DouyinForwardPanel.swift").read_text()
        self.assertIn('Text("分享至")', panel)
        self.assertIn("HStack { closeButton; Spacer(minLength: 0) }", panel)
        msgs = (ROOT / "DouDuo/DouyinMessages.swift").read_text()
        self.assertIn(".frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)", msgs)
        self.assertIn('result.append(.init(id: "download", title: saving ? "保存中…" : "下载", symbol: "arrow.down.to.line"))\n', msgs)
        duo = (ROOT / "DouDuo/DouyinDuoLayout.swift").read_text()
        self.assertIn("aweme.videoAspect.isFinite && aweme.videoAspect > 0", duo)
        self.assertIn("opaque: true, onClose: onClose", duo)
        self.assertIn('"共 \\(DYFormat.count(total)) 条评论"', FEED)
        self.assertIn('"留下你的想法吧"', FEED)
        # 官网朋友行没就绪前，先用缓存头像顶上（不假装能发送）
        self.assertIn("DYForwardCachedRow(contacts: Array(model.contacts.prefix(12)), avatar: avatar)", msgs)
        self.assertIn('model.pickStatus = "正在连上抖音，马上就能发送…"', msgs)
        self.assertIn("DDFWDTIME pickerReady=", msgs)
        # 面板先弹出来再建网页；登录后空闲时预热分享网页
        self.assertIn("if accountPrepared && webAllowed {", msgs)
        self.assertIn("func prewarm(scope: String)", msgs)
        # 进出场：不用系统全屏弹层的上滑（会把遮罩整块推上来），遮罩淡入淡出、面板自己滑
        self.assertIn("withTransaction(t) { showing = true }", msgs)
        self.assertIn(".opacity(slidIn ? 0.24 : 0)", msgs)
        self.assertIn(".offset(y: slidIn ? 0 : geo.size.height)", msgs)
        # 操作行一打开就给全，不等账号准备好（否则面板滑到一半长高，像卡一下）；建网页等动画落定
        self.assertNotIn("accountPrepared ? actions : []", msgs)
        self.assertIn("DispatchQueue.main.async { attachWeb() }", msgs)
        self.assertIn("withTransaction(t) { dismiss() }", msgs)
        sync = (ROOT / "DouDuo/DYConversationSync.swift").read_text()
        self.assertIn("DYForwardWebModel.cachedNative.prewarm(scope: scope)", sync)

    def test_current_item_menu(self):
        menu = block(UPSTREAM_PAGE, "private func moreMenu")
        quick = block(menu, "ControlGroup")
        # 自改：转发单独成胶囊里的「分享」格，「更多」也是胶囊里的一格；收藏、搜索收进「更多」
        self.assertNotIn("DYForwardMenu", quick)
        slots = block(UPSTREAM_PAGE, "private func railSlots")
        self.assertIn('DYRailSlot(id: "douyin.share", icon: "arrowshape.turn.up.right"', slots)
        self.assertIn('DYRailSlot.menu(id: "douyin.more", icon: "ellipsis"', slots)
        self.assertNotIn('"douyin.collect"', slots)
        self.assertNotIn("onSearch", slots)
        self.assertIn("forward?()", slots)
        self.assertIn("DYCopyVideoLink.copy(item)", slots)
        self.assertNotIn("moreMenu(fg)", UPSTREAM_PAGE)
        self.assertIn('"douyin.collect"', quick)
        self.assertIn('"douyin.search"', quick)
        self.assertIn('"下载"', quick)
        self.assertNotIn("ShareLink", menu)
        self.assertNotIn("danmaku", quick.lower())
        self.assertLess(quick.index('"douyin.collect"'), quick.index('"不感兴趣"'))
        self.assertLess(quick.index('"不感兴趣"'), quick.index('"下载"'))
        self.assertNotIn("role: .destructive", quick)
        self.assertEqual(menu.count('"不感兴趣"'), 1)
        # 表层：倍速 / 静音 / 听书 / 自动连播 + 发弹幕；刷新推荐、弹幕设置、界面都只在设置页
        for token in ('"douyin.quick.speed"', "$muted", "$bgPlay", "$autoNext", '"douyin.quick.autonext"',
                      '"发弹幕"', "dm.showInput = true", "danmakuFocused = true", "moreExtras"):
            self.assertIn(token, menu)
        for gone in ("DYDanmakuOptions", "$chromeModeRaw", '"刷新推荐"', "界面模式"):
            self.assertNotIn(gone, menu)
        self.assertLess(menu.index('"发弹幕"'), menu.index("moreExtras"))

    def test_danmaku_settings_only_in_settings_screen(self):
        self.assertNotIn("struct DYDanmakuOptions", EXTRAS)
        screen = (ROOT / "DouDuo/DYSettingsScreen.swift").read_text()
        for token in ('Toggle("显示弹幕"', 'Picker("弹幕密度"'):
            self.assertIn(token, screen)

    def test_settings_paths_and_duration_preferences(self):
        # 刷新推荐 / 弹幕 / 界面都在设置页。
        upstream = block(UPSTREAM_ROOT, "private func moreExtrasMenu")
        classic = block(FEED, "    private var moreExtrasMenu: some View")
        for menu in (upstream, classic):
            self.assertIn("DYSettingsButton()", menu)
            for gone in ("DYHashtagFilterButton", "Label(\"设置\"", "$cacheCount", "播放设置", "内容偏好",
                         '"刷新推荐"', "DYChromeModePicker", "DYDanmakuOptions"):
                self.assertNotIn(gone, menu)
            self.assertNotIn("@State", menu)
        # 经典顶栏「更多」表层：静音 / 听书 / 自动连播
        self.assertIn("$muted", classic)
        self.assertIn("$bgPlay", classic)
        self.assertIn("$autoNext", classic)
        self.assertLess(classic.index("$bgPlay"), classic.index("DYSettingsButton()"))
        self.assertNotIn("struct DYChromeModePicker", FEED)
        screen = (ROOT / "DouDuo/DYSettingsScreen.swift").read_text()
        order = ['Text("界面")', 'Text("播放")', 'Text("推荐")', 'Text("存储")', 'Text("关于")']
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
        for token in ("DYVideoAmbient.key",
                      "DYHashtagFilterScreen(currentTags: [], embedded: true)",
                      '"douyin_danmaku_v1"', "DYDanmakuPolicy.densityKey",
                      "DYStorageScreen(", "DYOfflineDownloadScreen(candidateSource:", "DDUpdateChecker.repoURL",
                      "DDAppVersion.display", "DDChromeMode.key"):
            self.assertIn(token, screen)
        self.assertEqual(FEED.count(".environment(\\.dyOpenSettings, { showSettings = true })"), 2)
        self.assertEqual(FEED.count("DYSettingsScreen(onCacheCleared: { focusCurrent() },"), 2)
        # 经典长按面板只留当前视频相关：铺满 / 静音 / 听书 / 自动连播 / 不感兴趣 / 倍速 / 发弹幕
        panel = (ROOT / "DouDuo/DYVideoOptionsPanel.swift").read_text()
        for token in ('"douyin.options.fit"', '"douyin.options.muted"', '"douyin.options.bgplay"', '"douyin.options.autonext"',
                      '"douyin.dislike"', '"douyin.options.rate.', '"发弹幕"', '"douyin.options.settings"'):
            self.assertIn(token, panel)
        for gone in ("ambientLevel", "landscapeOnly", "portraitRatio", "landscapeRatio",
                     "danmakuEnabled", "弹幕密度", "内容偏好"):
            self.assertNotIn(gone, panel)
        load = block(FEED, "func loadMore(_ bridge:")
        self.assertIn("added += fill(want - added)", load)
        # 凑不齐才放宽，横屏限定不放宽
        self.assertIn("if added == 0, !landscapeOnlyActive { added += fill(want, relaxed: true) }", load)
        self.assertIn("static let portraitTarget = 0.7", FEED)

    def test_feed_uses_recommend_endpoint_only(self):
        fetch = block(FEED, "func fetchFeed()")
        self.assertIn("Self.tabFeedJS", fetch)
        self.assertNotIn("feedJS,", fetch.replace("tabFeedJS", ""))
        self.assertIn("/aweme/v1/web/tab/feed/", FEED)
        self.assertNotIn("private static let feedJS", FEED)
        self.assertNotIn("DYFeedSource", FEED)

    def test_execute_extracted_swift_model(self):
        # Compile production properties + policy/fill/pick/remix/trim, excluding all network code.
        model = FEED[FEED.index("final class DYFeedModel:"):FEED.index("    func loadMore(_ bridge:")]
        model += "}\n"
        clamp = block(FEED, "private extension Double")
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
}
'''
        checks = r'''
defer { preferences.removePersistentDomain(forName: suiteName) }
// 1) 竖屏 / 横屏限定关闭：约 70% 竖屏均匀穿插，首条竖屏，同方向内保持推荐原顺序
for (wide, only) in [(false, false), (false, true), (true, false)] {
    preferences.removePersistentDomain(forName: suiteName)
    preferences.set(only, forKey: "douyin_wide_landscape_v1")
    let feed = DYFeedModel()
    feed.portraitMix = true   // 11-24 起默认关，这里显式打开测穿插
    feed.screenWide = wide
    // 接口式素材：竖屏只占 1/5
    feed.pool = (0..<100).map { DYAweme(id: "r\($0)", isTallFrame: $0 % 5 == 0) }
    let tallOrder = feed.pool.filter(DYFeedModel.isPortrait).map(\.id)
    let wideOrder = feed.pool.filter { !DYFeedModel.isPortrait($0) }.map(\.id)
    precondition(!feed.landscapeOnlyActive && feed.targetRatio == 0.7)
    let n = feed.fill(20)
    precondition(n == 20, "filled \(n) wide=\(wide) only=\(only)")
    precondition(DYFeedModel.isPortrait(feed.items[0]), "first should be portrait")
    let tall = feed.items.filter(DYFeedModel.isPortrait)
    precondition(tall.count == 14, "portrait \(tall.count)/20")
    precondition(tall.map(\.id) == Array(tallOrder.prefix(14)), "portrait order changed")
    precondition(feed.items.filter { !DYFeedModel.isPortrait($0) }.map(\.id) == Array(wideOrder.prefix(6)), "landscape order changed")
    // 竖屏用完：严格比例停住等下一页，relaxed 才按原顺序补
    let more = feed.fill(20)
    precondition(more < 20 && !feed.pool.contains(where: DYFeedModel.isPortrait), "strict fill should stop when portraits run out: \(more)")
    let before = feed.items.count
    precondition(feed.fill(5, relaxed: true) == 5 && feed.items.count == before + 5)
}
// 2) 横着看 + 只放横屏：只取横屏，保持横屏之间的原顺序，竖屏留在候选池
preferences.removePersistentDomain(forName: suiteName)
let wide = DYFeedModel()
wide.screenWide = true
wide.landscapeWhenWide = true
wide.pool = (0..<20).map { DYAweme(id: "w\($0)", isTallFrame: $0 % 2 == 0) }
precondition(wide.landscapeOnlyActive)
precondition(wide.fill(20) == 10)
precondition(wide.items.map(\.id) == (0..<20).filter { $0 % 2 == 1 }.map { "w\($0)" })
precondition(wide.pool.allSatisfy(DYFeedModel.isPortrait) && wide.pool.count == 10)
// 3) 关掉横屏限定后，池里留着的竖屏按原顺序接着放
wide.landscapeWhenWide = false
precondition(!wide.landscapeOnlyActive && wide.fill(3, relaxed: true) == 3 && wide.items.suffix(3).map(\.id) == ["w0", "w2", "w4"])
// 4) remix：当前条不动，后面的按当前规则重排
let remix = DYFeedModel()
remix.portraitMix = true   // 原用例假设 70% 竖屏开着：关掉限定后按竖屏优先重排
remix.items = [DYAweme(id: "current", isTallFrame: true), DYAweme(id: "upcoming-tall", isTallFrame: true), DYAweme(id: "upcoming-wide")]
remix.screenWide = true
remix.landscapeWhenWide = true
remix.remix(after: 0)
precondition(remix.items.map(\.id) == ["current", "upcoming-wide"])
precondition(remix.pool.map(\.id) == ["upcoming-tall"])
remix.landscapeWhenWide = false
remix.remix(after: 0)
precondition(remix.items.map(\.id) == ["current", "upcoming-tall", "upcoming-wide"], "\(remix.items.map(\.id))")
precondition(DYFeedModel.isPortrait(DYAweme(id: "gallery", images: ["fixture"])))
// 5) 「竖屏时固定 70% 竖屏」「横屏只放横屏」默认都关：竖着看按推荐原顺序，不再穿插
preferences.removePersistentDomain(forName: suiteName)
let plain = DYFeedModel()
precondition(!plain.portraitMix && !plain.landscapeWhenWide, "11-24 起两个筛选默认关")
plain.pool = (0..<10).map { DYAweme(id: "p\($0)", isTallFrame: $0 % 5 == 0) }
precondition(plain.targetRatio == nil)
precondition(plain.fill(6) == 6 && plain.items.map(\.id) == (0..<6).map { "p\($0)" }, "off should keep original order")
plain.screenWide = true
precondition(plain.targetRatio == nil, "both off: wide also keeps original order")
plain.landscapeWhenWide = true
precondition(plain.targetRatio == 0, "landscape-only still wins when wide")
print("PASS 70% portrait interleave; toggle off keeps original order; per-orientation order kept; relaxed fallback; landscape-only filter; toggle back; remix; gallery classification")
'''
        scratch = Path(tempfile.gettempdir())
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="menu-policy-", dir=scratch) as folder:
            source = Path(folder) / "Policy.swift"
            hashtags = (ROOT / "DouDuo/DYHashtag.swift").read_text()
            filters = (ROOT / "DouDuo/DYHashtagFilter.swift").read_text()
            fit = (ROOT / "DouDuo/DYVideoFit.swift").read_text()
            source.write_text(fit + adapters + hashtags + filters + model + clamp + checks)
            result = subprocess.run(["swift", str(source)], text=True, capture_output=True, timeout=120)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        print(result.stdout.strip())


if __name__ == "__main__":
    unittest.main(verbosity=2)
