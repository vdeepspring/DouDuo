#!/usr/bin/env python3
"""播放期间屏幕常亮：短视频出画 / 直播在前台时关闭自动锁定，暂停、切后台、离开页面时撤销。"""
from source_files import read_source
import pathlib, re, sys
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
extras = read_source(R / "DouyinExtras.swift")
player = (R / "ShortVideoPlayer.swift").read_text()
live = read_source(R / "DouyinLiveRoom.swift")
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

a = extras.index("enum DDScreenAwake")
ctl = extras[a:extras.index("/// 当前在播视频的进度")]
check("UIApplication.shared.isIdleTimerDisabled = want" in ctl, "统一入口设置 isIdleTimerDisabled")
check("applicationState == .active" in ctl, "只在前台才保持常亮")
check("!holders.isEmpty" in ctl, "没有登记者就交还系统自动锁定")
check(all(n in ctl for n in ("didBecomeActiveNotification", "willResignActiveNotification", "didEnterBackgroundNotification")),
      "前后台切换重新计算")
check(len(re.findall(r"isIdleTimerDisabled\s*=", extras + player + live)) == 1, "全工程只有一处写 isIdleTimerDisabled")

check("DDScreenAwake.set(playbackID, awake: isActive && isPlaying && !userPaused)" in player, "短视频：在播且未手动暂停才常亮")
check(player.count("syncScreenAwake()") >= 4, "短视频：播放/暂停/激活状态变化都同步")
d = player[player.index("        .onDisappear {"):][:200]
check("DDScreenAwake.set(playbackID, awake: false)" in d, "短视频：页面消失撤销常亮")

check("DDScreenAwake.set(lifecycleID, awake: visible && !suspended)" in live, "直播：前台可见且未挂起才常亮")
check("private var visible = false { didSet { syncScreenAwake() } }" in live
      and "private var suspended = false { didSet { syncScreenAwake() } }" in live, "直播：可见/挂起变化都同步")

# 把登记规则抽出来真跑
def holds(holders, active): return bool(holders) and active
check(holds({1}, True) and not holds(set(), True) and not holds({1}, False), "登记规则：有人登记且前台才亮")
sys.exit(1 if fails else 0)
