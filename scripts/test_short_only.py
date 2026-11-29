#!/usr/bin/env python3
"""只刷短视频：设置项、键名一致、推荐过滤入口统一生效、切换后立即重筛。"""
import re, sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
settings = (R / "DYSettingsScreen.swift").read_text()
extras = (R / "DYFeedLivePage.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

key = re.search(r'static let shortOnlyKey = "([^"]+)"', extras)
check(key is not None, "DYFeedExtras 定义了 shortOnlyKey")
key = key.group(1) if key else ""
check('(0, "关")' in extras and "(60," in extras and "(180," in extras and "(300," in extras, "时长选项：关 / 1 / 3 / 5 分钟")
model = feed[feed.index("final class DYFeedModel:"):feed.index("    func loadMore(_ bridge:")]
check(f'defaults.integer(forKey: "{key}")' in model, "推荐模型用同一个键名（字面量，脚本测试能单独编译）")
check("Self.isShortVideo($0, maxSeconds: shortMax)" in model, "过滤放在 withoutDisabledLive（所有推荐入口共用）")
fn = model[model.index("static func isShortVideo"):]
fn = fn[:fn.index("}\n")]
check("a.live != nil || !a.images.isEmpty || a.duration <= Double(maxSeconds)" in fn, "只筛超时长视频，图文、直播间照常保留")
check(settings.count("@AppStorage(DYFeedExtras.shortOnlyKey) private var shortOnly = 0") == 1, "设置页默认关")
check('Picker("只刷短视频", selection: $shortOnly)' in settings and 'title: "只刷短视频"' in settings, "设置 → 推荐 里有「只刷短视频」")
check(feed.count("@AppStorage(DYFeedExtras.shortOnlyKey) private var shortOnlyMax = 0") == 2, "两套推荐根视图都监听开关")
check(feed.count("|short=\\(shortOnlyMax)\") { await applyHashtagFilter() }") == 2, "切换时长后立即重筛当前列表")
check(feed.count(".onChange(of: portraitMixOn) { _, _ in remixUpcoming() }") == 2, "切换竖屏 70% 竖版后重排后面的")
check('@AppStorage("douyin_portrait_mix_v1") var portraitMix = false' in feed and 'portraitMixKey = "douyin_portrait_mix_v1"' in extras, "竖屏 70% 竖版开关键名一致")
check('var landscapeOnlyActive: Bool { screenWide && (landscapeWhenWide || defaults.integer(forKey: "douyin_short_only_v1") > 0) }' in model,
      "只刷短视频时横着看只放横屏")
check(feed.count(".onChange(of: shortOnlyMax) { _, _ in remixUpcoming() }") == 2, "切换只刷短视频后重排后面的")
sys.exit(1 if fails else 0)
