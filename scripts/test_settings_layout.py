#!/usr/bin/env python3
"""设置页：只留不常改、没有唯一答案的偏好（主页最多 15 行），系统表单样式；删掉的开关不再读旧存值。"""
import re, sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
s = (R / "DYSettingsScreen.swift").read_text()
every = "\n".join(p.read_text() for p in R.glob("*.swift"))
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

root = s[s.index("struct DYSettingsScreen: View"):s.index("struct DYDanmakuSettingsScreen: View")]
form = root[root.index("Form {"):root.index('.navigationTitle("设置")')]
# 只数表单里的设置项（不算工具栏按钮），写在 if 里、条件满足才出现的也算
rows = re.findall(r"^ {20,}(?:Picker|Toggle|NavigationLink|Button|(?:if .*\{ )?DY\w+Row)\b", form, re.M)
check(0 < len(rows) <= 15, f"设置主页 {len(rows)} 行，不超过 15")
check("Form {" in root and "DDSettingRow" not in root and "labelsHidden" not in root, "用系统表单控件，不自己拼行")
order = ['Text("播放")', 'Text("推荐")', 'Text("私信")', 'Text("储存")', 'Text("帮助")']
check([root.index(o) for o in order] == sorted(root.index(o) for o in order), "分组顺序")
for keep in ("DYFeedExtras.shortOnlyKey", "DYFeedExtras.portraitOnlyKey", "DYVideoQuality.wifiKey", "DYVideoQuality.cellularKey",
             "DYLaunchMute.key", "DYAutoPiP.storageKey", "DYDMNotificationSettings.notifyKey", "DYStreakSettingsScreen()",
             "DYOfflineDownloadScreen(", "DYStorageScreen(", "DDUpdateChecker.issuesURL", "DDAboutScreen()",
             "DYExperimentSettingsScreen()"):
    check(keep in root, f"主页有：{keep}")
for keep in ("DYDanmakuPolicy.densityKey", "DYDanmakuStyle.fontSizeKey", "DYDanmakuStyle.opacityKey",
             "DYHashtagFilterScreen(currentTags: [], embedded: true)", "DYFeedExtras.liveKey", "DYFeedExtras.adKey", "DYFeedExtras.productKey",
             "DYOpenDy.preferenceKey", "DYSmoothMotion.key", "DYSmoothMotion.hudKey", "DYVideoUpscale.key", "DYVideoUpscale.fastKey"):
    check(keep in s and keep not in root, f"收进子页：{keep}")
check("使用教程与公告" not in every and "oneduo.app" not in every, "公告已删，不再连原作者的服务器")
check("DDUpdateChecker.upstreamURL" in s and "原作者 81199000" in s and "GPL-3.0" in s, "关于页注明原作者和许可")
for gone in ("douyin_island_ring_v1", "douyin_duo_outer_status_v1", "douyin_bar_immersive_hide_status_v1", "douduo_cap60_v1",
             "douyin_letterbox_blur_v1", "douyin_danmaku_entry_v1", "douyin_wide_landscape_v1", "douyin_portrait_mix_v1", "douyin_two_finger_"):
    check(gone not in every, f"开关删了，旧存值也不再读：{gone}")
sys.exit(1 if fails else 0)
