#!/usr/bin/env python3
"""信息页用系统控件：分栏、列表、搜索、工具栏都不自己画；外观跟随系统。只读源码检查。"""
from source_files import read_source
from pathlib import Path
import sys
R = Path(__file__).resolve().parents[1] / "DouDuo"
every = "\n".join(p.read_text() for p in R.glob("*.swift"))
msg = read_source(R / "DouyinMessages.swift")
screen = msg[msg.index("struct DYMessagesScreen: View"):msg.index("struct DYNoticeCenterScreen: View")]
fails = []
def check(ok, m):
    print(("PASS " if ok else "FAIL ") + m)
    if not ok: fails.append(m)
check("NavigationSplitView(" in screen and "navigationSplitViewColumnWidth" not in screen, "系统分栏；不限左栏宽度，半折叠才能按折痕对半分")
check("List(selection: selection)" in screen and ".searchable(text: $query" in screen, "系统列表和下拉搜索")
check("allowsFullSwipe: false" in screen and "deletingConversation = row" in screen, "左滑删除要先确认，滑到底也不会直接删")
check("DYNoticeCenterScreen(" in screen and ".badge(noticeBadge)" in screen, "互动 / 粉丝 / 系统合并成通知入口")
check(all(x not in every for x in ("messageRail", "DYMessageDivider", "DYEdgeSwipeBack", "conceptNav:")), "自绘分类栏、拖动条、返回手势已删")
bg = screen[screen.index("        splitView\n"):screen.index(".overlay {", screen.index("        splitView\n"))]
check("DYChatWebSurface(" in bg, "发消息用的网页一直挂在分栏后面")
check(".navigationBarBackButtonHidden(composer.working)" in screen, "图片发送中不能退出聊天")
check(".toolbarVisibility(singleColumn && navigation.isChat ? .hidden : .automatic, for: .tabBar)" in screen, "单栏进聊天收起标签栏，两栏时留着")
check("$0.size.width >= 700" in screen and ".environment(\\.horizontalSizeClass, singleColumn ? .compact : .regular)" in screen, "内屏竖放收成一栏，横放两栏，用同一个分栏")
check("DYMessageListStyle(sidebar: !singleColumn)" in screen, "两栏时左栏是系统侧边栏样式")
check(".toolbarRole(.editor)\n        .navigationBarTitleDisplayMode(.inline)" in screen, "聊天标题靠左且滚动时不消失")
chat, comp, head = ((R / f).read_text() for f in ("DYNativeChatView.swift", "DYChatComposer.swift", "DYChatHeader.swift"))
check(".scrollEdgeEffectStyle(.soft, for: .vertical)" in chat, "消息滑到标题和输入框附近柔和渐隐")
check("bubbleRow(m).padding(.leading, 20).padding(.trailing, 12)" in chat and "width: 36, height: 36" in chat and "width: 36, height: 36" in head, "标题头像和消息头像左边对齐、一样大")
check("GlassEffectContainer(" in comp and comp.count(".glassEffect(.regular.interactive()") == 2, "输入框是系统玻璃，图片单独一颗，按下有反馈")
check("background(color, ignoresSafeAreaEdges: [.top, .horizontal])" in read_source(R / "DouyinMessages.swift"), "标题后面只剩背景，消息不跟标题头像重叠")
check(".toolbarTitleDisplayMode(.inlineLarge)" in screen, "大标题和通知按钮同一行")
check(screen.count("DYMessageSidebarBackground(on: !singleColumn)") == 2, "左栏各页底色一致，跟聊天分开")
check(screen.count("DYMessageTopFade(color:") == 2, "聊天和会话列表滚动时都不从标题后面透出来")
bar = screen[screen.index("private var composerBar"):][:3200]
check(".frame(height: 36)" in bar and ".ignoresSafeArea(edges: [.bottom, .horizontal])" in bar, "输入框下面只剩背景，不透出消息")
streak = screen[screen.index("row.streak != snapshot.streak"):][:700]
check("conversations.first(where: { $0.id == id })" in streak, "更新火花不把旧未读写回列表")
check("DDAppearance.key" not in every and "douyin_appearance_v1" not in every, "没有单独的外观设置，跟随系统")
feed = read_source(R / "DouyinFeedView.swift")
check("private var hidesSystemBar: Bool {\n        guard !showMessages else { return false }" in feed, "首页的隐藏规则不影响信息 / 我的：内屏打开再合上标签栏还在")
check(".onChange(of: singleColumn) { _, single in if single { refoldChat() } }" in screen and "navigation.isChat && !refoldingChat ? .detail : .sidebar" in screen, "内屏开着聊天合上，外屏有返回键也能右滑返回")
check("autoLoginShown" not in every and 'Button("去登录") { showLogin = true }' in every, "未登录进「我的」不自动弹登录，点「去登录」才弹")
check('Button("设置", systemImage: "gearshape", action: onSettings)' in every and "onSettings: { showSettings = true })" in feed and "DYSideColumnSettingsButton" not in every, "我的页的设置是系统工具栏按钮")
sys.exit(1 if fails else 0)
