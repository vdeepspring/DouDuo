#!/usr/bin/env python3
"""聊天分享作品播放器：上下滑切换同会话的视频/图文卡片，详情按需解析，滑到顶部翻更旧消息。"""
from source_files import read_source
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
messages = read_source(root / "DouDuo/DouyinMessages.swift")
extras = read_source(root / "DouDuo/DouyinExtras.swift")
chat = (root / "DouDuo/DYNativeChatView.swift").read_text()

assert "var loadingOlder = false" in extras, "播放状态要有独立的翻旧页标志"
assert "let loadOlder: (() async -> [DYAweme])?" in extras, "列表播放器要暴露翻旧钩子"
assert extras.count("loadOlderIfNeeded(around: i)") == 2, "当前条变化与首次出现都要触发翻旧"
load_older = extras.split("loadOlderIfNeeded(around i: Int)")[1].split("private func playNext")[0]
assert "i <= 3" in load_older and "playback.mergeIncoming(older, prepend: true)" in load_older, "靠近顶部时把更旧的条放在前面"
assert "guard !offlineLibrary" in load_older, "离线库不翻旧"

assert "var sharedWorkCards: [DYAweme]" in chat, "会话要能提取分享作品卡片"
assert "case .video(let itemID, let cover, let title, let author, let w, let h) = message.body" in chat
assert "seen.insert(itemID).inserted" in chat, "同一作品多次分享只留最早一条"
assert "play: nil" in chat.split("sharedWorkCards")[1], "卡片先做占位，播放地址按需解析"

assert "var items: [DYAweme] = []" in messages and "var start: Int = 0" in messages
assert "nativeChat.sharedWorkCards" in messages, "打开时以会话卡片建列表"
assert "items[i] = item" in messages and "DYMessagePlay(item: item, items: items, start: i)" in messages, "被点的条用完整详情替换并定位"
assert "if p.items.isEmpty" in messages, "拿不到会话列表时退回单条播放"
assert "DYChatWorkPlayer(bridge: bridge, play: p, chat: nativeChat)" in messages

player = messages.split("struct DYChatWorkPlayer: View")[1].split("extension DYMessagesScreen")[0]
assert "loadOlder: { await loadOlderCards() }" in player
assert "hardStopOnDismiss: true" in player, "关闭仍要彻底收声"
assert "max(0, i - 1)...min(playback.items.count - 1, i + 1)" in player, "预取相邻 ±1 条详情"
assert "bridge.awemeDetail(id)" in player and "playback.items[i] = item" in player, "解析成功后替换占位"
assert "failed.insert(id)" in player and "视频不可用" in player, "失效视频提示且不卡死滑动"
assert "await chat.loadOlder()" in player and "!known.contains($0.id)" in player, "翻旧页只返回新增的更旧卡片"
assert "onChange(of: playback.currentID)" in player

# Run the real merge method with minimal data types, no account or network needed.
merge = "func mergeIncoming(" + extras.split("func mergeIncoming(", 1)[1].split("\n    func applyExternalLikeChange", 1)[0]
swift = r"""
struct DYAweme {
    var id: String
    var userDigged: Int? = nil
    var isCollect: Int? = nil
}
struct DYLikeSyncCenter {
    static let shared = Self()
    let overrides = ["old2": false]
}
final class Playback {
    var items = [DYAweme(id: "current"), DYAweme(id: "next")]
    var liked: Set<String> = []
    var collected: Set<String> = []
""" + merge + r"""
}
let playback = Playback()
playback.mergeIncoming([DYAweme(id: "old1", isCollect: 1), DYAweme(id: "current"),
                        DYAweme(id: "old2", userDigged: 1)], prepend: true)
precondition(playback.items.map(\.id) == ["old1", "old2", "current", "next"], "older items must prepend in order without duplicating existing items")
precondition(playback.collected == ["old1"] && !playback.liked.contains("old2"), "paging must keep current like and collection state")
playback.mergeIncoming([DYAweme(id: "next"), DYAweme(id: "new")], prepend: false)
precondition(playback.items.map(\.id) == ["old1", "old2", "current", "next", "new"], "forward paging must still append")
"""
with tempfile.TemporaryDirectory() as tmp:
    source = Path(tmp) / "chat_video_swipe.swift"
    source.write_text(swift)
    subprocess.run(["swift", str(source)], check=True)

print("PASS: chat work swipe wiring and playback paging behavior")

# 作品被隐藏时头像仍可进作者主页：卡片带出作者标识，点头像时补 sec_uid
im = (root / "DouDuo" / "DYNativeIM.swift").read_text(encoding="utf-8")
extras = read_source(root / "DouDuo" / "DouyinExtras.swift")
search = (root / "DouDuo" / "DYSearchPresentation.swift").read_text(encoding="utf-8")
assert "var sharedAuthorIDs" in im, "消息要能取出分享卡片里的作者标识"
assert "message.sharedAuthorIDs" in chat.split("sharedWorkCards")[1], "占位卡片要带上作者标识"
assert "func resolveAuthorSec" in search and "$0.uid == uid" in search, "补 sec_uid 要用 uid 核对"
assert "openAuthor(item.author)" in extras, "点头像走 openAuthor，缺 sec_uid 时先补全"
