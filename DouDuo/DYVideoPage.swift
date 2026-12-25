// 单条视频页（原来在 DouyinFeedView.swift 里）
import QuartzCore
import SwiftUI
import Combine
import WebKit
import AVFoundation
import PhotosUI

// MARK: - 单页

struct DYVideoPage: View {
    @Environment(\.dySearchCoversVideo) private var searchCoversVideo
    @Environment(\.dyHashtagFilterPresented) private var filterPresented
    @Environment(\.dyStandaloneBack) private var standaloneBack
    let onSearch: () -> Void
    var onBack: (() -> Void)?
    let item: DYAweme
    let isCurrent: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let onLike: () -> Void
    let onCollect: () -> Void
    let onDoubleTap: () -> Void
    let onComments: () -> Void
    let onAuthor: () -> Void
    let onSavePosition: (Double) -> Void
    let preloader: DYPreloader
    let bridge: DouyinBridge?
    let onToast: ((String) -> Void)?
    /// 只有推荐流传：关注 / 搜索 / 我的 里不显示「不感兴趣」
    let onDislike: (() -> Void)?
    /// 播完切下一条（「自动连播」打开才生效）
    var onEnded: (() -> Void)? = nil
    var onNavigateLeft: (() -> Void)? = nil
    init(item: DYAweme, isCurrent: Bool, insets: EdgeInsets, resume: Double?, liked: Bool, collected: Bool,
         onLike: @escaping () -> Void, onCollect: @escaping () -> Void, onDoubleTap: @escaping () -> Void,
         onComments: @escaping () -> Void, onSearch: @escaping () -> Void = {}, onAuthor: @escaping () -> Void, onSavePosition: @escaping (Double) -> Void,
         preloader: DYPreloader, bridge: DouyinBridge? = nil, onToast: ((String) -> Void)? = nil,
         onDislike: (() -> Void)? = nil,
         onEnded: (() -> Void)? = nil,
         onNavigateLeft: (() -> Void)? = nil, onBack: (() -> Void)? = nil) {
        self.item = item; self.isCurrent = isCurrent; self.insets = insets; self.resume = resume
        self.liked = liked; self.collected = collected
        self.onLike = onLike; self.onCollect = onCollect; self.onDoubleTap = onDoubleTap
        self.onComments = onComments; self.onAuthor = onAuthor; self.onSavePosition = onSavePosition
        self.preloader = preloader; self.bridge = bridge; self.onToast = onToast
        self.onDislike = onDislike
        self.onEnded = onEnded
        self.onNavigateLeft = onNavigateLeft
        self.onSearch = onSearch; self.onBack = onBack
    }

    var body: some View {
        Group {
            DYUpstreamVideoPage(item: item, isCurrent: isCurrent && !searchCoversVideo && !filterPresented, insets: insets, resume: resume,
                liked: liked, collected: collected, onLike: onLike, onCollect: onCollect,
                onDoubleTap: onDoubleTap, onComments: onComments, onSearch: onSearch, onAuthor: onAuthor,
                onSavePosition: onSavePosition, preloader: preloader, bridge: bridge, onToast: onToast,
                onDislike: onDislike, onEnded: onEnded, onBack: onBack ?? standaloneBack,
                onSwipeLeft: onNavigateLeft)
        }
        .modifier(DYForwardFeedbackPresentation(bottomInset: insets.bottom, isCurrent: isCurrent))
        .onAppear {
            if isCurrent { DYCurrentVideo.author = item.author }
        }
        .onChange(of: isCurrent) { _, on in
            if on { DYCurrentVideo.author = item.author }
        }
    }
}

/// 签名页 + 推荐流：挂在 DouyinFeedScreen 上，经典与默认/简洁/极简两套根视图共用。
/// 以前两套根视图各建一份，切换界面模式等于重新启动一次推荐流（换一批视频、进度丢失）。
/// 不带 @Published：外层不需要跟着推荐流的变化重算。
@MainActor
final class DYFeedShared: ObservableObject {
    let bridge = DouyinBridge()
    let feed = DYFeedModel()
}

struct DouyinFeedScreen: View {
    @StateObject private var shared = DYFeedShared()
    var body: some View {
        Group {
            DYUpstreamFeedScreen(bridge: shared.bridge, feed: shared.feed)
        }
        .modifier(DYHashtagFilterPresentation())
        // 剪贴板里有抖音视频链接：回到 App 直接打开播放
        .modifier(DYSharedLinkOpener(bridge: shared.bridge))
        .background(alignment: .topLeading) {
            DYDMMonitorHost()
        }
        .task { DYLaunchMute.announce(shared.feed) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            DYLaunchMute.announce(shared.feed)
        }
    }
}

extension DYLaunchMute {
    static let notice = "已静音播放 · 按音量键或在菜单里取消静音"
    /// 开着「默认静音」且当前确实静音时才提示（用户在菜单里取消了静音就不再提示）
    @MainActor static func announce(_ feed: DYFeedModel) {
        guard UserDefaults.standard.bool(forKey: key), UserDefaults.standard.bool(forKey: mutedKey) else { return }
        // 首屏刚出来时让开 0.6 秒，免得和启动画面挤在一起
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { feed.showToast(notice) }
    }
}

extension EnvironmentValues {
    @Entry var dyStandaloneBack: (() -> Void)? = nil
    @Entry var dyStandaloneBackIdentifier = "douyin.list.back"
}

struct DYUpstreamVideoPage: View {
    @Environment(\.dyConceptRailLayout) private var conceptRailLayout
    @Environment(\.dyStandaloneBackIdentifier) private var backIdentifier
    @Environment(\.dyOfflineVideoPlayback) private var offlinePlayback
    private var usesOfflineFile: Bool { offlinePlayback?.inLibrary == true }
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.verticalSizeClass) private var vSize
    private var actionColumnWidth: CGFloat { 54 }
    /// 跟底部进度条同一条左边线
    private var chromeSidePadding: CGFloat { 16 }
    // Full-bleed ancestors may report zero safe-area insets. Read the app's
    // foreground key window as a fallback, never a guessed device/rail width.
    @Environment(\.dyCommentsOpen) private var commentsOpen
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    let item: DYAweme
    let isCurrent: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let onLike: () -> Void
    let onCollect: () -> Void
    let onDoubleTap: () -> Void
    let onComments: () -> Void
    let onSearch: () -> Void
    let onAuthor: () -> Void
    let onSavePosition: (Double) -> Void
    let preloader: DYPreloader
    let bridge: DouyinBridge?
    let onToast: ((String) -> Void)?
    /// 只有推荐流传：关注 / 搜索 / 我的 里不显示「不感兴趣」
    let onDislike: (() -> Void)?
    /// 「更多」菜单末尾追加的条目（消息 / 我的 / 设置），由推荐流注入
    /// 播完切下一条（「自动连播」打开才生效）
    var onEnded: (() -> Void)? = nil
    var onBack: (() -> Void)? = nil
    /// 左滑进作者主页；没给就跟点头像一样
    var onSwipeLeft: (() -> Void)? = nil
    @AppStorage("douyin_autoplay_v1") private var autoNext = false
    @AppStorage("douyin_muted_v1") private var muted = false
    @AppStorage("douyin_bg_play_v1") private var bgPlay = false
    @State private var heart = false
    @State private var shareCoversOfflineVideo = false
    /// 概念简洁：转发对话框开着没有、分享键在屏幕上的位置（对话框的尖角指着它）
    @State private var showForward = false
    @State private var saving = false
    @FocusState private var danmakuFocused: Bool
    @StateObject private var dm = DYDanmakuModel()
    @AppStorage(DYVideoFit.preferenceKey) private var autoFit = true
    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    @AppStorage("douyin_playback_rate_v1") private var playbackRate = 1.0
    @AppStorage(DYOrientationLock.key) private var orientationLock = DYOrientationLock.auto.rawValue
    @Environment(\.dyOpenSettings) private var openSettings
    /// 设置「胶囊靠左」：互动按钮列 / 导航胶囊换到左缘，文案跟着让位
    private var capsuleOnLeft: Bool { DYSideColumn.followsLeft }
    /// 单列侧栏（自改，见 DYSideColumn）
    @Environment(\.dyHingeClosed) private var hingeClosed
    /// 左滑进作者页、进度改拖底部进度条：默认界面和单列侧栏（底部有进度条的两种）。
    /// 简洁 / 极简 / TikTok 概念版没有底部进度条，保留作者原来的横滑快进。
    private var swipesToAuthor: Bool { true }
    /// 单列侧栏：进度条只画在画面下面，不伸进侧栏
    private var progressInsets: EdgeInsets {
        return capsuleOnLeft ? EdgeInsets(top: 0, leading: DYSideColumn.width, bottom: DYSideColumn.bottomLift, trailing: 0)
                             : EdgeInsets(top: 0, leading: 0, bottom: DYSideColumn.bottomLift, trailing: DYSideColumn.width)
    }
    /// 单独视频页的按钮列对齐右侧时间 / 电池列：条件与首页 alignsConceptToStatusColumn 相同
    private var alignsToStatusColumn: Bool {
        // 单列侧栏：跟着系统那一侧，总是对齐时间 / 摄像头
        return capsuleOnLeft == DYSideColumn.followsLeft
    }
    /// 长按加速时右侧按钮/作者区淡出；这些控件按住也能触发加速（见 DYHoldBoost）。
    @StateObject private var boost = DYBoostControl()
    private var immersive: DYImmersiveState { DYImmersiveState.shared }
    /// 首页和点进去的视频各记各的沉浸，互不带入
    private var immersed: Bool { onBack == nil ? immersive.on : immersive.listOn }
    private func setImmersed(_ on: Bool) {
        withAnimation(.easeOut(duration: 0.2)) { if onBack == nil { immersive.on = on } else { immersive.listOn = on } }
    }
    /// 沉浸只在播放时藏界面：暂停后侧栏 / 信息都回来，「更多」位仍是退出沉浸。
    /// 播放器自身的干净画面（duoCleanScreen）仍按 immersed，切暂停不重绑画中画音频。
    private var chromeHidden: Bool { immersed && (fullPicture || !DYPlaybackVisibility.shared.paused) }
    /// 内屏竖拿的沉浸 = 看完整画面：平时铺满，捏拢进来、捏开或点退出键回去
    private var fullPicture: Bool { immersed && DYSideColumn.fillsByDefault }

    init(item: DYAweme, isCurrent: Bool, insets: EdgeInsets, resume: Double?, liked: Bool, collected: Bool,
         onLike: @escaping () -> Void, onCollect: @escaping () -> Void, onDoubleTap: @escaping () -> Void,
         onComments: @escaping () -> Void, onSearch: @escaping () -> Void, onAuthor: @escaping () -> Void, onSavePosition: @escaping (Double) -> Void,
         preloader: DYPreloader, bridge: DouyinBridge? = nil, onToast: ((String) -> Void)? = nil,
         onDislike: (() -> Void)? = nil,
         onEnded: (() -> Void)? = nil, onBack: (() -> Void)? = nil, onSwipeLeft: (() -> Void)? = nil) {
        self.item = item; self.isCurrent = isCurrent; self.insets = insets; self.resume = resume
        self.liked = liked; self.collected = collected
        self.onLike = onLike; self.onCollect = onCollect; self.onDoubleTap = onDoubleTap
        self.onComments = onComments; self.onSearch = onSearch; self.onAuthor = onAuthor; self.onSavePosition = onSavePosition
        self.preloader = preloader; self.bridge = bridge; self.onToast = onToast
        self.onDislike = onDislike
        self.onEnded = onEnded
        self.onBack = onBack
        self.onSwipeLeft = onSwipeLeft
    }

    var body: some View {
        let fg = theme.media.onMedia.color(for: scheme)
        ZStack(alignment: .bottomLeading) {
            if item.images.isEmpty,
               let source = usesOfflineFile ? offlinePlayback?.localURL() : item.play.flatMap(URL.init(string:)) {
                // 只用「整条缓存」或「在线流」：不再走头部缓存 + 接续（那一下切换必然闪/卡）
                // 注意：不要拿「预存的第一段」起播——半截 MP4 的样本表指向文件尾，
                // AVFoundation 会直接报 -11828（实测长横屏视频因此黑屏 14–28 秒）。
                // 长视频：整条缓存好了本地播，没缓存好就走重定向地址流播（1–2 秒起播）。
                let url = usesOfflineFile ? source : (DYVideoCache.localURL(item.id) ?? source)
                // 复用影库播放器：横滑快进（带预览缩略图）、双击、长按 2 倍速、竖滑切视频、底部可拖进度条、VLC 兜底
                DYDanmakuFed(feed: dm.feed, enabled: danmakuOn) { danmaku in
                    PlayerPage.external(id: item.id, title: item.desc, url: url, durationSec: item.duration,
                                        isActive: isCurrent && !shareCoversOfflineVideo, topInset: insets.top, bottomInset: insets.bottom,
                                        resumePosition: resume, compactChrome: true,
                                        preparedPlayer: usesOfflineFile ? nil : { preloader.take(item.id) },
                                        returnPlayer: usesOfflineFile ? nil : { preloader.giveBack(item.id, $0) },
                                        onEnded: autoNext ? onEnded : nil,
                                        onDoubleTap: {
                                            onDoubleTap()
                                            heart = true
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                                        },
                                        onSavePosition: onSavePosition, onClose: {}, fillWidth: DYSideColumn.fillsByDefault ? !immersed : autoFit && !hingeClosed,
                                        onFillWidthChange: { fill in
                                            if DYSideColumn.fillsByDefault { setImmersed(!fill) } else { autoFit = fill }
                                        },
                                        danmaku: danmaku,
                                        altURL: usesOfflineFile ? nil : source,
                                        quality: item.q,
                                        fastURL: usesOfflineFile ? nil : item.playFast.flatMap(URL.init(string:)),
                                        posterURL: usesOfflineFile ? nil : item.cover.flatMap(URL.init(string:)),
                                        videoAspect: item.height > 0 ? item.width / item.height : 0,
                                        headEndSeconds: nil,
                                        continuationURL: nil,
                                        onSwipeLeft: swipesToAuthor ? { if !boost.blocksTap { (onSwipeLeft ?? onAuthor)() } } : nil,
                                        // 长按画面中间弹系统菜单，长按两侧仍是 2 倍速
                                        contextMenu: immersed ? nil : { moreItems },
                                        boost: boost)
                        .environment(\.duoCleanScreen, immersed)
                        .environment(\.dyFullPicture, fullPicture)
                        .environment(\.duoContentInsets, progressInsets)
                        .environment(\.dyInfoScrim, showsInfoScrim ? (captionExpanded ? 420 : 260) : 0)
                }
            } else if usesOfflineFile {
                ContentUnavailableView("这个离线视频已移除", systemImage: "airplane")
            } else {
                // 图集也要有背景音乐（原来只翻图、没声音）
                DYImageGallery(images: item.images,
                               liveClips: DYLiveClipStore.clips(item.liveVideos, alts: item.liveVideoAlts),
                               musicURLs: item.galleryMusicURLs,
                               isActive: isCurrent,
                               muted: muted,
                               onDoubleTap: {
                                   onDoubleTap()
                                   heart = true
                                   DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { heart = false }
                               })
                    .overlay { DYInfoScrim(height: showsInfoScrim ? (captionExpanded ? 420 : 260) : 0) }
            }

            if heart {
                Image(systemName: "heart.fill")
                    .font(.system(size: theme.typography.pointSize(.splash)))
                    .scaleEffect(1.7)
                    .foregroundStyle(theme.status.danger.color(for: scheme))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.scale.combined(with: .opacity))
                    .allowsHitTesting(false)
            }

            if commentsOpen {
                // 评论打开：视频上的按钮 / 信息全部收起，评论在最顶层
            } else {
                // 整组按钮跟着系统侧栏边缘走
                DYAdaptiveActionRail { edge in
                    HStack(alignment: .bottom, spacing: 12) {
                        // 胶囊靠左：给按钮列让位的占位块换到左边，文案跟着右移
                        if edge == .leading || capsuleOnLeft { railSpacer }
                        if !chromeHidden { info(fg).transition(.opacity) }
                        Spacer(minLength: 0)
                        if edge == .trailing, !capsuleOnLeft { railSpacer }
                    }
                    .padding(.horizontal, chromeSidePadding)
                    .padding(.bottom, max(insets.bottom, 18))
                    .padding(.bottom, DYSideColumn.bottomLift)
                }
                // 长按加速时淡出按钮和信息，画面干净；不禁用点击区，手指按在按钮上也能继续加速。
                .opacity(boost.boosting ? 0 : 1)
                .animation(.easeOut(duration: 0.15), value: boost.boosting)
            }
        }
        .overlay {
            if conceptStandalone, !commentsOpen { conceptStandaloneRail(fg) }
        }
        .overlay(alignment: .bottom) {
            if dm.showInput, rootRailTab == nil || onBack != nil {
                DYDanmakuBar(model: dm, focused: $danmakuFocused, onSend: sendDanmaku).padding(.bottom, max(insets.bottom, 12) + 6)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: liked) { old, new in !old && new }
        .preference(key: DYFeedInputActivePreference.self, value: isCurrent && dm.showInput)
        .preference(key: DYFeedComposerPreference.self, value: composerEntry)
        .preference(key: DYFeedRailPreference.self, value: railEntry(fg))
        .modifier(DYShareCardPresentation(isPresented: $showForward) {
            DYForwardScreen(item: item, fromOfflineLibrary: usesOfflineFile,
                            onlineActionsAllowed: offlinePlayback?.onlineActionsAllowed != false,
                            onWatchLater: bridge == nil ? nil : { addWatchLater() }, onDislike: onDislike)
        })
        .preference(key: DYTouchpadActionsKey.self, value: isCurrent && onBack == nil ? DYTouchpadActions(id: item.id, view: AnyView(actions(fg))) : nil)
        .animation(.snappy, value: heart)
        .onChange(of: isCurrent) { _, c in
            if !c { dm.showInput = false; showForward = false }
            if c, onBack == nil { DYBoostRouter.shared.adopt(boost) }
        }
        .onAppear { if isCurrent, onBack == nil { DYBoostRouter.shared.adopt(boost) } }
        // 弹幕：轮到这条时才拉（一次拉整条视频的）——共用 DYDanmakuModel
        .task(id: isCurrent) { await dm.load(item, isCurrent: isCurrent, bridge: bridge) }
        .onReceive(bridge?.$authorFollowStates.eraseToAnyPublisher() ?? Just([:]).eraseToAnyPublisher()) { states in
            followedOverride = item.author.secUid.flatMap { states[$0] } ?? item.author.uid.flatMap { states[$0] }
        }
    }
    @State private var followedOverride: Bool?

    private func sendDanmaku() {
        Task { if await dm.send(item, bridge: bridge, onToast: onToast) { danmakuFocused = false } }
    }

    private var composerEntry: [DYFeedComposerEntry] {
        guard isCurrent, dm.showInput, onBack == nil, let rootRailTab else { return [] }
        return [DYFeedComposerEntry(id: item.id, tab: rootRailTab,
                                   content: AnyView(DYDanmakuBar(model: dm, focused: $danmakuFocused, onSend: sendDanmaku).padding(.bottom, 8)))]
    }

    private func railEntry(_ fg: Color) -> [DYFeedRailEntry] {
        guard onBack == nil, let rootRailTab else { return [] }
        let column = AnyView(conceptColumn(fg))
        return [DYFeedRailEntry(id: item.id, tab: rootRailTab, isCurrent: isCurrent, actions: column)]
    }

    /// 加入稍后再看。抖音确认了才提示成功。
    private func addWatchLater() {
        guard let bridge else { return }
        Task {
            do {
                switch try await bridge.addWatchLater(item.id) {
                case .ok: onToast?("已加入稍后再看")
                case .notLoggedIn: onToast?("抖音未登录")
                case .failed(let why): onToast?("没加进去：" + why)
                }
            } catch { onToast?("没加进去：" + error.localizedDescription) }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        onToast?("正在保存…")
        Task {
            do {
                try await DYSaver.save(item, fromOfflineLibrary: usesOfflineFile)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onToast?(item.images.isEmpty ? "视频已保存到相册" : "图集已保存到相册")
            } catch {
                onToast?("保存失败：\(error.localizedDescription)")
            }
            saving = false
        }
    }

    @State private var captionExpanded = false
    private var showsInfoScrim: Bool { !chromeHidden && !commentsOpen && !boost.boosting }

    /// 左下信息区三层：作者和关注、文案、日期。小黄车单独在最上面一排
    private func info(_ fg: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let product = item.product {
                DYProductPill(product: product, foreground: fg)
                    // 直板机横屏时这一行贴左缘，正好压在灵动岛上：相交就整行往屏内让开
                    .modifier(DYIslandSideAvoid())
            }
            HStack(spacing: 12) {
                Button(action: { if !boost.blocksTap { onAuthor() } }) {
                    HStack(spacing: 8) {
                        CachedAsyncImage(url: item.author.avatar.flatMap(URL.init(string:))) { img in
                            img.resizable().scaledToFill()
                        } placeholder: { theme.media.chromeFill.color(for: scheme) }
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                        Text(item.author.name).font(.dyMediaName).foregroundStyle(fg).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .modifier(DYHoldBoost(control: boost))
                .accessibilityIdentifier("douyin.author")
                // 关注过就不显示。主页里关注的以 bridge 记下的为准，返回后立即消失
                if bridge != nil, !(followedOverride ?? ((item.author.follow ?? 0) > 0)) { followButton }
            }
            if !item.desc.isEmpty {
                DYExpandableTitle(text: item.desc, foreground: fg,
                                  secondary: theme.media.onMediaSecondary.color(for: scheme),
                                  hashtagNames: item.hashtagNames ?? [],
                                  expanded: $captionExpanded)
            }
            DYWorkMetadataText(item: item, active: isCurrent, compact: !captionExpanded)
                .font(.caption)
                .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
                .lineLimit(captionExpanded ? 3 : 1)
                .fixedSize(horizontal: false, vertical: true)
                // 文案短、没有「展开」时，点日期也能看完整信息（城市、AI 生成声明）
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(DYMotion.panel) { captionExpanded.toggle() } }
            // 不放音乐行：同款音乐的作品列表接口（music/aweme）被风控拦着，点了也去不了
        }
        .themeShadow(.mediaLabel)
        .dyMediaTypeLimit()
        .onChange(of: isCurrent) { _, current in if !current { captionExpanded = false } }
    }

    @State private var followBusy = false
    /// 单列侧栏：关注键跟作者名放一起
    private var followButton: some View {
        Button {
            guard !boost.blocksTap, let bridge, !followBusy else { return }
            followBusy = true
            Task {
                defer { followBusy = false }
                do { if let failure = try await bridge.followVideoAuthor(item.author) { onToast?(failure) } }
                catch { onToast?("关注失败：" + error.localizedDescription) }
            }
        } label: {
            Text("关注").font(.caption.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 24)
                .background(theme.status.danger.color(for: scheme), in: .capsule)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(followBusy)
        .padding(.vertical, -7)   // 点按区 44，不撑高这一行
        .accessibilityLabel("关注 " + item.author.name)
        .accessibilityIdentifier("douyin.author.follow")
    }

    /// 小红书式右侧栏：一根竖向液态玻璃胶囊（赞 / 评论 / 收藏 / 搜索，数字在图标下），下方单独一颗「更多」圆按钮
    @Environment(\.dyRootRailTab) private var rootRailTab

    /// 概念简洁里不在首页按钮列里的视频（朋友发的、博主主页、我的作品、搜索…）：按钮列自己画，和首页同位置同尺寸
    private var conceptStandalone: Bool { rootRailTab == nil || onBack != nil }

    /// 按钮列画在外层，这里只给它让出宽度
    private var railSpacer: some View {
        Color.clear.frame(width: actionColumnWidth, height: 0).allowsHitTesting(false)
        .padding(.horizontal, hSize == .compact ? 9 : 0)
    }

    /// 简洁 / 极简：点开的视频（搜索、博主主页、我的、消息）没有底部进度条，
    /// 进度画在返回键外圈——跟首页模块入口同一颗进度环（同尺寸、同线宽、同颜色）。
    private func backButton(_ fg: Color, _ onBack: @escaping () -> Void) -> some View {
        ZStack {
            Button(action: onBack) {
                Image(systemName: "chevron.backward")
                    .font(.title2.weight(.medium))
                    .foregroundStyle(fg)
                    .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .ddMediaGlassCircle()   // 亮色模式下视频上的玻璃控件仍保持暗色
        }
        .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("返回上一层")
        .accessibilityIdentifier(backIdentifier)
    }

    /// 概念简洁的单独视频：按钮列和首页 conceptTopRail 同一套位置（列中心对齐屏幕中心、右缘对齐），返回键独立放在点赞上面
    private func conceptStandaloneRail(_ fg: Color) -> some View {
        GeometryReader { screen in
            let h = screen.size.height
            let base = DYConceptRailLayout.forScreen(height: h, avatar: false, items: 3)
            let above = CGFloat((onBack == nil ? 0 : 1) + (immersed ? 1 : 0)) * (DDRailMetrics.entryDiameter + theme.media.actionGroupSpacing)
            let place = DYSideColumn.belowStatus(
                height: h, barTop: DYSideColumn.shared.barTop, above: above,
                bottom: DYSideColumn.railBottom(DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: base.height, items: 3), bottomInset: insets.bottom),
                layout: base)
            let layout = place.layout
            VStack(spacing: theme.media.actionGroupSpacing) {
                if immersed { DYImmersiveExitButton(tint: fg, hidesWhilePlaying: !fullPicture) { setImmersed(false) }.themeShadow(.mediaLabel) }
                // 看完整画面时只剩退出键，跟首页一样落到右下角
                if !fullPicture {
                    if let onBack {
                        backButton(fg, onBack).themeShadow(.mediaLabel)
                            .opacity(chromeHidden ? 0 : 1).allowsHitTesting(!chromeHidden)
                    }
                    conceptColumn(fg)
                }
            }
            .frame(width: DYRailCapsule.columnWidth)
            .environment(\.dyConceptRailLayout, layout)
            .padding(capsuleOnLeft ? .leading : .trailing,
                     DYConceptMetrics.edge - (DYRailCapsule.columnWidth - DYConceptMetrics.width) / 2)
            .padding(.bottom, fullPicture ? 34 : place.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: capsuleOnLeft ? .bottomLeading : .bottomTrailing)
            .animation(.easeOut(duration: 0.2), value: layout)
            .animation(.easeOut(duration: 0.2), value: place.bottom)
        }
        // 跟首页 conceptTopRail 一样让开右侧时间 / 电池那一列；要加在忽略安全区之前，加在外面会挪过头
        .modifier(DYStatusColumnAlign(enabled: alignsToStatusColumn, tag: "standalone", onLeft: capsuleOnLeft))
        .ignoresSafeArea()
        .opacity(boost.boosting ? 0 : 1)
        .animation(.easeOut(duration: 0.15), value: boost.boosting)
    }

    private func actions(_ fg: Color) -> some View {
        VStack(spacing: theme.media.actionGroupSpacing) {
            if let onBack { backButton(fg, onBack).opacity(chromeHidden ? 0 : 1).allowsHitTesting(!chromeHidden) }
            DYRailCapsule(slots: railSlots(fg), blocksTap: { boost.blocksTap }, boost: boost)
                .opacity(chromeHidden ? 0 : 1)
                .allowsHitTesting(!chromeHidden)
                .accessibilityHidden(chromeHidden)
            if immersed {
                DYImmersiveExitButton(tint: fg) { setImmersed(false) }
            } else {
                moreMenu(fg)
            }
        }
        .themeShadow(.mediaLabel)
    }

    /// 概念 / 概念简洁按钮列：点赞、收藏点完给一句提示（按点之前的状态说结果）
    private func likeWithHUD() {
        DYActionHUD.show(liked ? "已取消点赞" : "已点赞", icon: liked ? "heart.slash" : "heart.fill")
        onLike()
    }
    private func collectWithHUD() {
        DYActionHUD.show(collected ? "已取消收藏" : "已收藏", icon: collected ? "star.slash" : "star.fill")
        onCollect()
    }

    /// 概念简洁首页的按钮列：不放头像（左下作者区已有），只有实心图标。尺寸同概念模式，由外壳按屏幕高度给（矮屏自动收）。
    /// 分享键就是转发（弹对话框）；不感兴趣 / 倍速 / 稍后再看等在导航胶囊的「更多」里。
    private func conceptColumn(_ fg: Color) -> some View {
        let l = conceptRailLayout
        return VStack(spacing: l.spacing) {
            DYConceptRailButton(icon: DYSideColumn.icon("heart", "heart", on: liked), text: DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                                tint: liked ? theme.status.danger.color(for: scheme) : fg, id: "douyin.like", name: "点赞",
                                scale: l.glyph, number: l.number, blocksTap: { boost.blocksTap }, action: likeWithHUD)
            DYConceptRailButton(icon: DYSideColumn.icon("ellipsis.bubble", "comment"), text: DYFormat.count(item.stats.comment), tint: fg,
                                id: "douyin.comments", name: "评论", scale: l.glyph, number: l.number,
                                blocksTap: { boost.blocksTap }, action: onComments)
            DYConceptRailButton(icon: DYSideColumn.icon("star", "star", on: collected), text: DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                                tint: collected ? theme.status.warning.color(for: scheme) : fg, id: "douyin.collect", name: "收藏",
                                scale: l.glyph, number: l.number, blocksTap: { boost.blocksTap }, action: collectWithHUD)
            // 分享键就是转发：弹系统卡片（好友 / 复制链接 / 下载 / 更多分享）
            DYConceptRailButton(icon: DYSideColumn.icon("arrowshape.turn.up.right", "share", on: showForward), text: DYFormat.count(item.stats.share), tint: fg,
                                id: "douyin.share", name: "转发", scale: l.glyph, number: l.number,
                                blocksTap: { boost.blocksTap }) {
                DYLiveModel.log("DDFORWARD share tap ")
                showForward = true
            }
        }
        .padding(.vertical, DYConceptRailLayout.verticalPadding)
        .frame(width: DYConceptMetrics.width)
        .ddConceptRailBackground()
        .frame(width: DYRailCapsule.columnWidth)
        .modifier(DYHoldBoostArea(control: item.images.isEmpty ? boost : nil))
        .opacity(chromeHidden ? 0 : 1)
        .allowsHitTesting(!chromeHidden)
        .accessibilityHidden(chromeHidden)
        .frame(width: DYRailCapsule.columnWidth)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.video.actions")
    }

    private func railSlots(_ fg: Color) -> [DYRailSlot] {
        var out = [
            DYRailSlot(id: "douyin.like", icon: liked ? "heart.fill" : "heart", text: DYFormat.count(item.stats.digg + (liked ? 1 : 0)),
                       tint: liked ? theme.status.danger.color(for: scheme) : fg, action: onLike),
            DYRailSlot(id: "douyin.comments", icon: "ellipsis.bubble", text: DYFormat.count(item.stats.comment), tint: fg, action: onComments),
            DYRailSlot(id: "douyin.collect", icon: collected ? "star.fill" : "star", text: DYFormat.count(item.stats.collect + (collected ? 1 : 0)),
                       tint: collected ? theme.status.warning.color(for: scheme) : fg, action: onCollect),
        ]
        // 原来的全屏（铺满）键换成转发，铺满收进「更多」；转发弹分享卡片
        out.append(DYRailSlot(id: "douyin.share", icon: "arrowshape.turn.up.right", text: DYFormat.count(item.stats.share),
                              tint: fg, label: "转发") {
            DYLiveModel.log("DDFORWARD share tap  bar=rail")
            showForward = true
        })
        return out
    }

    private func rateTitle(_ r: Double) -> String { r == 1 ? "正常速度" : String(format: "%g 倍速", r) }

    /// 半折叠时按钮栏上的「更多」
    private func moreMenu(_ fg: Color) -> some View {
        Menu { DYMoreMenuContent(items: moreItems) } label: { DYRailMoreLabel(tint: fg) }
            .buttonStyle(.plain)
            .environment(\.colorScheme, .dark)   // 跟旁边的按钮栏一样，固定深色
            .accessibilityLabel("更多")
            .accessibilityIdentifier("douyin.more")
    }

    /// 长按视频、半折叠「更多」共用的菜单
    private var moreItems: [DYMoreAction] {
        // 顶上一排图标：最常用的三个
        var out: [DYMoreAction] = [
            DYMoreAction(id: "douyin.save", title: saving ? "正在保存…" : "下载", icon: "arrow.down.to.line", compact: true) {
                if !saving { save() }
            },
        ]
        if bridge != nil {
            out.append(DYMoreAction(id: "douyin.watchlater.add", title: "稍后再看", icon: "clock", compact: true) { addWatchLater() })
        }
        if let onDislike {
            out.append(DYMoreAction(id: "douyin.dislike", title: "不感兴趣", icon: "hand.thumbsdown", compact: true, action: onDislike))
        }
        if item.images.isEmpty {
            out.append(DYMoreAction(id: "douyin.quick.speed", title: "倍速", icon: "speedometer",
                                    choices: [0.75, 1.0, 1.25, 1.5, 2.0].map { r in
                .init(id: "douyin.quick.speed.\(r)", title: rateTitle(r), isOn: playbackRate == r) { playbackRate = r }
            }, group: 1))
        }
        out += [
            DYMoreAction(id: "douyin.quick.autonext", title: "自动连播", icon: "play.square.stack", isOn: autoNext, group: 1) { autoNext.toggle() },
            DYMoreAction(id: "douyin.quick.muted", title: "静音", icon: "speaker.slash", isOn: muted, group: 1) { muted.toggle() },
            DYMoreAction(id: "douyin.quick.bgplay", title: "后台播放", icon: "headphones", isOn: bgPlay, group: 1) { bgPlay.toggle() },
            DYMoreAction(id: "douyin.immersive", title: "沉浸播放", icon: "arrow.up.left.and.arrow.down.right", group: 2) { setImmersed(true) },
        ]
        // 外屏合着时画面固定完整显示，内屏竖拿固定铺满（捏拢看完整），铺满不起作用，不列出来
        if item.images.isEmpty, !hingeClosed, !DYSideColumn.fillsByDefault {
            out.append(DYMoreAction(id: DYVideoFit.moreIdentifier, title: "铺满屏幕", icon: "rectangle.expand.vertical",
                                    isOn: autoFit, group: 2) { autoFit.toggle() })
        }
        let o = DYOrientationLock(rawValue: orientationLock) ?? .auto
        out.append(DYMoreAction(id: DYOrientationLock.moreIdentifier, title: "锁定横屏", icon: o.icon,
                                isOn: o != .auto, group: 2) { DYOrientationLock.set(o.next) })
        if item.images.isEmpty, bridge != nil {
            out.append(DYMoreAction(id: "douyin.danmaku.open", title: "发弹幕", icon: "text.bubble", group: 3) {
                dm.showInput = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { danmakuFocused = true }
            })
        }
        if let openSettings, offlinePlayback?.inLibrary != true {
            out.append(DYMoreAction(id: "douyin.settings", title: "设置", icon: "gearshape", group: 3, action: openSettings.open))
        }
        return out
    }


}

enum DYFormat {
    private static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func dateTime(_ date: Date) -> String {
        dateTimeFormatter.string(from: date)
    }

    static func clock(_ t: Double) -> String {
        guard t.isFinite, t >= 0 else { return "0:00" }
        let i = Int(t.rounded(.down))
        return i >= 3600 ? String(format: "%d:%02d:%02d", i / 3600, i % 3600 / 60, i % 60) : String(format: "%d:%02d", i / 60, i % 60)
    }
    static func count(_ n: Int) -> String {
        // 10.7万、3万、383万、1.2亿：整数不带「.0」，过百万不留小数，按钮列放得下
        func short(_ v: Double, _ unit: String) -> String {
            let s = String(format: v >= 100 ? "%.0f" : "%.1f", v)
            return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + unit
        }
        if n >= 100_000_000 { return short(Double(n) / 1e8, "亿") }
        if n >= 10_000 { return short(Double(n) / 1e4, "万") }
        return "\(n)"
    }
    static func time(_ ts: Double) -> String {
        let d = Date().timeIntervalSince1970 - ts
        if d < 3600 { return "\(max(1, Int(d / 60)))分钟前" }
        if d < 86400 { return "\(Int(d / 3600))小时前" }
        if d < 86400 * 30 { return "\(Int(d / 86400))天前" }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: ts))
    }
}
