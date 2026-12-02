#!/usr/bin/env python3
"""聊天分享作品播放器：上下滑切换同会话的视频/图文卡片，详情按需解析，滑到顶部翻更旧消息。"""
from pathlib import Path

root = Path(__file__).resolve().parents[1]
messages = (root / "DouDuo/DouyinMessages.swift").read_text()
extras = (root / "DouDuo/DouyinExtras.swift").read_text()
chat = (root / "DouDuo/DYNativeChatView.swift").read_text()

assert "var loadingOlder = false" in extras, "播放状态要有独立的翻旧页标志"
assert "let loadOlder: (() async -> [DYAweme])?" in extras, "列表播放器要暴露翻旧钩子"
assert extras.count("loadOlderIfNeeded(around: i)") == 2, "当前条变化与首次出现都要触发翻旧"
assert "i <= 3" in extras and "playback.items.insert(contentsOf:" in extras and "at: 0" in extras, "靠近顶部时把更旧的条 prepend，保持旧→新顺序"
assert "guard !offlineLibrary" in extras.split("loadOlderIfNeeded(around i: Int)")[1].split("private func playNext")[0], "离线库不翻旧"

assert "var sharedWorkCards: [DYAweme]" in chat, "会话要能提取分享作品卡片"
assert "case .video(let itemID, let cover, let title, let author, let w, let h) = message.body" in chat
assert "seen.insert(itemID).inserted" in chat, "同一作品多次分享只留最早一条"
assert "play: nil" in chat.split("sharedWorkCards")[1], "卡片先做占位，播放地址按需解析"

assert "var items: [DYAweme] = []" in messages and "var start: Int = 0" in messages
assert "nativeChat.sharedWorkCards" in messages, "打开时以会话卡片建列表"
assert "items[i] = item" in messages and "DYMessagePlay(item: item, items: items, start: i)" in messages, "被点的条用完整详情替换并定位"
assert "if p.items.isEmpty" in messages, "拿不到会话列表时退回单条播放"
assert "DYChatWorkPlayer(bridge: bridge, play: p, chat: nativeChat)" in messages

player = messages.split("private struct DYChatWorkPlayer: View")[1].split("extension DYMessagesScreen")[0]
assert "loadOlder: { await loadOlderCards() }" in player
assert "hardStopOnDismiss: true" in player, "关闭仍要彻底收声"
assert "max(0, i - 1)...min(playback.items.count - 1, i + 1)" in player, "预取相邻 ±1 条详情"
assert "bridge.awemeDetail(id)" in player and "playback.items[i] = item" in player, "解析成功后替换占位"
assert "failed.insert(id)" in player and "视频不可用" in player, "失效视频提示且不卡死滑动"
assert "await chat.loadOlder()" in player and "!known.contains($0.id)" in player, "翻旧页只返回新增的更旧卡片"
assert "onChange(of: playback.currentID)" in player

print("PASS: chat work swipe wiring (list build, lazy detail, older paging, fallback)")
