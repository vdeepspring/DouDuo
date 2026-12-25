#!/usr/bin/env python3
"""陌生人私信：点进去看过返回后未读要清掉（本机先清 + 上报已读），列表刷新不被旧未读盖回。"""
from source_files import read_source
import pathlib, sys
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
m = read_source(R / "DouyinMessages.swift")
im = (R / "DYNativeIM.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

i = m.index("DYStrangerListScreen(\n")
seg = m[i:i + 1300]
check("markChatRead(row.id, fallbackLast: row.lastMessageID)" in seg, "从陌生人列表打开会话也上报已读")
check("if !row.stranger, row.id.hasPrefix(\"conversation:\")" in seg and "Task { await openConversation(row) }" in seg, "没关注的普通单聊接上输入框")
check("cache.markConversationReadLocally(row.id, lastMessageID: row.lastMessageID)" in seg, "非原生聊天时也先在本机清角标")
mk = m[m.index("    func markConversationReadLocally("):m.index("    func isUnfollowed(")]
check("clearStrangerBadge(rowID)" in mk, "标已读时陌生人列表那一行一起清")
check("strangerUnread = strangerRows.reduce(" in mk, "陌生人总未读跟着重算")
check("readMarks.covers(r.id, lastMessageID: r.lastMessageID)" in mk, "本机看过且没有新消息的行不显示未读")
check(m.count("let rows = cache.applyReadMarks(fetched)") == 2, "原生 / 网页两条刷新路径都套本机已读")
check("guard page > 0 else { throw error }" in im, "陌生人列表翻页被 409 限流时保留第一页，不整表退回网页")
import re
cu = m[m.index("    var conversationUnread: Int {"):m.index("    /// 底栏「信息」总角标")]
check("!$0.stranger && !isUnfollowed($0)" in cu and "strangerUnread" not in cu, "首页信息角标不算陌生人 / 我没关注")
lb = m[m.index("    private var liveEntryBadge: Int {"):m.index("    private var strangerBadge: Int {")]
check("!$0.stranger && !cache.isUnfollowed($0)" in lb and "strangerUnread" not in lb, "导航胶囊信息角标同样不算陌生人")
check(not re.search(r"\bInt\((?:f|body|setting\?|core\?)\.int\(", im), "服务端数字一律截断转 Int，-1 / 超大值不崩")
check("Int(truncatingIfNeeded: v)" in im and "n < 0 ? 0" in im, "计数负数当 0")
sys.exit(1 if fails else 0)
