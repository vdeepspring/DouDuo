import SwiftUI
import UIKit
import Combine
import AVFoundation

private enum DYLiveCategoryKind {
    case featured, gameZones
    case partition(DYLiveZone)
}
private struct DYLiveCategory: Identifiable {
    let id: String, name: String
    let kind: DYLiveCategoryKind
}
private let ddLiveCategories: [DYLiveCategory] = [
    .init(id: "featured", name: "精选", kind: .featured),
    .init(id: "game", name: "游戏", kind: .gameZones),
    .init(id: "chat", name: "聊天", kind: .partition(.init(id: "101", type: "4", name: "聊天"))),
    .init(id: "music", name: "音乐", kind: .partition(.init(id: "102", type: "4", name: "音乐"))),
    .init(id: "anime", name: "二次元", kind: .partition(.init(id: "104", type: "4", name: "二次元"))),
    .init(id: "dance", name: "舞蹈", kind: .partition(.init(id: "105", type: "4", name: "舞蹈"))),
    .init(id: "culture", name: "文化", kind: .partition(.init(id: "106", type: "4", name: "文化"))),
    .init(id: "life", name: "生活", kind: .partition(.init(id: "107", type: "4", name: "生活"))),
    .init(id: "exercise", name: "运动", kind: .partition(.init(id: "108", type: "4", name: "运动"))),
]

private func dyLiveHingeStatus(_ hinge: DeviceHinge?) -> DYLiveHingeStatus {
    guard let hinge else { return .unsupported }
    if hinge.status == .closed { return .closed }
    if hinge.status == .partiallyOpen { return .partiallyOpen }
    if hinge.status == .fullyOpen { return .fullyOpen }
    return .unsupported
}

extension View {
    @ViewBuilder
    func onLiveHingeChange(_ apply: @escaping (DYLiveHingeStatus) -> Void) -> some View {
        onHingeChange { _, context in apply(dyLiveHingeStatus(context.hinge)) }
    }

    func placed(in pane: CGRect) -> some View {
        frame(width: pane.width, height: pane.height)
            .position(x: pane.midX, y: pane.midY)
    }
}

func livePane(_ requested: CGRect, fallback: CGSize) -> CGRect {
    let rect = requested.standardized
    guard rect.width > 1, rect.height > 1 else { return CGRect(origin: .zero, size: fallback) }
    return rect
}

/// 预览和直播间共用同一个 drawable / VLC，不用网页开第二套播放器。
/// 直播画面的挂载点：挂的是当前这一路自己的画面视图（不是每次新建）。
/// 换到预加载好的下一间时，那一路的视图已经在出画，直接搬进来，不用重新挂 drawable、不用重连。
/// 其余行为同 VLCPlayerSurface：drawable 丢了才补挂，页面拆掉时摘掉 drawable。
struct DYLiveVideoHost: UIViewRepresentable {
    let controller: VLCPlayerController
    let view: VLCPlayerUIView
    var fillWidth: Bool = true
    var letterbox: UIColor? = nil

    func makeUIView(context: Context) -> UIView {
        let box = UIView()
        box.clipsToBounds = true
        box.backgroundColor = .clear
        box.isUserInteractionEnabled = false
        mount(in: box)
        return box
    }

    func updateUIView(_ box: UIView, context: Context) { mount(in: box) }

    private func mount(in box: UIView) {
        if view.superview !== box {
            for old in box.subviews { old.removeFromSuperview() }
            view.removeFromSuperview()
            view.frame = box.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            box.addSubview(view)
        }
        view.controller = controller
        view.fillWidth = fillWidth
        view.backgroundColor = letterbox ?? .black
        view.isUserInteractionEnabled = false
        controller.boundSurface = view
        if !controller.blocksSurfaceAttachment, controller.mediaPlayer.drawable == nil {
            controller.mediaPlayer.drawable = view
            controller.drawableAttached()   // drawable 就绪后才真正 play，避免「有声无画」
        }
        view.applyFill()
    }

    static func dismantleUIView(_ box: UIView, coordinator: ()) {
        for case let v as VLCPlayerUIView in box.subviews {
            if let c = v.controller, c.mediaPlayer.drawable as? UIView === v { c.mediaPlayer.drawable = nil }
            if v.controller?.boundSurface === v { v.controller?.boundSurface = nil }
            v.removeFromSuperview()
        }
    }
}

/// 直播「更多」菜单发给直播页的一次性动作。token 变化才会再次触发。
struct DYLiveModuleRequest: Equatable {
    enum Action: Equatable {
        case followedLive
        case discover
    }
    var token: Int
    var action: Action
}

struct DYLiveFeed: View {
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var hSize
    let bridge: DouyinBridge
    @ObservedObject var model: DYLiveModel
    let onWeb: (URL) -> Void
    var active = true
    /// 顶栏在 `douduo.feed` 坐标里的框。位置仍由顶栏自己决定，这里只用来把按钮放到它下面。
    var topChrome: CGRect = .zero
    var screenInsets: EdgeInsets = .init()
    var moduleRequest: DYLiveModuleRequest? = nil
    /// 没进房时长按画面弹出的菜单
    var previewMenu: () -> [DYMoreAction] = { [] }
    /// 默认模式保留左上角「发现更多 / 正在直播」。简洁和极简只从模块菜单进入。
    var onChannelDragEnd: ((CGFloat, CGFloat, CGFloat, Bool) -> Void)? = nil
    @StateObject private var chat = DYLiveChat()
    @State private var draft = ""
    @State private var sending = false
    /// 输入框还没连上时先排队的文字：连通后自动发出去，不用让用户干等 15 秒再打一遍
    @State private var queuedSend: String?
    /// 表情面板（跟官网直播间输入框的「小表情」一样：点一下把 [名称] 插进输入框）
    @State private var emojiOpen = false
    /// 横着看几秒没碰、房间页把控件收起来了：外层的「整屏 / 分屏」跟着收
    @State private var roomChromeDimmed = false
    @State private var sendError: String?
    @State private var showCategories = false
    /// 直播间里点了主播：打开原生主播主页
    @State private var liveAuthor: DYAweme.Author?
    /// 「发现更多」只放分类。关注开播走旁边的「关注直播」。
    @State private var showDiscover = false
    /// 关注主播头像条：默认收起，只显示「N 位正在直播」胶囊；点胶囊展开，选了主播或离开直播页就收起。
    @State private var followStripExpanded = false
    @State private var appliedModuleToken = 0
    @State private var selectedCategory = "featured"
    @State private var categoryHint: String?
    @State private var followPick = DYFollowSelection()
    @State private var scrollID: String?
    @State private var userScrolling = false
    @State private var gestureStartID: String?
    @State private var scrollEndTask: Task<Void, Never>?
    @FocusState private var inputFocused: Bool
    /// 键盘盖住当前视口底部的高度。分页本身忽略键盘安全区，只用这个值把评论栏抬上去。
    @State private var keyboardOverlap: CGFloat = 0
    @State private var viewportMinY: CGFloat = 0
    @State private var viewportMaxY: CGFloat = 0
    @AppStorage("douyin_danmaku_v1") private var danmakuOn = true
    /// 横屏飞过式弹幕的单独开关：关掉后横屏干脆不显示评论，不退回左侧那一列。
    @Environment(\.dyHingeClosed) private var hingeClosedRoot
    /// 系统只通过 onHingeChange 给出开合。没收到回调前保持不支持，继续整屏。
    @State private var hingeStatus: DYLiveHingeStatus = .unsupported
    @State private var layoutMemory = DYLiveAdaptiveMemory.empty
    /// 半折叠时仍可手动回到原来的整屏。只在同一种分屏仍然成立时保留。
    @State private var forceImmersive = false
    /// 内屏完全展开时，用户在「更多」里手动分屏（不需要半折叠）。
    @State private var manualSplit = false
    @State private var immersiveAnchor: DYLiveAdaptiveLayout = .existing
    private var foreground: Color { theme.media.onMedia.color(for: scheme) }
    private var currentRoom: DYLiveRoom? { model.rooms.first { $0.id == model.currentID } }
    private var chatRoom: String? {
        guard model.entered, danmakuOn, let rid = currentRoom?.webRid, !rid.isEmpty else { return nil }
        return rid
    }
    /// 评论网页要加载的房间。进房立刻加载；预览阶段视频出画后再预热当前这一间，进房时评论区已经连上。
    private var chatTarget: String? {
        guard active, danmakuOn, let rid = currentRoom?.webRid, !rid.isEmpty else { return nil }
        if model.entered { return rid }
        return model.ready ? rid : nil
    }
    /// 键盘弹出期间锁住换台。收起后再接受竖滑。
    private var keyboardLocksPaging: Bool { inputFocused || keyboardOverlap > 1 }

    var body: some View {
        GeometryReader { geo in
            let viewport = geo.frame(in: .global)
            let layout = resolvedLayout(in: geo)
            let shown = layout.shown
            let placement = layoutTogglePlacement(stable: layout.stable.decision, in: geo)
            // 整屏仍按竖屏铺满。只有桌面模式把横屏画面放到状态栏下面，并贴住上窗格底边。
            // 铺满完全听按钮的：开着就铺满，方向不同（横屏放竖屏 / 竖屏放横屏）由 DYVideoFit.vlcScale 自己不铺
            // 单列侧栏的频道预览不铺满：铺满会盖进时间 / 按钮那一列。进了直播间仍听按钮的
            let inColumn = hingeClosedRoot && shown.layout == .existing
            let fillWidth = model.fillScreen && !(inColumn && !model.entered)
            let known = Double(DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize))
            let stageAspect = known > 0 ? known : currentRoom?.portrait == false ? 16.0 / 9 : 9.0 / 16
            let hidesStatus = active && model.entered && DYLiveStage.hidesStatus(split: shown.layout != .existing, clean: model.clean)
            let videoFrame = shown.layout == .layoutA
                ? DYLiveLayoutAVideo.frame(
                    in: shown.video,
                    aspect: DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize),
                    safeTop: inset(geo.safeAreaInsets.top, screenInsets.top))
                : shown.video
            ZStack {
                Color.black
                if shown.layout == .existing {
                    DYCoverBackdrop(url: currentRoom?.cover.flatMap(URL.init(string:)))
                        .frame(width: videoFrame.width, height: videoFrame.height)
                        .position(x: videoFrame.midX, y: videoFrame.midY)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("live.letterbox.cover")
                }
                // 进房后竖着看横屏直播：画面放到主播栏下面，评论全排在画面下方
                let raised = shown.layout == .existing && model.entered
                    ? DYLiveStage.raised(page: geo.size, aspect: stageAspect,
                                         headerTop: DYLiveStage.headerTop(page: geo.size, compact: hSize == .compact,
                                                                          safeTop: max(geo.safeAreaInsets.top, screenInsets.top, DYDuoMetrics.windowSafeTop))) : nil
                // 画面层缩到画面本身大小：VLC 渲染层的留边不透明，按整格铺开再左贴边时会在另一侧留下黑条
                let hostSize = raised?.size ?? (DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize) > 0
                    ? DYVideoFit.contentSize(container: videoFrame.size,
                                             videoAspect: Double(DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize)),
                                             fillWidth: fillWidth)
                    : videoFrame.size)
                let columnPlace = inColumn && !fillWidth
                    ? DYSideColumn.placement(viewport: videoFrame.size,
                                             videoAspect: Double(DYLiveLayoutAVideo.aspect(of: model.playbackVideoSize)),
                                             column: DYSideColumn.width) : nil
                let center = CGPoint(x: videoFrame.midX + (columnPlace?.x ?? DYDuoMetrics.closedPortraitVideoOffset(
                                         viewport: videoFrame.size,
                                         videoAspect: model.playbackVideoSize.height > 1
                                             ? model.playbackVideoSize.width / model.playbackVideoSize.height : 0,
                                         fills: fillWidth, isDuo: DYDuoMetrics.isDuoHardware, isClosed: hingeClosedRoot)),
                                     y: raised?.midY ?? videoFrame.midY)
                DYLiveVideoHost(controller: model.vlc, view: model.videoView, fillWidth: fillWidth,
                                letterbox: shown.layout == .existing ? .clear : .black)
                    .frame(width: hostSize.width, height: hostSize.height)
                    // 满宽那张多放一点点：VLC 按整数像素排，左右会各露一条黑线
                    .scaleEffect(raised != nil ? 1.01 : columnPlace?.scale ?? 1)
                    .position(center)
                    .allowsHitTesting(false)
                    .opacity(currentRoom?.isAudioOnly == true ? 0 : 1)
                // 进房后留边跟着画面变色；预览列表照旧用封面垫底
                if shown.layout == .existing, model.entered {
                    let size = CGSize(width: hostSize.width * (columnPlace?.scale ?? 1), height: hostSize.height * (columnPlace?.scale ?? 1))
                    let picture = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
                    DYLiveStageLight(model: model, cover: currentRoom?.cover.flatMap(URL.init(string:)), video: picture,
                                     running: active && model.ready && currentRoom?.isAudioOnly != true)
                }
                if model.rooms.isEmpty { emptyState }
                else {
                    pages(video: shown.video, interaction: shown.interaction,
                          ambientAxis: DYLiveAmbientTreatment.axis(for: shown.layout),
                          paneWidth: geo.size.width,
                          splitRole: menuSplitRole(placement.role),
                          splitAction: {
                              if canManualSplit { withAnimation(DYMotion.panel) { manualSplit.toggle() } }
                              else { performSplitToggle(role: placement.role, eligible: layout.stable.decision.layout) }
                          })
                }
                if !model.entered, showDiscover || followStripExpanded {
                    let chrome = previewChrome(in: geo, pane: shown.interaction)
                    VStack(alignment: .leading, spacing: 0) {
                        if followStripExpanded {
                            // 关闭键只占发现按钮那一行的高度，头像条才和经典模式展开后对齐。
                            railFollowDismiss
                                .padding(.trailing, chrome.trailing)
                        }
                        if followStripExpanded {
                            Group {
                                if model.followLive.isEmpty {
                                    railFollowNote
                                } else {
                                    followStrip(scrollTail: chrome.stripTail)
                                }
                            }
                            .padding(.top, 8)
                            .padding(.trailing, chrome.stripTrailing)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        if showDiscover {
                            discoverPanel
                                .padding(.trailing, chrome.trailing)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .padding(.leading, chrome.leading)
                    .padding(.top, chrome.top)
                    .frame(width: shown.interaction.width, height: shown.interaction.height, alignment: .topLeading)
                    .position(x: shown.interaction.midX, y: shown.interaction.midY)
                    .animation(DYMotion.panel, value: showDiscover)
                    .animation(DYMotion.panel, value: followStripExpanded)
                }
                // 清屏、横着看自动收起界面时，它也一起收起
                if placement.role != .hidden, !model.clean, !roomChromeDimmed {
                    layoutToggle(placement, eligible: layout.stable.decision.layout)
                }
                #if DEBUG
                VStack {
                    Text(model.currentID ?? "-").accessibilityIdentifier("live.currentID")
                    Text(String(format: "%.1f", model.vlc.current)).accessibilityIdentifier("live.time")
                    Text(model.ready ? "1" : "0").accessibilityIdentifier("live.status")
                    Text("\(model.zone?.id ?? "featured")|\(model.rooms.count)|\(model.loading ? "loading" : "loaded")")
                        .accessibilityIdentifier("live.source")
                }.font(.caption2).opacity(0.01).allowsHitTesting(false)
                #endif
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .onAppear { syncViewport(minY: viewport.minY, maxY: viewport.maxY) }
            .onChange(of: viewport) { _, frame in syncViewport(minY: frame.minY, maxY: frame.maxY) }
            // 侧边列里有时间和电量的位置，进房照常显示；只有分屏（退出键在右上角）、清屏和直板机才藏。
            // 直播页嵌在分页容器里，statusBarHidden 挂这里传不到窗口，改由根视图按 DDStatusBarPolicy 藏
            .onChange(of: hidesStatus, initial: true) { _, hide in DDStatusBarPolicy.shared.liveRoom = hide }
            .onChange(of: layout.stable) { _, memory in layoutMemory = memory }
            .onChange(of: layout.stable.decision.layout) { _, kind in
                if !DYLiveLayoutToggle.manualApplies(active: forceImmersive, anchored: immersiveAnchor, eligible: kind) {
                    forceImmersive = false
                }
            }
        }
        .onDisappear { DDStatusBarPolicy.shared.liveRoom = false }
        .onLiveHingeChange { status in
            hingeStatus = status
            if status == .closed || status == .partiallyOpen { manualSplit = false }
        }
        // 分页与 drawable 共用整屏视口。键盘安全区不能把这一屏缩短，否则上一间封面会从顶上露出来。
        .ignoresSafeArea(.container, edges: .bottom)
        .ignoresSafeArea(.keyboard)
        .background(DYLiveChatHost(chat: chat).frame(width: 1, height: 1).allowsHitTesting(false))
        .onAppear {
            guard active else { return }
            model.activate()
        }
        .onChange(of: active) { _, value in
            if value {
                followStripExpanded = false
                model.activate()
                presentCurrentRoom()
            } else {
                dismissPreviewOverlays()
                model.deactivate()
            }
        }
        .task {
            // 列表旧了就刷新——但人还在直播间里（比如去官网送礼物回来）时不能刷，不然会被甩回第一间
            if model.rooms.isEmpty || (Date().timeIntervalSince(model.fetchedAt) > 60 && !model.entered) {
                await model.load(bridge, reset: true)
            }
            scrollID = model.currentID
            presentCurrentRoom()
            model.warmNeighbors()
            // 并发拉取关注主播，不占用首播带宽也不阻塞起播
            Task { await model.loadFollowLive(bridge) }
            // 弹幕里的 [表情] 要换成官方表情图（跟评论区同一套，已加载过不会重复拉）
            Task { await DYEmojiStore.shared.load(bridge: bridge) }
        }
        .onChange(of: model.currentID) { _, id in
            if let id, scrollID != id { scrollID = id }
            draft = ""; sendError = nil; inputFocused = false; queuedSend = nil; emojiOpen = false; roomChromeDimmed = false
            presentCurrentRoom()
            model.warmNeighbors()
            if !model.isFollowedVisit, let id, let i = model.rooms.firstIndex(where: { $0.id == id }), i >= model.rooms.count - 3 {
                Task { await model.load(bridge) }
            }
        }
        .task(id: chatTarget) {
            guard let id = chatTarget else {
                // 离开直播页或关闭弹幕才断开；退出房间回到预览时保留，下次进同一间不用重连。
                if !active || !danmakuOn { chat.close() }
                return
            }
            if chat.loadedRoom == id { return }
            // 预览预热：官网页面渲染输入框要十几秒，停留 0.7 秒没翻走就先开起来，
            // 但快速上下翻台不会每间都开一次评论网页。
            if !model.entered {
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                guard !Task.isCancelled, id == chatTarget else { return }
            }
            chat.open(id)
        }
        .onChange(of: chat.composer) { _, state in
            switch state {
            case .ready:
                // 排队的那句话：连通后自动发出，用户不用重新打字
                guard let queued = queuedSend else { return }
                queuedSend = nil
                if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { draft = queued }
                sendComment()
            case .loginRequired:
                if queuedSend != nil { queuedSend = nil; sendError = "直播发言需要先登录" }
            case .loading, .unavailable:
                break
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // 从网页版登录回来：隐藏页还停在登录墙，重载一次才会渲染输入框
            if chat.composer == .loginRequired { chat.refresh() }
        }
        .onChange(of: model.entered) { _, entered in
            if entered { dismissPreviewOverlays() }
            else {
                // 排队没发的那句也清掉，不然再进同一间会自己发出去
                inputFocused = false; draft = ""; sendError = nil; queuedSend = nil; emojiOpen = false; roomChromeDimmed = false
            }
        }
        .onChange(of: model.isFollowedVisit) { _, followed in
            if !followed, model.rooms.isEmpty { Task { await model.load(bridge, reset: true) } }
        }
        .onChange(of: moduleRequest) { _, request in
            guard let request, request.token != appliedModuleToken else { return }
            appliedModuleToken = request.token
            DYLiveModel.log("DDLIVEMODULE apply \(request.action) token=\(request.token)")
            switch request.action {
            case .followedLive:
                withAnimation(DYMotion.panel) {
                    if followStripExpanded {
                        followStripExpanded = false
                    } else {
                        showDiscover = false
                        followStripExpanded = true
                    }
                }
            case .discover:
                withAnimation(DYMotion.panel) {
                    followStripExpanded = false
                    showDiscover = true
                }
            }
        }
        .onChange(of: bridge.followSession) { _, _ in
            cancelFollowPick()
            model.invalidateFollowLive()
            Task { await model.loadFollowLive(bridge) }
        }
        .onDisappear { dismissPreviewOverlays(); scrollEndTask?.cancel(); cancelFollowPick(); model.deactivate(); chat.close()
            // 离开直播频道必须把方向还给系统：横屏是直播间自己的状态，别带回推荐页
            DYLiveOrientation.shared.followSystem()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { applyKeyboard($0) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardOverlap = 0
            userScrolling = false
            gestureStartID = nil
            pinCurrentPage()
        }
        .sheet(isPresented: $showCategories) {
            DYLiveCategories(selection: model.zone) { z in
                showCategories = false
                cancelFollowPick()
                if let z {
                    model.select(z, bridge)
                    selectedCategory = "game"
                    categoryHint = "已切到「\(z.name)」专区"
                } else {
                    model.backToFeatured(bridge)
                    selectedCategory = "featured"; categoryHint = nil
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .dySlideCover(item: $liveAuthor, onDismiss: { DDPlayback.shared.releaseCover() }) { author, close in
            NavigationStack {
                DYAuthorScreen(bridge: bridge, author: author, onClose: close)
            }
            // 主页里可能点开作品播放：先把直播停住，关掉主页再接上
            .onAppear { DDPlayback.shared.pauseAll(reason: .cover) }
        }
    }

    /// 按钮顶边取导航下沿加 8pt，若顶部安全区更靠下则改到安全区下沿。左右各自让开安全区。
    private func resolvedLayout(in geo: GeometryProxy) -> (shown: DYLiveAdaptiveDecision, stable: DYLiveAdaptiveMemory) {
        let bounds = CGRect(origin: .zero, size: geo.size)
        let allowsFold = DYDuoMetrics.canUseFoldLayout
        let divisions = allowsFold ? liveDivisions(in: geo) : []
        let status: DYLiveHingeStatus = allowsFold ? hingeStatus : .unsupported
        let proposed = DYLiveAdaptiveLayoutEngine.decide(
            bounds: bounds,
            status: status,
            divisions: divisions,
            videoSize: DYLiveAdaptiveLayoutEngine.presentationSize(ready: model.ready, videoSize: model.playbackVideoSize))
        let stable = DYLiveAdaptiveLayoutEngine.stabilize(
            previous: layoutMemory,
            proposed: proposed,
            status: status,
            bounds: bounds,
            divisions: divisions)
        let manual = DYLiveLayoutToggle.manualApplies(
            active: forceImmersive,
            anchored: immersiveAnchor,
            eligible: stable.decision.layout)
        var shown = manual
            ? DYLiveAdaptiveDecision(layout: .existing, video: bounds, interaction: bounds)
            : stable.decision
        // 只在房间里分屏：退到预览就没有「整屏」入口了，停在分屏改不回来
        if canManualSplit, manualSplit, model.entered {
            shown = DYLiveAdaptiveLayoutEngine.manualSplit(bounds: bounds, videoSize: manualSplitVideoSize)
        }
        return (shown, stable)
    }

    private func layoutTogglePlacement(stable: DYLiveAdaptiveDecision, in geo: GeometryProxy) -> DYLiveLayoutTogglePlacement {
        var placement = DYLiveLayoutToggle.place(
            eligible: stable.layout,
            manual: DYLiveLayoutToggle.manualApplies(active: forceImmersive, anchored: immersiveAnchor, eligible: stable.layout),
            bounds: CGRect(origin: .zero, size: geo.size),
            interaction: stable.interaction,
            compact: hSize == .compact,
            safeBottom: geo.safeAreaInsets.bottom,
            safeTrailing: geo.safeAreaInsets.trailing,
            keyboardOverlap: keyboardOverlap,
            entered: model.entered)
        // 半折叠上下分屏：× 也在这半边的右上角，「整屏」往左让一格，跟它同一行
        if placement.role == .enterImmersive, stable.layout == .layoutA, model.entered,
           !DYLiveChromePlacement.closeOnBottomTrailing(regularWidth: hSize == .regular, foldActive: DYDuoMetrics.foldIsActive(geo)) {
            placement.frame = placement.frame.offsetBy(dx: -(DYLiveStage.headerHeight + DYLiveLayoutToggle.spacing), dy: 4)
        }
        // 整屏时右边是按钮列（预览时是标签栏），「分屏」排在它左侧，不压在一起
        if placement.role == .restoreSplit, !DYSideColumn.followsLeft {
            let edge = geo.size.width - DYLiveRoomPage.columnWidth(left: false)
            placement.frame.origin.x = min(placement.frame.origin.x, edge - placement.frame.width)
        }
        return placement
    }

    private func liveDivisions(in geo: GeometryProxy) -> [DYLiveDivision] {
        return geo.reservedRegions(kind: .division).map {
            DYLiveDivision(frame: $0.frame, isActive: $0.isActive)
        }
    }

    /// 手动分屏时画面那一格的大小按它算。还没出画（换台、重连）时按房间标的横竖占个位，出画后不会跳一大截。
    /// 只影响大小：上下分还是左右分看屏幕横竖，折痕自动分屏只认真实画面尺寸，都不看这个标记（接口没写时一律当竖屏，拿不准）
    private var manualSplitVideoSize: CGSize? {
        DYLiveAdaptiveLayoutEngine.presentationSize(ready: model.ready, videoSize: model.playbackVideoSize)
            ?? currentRoom.map { $0.portrait ? CGSize(width: 9, height: 16) : CGSize(width: 16, height: 9) }
    }

    /// 「更多」里的分屏/整屏：内屏完全展开时随时可点；半折叠沿用原来的资格判断；其余（外屏/普通手机）灰掉。
    /// restoreSplit = 当前是整屏，点了去分屏；enterImmersive = 当前是分屏，点了去整屏。
    /// 内屏完全展开。系统若没回调铰链状态（unsupported），宽屏（regular）也按展开处理，免得按钮永远灰掉。
    private var canManualSplit: Bool {
        hingeStatus == .fullyOpen || (hingeStatus == .unsupported && hSize == .regular)
    }

    private func menuSplitRole(_ placed: DYLiveLayoutToggleRole) -> DYLiveLayoutToggleRole {
        if canManualSplit { return manualSplit ? .enterImmersive : .restoreSplit }
        return placed
    }

    private func performSplitToggle(role: DYLiveLayoutToggleRole, eligible: DYLiveAdaptiveLayout) {
        if role == .restoreSplit {
            forceImmersive = false
        } else if role == .enterImmersive, eligible != .existing {
            immersiveAnchor = eligible
            forceImmersive = true
        }
    }

    private func layoutToggle(_ placement: DYLiveLayoutTogglePlacement, eligible: DYLiveAdaptiveLayout) -> some View {
        let restoring = placement.role == .restoreSplit
        return Button {
            performSplitToggle(role: placement.role, eligible: eligible)
        } label: {
            Text(restoring ? "分屏" : "整屏")
                .font(.subheadline.weight(.semibold))
                .frame(width: placement.frame.width, height: placement.frame.height)
                .modifier(DYSideColumnGlass())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(restoring ? "live.layout.adaptive" : "live.layout.immersive")
        .position(x: placement.frame.midX, y: placement.frame.midY)
    }

    /// 按钮顶边取导航下沿加 8pt，若顶部安全区更靠下则改到安全区下沿。
    /// 遮挡区和折痕改成窗格内的内边距：整段平移会把左侧按钮和第一颗头像推出外屏。
    private func previewChrome(in geo: GeometryProxy, pane: CGRect) -> (top: CGFloat, leading: CGFloat, trailing: CGFloat, stripTrailing: CGFloat, stripTail: CGFloat) {
        let paneAtTop = pane.minY < 24
        let feedTop = geo.frame(in: .named("douduo.feed")).minY
        let top = paneAtTop
            ? DYLivePreviewChrome.buttonOriginY(
                feedMinY: feedTop,
                navMaxY: topChrome.maxY,
                safeTop: inset(geo.safeAreaInsets.top, screenInsets.top))
            : 12
        let leading = DYLivePreviewChrome.horizontalInset(inset(geo.safeAreaInsets.leading, screenInsets.leading))
        let trailing = DYLivePreviewChrome.horizontalInset(inset(geo.safeAreaInsets.trailing, screenInsets.trailing))
        let divisions = previewDivisions(in: geo)
        var regions = divisions
        for region in geo.reservedRegions(kind: .occlusion) where region.isActive {
            regions.append(region.frame)
        }
        let fitted = DYLivePreviewChrome.containedInsets(
            pane: pane, top: top, leading: leading, trailing: trailing, regions: regions)
        let strip = DYLivePreviewChrome.avatarStripInsets(
            conservativeTrailing: fitted.trailing, pane: pane, top: fitted.top,
            leading: fitted.leading, divisions: divisions)
        return (fitted.top, fitted.leading, fitted.trailing, strip.trailing, strip.scrollTail)
    }

    private func previewDivisions(in geo: GeometryProxy) -> [CGRect] {
        var frames: [CGRect] = []
        for region in geo.reservedRegions(kind: .division) where region.isActive {
            frames.append(region.frame)
        }
        return frames
    }

    private func inset(_ local: CGFloat, _ passed: CGFloat) -> CGFloat {
        local > 0.5 ? local : passed
    }


    private var discoverPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button {
                withAnimation(DYMotion.panel) { showDiscover = false }
            } label: {
                Text("关闭")
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.plain)
            .foregroundStyle(foreground)
            .accessibilityIdentifier("live.discover.close")
            categoryStrip
            if let categoryHint {
                Text(categoryHint).font(.caption)
                    .foregroundStyle(theme.media.onMediaSecondary.color(for: scheme))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 一级分类条：只显示有真实列表接口的入口，横向滚动容纳窄屏。
    private var categoryStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("全部分类").font(.subheadline.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(ddLiveCategories) { c in
                        Button { pickCategory(c) } label: {
                            Text(c.name)
                                .font(.subheadline.weight(selectedCategory == c.id ? .semibold : .regular))
                                .foregroundStyle(foreground)
                                .padding(.horizontal, 16).frame(minHeight: 34)
                                .background(Capsule().fill(selectedCategory == c.id
                                    ? foreground.opacity(0.22)
                                    : theme.media.chromeFill.color(for: scheme)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("live.category.\(c.id)")
                        .accessibilityValue(selectedCategory == c.id ? "已选择" : "未选择")
                    }
                }
            }
            .scrollIndicators(.hidden)
            .accessibilityIdentifier("live.categoryStrip")
        }
        .foregroundStyle(foreground)
    }

    private func pickCategory(_ c: DYLiveCategory) {
        cancelFollowPick()
        switch c.kind {
        case .featured:
            selectedCategory = c.id; categoryHint = nil
            model.backToFeatured(bridge)
        case .gameZones:
            selectedCategory = c.id
            model.select(DYLiveZone(id: "103", type: "4", name: "游戏"), bridge)
            categoryHint = "「游戏」下可选具体专区"
            showCategories = true
        case .partition(let zone):
            selectedCategory = c.id; categoryHint = nil
            model.select(zone, bridge)
        }
        withAnimation(DYMotion.panel) { showDiscover = false }
    }

    private func dismissPreviewOverlays() {
        showDiscover = false
        followStripExpanded = false
    }

    private func presentCurrentRoom() {
        model.play(currentRoom)
    }

    /// 列表里的关注直播只有展示信息。点某一间时，才补这一间的播放地址。
    private func resolveListedFollow(_ room: DYLiveRoom) {
        var pick = followPick
        let ticket = pick.begin(roomID: room.id, webRid: room.webRid, hasStream: !room.liveStreams.isEmpty)
        followPick = pick
        guard room.liveStreams.isEmpty else {
            model.open(room)
            return
        }
        guard !room.webRid.isEmpty else { return }
        Task {
            let result = await bridge.resolveFollowRoom(webRid: room.webRid)
            guard followPick.isCurrent(roomID: room.id, token: ticket), !result.stale else { return }
            if result.kind == .notLoggedIn {
                model.followLive = []
                return
            }
            if result.kind == .rooms, let resolved = result.items.first, !resolved.liveStreams.isEmpty {
                model.open(DYLiveRoom(playback: resolved, fallback: room))
            }
        }
    }

    private func cancelFollowPick() {
        var pick = followPick
        pick.cancel()
        followPick = pick
    }


    private func followStrip(scrollTail: CGFloat) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 16) {
                ForEach(model.followLive) { r in
                    Button {
                        followStripExpanded = false
                        resolveListedFollow(r)
                    } label: {
                        VStack(spacing: 4) {
                            CachedAsyncImage(url: r.avatar.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                                placeholder: { theme.media.chromeFill.color(for: scheme) }
                                .frame(width: 54, height: 54).clipShape(Circle())
                                .padding(3)
                                .overlay(Circle().stroke(theme.status.danger.color(for: scheme), lineWidth: 2.5))
                                .overlay(alignment: .bottom) {
                                    Text("直播中").font(.dyBadge).foregroundStyle(foreground)
                                        .padding(.horizontal, 8).padding(.vertical, 2)
                                        .background(Capsule().fill(theme.status.danger.color(for: scheme)))
                                        .offset(y: 6)
                                }
                            Text(r.owner).font(.caption).foregroundStyle(foreground).lineLimit(1).frame(width: 68)
                                .padding(.top, 4)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(r.owner)，直播中")
                    .accessibilityIdentifier("live.strip.\(r.id)")
                }
            }
            .padding(.leading, 2)
            .padding(.trailing, 2 + scrollTail)
        }
        .scrollIndicators(.hidden)
        .themeShadow(.mediaLabel)
        .dyMediaTypeLimit()
        .accessibilityIdentifier("live.follow.strip")
    }

    /// 简洁 / 极简没有发现和人数按钮。关闭键单独占这一行，高度与那两个按钮相同。
    private var railFollowDismiss: some View {
        Button {
            withAnimation(DYMotion.panel) { followStripExpanded = false }
        } label: {
            Image(systemName: "xmark")
                .font(.subheadline.weight(.semibold))
                .frame(width: DYLivePreviewChrome.minTapHeight, height: DYLivePreviewChrome.minTapHeight)
        }
        .buttonStyle(.plain)
        .foregroundStyle(foreground)
        .accessibilityLabel("关闭我的关注")
        .accessibilityIdentifier("live.follow.strip.close")
    }

    /// 没有可展示的主播时，说明落在头像条同一条上，不开整页列表。
    private var railFollowNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(followStripNote)
                .font(.dyNote)
                .foregroundStyle(foreground)
                .accessibilityIdentifier("live.follow.strip.empty")
            if model.followLiveKind == .notLoggedIn {
                Button("登录") { onWeb(DouyinWeb.home) }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("live.follow.strip.login")
            } else if model.followLiveKind == .requestFailed || model.followLiveKind == .decodeFailed || model.followLiveKind == .unexpectedShape {
                Button("重试") { Task { await model.loadFollowLive(bridge, refresh: true) } }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("live.follow.strip.retry")
            }
        }
        .padding(.leading, 2)
    }

    private var followStripNote: String {
        switch model.followLiveKind {
        case .notLoggedIn: "登录后才能看到关注的直播"
        case .filtered: "暂时没有可播放的线路"
        case .requestFailed: "关注直播加载失败"
        case .decodeFailed, .unexpectedShape: "直播数据无法解析"
        case .nobodyLive, .rooms: "关注的人现在没有在直播"
        case nil: "正在查看关注的直播"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            // 重试时先换成转圈，不然点了像没反应
            if let error = model.error, !model.loading {
                Text(error).font(.footnote)
                Button("重试") { Task { await model.load(bridge, reset: true) } }
                Button("网页版 / 登录") { onWeb(URL(string: "https://live.douyin.com/")!) }
            } else {
                ProgressView().tint(foreground)
                Text("连接直播…").font(.footnote)
            }
        }.foregroundStyle(foreground).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pages(video: CGRect, interaction: CGRect, ambientAxis: DYLiveAmbientAxis?,
                       paneWidth: CGFloat, splitRole: DYLiveLayoutToggleRole, splitAction: @escaping () -> Void) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(model.rooms) { room in
                    DYLiveRoomPage(room: room, model: model, isCurrent: model.currentID == room.id,
                                   messages: model.currentID == room.id && chat.loadedRoom == room.webRid ? chat.messages : [],
                                   ticker: model.currentID == room.id && chat.loadedRoom == room.webRid ? chat.ticker : nil,
                                   stats: model.currentID == room.id && chat.loadedRoom == room.webRid ? chat.stats : DYLiveRoomStats(),
                                   keyboardOverlap: model.currentID == room.id ? keyboardOverlap : 0,
                                   input: AnyView(commentInput), onWeb: onWeb,
                                   videoPane: video, interactionPane: interaction,
                                   screenTop: screenInsets.top,
                                   ambientAxis: model.currentID == room.id ? ambientAxis : nil,
                                   splitRole: splitRole, splitAction: splitAction,
                                   isolationID: "\(bridge.followSession):\(room.id)",
                                   bridge: bridge, onAuthor: { liveAuthor = $0 },
                                   onLike: { await chat.like() },
                                   previewMenu: previewMenu,
                                   avoidsRail: true,
                                   holdsChrome: emojiOpen,
                                   onChromeDimmed: { dimmed in withAnimation(.easeInOut(duration: 0.2)) { roomChromeDimmed = dimmed } })
                        .containerRelativeFrame([.horizontal, .vertical])
                        .contentShape(Rectangle())
                        .accessibilityHidden(model.currentID != room.id)
                        .id(room.id)
                }
            }.scrollTargetLayout()
            // 换台和短视频同一套收尾；停稳后走 scrollID，照旧由下面的 onChange 判断能不能换
            .background(DYPagingSpeedBridge(ids: model.rooms.map(\.id), currentID: Binding(
                get: { model.currentID },
                set: { id in if let id, scrollID != id { scrollID = id } }), isFeed: false))
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $scrollID)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .ignoresSafeArea(.container, edges: .bottom)
        .ignoresSafeArea(.keyboard)
        .background(DYLivePagingKeyboardLock(locked: keyboardLocksPaging))
        .simultaneousGesture(DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                if !userScrolling {
                    gestureStartID = model.currentID
                    #if DEBUG
                    DYLiveModel.log("DDLIVE_SCROLL start=\(model.currentID ?? "-") count=\(model.rooms.count)")
                    #endif
                }
                scrollEndTask?.cancel(); userScrolling = true
            }
            .onEnded { value in
                let horizontal = abs(value.translation.width) > abs(value.translation.height) * 1.2
                if horizontal, !model.entered, !model.clean, onChannelDragEnd != nil {
                    onChannelDragEnd?(value.translation.width, value.predictedEndTranslation.width, paneWidth, false)
                    return
                }
                // 进房后横滑（官方同款）：右滑一次把界面上的信息全划走（清屏），清屏后再右滑一次退出直播间；左滑恢复。
                // 刻意复用分页这一个手势，不再叠第二层 simultaneousGesture，避免影响上滑换台。
                if model.entered, DYLiveRoomSwipe.isHorizontal(width: value.translation.width, height: value.translation.height) {
                    switch DYLiveRoomSwipe.action(width: value.translation.width, clean: model.clean) {
                    case .clean: withAnimation(DYMotion.panel) { model.clean = true }
                    case .leave: model.leaveRoom()
                    case .restore: withAnimation(DYMotion.panel) { model.clean = false }
                    case .none: break
                    }
                    scrollEndTask?.cancel(); userScrolling = false; gestureStartID = nil
                    return
                }
                scrollEndTask = Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    userScrolling = false; gestureStartID = nil
                }
            })
        .onChange(of: scrollID) { _, id in
            // 键盘把分页视口顶偏时，把位置钉回当前房间，不接受这次换台。
            if keyboardLocksPaging {
                if id != model.currentID { pinCurrentPage() }
                return
            }
            guard let id, id != model.currentID else { return }
            // 仅接受真实竖滑引起的相邻页变化，布局/追加列表不得偷偷切台。
            let start = gestureStartID ?? model.currentID
            if userScrolling, let a = model.rooms.firstIndex(where: { $0.id == id }),
               let b = model.rooms.firstIndex(where: { $0.id == start }), abs(a - b) <= 1 {
                model.noteVisibleRoom(id)
            } else { scrollID = model.currentID }
        }
    }

    private func syncViewport(minY: CGFloat, maxY: CGFloat) {
        viewportMinY = minY
        viewportMaxY = maxY
    }

    private func applyKeyboard(_ note: Notification) {
        guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let overlap = DYLiveKeyboardLayout.overlap(
            viewportMinY: viewportMinY,
            viewportMaxY: viewportMaxY,
            keyboardMinY: frame.minY,
            keyboardMaxY: frame.maxY)
        if abs(keyboardOverlap - overlap) > 0.5 {
            let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            withAnimation(.easeOut(duration: min(duration, 0.35))) { keyboardOverlap = overlap }
        }
        if overlap > 1 { pinCurrentPage() }
    }

    private func pinCurrentPage() {
        guard let id = model.currentID, scrollID != id else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { scrollID = id }
    }

    private var commentInput: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let sendError { Text(sendError).font(.caption).foregroundStyle(theme.status.warning.color(for: scheme)) }
            if emojiOpen { DYLiveEmojiPanel(bridge: bridge) { draft += $0 } }
            HStack(spacing: 8) {
                // 官方同款：表情按钮在输入框里面右侧
                HStack(spacing: 4) {
                    TextField(composerHint, text: $draft, prompt: Text(composerHint).foregroundStyle(.white.opacity(0.7)))
                        .font(.subheadline).foregroundStyle(.primary).focused($inputFocused)
                        .submitLabel(.send).onSubmit(sendComment)
                        .accessibilityIdentifier("live.chat.input")
                        .onChange(of: inputFocused) { _, focused in if focused { emojiOpen = false } }
                        .onChange(of: draft) { _, text in if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { queuedSend = nil } }
                    Button {
                        inputFocused = false
                        withAnimation(.easeOut(duration: 0.2)) { emojiOpen.toggle() }
                    } label: {
                        Image(systemName: emojiOpen ? "keyboard" : "face.smiling").environment(\.symbolVariants, .none).font(.title3)
                            .frame(width: 36, height: 40).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(emojiOpen ? "收起表情" : "表情")
                    .accessibilityIdentifier("live.chat.emoji")
                }
                .padding(.leading, 16).padding(.trailing, 4).frame(minHeight: 44).modifier(DYSideColumnGlass())
                if !draft.isEmpty {
                    Button(action: sendComment) {
                        if sending { ProgressView() } else { Text(sendLabel).font(.subheadline.weight(.semibold)) }
                    }.disabled(sending || isSendBlocked).accessibilityIdentifier("live.chat.send")
                }
            }
        }
    }

    /// 输入框提示：登录墙 / 禁言 / 加载中要分开说，不能一律显示「连接中」
    private var composerHint: String {
        if chat.canSendNatively { return "说点什么…" }
        switch chat.composer {
        case .ready: return "说点什么…"
        case .loading: return "连接中…"
        case .loginRequired: return "登录后才能发言"
        case .unavailable: return "当前直播间不能发言"
        }
    }

    /// 登录墙和发言限制时按钮置灰；只是还在加载时允许点，点了排队自动发
    private var isSendBlocked: Bool {
        if chat.canSendNatively { return false }
        switch chat.composer {
        case .loginRequired, .unavailable: return true
        case .loading, .ready: return false
        }
    }

    private var sendLabel: String { queuedSend != nil ? "待发送" : "发送" }

    private func sendComment() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        guard chatRoom != nil else { sendError = "评论区连接中，稍后再试"; return }
        if !chat.canSendNatively {
            switch chat.composer {
            case .loginRequired:
                sendError = "直播发言需要先登录"
                onWeb(DouyinWeb.home)
                return
            case .unavailable(let note):
                sendError = note
                return
            case .loading:
                queuedSend = text
                sendError = nil
                return
            case .ready:
                break
            }
        }
        queuedSend = nil
        sending = true
        let target = chatRoom, submittedDraft = draft
        Task {
            let error = await chat.send(text)
            guard chatRoom == target else { sending = false; return }
            if let error { sendError = error }
            else if draft == submittedDraft { draft = ""; sendError = nil; inputFocused = false; emojiOpen = false }
            sending = false
        }
    }
}
