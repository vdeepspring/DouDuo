#!/usr/bin/env python3
"""只刷短视频 / 竖屏只放竖屏：设置项、键名一致、推荐过滤入口统一生效、切换后立即重筛。"""
import re, sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
settings = (R / "DYSettingsScreen.swift").read_text()
extras = (R / "DYFeedLivePage.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
life = (R / "DYFeedLifecycle.swift").read_text()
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
check(life.count("@AppStorage(DYFeedExtras.shortOnlyKey) private var shortOnlyMax = 0") == 1, "两套推荐根视图都监听开关")
check(life.count("|short=\\(shortOnlyMax)") == 1, "切换时长后立即重筛当前列表")
check('var landscapeOnlyActive: Bool { screenWide && (landscapeWhenWide || defaults.integer(forKey: "douyin_short_only_v1") > 0) }' in model,
      "只刷短视频时横着看只放横屏")
check(life.count(".onChange(of: shortOnlyMax) { _, _ in host.remixUpcoming() }") == 1, "切换只刷短视频后重排后面的")
# 竖屏时只放竖屏视频
check('static let portraitOnlyKey = "douyin_portrait_only_v1"' in extras
      and 'var portraitOnlyActive: Bool { !screenWide && defaults.bool(forKey: "douyin_portrait_only_v1") }' in model,
      "竖屏只放竖屏：键名一致，只在竖着看时生效")
fill = model[model.index("fill("):]
check(fill.index("if portraitOnlyActive {") < fill.index("guard let r = targetRatio"), "在 fill 里最先拦，relaxed 补货也不放横屏")
check("pool.firstIndex(where: Self.fitsPortrait)" in fill, "直播按自己标的方向，图文算竖屏")
check("private var portraitOnly = false" in settings and "settings.portrait.only" in settings, "设置页默认关")
check(life.count(".onChange(of: portraitOnly) { _, _ in host.remixUpcoming() }") == 1, "切换后重排后面的")
sys.exit(1 if fails else 0)
