#!/usr/bin/env python3
"""直播间双击点赞：接口、节流、手势层位置必须满足的约束（静态检查，真机行为另测）。"""
from source_files import read_source
import pathlib, re, sys
root = pathlib.Path(__file__).resolve().parent.parent / 'DouDuo'
api = (root / 'DYNativeAPI.swift').read_text(encoding='utf-8')
chat = (root / 'DouyinLiveChat.swift').read_text(encoding='utf-8')
room = read_source(root / 'DouyinLiveRoom.swift')
errs = []
if '"/webcast/room/like/"' not in api: errs.append('没走官网点赞接口 /webcast/room/like/')
if '("room_id", roomID)' not in api or '("count"' not in api: errs.append('点赞参数 room_id/count 缺失')
if 'r.httpMethod = "POST"' not in api.split('static func post(_ path: String, _ extra')[1].split('}\n    }')[0]: errs.append('点赞必须是 POST')
if 'pendingLikes += 1' not in chat or 'scheduleLikeFlush' not in chat: errs.append('连点必须累计合并，不能丢')
if 'timeIntervalSince(lastLikeAt)' in chat: errs.append('不能再用「0.6 秒内丢弃」的节流，连点会被吞')
if 'min(pendingLikes, 15)' not in chat: errs.append('单次 count 要有上限')
# 结果不明/被拒绝时不重试、不弹提示（只有未登录才提示）
body = chat.split('func like() async -> String?')[1].split('/// 输入框状态')[0]
if body.count('sendLiveLike') != 1: errs.append('一次合并只能发一次请求，失败不重发')
if '点赞需要先登录' not in body: errs.append('缺未登录提示')
if '点赞暂不可用' in chat: errs.append('不能再弹「点赞暂不可用」：房间号取不到应当静默')
# 手势：只在进房后，且是 count: 2 的点击，放在控件层之前（被控件盖住，按钮照常接点击）
m = re.search(r'if isCurrent && model\.entered \{\s*GeometryReader.*?onTapGesture\(count: 2', room, re.S)
if not m: errs.append('缺进房后的双击手势层')
else:
    pos_tap = m.start()
    pos_chrome = room.index('header(showsClose: !closeOnBottom)')
    if pos_tap > pos_chrome: errs.append('双击层必须在控件层下面，否则会盖住按钮')
if 'DragGesture' in room[room.index('private func likeTapped'):room.index('private func likeTapped') + 900]: errs.append('点赞处理里不能有拖动手势')
print('\n'.join(errs) or 'ok'); sys.exit(1 if errs else 0)
