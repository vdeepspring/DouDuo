// 直播间里的一页（原来在 DouyinLiveRoom.swift 里）
import SwiftUI
import UIKit
import Combine
import AVFoundation

/// 直播间「小表情」面板：官方表情（跟评论区同一套），点一下把 [名称] 插进输入框，发出去跟官网一样是表情代码
struct DYLiveEmojiPanel: View {
    @ObservedObject private var store = DYEmojiStore.shared
    let bridge: DouyinBridge
    let insert: (String) -> Void
    static let height: CGFloat = 168
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 8)

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(store.names, id: \.self) { name in
                    Button { insert(name) } label: {
                        if let img = store.images[name] {
                            Image(uiImage: img).resizable().scaledToFit().frame(width: 28, height: 28)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name)
                }
            }
            .padding(8)
        }
        .frame(height: Self.height)
        .overlay {
            if store.names.isEmpty {
                if store.failed { Button("表情没加载出来，点此重试") { Task { await store.load(bridge: bridge) } }.font(.footnote) }
                else { ProgressView() }
            }
        }
        .task { await store.load(bridge: bridge) }
        .background(RoundedRectangle(cornerRadius: 16).fill(.black.opacity(0.55)))
        .accessibilityIdentifier("live.chat.emojiPanel")
    }
}

/// 进房后整页的摆放：画面层在外层、控件和封面在分页里，两边都从这里取同一个位置，出画那一刻才不会跳
@MainActor enum DYLiveStage {
    /// 主播栏高度（头像 36 + 上下各 4）
    static let headerHeight: CGFloat = 44

    /// 主播栏离顶多远。内屏竖拿跟右上角的时间同一行，跟视频页的频道栏一样
    static func headerTop(page: CGSize, compact: Bool, safeTop: CGFloat) -> CGFloat {
        if DYSideColumn.tabsBesideClock(width: page.width) { return 26 }
        return DYLiveLayoutToggle.returnTopInset(paneMinY: 0, compact: compact, statusHidden: true, safeTop: safeTop)
    }

    /// 竖着拿看横屏直播：画面满宽，放在主播栏下面。其余情况返回 nil，照旧居中
    static func raised(page: CGSize, aspect: Double, headerTop: CGFloat) -> CGRect? {
        guard page.height > page.width, page.width > 1, aspect > 1 else { return nil }
        return CGRect(x: 0, y: headerTop + headerHeight + 12, width: page.width, height: page.width / aspect)
    }

    /// 键盘弹起时整页会先少掉底部安全区那一截（678 → 644），× 按屏幕中心算会往上跳、压到 Wi-Fi 图标。
    /// 宽度没变、只矮了不超过一个安全区，就当没变
    static func steadyHeight(_ page: CGSize, rest: CGSize, bottomInset: CGFloat) -> CGFloat {
        let lost = rest.height - page.height
        return abs(rest.width - page.width) < 1 && lost > 0 && lost <= bottomInset + 1 ? rest.height : page.height
    }

    /// × 离屏幕底多远：平时在视频页返回键的位置。外屏横放只有 466 高，照那个位置会顶出屏幕、
    /// 压到摄像头（下沿离顶 66），改成紧挨在胶囊上面
    static func closeBottom(back: CGFloat, stacked: CGFloat, height: CGFloat) -> CGFloat {
        height - back - 44 < 80 ? stacked : max(back, stacked)
    }

    static func hidesStatus(split: Bool, clean: Bool) -> Bool { split || clean || !DYDuoMetrics.isDuoHardware }
}

struct DYLiveRoomPage: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    @AppStorage(DYLiveBackgroundSound.storageKey) private var backgroundSound = false
    /// 横屏飞过式弹幕开关（直播间「更多」里可关）
    @AppStorage("douduo_live_fly_danmaku_v1") private var flyDanmakuOn = true
    /// 横屏弹幕大字开关：打开后字号从 16 提到 22（直播间「更多」里切）
    @AppStorage("douduo_live_danmaku_bigfont_v1") private var bigDanmakuFont = false
    /// 飘屏弹幕：评论不再堆在左下角，而是像视频弹幕一样从顶部区域飘过，前面带昵称（直播间「更多」里切）
    @AppStorage(DYLiveFloatDanmaku.key) private var floatDanmaku = false
    @AppStorage(DYDanmakuStyle.fontSizeKey) private var videoDanmakuFont = DYDanmakuStyle.defaultFontSize
    @Environment(\.dyHingeClosed) private var hingeClosed
    let room: DYLiveRoom
    @ObservedObject var model: DYLiveModel
    let isCurrent: Bool
    let messages: [DYLiveIMEvent]
    var ticker: DYLiveIMEvent? = nil
    /// 头部：本场点赞、在线人数、前三名观众（来自弹幕数据）
    var stats = DYLiveRoomStats()
    let keyboardOverlap: CGFloat
    let input: AnyView
    let onWeb: (URL) -> Void
    var videoPane: CGRect
    var interactionPane: CGRect
    /// 外层传入的顶部安全区。直播页 ignoresSafeArea(.top)，GeometryReader 量不到灵动岛高度时用它兜底。
    var screenTop: CGFloat = 0
    var ambientAxis: DYLiveAmbientAxis?
    /// 「更多」里的分屏/整屏入口。只有折叠屏处在可分屏姿态时才可点。
    var splitRole: DYLiveLayoutToggleRole = .hidden
    var splitAction: () -> Void = {}
    var isolationID: String
    /// 关注主播 / 读关注状态用
    @ObservedObject var bridge: DouyinBridge
    /// 点主播头像/昵称：打开原生主播主页
    var onAuthor: (DYAweme.Author) -> Void = { _ in }
    /// 双击屏幕点赞：返回给用户看的提示（nil = 点上了或静默忽略）
    var onLike: () async -> String? = { nil }
    var previewMenu: () -> [DYMoreAction] = { [] }
    /// 简洁 / 极简模式的预览态右缘由功能栏占着：横屏钮要往画面里让一格，不压在模块圆钮上
    var avoidsRail = false
    /// 表情面板开着：在里面翻找不算「没碰过」，不自动收起
    var holdsChrome = false
    /// 控件自动收起 / 叫回来时告诉外层
    var onChromeDimmed: (Bool) -> Void = { _ in }
    /// 横屏观看的状态镜像：系统的旋转回调不会通知 SwiftUI，靠这个单例的 @Published 驱动按钮
    @StateObject private var orientation = DYLiveOrientation.shared
    /// 横屏挂机：若干秒无操作就把主播栏、输入框、礼物/转发/更多、横屏钮全部隐去，
    /// 只留观看人数和弹幕；点一下画面立刻恢复。竖屏完全不受影响。
    @State private var chromeHidden = false
    /// 每次交互自增，用来重启空闲计时（旧 Task 由 .task(id:) 自动取消）。
    @State private var chromeIdleToken = 0
    /// 双击点赞时屏幕上冒的爱心（每次点击一个，带触点位置）
    @State private var likeHearts: [DYLiveLikeHeart] = []
    @State private var likeToast: String?
    @State private var followBusy = false
    @State private var followMsg: String?
    /// 侧边列按这个尺寸摆：没有键盘时的整页
    @State private var railPage = CGSize.zero
    private var foreground: Color { theme.media.onMedia.color(for: scheme) }
    private var ownerFollowed: Bool {
        guard let author = room.ownerAuthor else { return false }
        return author.secUid.flatMap { bridge.authorFollowStates[$0] }
            ?? author.uid.flatMap { bridge.authorFollowStates[$0] }
            ?? ((author.follow ?? 0) > 0)
    }

    /// 双击一次：本地先冒爱心（不等网络），再发点赞；平台给了需要看的提示（如未登录）才弹一下。
    private func likeTapped(at point: CGPoint, in size: CGSize) {
        let heart = DYLiveLikeHeart(id: UUID(), x: point.x, y: point.y,
                                    tilt: Double.random(in: -18...18))
        withAnimation(.easeOut(duration: 0.15)) { likeHearts.append(heart) }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            likeHearts.removeAll { $0.id == heart.id }
        }
        Task {
            if let tip = await onLike() {
                likeToast = tip
                try? await Task.sleep(for: .seconds(1.6))
                if likeToast == tip { likeToast = nil }
            }
        }
    }

    /// 有触摸就把控件叫回来，并重新计时；隐藏期间任何点击都走这里。
    private func wakeChrome() {
        if chromeHidden {
            withAnimation(.easeInOut(duration: 0.18)) { chromeHidden = false }
        }
        chromeIdleToken &+= 1
    }

    var body: some View {
        GeometryReader { geo in
            let video = livePane(videoPane, fallback: geo.size)
            let interaction = livePane(interactionPane, fallback: geo.size)
            let isLandscape = orientation.landscape || geo.size.width > geo.size.height
            // 分屏时控件在另外半边，不挡画面，不用自动收起
            let split = videoPane != interactionPane
            let chromeDimmed = chromeHidden && isLandscape && !split && model.entered && !model.clean
            let safeTop = max(geo.safeAreaInsets.top, screenTop, DYDuoMetrics.windowSafeTop)
            let topInset = split || !model.entered
                ? DYLiveLayoutToggle.returnTopInset(paneMinY: interaction.minY, compact: hSize == .compact,
                                                    statusHidden: model.entered, safeTop: safeTop)
                : DYLiveStage.headerTop(page: geo.size, compact: hSize == .compact, safeTop: safeTop)
            let known = Double(DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize))
            let stage = model.entered && !split
                ? DYLiveStage.raised(page: geo.size, aspect: isCurrent && known > 0 ? known : room.portrait ? 9.0 / 16 : 16.0 / 9, headerTop: topInset) : nil
            ZStack(alignment: .topLeading) {
                ZStack {
                if DYLivePlaybackGate.mask(isCurrent: isCurrent, ready: model.ready, failed: model.playbackError != nil) == .coverPrevious {
                    ZStack {
                        // 视频画面区出画前保持纯黑，不随亮色外观变白
                        Color.black
                        // 分屏时画面只占自己那一格，封面也按那一格摆，出画时才不会突然变小
                        let area = split ? video.size : geo.size
                        // 省电预加载截到的真实画面优先（划的过程中、现连出画前都垫着它），没有才用封面
                        let frame = model.previewFrame(for: room.id)
                        let inColumn = hingeClosed
                        let fills = model.fillScreen && !(inColumn && !model.entered) && room.portrait == (area.height >= area.width)
                        let aspect = frame.map { $0.size.width / max($0.size.height, 1) } ?? (room.portrait ? 9.0 / 16 : 16.0 / 9)
                        let box = fills ? area
                            : DYVideoFit.contentSize(container: area, videoAspect: aspect, fillWidth: false)
                        let place = inColumn && !fills
                            ? DYSideColumn.placement(viewport: area, videoAspect: aspect, column: DYSideColumn.width) : nil
                        Group {
                            if let frame {
                                Image(uiImage: frame).resizable().aspectRatio(contentMode: .fill)
                            } else if let cover = room.cover, let url = URL(string: cover) {
                                CachedAsyncImage(url: url) { $0.resizable().aspectRatio(contentMode: .fill) }
                                    placeholder: { Color.black }
                            }
                        }
                        .frame(width: box.width, height: box.height).clipped()
                        .scaleEffect(place?.scale ?? 1)
                        .position(x: area.width / 2 + (place?.x ?? DYDuoMetrics.closedPortraitVideoOffset(
                                      viewport: area, videoAspect: aspect, fills: fills,
                                      isDuo: DYDuoMetrics.isDuoHardware, isClosed: hingeClosed)),
                                  y: stage?.midY ?? area.height / 2)
                    }
                    .frame(width: split ? video.width : geo.size.width, height: split ? video.height : geo.size.height)
                    .allowsHitTesting(false)
                }
                if isCurrent, room.isAudioOnly {
                    DYLiveAudioOnlyCover(room: room).placed(in: video)
                }
                if isCurrent && !model.entered {
                    DYTapMenuLayer(onTap: { model.enterRoom() }, items: previewMenu)
                }
                // 进房后双击画面点赞（官网同款：鼠标双击屏幕）。放在控件层下面，按钮 / 输入框照常接点击；
                // 只认「点」，不吃拖动，上下滑换台、横滑清屏照旧。清屏状态下也允许点赞（官方清屏后双击也出爱心）。
                if isCurrent && model.entered {
                    GeometryReader { g in
                        Color.clear.contentShape(Rectangle())
                            .onTapGesture(count: 2, coordinateSpace: .local) { point in
                                wakeChrome()
                                likeTapped(at: point, in: g.size)
                            }
                            // 单击只负责把隐藏的控件叫回来，不拦截双击点赞。
                            .simultaneousGesture(TapGesture(count: 1).onEnded { _ in wakeChrome() })
                    }
                    .accessibilityIdentifier("live.room.doubleTapLike")
                }
                if isCurrent, !model.ready || model.playbackError != nil {
                    VStack(spacing: 12) {
                        if let error = model.playbackError {
                            Text(error).font(.footnote).multilineTextAlignment(.center)
                            Button("重试", action: model.retry).buttonStyle(.bordered)
                        } else {
                            ProgressView().tint(foreground)
                            // 已经垫着这一间的真实画面时不再写「连接直播…」，看起来就是马上要动的画面
                            if model.previewFrame(for: room.id) == nil { Text("连接直播…").font(.caption) }
                        }
                    }.foregroundStyle(foreground).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .offset(y: stage.map { $0.midY - geo.size.height / 2 } ?? 0)
                }
                }
                .placed(in: video)
                // 横屏弹幕贴着播放画面走：只在画面上三分之一区域，从画面右边缘飞到左边缘。
                // 独立于左下角评论列；礼物 / 进场 / 点赞事件在弹幕层内部就被剔除。
                if isCurrent && model.entered && isLandscape && flyDanmakuOn {
                    DYLiveDanmakuView(events: messages, fontSize: bigDanmakuFont ? 22 : 16, showsName: floatDanmaku,
                                      fadesTrailing: danmakuReserve > 0 || split)
                        .frame(width: max(0, video.width - danmakuReserve), height: video.height / 3)
                        .clipped()
                        .position(x: video.minX + max(0, video.width - danmakuReserve) / 2, y: video.minY + video.height / 6)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("live.room.danmaku")
                }
                // 竖屏飘屏：跟视频弹幕同一块区域（顶栏下方到屏幕上三分之一），同字号设置
                if isCurrent && model.entered && !isLandscape && floatDanmaku {
                    let region = DYLiveFloatDanmaku.region(size: geo.size, topInset: topInset)
                    DYLiveDanmakuView(events: messages, fontSize: bigDanmakuFont ? 22 : CGFloat(videoDanmakuFont), showsName: true,
                                      fadesTrailing: danmakuReserve > 0)
                        .frame(width: max(0, geo.size.width - danmakuReserve), height: region.height)
                        .clipped()
                        .position(x: max(0, geo.size.width - danmakuReserve) / 2, y: region.midY)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("live.room.floatDanmaku")
                }
                if isCurrent, let axis = ambientAxis {
                    let surface = DYLiveAdaptiveLayoutEngine.interactionSurface(
                        video: video, interaction: interaction, book: axis == .horizontal)
                    DouyinLiveAmbientBackground(
                        coverURL: room.cover.flatMap(URL.init(string:)), axis: axis, isolationID: isolationID)
                        .frame(width: surface.width, height: surface.height)
                        .padding(.leading, surface.minX)
                        .padding(.top, surface.minY)
                }
                Group {
                if !isCurrent {
                    Color.clear.allowsHitTesting(false)
                } else if model.clean {
                    // 清屏：界面上什么都不留（官方同款），点任意处或左滑恢复，再右滑退出
                    // 双击照样点赞，不把界面叫回来
                    GeometryReader { g in
                        Color.clear.contentShape(Rectangle())
                            .gesture(ExclusiveGesture(SpatialTapGesture(count: 2), TapGesture()).onEnded { tap in
                                switch tap {
                                case .first(let double):
                                    likeTapped(at: CGPoint(x: double.location.x + (split ? interaction.minX : 0),
                                                           y: double.location.y + (split ? interaction.minY : 0)), in: g.size)
                                case .second: withAnimation(DYMotion.panel) { model.clean = false }
                                }
                            })
                    }
                    .accessibilityElement()
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { withAnimation(DYMotion.panel) { model.clean = false } }
                    .accessibilityLabel("恢复直播间界面")
                    .accessibilityIdentifier("live.room.restore")
                } else if model.entered, !split {
                    columnChrome(geo, topInset: topInset, stage: stage, isLandscape: isLandscape)
                } else if model.entered {
                    // 半折叠 / 手动分屏：控件都在自己那半边，不进侧边列
                    let closeOnBottom = DYLiveChromePlacement.closeOnBottomTrailing(
                        regularWidth: hSize == .regular,
                        foldActive: DYDuoMetrics.foldIsActive(geo))
                    VStack {
                        header(showsClose: !closeOnBottom)
                        Spacer(minLength: 12)
                        HStack(alignment: .bottom, spacing: 12) {
                            VStack(alignment: .leading, spacing: 12) {
                                // 横着半折叠时这半边也照常列评论，不然整块是空的。
                                // 飘屏时评论去顶部飘，左下只留进场 / 礼物那一行提示
                                if showsChat {
                                    DYLiveChatOverlay(messages: floatDanmaku ? giftNote : messages, ticker: ticker,
                                                      rows: floatDanmaku ? (giftNote.isEmpty ? 1 : 3) : 8)
                                }
                                // 底对齐：表情面板展开时别的按钮不跟着飘上去
                                HStack(alignment: .bottom, spacing: 12) {
                                    input
                                    giftButton.modifier(DYSideColumnGlass())
                                    shareButton.modifier(DYSideColumnGlass())
                                    moreButton(geo, canFill: false).modifier(DYSideColumnGlass())
                                }
                            }
                            .frame(maxWidth: 420, alignment: .leading)
                            if closeOnBottom {
                                Spacer(minLength: 12)
                                closeButton.modifier(DYRailReservedNudge())
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, hSize == .compact ? 64 : 0)
                    }
                    .padding(.leading, 18 + (geo.size.width > geo.size.height ? geo.safeAreaInsets.leading : 0))
                    .padding(.trailing, 18 + (geo.size.width > geo.size.height ? geo.safeAreaInsets.trailing : 0))
                    .padding(.top, topInset)
                    .padding(.bottom, DYLiveKeyboardLayout.bottomPadding(
                        safeBottom: geo.safeAreaInsets.bottom,
                        keyboardOverlap: isCurrent ? keyboardOverlap : 0))
                } else {
                    // 与推荐流里的直播卡同一套：下方居中「点击进入直播间」
                    // 左下「直播中」小标签 + @主播 + 标题；不挡画面中间。
                    VStack(spacing: 16) {
                        Spacer()
                        Button(action: model.enterRoom) {
                            HStack(spacing: 8) {
                                Image(systemName: "chart.bar.fill")
                                Text(room.viewers.isEmpty ? "点击进入直播间" : "点击进入直播间 · \(room.viewers)人在看")
                            }
                            .font(.subheadline)
                            .padding(.horizontal, 16).padding(.vertical, 8)
                            .background(Capsule().fill(.black.opacity(0.28)))
                            .overlay(Capsule().stroke(foreground.opacity(0.25), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("live.room.enter")
                        // 跟视频左下角同一套层次：主播一行、标题两行
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text("直播中")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 2)
                                    .background(theme.status.danger.color(for: scheme), in: .rect(cornerRadius: 4))
                                Text(room.owner).font(.dyMediaName).lineLimit(1)
                            }
                            Text(room.title.isEmpty ? "\(room.owner) 正在直播" : room.title)
                                .font(.subheadline)
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .themeShadow(.mediaLabel)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, hSize == .compact ? 62 : 0)
                    }
                    .dyMediaTypeLimit()
                    .padding(.horizontal, 16)
                    .padding(.bottom, max(geo.safeAreaInsets.bottom, 12) + 12)
                    .padding(.bottom, DYSideColumn.liveLift)
                    .background { DYInfoScrim(height: 260) }
                }
                }
                // 分屏时弹键盘，半格可能放不下：往上溢出，输入框始终贴着键盘
                .frame(width: interaction.width, height: interaction.height, alignment: split ? .bottom : .center)
                .padding(.leading, interaction.minX)
                .padding(.top, interaction.minY)
                // 横屏空闲时整层隐去（含输入框），不吃点击，让底下的画面接住「点一下恢复」。
                .opacity(chromeDimmed ? 0 : 1)
                .allowsHitTesting(!chromeDimmed)
                .simultaneousGesture(TapGesture().onEnded { _ in wakeChrome() })
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .foregroundStyle(foreground)
            .task(id: chromeIdleToken) {
                guard isCurrent, model.entered, isLandscape, !split, !model.clean, keyboardOverlap <= 0, !holdsChrome else { return }
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard isCurrent, model.entered, isLandscape, !split, !model.clean, keyboardOverlap <= 0, !holdsChrome else { return }
                    withAnimation(.easeInOut(duration: 0.25)) { chromeHidden = true }
                }
            }
            .onChange(of: isLandscape) { _, _ in wakeChrome() }
            .onChange(of: split) { _, _ in wakeChrome() }
            .onChange(of: model.entered) { _, _ in wakeChrome() }
            .onChange(of: keyboardOverlap) { _, _ in wakeChrome() }
            // 换台划到这一间、清屏后左滑恢复、开关表情面板，都算一次操作，重新计时
            .onChange(of: isCurrent) { _, _ in wakeChrome() }
            .onChange(of: model.clean) { _, _ in if isCurrent { wakeChrome() } }
            .onChange(of: holdsChrome) { _, _ in if isCurrent { wakeChrome() } }
            .onChange(of: chromeDimmed) { _, dimmed in if isCurrent { onChromeDimmed(dimmed) } }
            .overlay(alignment: .topLeading) {
                // 横屏按钮跟画面走：右边缘内缩（横屏时再让开刘海侧安全区），垂直居中。
                // 不再顶进主播栏那一排，也不跟底部输入框/关闭按钮抢宽度。
                // 整页进房后它在侧边那根胶囊里，这里只管预览和分屏。
                if isCurrent, !model.clean, !chromeDimmed, !model.entered || split {
                    landscapeButton(geo.size)
                        .position(x: video.maxX - Self.landscapeButtonInset(geo, besideRail: avoidsRail && !model.entered && !split),
                                  y: video.midY)
                }
            }
            .overlay(alignment: .topLeading) {
                // 横屏挂机只留观看人数：主播名、点赞、输入框、返回键都收起来，弹幕照飞。
                if chromeDimmed {
                    HStack(spacing: 8) {
                        if !watching.isEmpty {
                            Text(watching)
                                .font(.footnote.weight(.semibold)).monospacedDigit()
                                .padding(.horizontal, 12).frame(height: 32)
                                .modifier(DYSideColumnGlass())
                        }
                    }
                    .padding(.leading, 16 + (DYSideColumn.followsLeft ? Self.columnWidth(left: true) : geo.safeAreaInsets.leading))
                    .padding(.top, topInset + 4)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    .accessibilityIdentifier("live.room.online.idle")
                }
            }
            .overlay {
                // 双击点赞的爱心：在触点冒出、上飘、淡出；不吃点击，不挡任何控件
                ZStack {
                    ForEach(likeHearts) { h in
                        DYLiveLikeHeartView(heart: h, tint: theme.status.danger.color(for: scheme))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .top) {
                if let likeToast {
                    Text(likeToast)
                        .font(.footnote.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(Capsule().fill(.black.opacity(0.6)))
                        .padding(.top, topInsetForToast(geo))
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.2), value: likeToast)
        }
        #if DEBUG
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.page.\(room.id)")
        #endif
    }

    private func topInsetForToast(_ geo: GeometryProxy) -> CGFloat { max(geo.safeAreaInsets.top, 20) + 56 }

    /// 按钮中心到画面右边缘的距离。竖屏贴边 26pt；横屏刘海一侧安全区通常 44~59pt，
    /// 再留 26pt 给按钮自身，整颗按钮刚好落在可用区域的边缘内，不会被系统手势区吞掉。
    /// besideRail：右缘有功能栏（54pt 一列 + 外边距）时，按钮整颗落在这一列的左侧。
    private static func landscapeButtonInset(_ geo: GeometryProxy, besideRail: Bool = false) -> CGFloat {
        let edge = max(26, geo.safeAreaInsets.trailing + 26)
        // 外屏竖放时画面让出整条侧边列，按钮再往里收，不骑在画面右边缘上
        return besideRail ? max(max(edge, 94), DYSideColumn.width + 28) : edge
    }

    private var avatar: some View {
        CachedAsyncImage(url: room.avatar.flatMap(URL.init(string:))) { $0.resizable().scaledToFill() }
            placeholder: { theme.media.chromeFill.color(for: scheme) }
            .frame(width: 36, height: 36).clipShape(Circle())
    }
    /// 在看人数：弹幕数据里的实时在线优先，没收到时退回列表页带来的数
    private var watching: String {
        if let n = stats.online { return "\(DYLiveRoomStats.short(n))人在看" }
        return room.viewers.isEmpty ? "" : "\(room.viewers)人在看"
    }
    private var showsChat: Bool { floatDanmaku ? ticker != nil || !giftNote.isEmpty : (!messages.isEmpty || ticker != nil) }
    /// 飘屏时文字评论在上面飘，礼物和关注不飘，左下留最近的一条；被后面的评论顶远了就不再留
    private var giftNote: [DYLiveIMEvent] {
        messages.suffix(12).last { $0.kind == .gift || $0.kind == .social }.map { [$0] } ?? []
    }

    /// 侧边列占多宽：右边跟视频页同一个值，系统竖栏在左（外屏横放）时量左边
    static func columnWidth(left: Bool) -> CGFloat {
        left ? max(DYDuoMetrics.windowLeftInset, DYConceptMetrics.trailingReserve) : DYSideColumn.width
    }

    /// 飞过的弹幕给右边那一列（时间、电量、×）让出的宽度，不从它们底下穿过去。
    /// 清屏和分屏时那一列不在；外屏横放那一列在左边，只有摄像头，不让
    private var danmakuReserve: CGFloat {
        let split = videoPane != interactionPane
        return split || model.clean || DYSideColumn.followsLeft ? 0 : Self.columnWidth(left: false)
    }

    /// 整页进房：左上主播、左下评论和输入框，按钮全在侧边列（跟视频页同一列、同一种玻璃）
    private func columnChrome(_ geo: GeometryProxy, topInset: CGFloat, stage: CGRect?, isLandscape: Bool) -> some View {
        let left = DYSideColumn.followsLeft
        // 键盘弹起时 geo 的底部安全区会把键盘算进去，按钮列要按没有键盘时的位置放，不然 × 会顶到 Wi-Fi 上
        let safeBottom = min(geo.safeAreaInsets.bottom, max(DYDuoMetrics.windowBottomInset, 0))
        let rest = DYLiveKeyboardLayout.bottomPadding(safeBottom: safeBottom, keyboardOverlap: 0)
        let bottom = DYLiveKeyboardLayout.bottomPadding(safeBottom: geo.safeAreaInsets.bottom, keyboardOverlap: keyboardOverlap)
        // 横屏直播的评论从画面下面开始排；键盘或表情面板弹起、下面放不下两三条时才压到画面上。
        // 表情面板的高度不扣掉，整层会比屏幕高，主播栏和按钮列跟着错开
        let panel = holdsChrome ? DYLiveEmojiPanel.height + 4 : 0
        let room: CGFloat = geo.size.height - bottom - panel - 68
        let below: CGFloat = stage.map { room - $0.maxY } ?? 0
        let onVideo = below < 80
        let chatTop = onVideo ? topInset + DYLiveStage.headerHeight + 12 : (stage?.maxY ?? 0) + 12
        return ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 12) {
                if !isLandscape, showsChat {
                    DYLiveChatOverlay(messages: floatDanmaku ? giftNote : messages, ticker: ticker,
                                      rows: floatDanmaku ? (giftNote.isEmpty ? 1 : 3) : stage != nil ? 3 : 8,
                                      fills: !onVideo && !floatDanmaku, onVideo: onVideo)
                }
                input
            }
            .frame(maxWidth: 420, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .padding(.top, chatTop)
            .padding(.bottom, bottom)
            header(showsClose: false).padding(.top, topInset)
        }
        .padding(.horizontal, 16)
        .padding(left ? .leading : .trailing, Self.columnWidth(left: left) - 8)
        .padding(left ? .trailing : .leading, left ? geo.safeAreaInsets.trailing : geo.safeAreaInsets.leading)
        // 画面亮的时候，下面那块光也亮，白字会糊：从画面下沿往下慢慢压暗，接缝处不压
        .background(alignment: .top) {
            if let stage, !onVideo {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.35), location: 0.25),
                                       .init(color: .black.opacity(0.35), location: 1)], startPoint: .top, endPoint: .bottom)
                    .padding(.top, stage.maxY)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) { sideRail(geo, left: left, bottom: rest, safeBottom: safeBottom) }
    }

    /// × 在视频页返回键的位置；礼物、转发、横屏、更多一根胶囊，底边对齐输入框
    private func sideRail(_ geo: GeometryProxy, left: Bool, bottom: CGFloat, safeBottom: CGFloat) -> some View {
        let h = DYLiveStage.steadyHeight(geo.size, rest: railPage, bottomInset: DYDuoMetrics.windowBottomInset)
        let video = DYConceptRailLayout.forScreen(height: h, avatar: false, items: DYSideColumn.navItems)
        let back = DYSideColumn.railBottom(DYConceptMetrics.centeredRailBottom(screenHeight: h, railHeight: video.height, items: DYSideColumn.navItems),
                                           bottomInset: safeBottom) + video.height + theme.media.actionGroupSpacing
        let capsule = DYConceptMetrics.navHeight(items: 4)
        return ZStack(alignment: .bottom) {
            closeButton
                .padding(.bottom, DYLiveStage.closeBottom(back: back, stacked: bottom + capsule + theme.media.actionGroupSpacing, height: h))
            VStack(spacing: 0) {
                giftButton
                shareButton
                DYLiveLandscapeButton(tint: foreground, bare: true, pageLandscape: geo.size.width > geo.size.height)
                moreButton(geo, canFill: canFill(geo.size))
            }
            .padding(.vertical, DYConceptMetrics.navPadding)
            .frame(width: DYConceptMetrics.width)
            .modifier(DYSideColumnGlass())
            .padding(.bottom, bottom)
        }
        .padding(left ? .leading : .trailing, DYConceptMetrics.edge)
        .modifier(DYStatusColumnAlign(enabled: true, tag: "live", onLeft: left))
        .frame(width: geo.size.width, height: h, alignment: left ? .bottomLeading : .bottomTrailing)
        .onChange(of: geo.size, initial: true) { _, size in
            railPage = CGSize(width: size.width, height: DYLiveStage.steadyHeight(size, rest: railPage, bottomInset: DYDuoMetrics.windowBottomInset))
        }
    }

    /// 铺满只在真能铺满时出现：画面和屏幕同方向，而且铺满前后不一样
    private func canFill(_ page: CGSize) -> Bool {
        let aspect = Double(DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize))
        guard aspect > 0, (aspect < 1) == (page.width < page.height) else { return false }
        if hingeClosed { return true }
        let fit = DYVideoFit.contentSize(container: page, videoAspect: aspect, fillWidth: false)
        return page.width - fit.width > 1 || page.height - fit.height > 1
    }

    private func railIcon(_ name: String) -> some View {
        Image(systemName: name).font(.title3.weight(.medium)).dyMediaTypeLimit()
            .foregroundStyle(foreground)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
    /// 送礼物要花抖币：打开这一间的官网页面，用抖音自己的送礼和支付确认流程，App 不代发
    private var giftButton: some View {
        Button { onWeb(room.webURL) } label: { railIcon("gift") }
            .buttonStyle(.plain)
            .accessibilityLabel("送礼物（打开官网直播间）")
            .accessibilityIdentifier("live.room.gift")
    }
    private var shareButton: some View {
        ShareLink(item: room.webURL, subject: Text(room.owner),
                  message: Text(room.title.isEmpty ? "\(room.owner) 正在直播" : "\(room.owner) 正在直播：\(room.title)")) {
            railIcon("arrowshape.turn.up.right")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("转发直播间")
        .accessibilityIdentifier("live.room.share")
    }
    private func moreButton(_ geo: GeometryProxy, canFill: Bool) -> some View {
        Menu {
            if canFill {
                Button(model.fillScreen ? "显示完整画面" : "铺满屏幕",
                       systemImage: model.fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    withAnimation(DYMotion.panel) { model.fillScreen.toggle() }
                }
                .accessibilityIdentifier("live.room.fill")
            }
            Button("清屏", systemImage: "rectangle") { model.clean = true }
            Button((orientation.landscape || geo.size.width > geo.size.height) ? "退出横屏" : "横屏观看",
                   systemImage: (orientation.landscape || geo.size.width > geo.size.height) ? "rectangle.portrait" : "rectangle.landscape.rotate") {
                orientation.switchFrom(orientation.landscape || geo.size.width > geo.size.height)
            }
            .accessibilityIdentifier("live.room.landscape.menu")
            Toggle("横屏弹幕", systemImage: "text.bubble", isOn: $flyDanmakuOn)
                .accessibilityIdentifier("live.room.flyDanmaku")
            Toggle("飘屏弹幕", systemImage: "captions.bubble", isOn: $floatDanmaku)
                .accessibilityIdentifier("live.room.floatDanmaku")
            Toggle("弹幕大字", systemImage: "textformat.size", isOn: $bigDanmakuFont)
                .accessibilityIdentifier("live.room.bigDanmakuFont")
            Toggle("静音", systemImage: "speaker.slash", isOn: $model.muted)
            Toggle("后台播放", systemImage: "speaker.wave.2", isOn: $backgroundSound)
                .accessibilityIdentifier("live.room.backgroundSound")
            Menu("清晰度", systemImage: "sparkles.tv") {
                Picker("清晰度", selection: Binding(get: { model.quality ?? "" },
                                                 set: { model.setQuality($0.isEmpty ? nil : $0) })) {
                    Text("自动").tag("")
                    ForEach(model.qualityOptions, id: \.self) { Text(DYLiveModel.qualityName($0)).tag($0) }
                }
            }
            .accessibilityIdentifier("live.room.quality")
            Button(splitRole == .restoreSplit ? "分屏" : "整屏",
                   systemImage: splitRole == .restoreSplit ? "rectangle.split.1x2" : "rectangle.expand.vertical",
                   action: splitAction)
                .disabled(splitRole == .hidden)
                .accessibilityIdentifier("live.room.split")
            Button("重新连接", systemImage: "arrow.clockwise", action: model.retry)
            Button("官网互动（礼物）", systemImage: "safari") { onWeb(room.webURL) }
        } label: { railIcon("ellipsis") }
        .buttonStyle(.plain)
        .accessibilityLabel("更多")
        .accessibilityIdentifier("live.room.more")
    }
    private var closeButton: some View {
        closeX(action: model.leaveRoom, id: "live.room.close")
    }

    /// 主播栏：观众头像只在内屏放，放不下就不放
    private func header(showsClose: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                if !hingeClosed, stats.topViewers?.isEmpty == false {
                    HStack(alignment: .top, spacing: 12) { ownerBlock; viewerAvatars }
                }
                ownerBlock
            }
            Spacer(minLength: 0)
            if showsClose { closeButton }
        }
        .dyMediaTypeLimit()
    }

    private var ownerBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    if let author = room.ownerAuthor { onAuthor(author) }
                } label: {
                    HStack(spacing: 8) {
                        avatar
                        VStack(alignment: .leading, spacing: 2) {
                            Text(room.owner).font(.dyMediaName).lineLimit(1)
                            if !watching.isEmpty {
                                Text(watching)
                                    .font(.dyMeta).monospacedDigit().lineLimit(1).fixedSize()
                                    .contentTransition(.numericText())
                                    .accessibilityIdentifier("live.room.online")
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(room.ownerAuthor == nil)
                .accessibilityLabel("主播 \(room.owner)，打开主页")
                .accessibilityIdentifier("live.room.owner")
                if room.ownerAuthor != nil, !ownerFollowed {
                    Button { Task { await followOwner() } } label: {
                        ZStack {
                            Text("关注").opacity(followBusy ? 0 : 1)
                            if followBusy { ProgressView().controlSize(.mini).tint(.white) }
                        }
                        .font(.caption.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 12).frame(height: 28)
                        .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                    }
                    .buttonStyle(.plain)
                    .disabled(followBusy)
                    .accessibilityLabel("关注 \(room.owner)")
                    .accessibilityIdentifier("live.room.follow")
                }
            }
            .padding(.trailing, room.ownerAuthor != nil && !ownerFollowed ? 4 : 12).padding(.leading, 4).padding(.vertical, 4)
            .foregroundStyle(.primary).modifier(DYSideColumnGlass())
            if let followMsg {
                Text(followMsg).font(.dyNote).foregroundStyle(theme.status.warning.color(for: scheme))
                    .themeShadow(.mediaLabel)
            }
        }
    }

    private func followOwner() async {
        guard let author = room.ownerAuthor, !followBusy, !ownerFollowed else { return }
        followBusy = true
        defer { followBusy = false }
        let failure: String?
        do { failure = try await bridge.followVideoAuthor(author) } catch { failure = "关注失败：" + error.localizedDescription }
        DYLiveModel.log("DDLIVE_FOLLOW room=\(room.id) ok=\(failure == nil)")
        followMsg = failure
        guard failure != nil else { return }
        try? await Task.sleep(for: .seconds(3))
        if followMsg == failure { followMsg = nil }
    }
    private var viewerAvatars: some View {
        HStack(spacing: -8) {
            ForEach(Array((stats.topViewers ?? []).prefix(3).enumerated()), id: \.offset) { _, url in
                CachedAsyncImage(url: URL(string: url)) { $0.resizable().scaledToFill() }
                    placeholder: { Color.white.opacity(0.18) }
                    .frame(width: 32, height: 32).clipShape(Circle())
                    .overlay(Circle().stroke(.white.opacity(0.55), lineWidth: 1))
            }
        }
        .frame(height: DYLiveStage.headerHeight)
        .accessibilityHidden(true)
    }

    /// 横屏观看 / 退出横屏：真旋转窗口并锁方向，实现见 DYLiveLandscape.swift
    @ViewBuilder private func landscapeButton(_ page: CGSize) -> some View {
        let landscape = page.width > page.height
        if model.entered { DYLiveLandscapeButton(tint: foreground, bare: true, pageLandscape: landscape).modifier(DYSideColumnGlass()) }
        else { DYLiveLandscapeButton(tint: foreground, pageLandscape: landscape) }
    }

    /// 退出直播间：跟视频页返回键同样大小、同一种玻璃
    private func closeX(action: @escaping () -> Void, id: String) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.title3.weight(.medium)).dyMediaTypeLimit()
                .foregroundStyle(foreground)
                .frame(width: DDRailMetrics.entryDiameter, height: DDRailMetrics.entryDiameter)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(DYSideColumnGlass())
        .accessibilityLabel("退出直播间")
        .accessibilityIdentifier(id)
    }
}
