// 抖多：抖音第三方客户端。数据走抖音网页端接口，界面 / 播放全原生。
// - 一个看不见的 WKWebView（电脑版 UA）挂在抖音页面上，只当「签名代理」：在页面里发 XHR，
//   抖音自己的安全 SDK 自动补 a_bogus 等签名，签名算法跟着官方更新走，我们不用逆向。
// - 登录态与「网页版」共用 WKWebsiteDataStore.default()，在网页版登录后原生模式即带账号。
// - 推荐流：GET /aweme/v1/web/tab/feed/（网页首页「推荐」竖屏流，不用精选 module/feed）；
//   播放用 /aweme/v1/play/ 链接（302 到 CDN mp4，不需要 cookie，系统播放器直接播）。
// - 评论：GET /aweme/v1/web/comment/list/。
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

private struct DYFeedHostFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > value.width { value = next }
    }
}

extension EnvironmentValues {
    /// 评论区点头像/昵称：打开该用户的原生作者主页（由所在的 feed 页注入）
    @Entry var dyOpenCommentAuthor: ((DYAweme.Author) -> Void)? = nil
    @Entry var duoSystemBars = false
    @Entry var dyOfflineVideoPlayback: DYOfflinePlaybackContext? = nil
    /// 全屏播放器打开时的遮罩层级（见 DDPlayback.coverLevels）；首页为 0
    @Entry var ddCoverLevel = 0
    @Entry var duoInlineVideoNavigation = false
    @Entry var duoContentInsets = EdgeInsets()
    @Entry var duoCleanScreen = false
    /// 左下信息区底下暗色渐变的高度，0 = 不画。播放器把它画在进度条下面，不压暗进度条
    @Entry var dyInfoScrim: CGFloat = 0
}

struct DYUpstreamFeedScreen: DYRecommendFeedHost {
    init(bridge: DouyinBridge, feed: DYFeedModel) {
        self.bridge = bridge
        self.feed = feed
        // 从另一套界面切过来：接着播同一条、同一进度
        // 首次布局 LazyVStack 不认 scrollPosition 初值（会停在第一条），由 DYFeedPager.onAppear 显式滚到当前条。
        let handoff = feed.handoff()
        _resumeStore = State(initialValue: DYResumeStore(handoff?.positions ?? [:]))
        _handoffID = State(initialValue: handoff?.currentID)
        _currentID = State(initialValue: handoff?.currentID)
        _scrollID = State(initialValue: handoff?.currentID)
    }
    @State private var handoffID: String?

    @State private var followCommentItem: DYAweme?
    // 评论排布与经典同一份（DYCommentStage）；系统铰链状态同一来源（DYHingeStateRoot）
    @Environment(\.dyStacksLandscapeComments) private var stacksLandscapeComments
    @Environment(\.dyDuoLandscapeWindow) private var duoLandscapeWindow
    @Environment(\.dyHingeClosed) private var hingeClosed
    @State private var residentComments = false
    @State private var bookFoldComments = false
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    /// 签名页和推荐流由 DouyinFeedScreen 持有，两套根视图共用：切换界面模式不重新连接、不换一批视频。
    @ObservedObject var bridge: DouyinBridge
    @ObservedObject var feed: DYFeedModel
    @Environment(\.dyHashtagFilterPresented) private var hashtagFilterPresented
    @State private var insets = EdgeInsets()
    @State var preloader = DYPreloader()
    /// 各条看到哪了。故意不通知界面：每次换条都会存一两次，存一次整个首页就白算一遍；
    /// 换条后分页器移动窗口时页面会重新读到最新值（见 DYFeedPageKey.resume）
    @State private var resumeStore = DYResumeStore([:])
    var resume: [String: Double] {
        get { resumeStore.positions }
        nonmutating set { resumeStore.positions = newValue }
    }
    @State var currentID: String?
    @State var scrollID: String?
    @State var userScrolling = false
    @State var scrollEndTask: Task<Void, Never>?
    @State var initialized = false
    @State var refreshing = false
    @State var showComments = false
    /// 评论面板收起时下滑动画还没走完：这段时间右侧按钮列先不回来
    @State private var commentRailSettle = false
    @State private var commentRailSettleToken = UUID()
    @State private var web: DYWebTarget?
    /// App 内登录页（关注页「登录」等入口）
    @State private var showAppLogin = false
    @State private var showSettings = false
    @State private var settingsCoverID = UUID()
    @State var tab: DYTab = {
        let e = ProcessInfo.processInfo.environment
        if e["DOUDUO_STARTLIVE"] == "1" { return .live }
        if e["DOUDUO_STARTFOLLOW"] == "1" { return .follow }
        return .recommend
    }()
    @StateObject private var live = DYLiveModel()
    /// 从推荐流点进的直播间：退出直播间就回推荐原位（不留在直播频道）
    @State private var liveFromFeed = false
    @State var searchSession: DYSearchSession?
    @State private var searchIsSplit = false
    private var showSearch: Bool { searchSession != nil }
    @State var lastFeedPull = Date.distantPast
    @State private var showMine = false
    /// 作者主页。点头像 = 内外屏都是从右侧推入的整页；
    /// 视频上左滑 = 内屏等宽屏开右侧 1/3 栏、视频照播，外屏等窄屏也是整页
    @State private var authorFullTarget: DYAweme.Author?
    /// 当前宽度放得下右侧作者栏
    @State private var authorMeasuredSide = false
    /// 实际用的：作者栏里开着作品播放器时冻结，折叠 / 展开不把播放器的宿主换掉
    @State private var authorSidePanel = false
    /// 作者栏里点开了作品（全屏播放器盖着）
    @State private var authorWorkOpen = false
    /// 侧栏里点了「进入主页」：同一个作者改成整页
    @State private var authorExpanded = false
    private var authorInPane: Bool { authorSidePanel && !authorExpanded }
    /// 左滑作者页正以整页（而不是侧栏）盖着
    private var authorCovers: Bool { authorFullTarget != nil && !authorInPane }
    /// 内屏右侧作者栏开着：视频上的按钮和标签栏收起。整页是系统推入的，首页原样留在下面，不收
    private var authorPaneOpen: Bool { authorFullTarget != nil && showsAuthorPane }
    /// 从侧栏点「进入主页」：侧栏先留在底下，整页盖严了再收。一起动的话右边会闪一下黑
    @State private var authorPaneUnder = false
    private var showsAuthorPane: Bool { authorInPane || authorPaneUnder }
    /// 整页作者主页交给系统导航推入：返回 / 关注在外屏右侧栏里，由系统跟标签栏一起过渡。
    /// 自己盖一层滑进来的话，系统不知道在换页，工具栏会先跳到上方，返回时还残留在右侧
    private var pushedAuthor: DYAweme.Author? { authorCovers ? authorFullTarget : nil }
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    @State private var showMessages = false
    /// 从模块菜单「我的」打开信息页时直接停在「我的」
    @State private var messagesStartOnMine = false
    /// 信息页「已盖上」：比 showMessages 晚一点置位。
    /// 点信息时如果同一帧就把所有视频页标成 inactive，整列视频页重建 + 播放器拆停都挤在弹出前（实测 ~550ms 才开始弹）。
    /// 先弹页面、动画走完再让视频页退场；弹出时外层视频已经由 pauseAll(.cover) 暂停，不会漏声。
    @State private var messagesCovering = false
    /// 盖在视频上的页面（我的/信息/搜索/作者）打开时，所有视频和直播都停
    private var overlayOpen: Bool { hashtagFilterPresented || (showSearch && (!searchIsSplit || searchSession?.presentsVideo == true)) || showMine || messagesCovering || authorCovers || (authorWorkOpen && authorFullTarget != nil) }
    /// 设置「胶囊靠左」：概念模式的两根胶囊（按钮列 + 导航胶囊）和直播信息块换到左缘
    private var capsuleOnLeft: Bool { DYSideColumn.followsLeft }
    /// 单列侧栏（自改，见 DYSideColumn）
    private var navItems: Int { DYSideColumn.navItems }
    /// 关注流列表与当前条留在屏幕上：切回关注页直接复用，不再每次重建、重新拉第一页。
    @StateObject private var followList = DYPagedModelHolder()
    @State private var followCurrentID: String?
    /// 直播视图报上来的布局 A 下窗格，坐标在 `douduo.feed`。
    /// 本视图在 `douduo.feed` 里的框，用来把窗格坐标换成 overlay 的本地坐标。
    @State private var feedHost = CGRect.zero
    @State private var railInputActive = false
    /// 播放速度（更多 → 倍速）：全局速度，长按锁定只作用于单条视频，不写这里
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    @State var noticeUnread = 0
    @State private var wideToken = UUID()

    /// 时间 / 信号：Duo 沉浸播放时藏，暂停就回来；直板机照常显示（灵动岛进度圈在中间，不挡）
    private var statusBarHidden: Bool {
        guard immersiveOn, DYDuoMetrics.isDuoHardware, !DYImmersiveState.shared.fullPicture else { return false }
        return DYImmersiveState.shared.on
    }
    /// 推荐里刷到的是直播卡：直播没有进度，灵动岛进度圈收起
    private var currentIsLiveCard: Bool {
        guard let id = currentID else { return false }
        return feed.items.first(where: { $0.id == id })?.live != nil
    }
    /// 灵动岛进度圈：沉浸模式播放时画；概念模式横屏收起了导航胶囊（进度原本画在它外圈），也改画到灵动岛 / 前摄
    private var showsIslandRing: Bool {
        guard immersiveOn, !DYImmersiveState.shared.fullPicture, !overlayOpen, !showSettings, web == nil, !currentIsLiveCard else { return false }
        return DYImmersiveState.shared.on
    }
    /// 沉浸只在播放时生效：暂停后顶栏 / 状态栏 / 模块入口都回来（直播卡没有暂停态，一直沉浸）
    private var immersiveOn: Bool {
        guard tab != .live, !DYPlaybackVisibility.shared.paused else { return false }
        // 概念简洁：视频播放时同样藏时间 / 信号（灵动岛两侧），盖着别的页面时不藏
        let conceptPlaying = !overlayOpen && !showSettings && web == nil
        return DYImmersiveState.shared.on || conceptPlaying
    }

    private var chrome: some View {
        // 关注页和推荐页用同一套简洁模式控件：右下角那颗「…」模块入口必须一直在，
        // 否则进关注页就没有回推荐 / 切模块的入口了。
        ZStack(alignment: .top) {
            layoutRoot
                .ignoresSafeArea(edges: [.top, .horizontal])
                .environment(\.dyRootRailTab, (tab != .live) ? tab : nil)
        }
        // 单列侧栏：频道和搜索在画面顶上，按画面宽度居中（外屏竖拿画面靠左，要扣掉侧栏那一条）
        .overlay {
            ZStack {
            if !(tab == .live && (live.clean || live.entered)), !commentChromeHidden, !authorPaneOpen,
               !DYImmersiveState.shared.on || DYPlaybackVisibility.shared.paused && !DYImmersiveState.shared.fullPicture {
                DYSideColumnTabs(tab: tab, onTab: { tapChannel($0, switchTab: selectTab) }, onSearch: { openSearch() })
                    // 内屏竖拿跟时间中线对齐；外屏跟摄像头平齐；内屏横拿离顶边 16；分屏窄窗排在时间下面，贴近一点
                    .padding(.top, DYSideColumn.tabsBesideClock(width: feedHost.width) ? 30
                             : hingeClosed ? DYSideColumnTabs.cameraTop : !DYSideColumn.shared.barAtBottom ? 16 : 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(capsuleOnLeft ? .leading : .trailing,
                             hingeClosed && feedHost.height > feedHost.width ? DYSideColumn.width : 0)
                    .ignoresSafeArea(.container, edges: DYSideColumn.tabsBesideClock(width: feedHost.width) ? [.horizontal, .top] : .horizontal)
            }
            }
            .opacity(sidePanelHidesChrome ? 0 : 1)
            .animation(nil, value: sidePanelHidesChrome)
        }
        .overlayPreferenceValue(DYFeedRailPreference.self) { entries in
            ZStack {
                if !commentChromeHidden, !authorPaneOpen {
                    conceptTopRail(entries.filter { $0.tab == tab })
                }
            }
            .opacity(sidePanelHidesChrome ? 0 : 1)
            .animation(nil, value: sidePanelHidesChrome)
        }
        .overlay {
            if !(tab == .live && (live.clean || live.entered)), !commentChromeHidden, !authorPaneOpen {
                conceptNavDock
            }
        }
        // 放在全部菜单栏 overlay 之后，确保发送键视觉和触摸层级都在最前。
        .overlayPreferenceValue(DYFeedComposerPreference.self) { entries in
            if let composer = entries.first(where: { $0.tab == tab && (tab != .recommend || $0.id == currentID) }) {
                composer.content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .onPreferenceChange(DYFeedInputActivePreference.self) { railInputActive = $0 }
        .environment(\.dyRailInputActive, railInputActive)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: DYFeedHostFrameKey.self, value: proxy.frame(in: .named("douduo.feed")))
            }
            .allowsHitTesting(false)
        }
        .onPreferenceChange(DYFeedHostFrameKey.self) { next in
            guard abs(next.minX - feedHost.minX) > 0.5 || abs(next.minY - feedHost.minY) > 0.5
                    || abs(next.width - feedHost.width) > 0.5 || abs(next.height - feedHost.height) > 0.5 else { return }
            feedHost = next
        }
        // 简洁/极简模式的 ignoresSafeArea 已在 layoutRoot 上，这里不重复加，避免影响侧边栏的安全区测量。
        .coordinateSpace(.named("douduo.feed"))
        .environment(\.dyCommentsOpen, commentsOpen)
        // 外屏叠放评论时状态栏让位（与经典首页同口径）
        .modifier(DYCommentBarPolicy(hidesStatus: hidesCommentStatus,
                                     usesHorizontalStatus: horizontalCommentStatus,
                                     hasTabBar: true))
        // 直播间返回键只保留 DYLiveRoomPage 里那一颗画面内「返回」胶囊：
        // 主视图不挂 NavigationStack / toolbar，避免 Duo 系统侧栏再渲染一个重复的返回按钮。
    }

    /// 单列侧栏：首页 / 信息 / 我的 放进系统标签栏，滑块、拖动、图标变形都由系统做；切页只换内容，栏不动。
    /// 选中哪格沿用 showMessages + messagesStartOnMine，原有的停播、未读、横幅逻辑照旧生效
    @ViewBuilder private var tabbedChrome: some View {
        TabView(selection: columnTab) {
            Tab(value: DYMainTab.home) {
                chrome
                    .environment(\.dyUnderPushedPage, homeCovered)
                    .tint(nil)
                    .environment(\.colorScheme, scheme)   // 评论等面板仍跟随系统
                    .background(Color.black.ignoresSafeArea())   // 放视频的地方，出画前保持黑底
                    .toolbarVisibility(hidesSystemBar ? .hidden : .visible, for: .tabBar)
                    .toolbarColorScheme(.dark, for: .tabBar)
            } label: { columnLabel("首页", "dy.home", .home) }
            Tab(value: DYMainTab.messages) {
                DYMessagesScreen(bridge: bridge,
                                 onUnread: { noticeUnread = $0 },
                                 onLogin: { reloadAfterLogin() },
                                 onWeb: { u in
                    showMessages = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { web = DYWebTarget(url: u) }
                })
                .tint(nil)
            } label: { columnLabel("信息", "dy.message", .messages) }
            .badge(noticeUnread)
            Tab(value: DYMainTab.mine) {
                DYMineScreen(bridge: bridge,
                             onLogin: { reloadAfterLogin() },
                             onAuthor: { a in showMessages = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openAuthorPage(a.author) } },
                             embedded: true,
                             onSettings: { showSettings = true })
                    .environment(\.dyMineVisible, showMessages && messagesStartOnMine)
                    .tint(nil)
            } label: { columnLabel("我的", "dy.person", .mine) }
        }
        // 选中图标用黑 / 白，不用系统蓝；页面内容里再还原
        .tint(Color.primary)
        // 首页背后是视频：标签栏跟按钮列一样按深色画；信息 / 我的跟随系统
        .environment(\.colorScheme, columnTab.wrappedValue == .home && !authorPaneOpen ? .dark : scheme)
    }
    /// 自己画的图标：当前页实心，其余描边
    private func columnLabel(_ title: String, _ icon: String, _ t: DYMainTab) -> some View {
        Label(title, image: columnTab.wrappedValue == t ? icon + ".fill" : icon)
    }
    private var columnTab: Binding<DYMainTab> {
        Binding(get: { !showMessages ? .home : messagesStartOnMine ? .mine : .messages }, set: { t in
            messagesStartOnMine = t == .mine
            showMessages = t != .home
        })
    }
    /// 系统标签栏让位：评论 / 作者整页 / 直播间 / 沉浸 / 外屏横放看视频
    /// 只在停在首页时算：在信息 / 我的页合上手机，首页不重新排版，还记着内屏的宽高，
    /// 会误判成「外屏横放」，把整个标签栏藏掉
    private var hidesSystemBar: Bool {
        guard !showMessages else { return false }
        return commentChromeHidden || authorPaneOpen || (tab == .live && (live.clean || live.entered))
            || (DYImmersiveState.shared.on && tab != .live) || hidesConceptNavForLandscape
    }

    private var loadedFeed: some View {
        DYPagePush(item: pushedAuthor, onPop: { if authorCovers { closeAuthorFull() } }, onShown: {
            guard authorPaneUnder else { return }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { authorPaneUnder = false }
        }) {
            tabbedChrome
        } page: { a in
            DYAuthorScreen(bridge: bridge, author: a, onClose: { closeAuthorFull() })
                .dySwipeRightToClose { closeAuthorFull() }
        }
        .ignoresSafeArea()
        .onChange(of: authorCovers) { _, covers in
            // 一开始返回就恢复播放。等作者页消失再恢复的话，视频会先播一下、停住、再接着播
            if covers { DDPlayback.shared.pauseAll(reason: .cover); return }
            DDPlayback.shared.releaseCover()
            flushHeldPages()
        }
        // 签名网页放在导航外面：推入作者页时首页会被系统移走，网页跟着走就取不到数据了
        .background(DouyinBridgeHost(bridge: bridge).frame(width: 1, height: 1).allowsHitTesting(false))
        .modifier(DYFeedLifecycle(host: self, feed: feed, live: live, handoffID: handoffID, settingsCoverID: settingsCoverID,
                                  onLaunch: { Task { _ = try? await bridge.selfProfile() } },
                                  debugOpen: debugOpen))
    }

    /// 首页被作者页或信息 / 我的盖着，马上会回来：播放器先留着，回来接着是原来那一帧，不重建。
    /// messagesCovering 晚一步复位，要一起算，否则切回首页那一下弹幕会被拆掉重来
    private var homeCovered: Bool { authorCovers || showMessages || messagesCovering }
    /// 返回动画走完，没再出现的播放页就是真没了，补上收尾
    private func flushHeldPages() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if !homeCovered { DYPushedPage.shared.flush() }
        }
    }

    /// 调试 DOUDUO_OPEN：需要本界面私有状态的入口
    private func debugOpen(_ o: String) {
        switch o {
        case "mine": showMine = true
        case "author": if let a = current?.author { openAuthorPage(a) }
        case "messages": showMessages = true
        case "login": web = DYWebTarget(url: URL(string: "https://www.douyin.com/?recommend=1")!)
        default: break
        }
    }

    /// 登录页 / 网页关掉后：重开签名页重新读登录态，再刷推荐，推荐流跟着账号走
    private func reloadAfterLogin() {
        DYLikeSyncCenter.shared.reset(reason: "reloadAfterLogin")
        live.reset()
        followList.resetModel(); followCurrentID = nil
        reloadRecommendationsAfterLogin()
        if tab == .live { Task { await live.load(bridge, reset: true) } }
    }

    var body: some View {
        loadedFeed
        .modifier(DYSearchPresentation(bridge: bridge, session: $searchSession, isSplit: $searchIsSplit,
                                      onOpen: { showComments = false }))
        .environment(\.dyOpenLiveRoom, { room in
            DYSearchSession.transition { searchSession = nil }
            enterFeedLive(room)
        })
        .onChange(of: showComments) { _, shown in
            if shown {
                searchSession = nil
                commentRailSettle = false
            } else {
                settleCommentRail()
            }
        }
        .environment(\.dyOpenCommentAuthor, { a in openAuthorPage(a) })
        .environment(\.dyOpenSettings, DYOpenSettingsAction { showSettings = true })
        .sheet(isPresented: $showSettings, onDismiss: {
            DDPlayback.shared.endSettingsCover(settingsCoverID)
            if feed.offlinePlayback { Task { await updateOfflineFeed(true, refresh: true) } }
        }) {
            DYSettingsScreen(onCacheCleared: { focusCurrent() },
                             offlineCandidateSource: { try await offlineCandidates($0) },
                             offlineInteractionBridge: bridge)
                .onAppear { DDPlayback.shared.beginSettingsCover(settingsCoverID) }
        }
        .fullScreenCover(item: $web, onDismiss: {
            // 人还在直播间里（点礼物去官网）时只关网页：重置直播会把人甩出直播间
            if tab == .live, live.entered { return }
            // 网页里可能登录 / 过了验证：重开签名页，先重新读登录态，再刷推荐
            reloadAfterLogin()
        }) { t in
            DouyinWebScreen(start: t.url)
        }
        .sheet(isPresented: $showAppLogin, onDismiss: { reloadAfterLogin() }) { DYAppLoginScreen() }
        .modifier(DYSessionLostAlert { showAppLogin = true })
        .onChange(of: bridge.followSession) { _, _ in
            followList.resetModel()
            followCurrentID = nil
        }
        .task { await pollNoticeUnread() }
        .task {
            #if DEBUG
            // 模拟器无触摸输入：DOUDUO_MSGTEST=1 → 起播后自动打开消息页
            if ProcessInfo.processInfo.environment["DOUDUO_MSGTEST"] == "1" {
                try? await Task.sleep(for: .seconds(8))
                showMessages = true
                DYLiveModel.log("DDMSGTEST auto-open messages")
            }
            #endif
        }
        .task {
            // 只预取一页直播元数据，不拉流、不进房；用户点直播时不必再从零等列表。
            guard tab != .live else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard live.rooms.isEmpty, !Task.isCancelled else { return }
            await live.load(bridge, reset: true)
        }
        .onChange(of: showMessages) { _, open in
            if open {
                DYMessageOpenProbe.tapped()
                DDPlayback.shared.pauseAll(reason: .cover)   // 立即停声，不等视频页退场
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))   // 弹出动画走完再让视频页退场
                    if showMessages { messagesCovering = true }
                }
            } else {
                messagesCovering = false
                DDPlayback.shared.releaseCover()   // 系统标签栏切页没有 onDismiss
                flushHeldPages()
                Task { await refreshNoticeUnread() }
            }
        }
        .modifier(DYDMBannerModifier(messagesVisible: showMessages, openMessages: { messagesStartOnMine = false; showMessages = true }))
        // 启动查新版本 / 刚升级完显示一次本次更新内容
        .modifier(DDReleaseNotesModifier())
        .onReceive(DYLikeSyncCenter.shared.$lastChange) { feed.applyExternalLikeChange($0) }
    }

    @ViewBuilder
    private var layoutRoot: some View {
        GeometryReader { geo in
            let wide = DYFeedOrientation.playAreaIsWide(geo)
            flatArrangement(geo)
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width >= DYDuoMetrics.legacyWideMin || (DYDuoMetrics.foldIsActive(proxy) && proxy.size.width > proxy.size.height)
                } action: { authorMeasuredSide = $0 }
                .onChange(of: authorMeasuredSide, initial: true) { _, side in
                    if !authorWorkOpen { authorSidePanel = side }
                }
                .onChange(of: authorWorkOpen) { _, open in
                    if !open { authorSidePanel = authorMeasuredSide }
                }
                .onAppear { feed.screenWide = wide }
                .onChange(of: wide) { _, w in
                    // 转屏过程中尺寸会抖几下，稳定 0.4 秒再重排
                    let token = UUID(); wideToken = token
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        guard wideToken == token, feed.screenWide != w else { return }
                        feed.screenWide = w
                        remixUpcoming()
                    }
                }
        }
    }

    /// 一套布局通吃所有状态，且**不换容器**（换容器会重建播放器 → 黑屏 / 重播）：
    /// - 平放/外屏：视频铺满；够宽时评论从右侧滑出（视频缩窄），窄屏走底部 sheet
    /// - 半折叠：视频自动缩到一多半，另一半常驻评论（宽>高→左右分；高>宽→上下分）
    private var commentItem: DYAweme? { tab == .follow ? followCommentItem : (current?.live == nil ? current : nil) }

    private var horizontalCommentStatus: Bool {
        (bookFoldComments || (duoLandscapeWindow && showComments))
            && !showSearch && !authorCovers && tab != .live && commentItem != nil
    }
    private var hidesCommentStatus: Bool {
        (hingeClosed || stacksLandscapeComments) && showComments && !showSearch
            && !authorCovers && tab != .live && commentItem != nil
    }
    /// 评论打开 → 顶栏、右侧栏、模块圆钮、视频上的按钮全部收起，评论在最顶层
    /// 评论打开或半折常驻 → 菜单和视频上的按钮全部收起，评论在最顶层（与经典 hidesVideoChrome 同口径）
    private var commentsOpen: Bool {
        !showSearch && tab != .live && commentItem != nil && (showComments || residentComments)
    }
    /// 右侧按钮列要不要收起：评论打开期间，以及评论面板滑下去的那段动画里。
    /// 按钮列画在这一层（评论区在视频页里面），面板收起时按钮列回来早了会压在面板上。
    private var commentChromeHidden: Bool { commentsOpen || commentRailSettle }
    /// 评论面板滑下去要这么久，按钮列等它走完再回来
    private static let commentRailSettleDelay: Duration = .seconds(DYCommentMotion.seconds)
    /// 宽屏的侧栏评论是当场出现的，频道栏和按钮列也当场收起。只靠上面的 if 拆掉，启动后第一次打开时
    /// 玻璃会慢慢散，半透明地压在评论上，所以外面这层容器直接不可见
    private var sidePanelHidesChrome: Bool { commentsOpen && feedHost.width >= DYDuoMetrics.legacyWideMin }

    private func settleCommentRail() {
        commentRailSettle = true
        let token = UUID()
        commentRailSettleToken = token
        Task { @MainActor in
            try? await Task.sleep(for: Self.commentRailSettleDelay)
            guard commentRailSettleToken == token else { return }
            commentRailSettle = false
        }
    }

    private func flatArrangement(_ geo: GeometryProxy) -> some View {
        // 评论排布四种界面同一份：DYCommentStage（搬自经典）
        DYCommentStage(geo: geo, bridge: bridge, aweme: commentItem, showComments: $showComments,
                       showSearch: showSearch, isLive: tab == .live,
                       stacksLandscapeComments: stacksLandscapeComments,
                       hidesCommentStatus: hidesCommentStatus, horizontalCommentStatus: horizontalCommentStatus,
                       authorPane: (id: showsAuthorPane ? authorFullTarget?.id : nil,
                                    workOpen: authorWorkOpen, supportsSidePanel: authorSidePanel),
                       authorPaneFraction: Self.authorPaneFraction(geo),
                       authorPaneSlides: true,
                       onPage: tab == .recommend ? { pageBy($0) } : nil,
                       onLiveTap: tab == .recommend ? current?.live.map { l in { enterFeedLive(l.room) } } : nil,
                       feed: { feedArea },
                       author: {
                           if showsAuthorPane, let a = authorFullTarget {
                               NavigationStack {
                                   DYAuthorScreen(bridge: bridge, author: a,
                                                  onClose: { closeAuthorFull() },
                                                  onWorkPresentationChange: { authorWorkOpen = $0 },
                                                  inlineChrome: true,
                                                  onExpand: { authorPaneUnder = true; authorExpanded = true })
                               }
                               .background(Color.ddBackground)
                               .dySwipeRightToClose { closeAuthorFull() }
                               .id(a.id)
                           }
                       },
                       onLayout: { resident, bookFold in
                           residentComments = resident
                           bookFoldComments = bookFold
                       })
    }

    /// 点页签只切页，不再顺手刷新（点顶部会误触成「刷新视频」）。
    /// 要换一批推荐走「更多 → 刷新推荐」。
    private func selectTab(_ target: DYTab) {
        DYLiveModel.log("DDTAB select target=\(target) from=\(tab) screen=upstream")
        guard tab != target else { return }
        if target != .live {
            liveModuleRequest = nil
        }
        tab = target
    }

    @ViewBuilder
    private var feedArea: some View {
        ZStack(alignment: .top) {
            if tab == .live {
                DYLiveFeed(bridge: bridge, model: live, onWeb: { u in web = DYWebTarget(url: u) }, active: web == nil && !overlayOpen,
                           topChrome: .zero, screenInsets: insets,
                           moduleRequest: liveModuleRequest,
                           previewMenu: { liveMoreItems },
                           // 简洁 / 极简：直播分类还没进房时右滑回推荐。
                           // 默认模式走频道分页自己的横滑，这里不重复接管。
                           onChannelDragEnd: { dx, _, _, _ in
                               guard !live.entered, dx > 70 else { return }
                               DYLiveModel.log("DDLIVE swipe-back dx=\(Int(dx))")
                               selectTab(.recommend)
                           })
            } else if tab == .follow {
                DYFollowFeed(bridge: bridge, insets: insets, active: tab == .follow && web == nil && !overlayOpen,
                             sharedPreloader: preloader,
                             onAuthor: { a in openAuthorPage(a.author) },
                             onAuthorFull: { a in openAuthorFull(a.author) },
                             onLogin: { showAppLogin = true },
                             onToast: { showToast($0) }, onComments: { item in
                                 followCommentItem = item; showComments = true
                             },
                             retainedList: followList,
                             preservedSelection: $followCurrentID)
            } else {
                recommendArea
            }
            if let t = feed.toast {
                Text(t).font(.footnote.weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.62)))
                    // 跟 DYActionHUD 同一位置
                    .padding(.bottom, DYSideColumn.noticeBottom)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .ignoresSafeArea(.container)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("douyin.toast")
            }
            #if DEBUG
            // UI 测试锚点：当前视频 id / 当前锁定倍速
            Text(currentID ?? "-").font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.currentID")
                .allowsHitTesting(false)
            Text(String(format: "%g", playbackRate)).font(.caption2).opacity(0.01)
                .accessibilityIdentifier("douyin.rate")
                .allowsHitTesting(false)
            DYRefreshProbeAnchor()
            #endif
        }
        // 顶栏要压在系统状态栏那一行，所以整块忽略顶部安全区；
        // 外屏左右有侧边控制区，安全区会把顶栏整行往左挤，所以水平方向也忽略（视频本来就铺满）
        .ignoresSafeArea(edges: [.top, .horizontal])
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { insets = geo.safeAreaInsets
                    }
                    .onChange(of: geo.safeAreaInsets) { _, v in insets = v }
            }
        }
        .onChange(of: tab) { _, t in
            // 关注流复用同一个预热池，切过去不清；只有进直播才收掉短视频播放器。
            if t == .follow { DYImmersiveState.shared.on = false }
            if t == .recommend { focusCurrent() } else if t == .live { preloader.clear() }
            if t != .live {
                live.stop()
                // 从横屏直播间直接切走也要回竖屏，别把直播间的方向锁带到推荐页。
                if DYLiveOrientation.shared.landscape { DYLiveOrientation.shared.exit() }
            }
        }
        .onChange(of: live.entered) { _, entered in
            guard !entered, liveFromFeed else { return }
            liveFromFeed = false
            DYLiveModel.log("DDFEEDLIVE back to recommend")
            if tab == .live { selectTab(.recommend) }
        }
        .onChange(of: tab) { _, t in if t != .live { liveFromFeed = false } }
        // 沉浸模式：进度画成彩虹圈套在灵动岛 / 外屏前摄外面（设置里可关）
        .overlay {
            if showsIslandRing {
                DYIslandProgressRing()
            }
        }
        // 沉浸模式同时藏时间 / 信号（根视图按 DDStatusBarPolicy 藏）
        .onChange(of: statusBarHidden, initial: true) { _, on in DDStatusBarPolicy.shared.immersive = on }
        .onDisappear { DDStatusBarPolicy.shared.immersive = false }
        // 完整画面只属于内屏竖拿：转横屏或合上就退出，不然界面一直藏着找不到退出键
        .onChange(of: DYSideColumn.fillsByDefault) { _, fills in
            guard !fills else { return }
            DYImmersiveState.shared.on = false
            DYImmersiveState.shared.listOn = false
        }
        .fullScreenCover(isPresented: $showMine, onDismiss: { DDPlayback.shared.releaseCover() }) {
            DYMineScreen(bridge: bridge,
                         onLogin: { reloadAfterLogin() },
                         onAuthor: { a in
                             showMine = false
                             DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { openAuthorPage(a.author) }
                         })
                .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        }
        .animation(DYMotion.panel, value: authorFullTarget?.id)
        .animation(DYMotion.panel, value: authorExpanded)
        // 右滑关栏时手指底下的作品格子会同时认成一次点击，栏随即被拆，onDismiss 永远不来：
        // 作者页没了就把 authorWorkOpen 归零，否则首页每条都不激活
        .onChange(of: authorFullTarget == nil) { _, gone in
            if gone { authorWorkOpen = false }
        }
        // 侧栏开着时换了视频：作者栏跟着换成新视频的作者
        .onReceive(NotificationCenter.default.publisher(for: DYCurrentVideo.changed)) { _ in
            followCurrentVideoAuthor()
        }

        .task(id: tab == .recommend && !feed.items.isEmpty) {
            guard tab == .recommend, !feed.items.isEmpty,
                  !UserDefaults.standard.bool(forKey: DYSideColumn.hintKey) else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            UserDefaults.standard.set(true, forKey: DYSideColumn.hintKey)
            showToast(DYSideColumn.hint)
        }

    }

    private func openAuthorFull(_ a: DYAweme.Author) { showComments = false; authorFullTarget = a }
    /// 点头像：内外屏都直接进整页，不经过右侧作者栏
    private func openAuthorPage(_ a: DYAweme.Author) { authorExpanded = true; openAuthorFull(a) }
    /// 关左滑打开的作者页：动画交给上面的 .animation(value:)，向右退出
    private func closeAuthorFull() { authorFullTarget = nil; authorExpanded = false; authorPaneUnder = false }
    /// 只在侧栏里跟随：整页盖着时视频划不动；作者栏里点开了作品时，当前条是作者自己的作品，不跟
    private func followCurrentVideoAuthor() {
        guard authorInPane, !authorWorkOpen, let shown = authorFullTarget,
              let next = DYCurrentVideo.author, next.id != shown.id else { return }
        authorFullTarget = next
    }
    /// 内屏右侧作者栏：内容占「扣掉右侧状态栏后」宽度的 1/3（状态栏那一列另算，挂在栏的右边）。
    /// Duo 内屏右侧状态栏不在 SwiftUI 安全区里，要用窗口量到的 windowRightInset 扣。
    static func authorPaneFraction(_ geo: GeometryProxy) -> CGFloat {
        let t = geo.safeAreaInsets.trailing
        let full = geo.size.width + t
        let status = max(t, DYDuoMetrics.windowRightInset)
        return ((full - status) / 3 + status) / max(full, 1)
    }




    /// 概念简洁：右缘上面那根按钮胶囊（当前视频的点赞等；直播频道放直播那一列），坐在导航胶囊正上方
    /// 和概念模式同一套尺寸：列中心对齐屏幕中心；外屏横放等矮屏按可用高度自动收行距、缩图标，绝不压住导航胶囊。
    private func conceptTopRail(_ entries: [DYFeedRailEntry]) -> some View {
        // 直播页不放右侧那根，关注 / 发现 / 铺满在顶上的「更多」里
        GeometryReader { screen in
            let h = screen.size.height
            // 直板机横屏收起了导航胶囊：不用再给它让位，按整屏高度取尺寸、上下居中
            let navHidden = hidesConceptNavForLandscape
            let layout = navHidden ? DYConceptRailLayout.fitting(h - 24, avatar: false)
                                   : DYConceptRailLayout.forScreen(height: h, avatar: false, items: navItems)
            DDBoostFade {
                ZStack(alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing) {
                    ForEach(entries, id: \.id) { entry in
                        entry.actions.modifier(DYRailSlideEffect(id: entry.id, current: entry.isCurrent && (tab != .recommend || entry.id == currentID)))
                    }
                }
            }
            .environment(\.dyConceptRailLayout, layout)
            // 列宽 54、胶囊宽 44 居中：外边距扣掉多出的一半，按钮和下面那根对齐
            .padding(capsuleOnLeft ? .leading : .trailing,
                     DYConceptMetrics.edge - (DYRailCapsule.columnWidth - DYConceptMetrics.width) / 2)
            .padding(.bottom, navHidden ? max(12, (h - layout.height) / 2)
                                        : DYSideColumn.railBottom(DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: layout.height, items: navItems), bottomInset: insets.bottom))
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
            .animation(.easeOut(duration: 0.2), value: layout)
        }
        // 挪动量要在忽略安全区之前加：加在外面会叠上系统那一列的宽度，挪过头
        .modifier(DYStatusColumnAlign(enabled: alignsConceptToStatusColumn, tag: "rail", onLeft: capsuleOnLeft))
        .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.top, .bottom, .leading] : [.top, .bottom, .trailing])
        .ignoresSafeArea(.keyboard)
        .modifier(DYRailInputLock())
    }

    /// 横屏看视频：黑色导航胶囊挡画面，收起。直板机看尺寸类；Duo 只在合上用外屏横放时收（展开的大屏不收）
    private var hidesConceptNavForLandscape: Bool {
        guard tab != .live else { return false }
        if DYDuoMetrics.isDuoHardware {
            return hingeClosed && (vSize == .compact || feedHost.width > feedHost.height)
        }
        return vSize == .compact
    }

    /// 沉浸退出键；外屏横放收起标签栏时换成解锁横屏的按钮
    @ViewBuilder
    private var conceptNavDock: some View {
        if hidesConceptNavForLandscape {
            // 横屏收起了导航胶囊；锁着横屏时常驻一颗解锁按钮（播放中也在），不然转不回竖屏
            if conceptOrientation == DYOrientationLock.landscape.rawValue {
                Button { DYOrientationLock.set(.auto) } label: {
                    Image(systemName: "lock.rotation")
                        .font(.headline)
                        .foregroundStyle(theme.media.onMedia.color(for: scheme))
                        .frame(width: DYRailCapsule.width, height: DYRailCapsule.width)
                        .contentShape(Circle())
                        .ddMediaGlassCircle()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("解除横屏锁定")
                .accessibilityIdentifier("douyin.orientation.unlock")
                .padding(capsuleOnLeft ? .leading : .trailing, 12).padding(.bottom, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
                .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.bottom, .leading] : [.bottom, .trailing])
            }
        } else if DYImmersiveState.shared.on, tab != .live {
            DYImmersiveExitButton(tint: theme.media.onMedia.color(for: scheme), hidesWhilePlaying: !DYImmersiveState.shared.fullPicture) {
                withAnimation(.easeOut(duration: 0.2)) { DYImmersiveState.shared.on = false }
            }
                .padding(capsuleOnLeft ? .leading : .trailing, DYConceptMetrics.edge)
                // 看完整画面时标签栏收起了，退出键落到右下角，跟进度条一行
                .padding(.bottom, DYImmersiveState.shared.fullPicture ? 34 : DYSideColumn.shared.barAtBottom ? 90 : DYConceptMetrics.bottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
                .modifier(DYStatusColumnAlign(enabled: alignsConceptToStatusColumn, tag: "nav", onLeft: capsuleOnLeft))
                .ignoresSafeArea(.container, edges: capsuleOnLeft ? [.bottom, .leading] : [.bottom, .trailing])
                .ignoresSafeArea(.keyboard)
                .modifier(DYRailInputLock())
        }
    }

    /// Duo 展开横放：系统把时间/电池放进右侧竖列，位置由系统定、App 挪不动。右缘两根胶囊对齐到这一列
    /// 外屏、内屏分别由设置开关决定（默认只对齐内屏）；胶囊挪到左边就不用对齐了
    private var alignsConceptToStatusColumn: Bool { true }

    @AppStorage(DYOrientationLock.key) private var conceptOrientation = DYOrientationLock.auto.rawValue
    /// 直播预览长按画面弹出的菜单：只放直播用得上的
    private var liveMoreItems: [DYMoreAction] {
        [
            DYMoreAction(id: "douyin.live.more.follow", title: "关注的直播", icon: "person.2") { publishLiveModule(.followedLive) },
            DYMoreAction(id: "douyin.live.more.discover", title: "发现", icon: "square.grid.2x2") { publishLiveModule(.discover) },
            DYMoreAction(id: "douyin.live.more.muted", title: "静音", icon: "speaker.slash", isOn: live.muted, group: 1) { live.muted.toggle() },
            DYMoreAction(id: "douyin.live.more.fill", title: "铺满屏幕", icon: "rectangle.expand.vertical", isOn: live.fillScreen, group: 1) {
                withAnimation(.easeInOut(duration: 0.2)) { live.fillScreen.toggle() }
            },
            DYMoreAction(id: "douyin.live.more.retry", title: "重新连接", icon: "arrow.clockwise", group: 1) { live.retry() },
            DYMoreAction(id: "douyin.settings", title: "设置", icon: "gearshape", group: 2) { showSettings = true },
        ]
    }

    @State private var liveModuleRequest: DYLiveModuleRequest?

    private func publishLiveModule(_ action: DYLiveModuleRequest.Action) {
        let token = (liveModuleRequest?.token ?? 0) + 1
        DYLiveModel.log("DDLIVEMODULE publish \(action) token=\(token)")
        liveModuleRequest = DYLiveModuleRequest(token: token, action: action)
    }

    @ViewBuilder
    private var recommendArea: some View {
        ZStack(alignment: .topLeading) {
            if feed.items.isEmpty {
                VStack(spacing: WuWeiDesign.Spacing.md) {
                    if let e = feed.error {
                        Text(e).font(.footnote).multilineTextAlignment(.center)
                            .foregroundStyle(Color.secondary)
                        HStack {
                            Button("重试") { Task { await retryEmptyRecommendations() } }
                                .buttonStyle(.borderedProminent)
                                .tint(.pink)   // 首页的强调色是白的，不指定就成了白底白字
                            Button("打开网页版") { web = DYWebTarget(url: DouyinWeb.home) }
                                .buttonStyle(.bordered)
                        }
                        DYHashtagFilterButton(tags: []).buttonStyle(.bordered)
                    } else {
                        ProgressView().tint(.primary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.colorScheme, .dark)
            } else {
                // 分页器（含「更快」收尾）见 DYFeedPager.swift
                DYFeedPager(items: feed.items, currentID: $currentID, scrollID: $scrollID,
                            userScrolling: $userScrolling, scrollEndTask: $scrollEndTask,
                            pageKey: { pageKey(for: $0, isCurrentItem: $1) }) { item, isCurrentItem in
                    if let live = item.live {
                        DYFeedLivePage(item: item, live: live,
                                       isCurrent: pageActive(isCurrentItem),
                                       insets: insets, onEnter: { enterFeedLive($0) },
                                       onEnded: { dropEndedLive(item.id) })
                    } else {
                        page(for: item, isCurrentItem: isCurrentItem)
                    }
                }
            }
        }
    }

    /// 推荐里刷到的直播 → 切到「直播」频道并直接进这一间（直播间页带弹幕、商品）
    private func enterFeedLive(_ room: DYLiveRoom) {
        liveFromFeed = true
        selectTab(.live)
        live.open(room)
    }

    private func pageActive(_ isCurrentItem: Bool) -> Bool {
        isCurrentItem && web == nil && tab == .recommend && !overlayOpen && !showSettings
    }
    /// 下面 page(for:) 和直播卡读到的数据，见 DYFeedPageKey
    private func pageKey(for item: DYAweme, isCurrentItem: Bool) -> DYFeedPageKey {
        let offline = offlinePlaybackContext(for: item)
        return DYFeedPageKey(item: item, active: pageActive(isCurrentItem), insets: insets, resume: resume[item.id],
                             liked: feed.liked.contains(item.id), collected: feed.collected.contains(item.id),
                             localOnly: offline.localOnly, offlinePosition: offline.position, offlineTotal: offline.total)
    }

    /// 单页构造拆成独立函数：参数太多，写在 ForEach 里会让类型检查超时。
    private func page(for item: DYAweme, isCurrentItem: Bool) -> some View {
        let active = pageActive(isCurrentItem)
        return DYVideoPage(item: item,
                           isCurrent: active,
                           insets: insets,
                           resume: resume[item.id],
                           liked: feed.liked.contains(item.id),
                           collected: feed.collected.contains(item.id),
                           onLike: { toggleLike(item.id, force: nil) },
                           onCollect: { toggleCollect(item.id) },
                           onDoubleTap: { toggleLike(item.id, force: true) },
                           onComments: { showComments.toggle() },
                           onSearch: { openSearch() },
                           onAuthor: { openAuthorPage(item.author) },
                           onSavePosition: { resume[item.id] = $0; saveSession() },
                           preloader: preloader,
                           bridge: bridge,
                           onToast: { showToast($0) },
                           onDislike: { dislike(item.id) },
                           onEnded: { playNext(after: item.id) },
                           // 左滑：打开作者主页（内屏先开右侧作者栏）
                           onNavigateLeft: { openAuthorFull(item.author) })
            .environment(\.dyOfflineVideoPlayback, offlinePlaybackContext(for: item))
            .environment(\.dyPiPChain, DYPiPChain.Hooks(next: { await pipNext(after: $0) }, settle: { pipSettle($0, $1) }))
    }

    private func rateTitle(_ r: Double) -> String { r == 1 ? "正常速度" : String(format: "%g 倍速", r) }
}

@MainActor private final class DYResumeStore {
    var positions: [String: Double]
    nonisolated init(_ positions: [String: Double]) { self.positions = positions }
}

struct DYWebTarget: Identifiable { let id = UUID(); let url: URL }

/// 右侧功能栏的几何：进度环外径 = 玻璃胶囊宽（50pt）；入口到胶囊的间距沿用胶囊到「更多」的间距（actionGroupSpacing）。
enum DDRailMetrics {
    static let entryDiameter: CGFloat = DYRailCapsule.width
}

/// 按住 ≥ threshold 秒算「长按」，抬手前一直保持；不满 threshold 抬手算「单击」。
/// 用 DragGesture(minimumDistance: 0) 自己计时：系统的 onLongPressGesture 达到时长后会自动结束，
/// 无法做到「按住期间一直显示、抬手才消失」。

/// 当前安装的版本号与构建号，读自 Info.plist。
enum DDAppVersion {
    static var display: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }
}

enum DYTab: CaseIterable { case follow, recommend, live
    var symbol: String {
        switch self {
        case .follow: "heart.fill"
        case .recommend: "play.rectangle"
        case .live: "dot.radiowaves.left.and.right"
        }
    }

    var title: String {
        switch self {
        case .follow: "关注"
        case .recommend: "推荐"
        case .live: "直播"
        }
    }
}

// MARK: - follow-selection

/// 关注流回来时按作品 ID 恢复，ID 不在当前列表里才落到第一条。
enum DYFollowFeedSelection {
    static func restored(preserved: String?, ids: [String]) -> String? {
        if let preserved, ids.contains(preserved) { return preserved }
        return ids.first
    }
}

// MARK: - follow-selection-end
