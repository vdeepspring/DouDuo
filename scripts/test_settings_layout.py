#!/usr/bin/env python3
"""设置页：GuoDuo 同款图标行；精简后的条目位置与默认值。"""
import re, sys, pathlib
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
s = (R / "DYSettingsScreen.swift").read_text()
feed = (R / "DouyinFeedView.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

check("struct DDSettingRow" in s and "RoundedRectangle(cornerRadius: 7, style: .continuous)" in s, "图标行与 GuoDuo 同款")
check('Toggle("环境光", isOn: ambientOn)' in s and "DYVideoAmbient.onLevel" in s, "环境光是开关")
for gone in ("刷新推荐", "不再推荐看过的视频", "Wi-Fi 省流量", "蜂窝数据省流量", "网页版 / 登录",
             "通知里显示会话名称", "onOpenWeb", "onRefresh", "DYSettingInfo"):
    check(gone not in s, f"已去掉：{gone}")
for gone in ("10 秒内重复弹幕去重", "用网页评论框发送", "点回复时自动弹出键盘",
             "边看边缓存", "清空看过记录", "高级设置", "private var advanced"):
    check(gone not in s, f"已去掉：{gone}")
check('"按关键词屏蔽视频"' in s and 'Toggle("离开应用时自动画中画"' in s, "关键词屏蔽、自动画中画留在设置主页")
check('@AppStorage("douyin_wide_landscape_v1") var landscapeWhenWide = false' in feed, "横屏只放横屏可开，默认关")
check('@AppStorage("douyin_portrait_mix_v1") var portraitMix = false' in feed, "70% 竖屏可开，默认关")
check(feed.count(".onChange(of: feed.portraitMix) { _, _ in remixUpcoming() }") == 2, "切换即重排")
for back in ('Toggle("横屏时只放横屏内容"', 'Toggle("竖屏时固定 70% 竖屏视频"', 'Toggle("应用内私信通知"'):
    check(back in s, f"加回：{back}")
# 自加：只刷短视频、预缓存数量（1 / 5 / 10 / 50）
check('Picker("只刷短视频", selection: $shortOnly)' in s, "推荐里有「只刷短视频」")
check('Picker("预缓存数量", selection: $cacheCount)' in s and '(50, "50 条")' in s, "存储里有预缓存数量，含 50 条")
sys.exit(1 if fails else 0)
