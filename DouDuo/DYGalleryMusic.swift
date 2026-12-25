import AVFoundation
import Combine
import SwiftUI

// BEGIN DYGalleryAudioGate
enum DYGalleryAudioGate {
    static func canPlay(wantsPlay: Bool, userPaused: Bool, suspended: Bool, uncovered: Bool) -> Bool {
        wantsPlay && !userPaused && !suspended && uncovered
    }
}
// END DYGalleryAudioGate

/// 图文（图集）作品的背景音乐。
/// 这里用 AVQueuePlayer + AVPlayerLooper 循环播放作品的音乐地址，跟随「当前页 / 静音 / 遮罩层级」开关。
@MainActor
final class DYGalleryAudio: ObservableObject {
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    /// 同一段配乐的几个地址，前面的连不上就换下一个
    private var sources: [URL] = []
    /// 还没试的地址；patient = 不限时等
    private var attempts: [(url: URL, patient: Bool)] = []
    private var loadTimeout: Task<Void, Never>?
    /// 几个地址都试过了还是不行；再划回这一条、或点继续时重新试
    private var gaveUp = false
    private var wantsPlay = false
    private var mutedNow = false
    private var suspended = false
    private var uncovered = true
    private var itemObs: NSKeyValueObservation?
    private var statusObs: NSKeyValueObservation?
    private var rateObs: NSKeyValueObservation?
    private var looperObs: NSKeyValueObservation?
    private var playRequestedAt: CFAbsoluteTime?

    /// 用户点了画面暂停；换到别的作品、或这一页重新出现时自动恢复
    @Published private(set) var userPaused = false


    /// 只在页面成为当前页且未被遮罩挡住时播放；切走/进后台立刻停
    func sync(urls: [URL], active: Bool, muted: Bool, uncovered: Bool = true, clearSuspended: Bool = false) {
        mutedNow = muted
        self.uncovered = uncovered
        if clearSuspended { suspended = false }
        if sources != urls {
            teardown()
            sources = urls
            userPaused = false
        }
        let becameActive = active && !wantsPlay
        wantsPlay = active && !urls.isEmpty
        guard !urls.isEmpty else { return }
        if player == nil, !gaveUp || becameActive { load() }
        apply()
    }

    func setSuspended(_ suspended: Bool) {
        self.suspended = suspended
        apply()
    }

    func resume(uncovered: Bool) {
        suspended = false
        self.uncovered = uncovered
        apply()
    }

    /// 单击画面：暂停 / 继续背景音乐（与视频的单击一致）
    func togglePause() {
        guard !sources.isEmpty else { return }
        userPaused.toggle()
        DYLiveModel.log("DDGALLERY 单击 paused=\(userPaused)")
        if !userPaused, gaveUp { load() }
        apply()
    }

    /// 从头试一轮：每个地址限时等，都不行再回到第一个慢慢等（网慢时不会一直掐断）
    private func load() {
        gaveUp = false
        attempts = sources.map { ($0, false) }
        if let first = sources.first { attempts.append((first, true)) }
        next()
    }

    private func next() {
        dropPlayer()
        guard !attempts.isEmpty else {
            gaveUp = true
            DYLiveModel.log("DDGALLERY 音乐加载失败，\(sources.count) 个地址都不行")
            return
        }
        let (url, patient) = attempts.removeFirst()
        build(url)
        guard !patient else { return }
        loadTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(DYStreamPlan.firstByteTimeout))
            guard !Task.isCancelled else { return }
            self?.swap(from: url, why: "超时")
        }
    }

    /// 换下一个地址；暂停、静音、是否当前页都不变，由 apply 照旧决定出不出声
    private func swap(from url: URL, why: String) {
        DYLiveModel.log("DDGALLERY 音乐换地址 \(url.host ?? "-") \(why) left=\(attempts.count)")
        next()
        apply()
    }

    private func build(_ url: URL) {
        let item = AVPlayerItem(asset: DYMedia.asset(url))
        let q = AVQueuePlayer()
        q.automaticallyWaitsToMinimizeStalling = true
        q.isMuted = mutedNow
        let loop = AVPlayerLooper(player: q, templateItem: item)
        looper = loop
        player = q
        // 地址连不上时失败记在循环器上，队列里根本不会出现播放项，只看 currentItem 等不到
        looperObs = loop.observe(\.status, options: [.initial, .new]) { [weak self, weak q] loop, _ in
            guard loop.status == .failed else { return }
            let err = (loop.error as NSError?).map { "\($0.domain)/\($0.code)" } ?? "-"
            Task { @MainActor [weak self, weak q] in
                guard let self, let q, self.player === q else { return }
                self.swap(from: url, why: err)
            }
        }
        observeReadiness(q, url)
    }

    /// 音乐数据到位后先 preroll：切到当前页时 play() 能立刻出声，不用再等缓冲。
    private func observeReadiness(_ q: AVQueuePlayer, _ url: URL) {
        itemObs = q.observe(\.currentItem, options: [.initial, .new]) { [weak self, weak q] _, _ in
            Task { @MainActor [weak self, weak q] in
                guard let self, let q else { return }
                self.statusObs = q.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self, weak q] item, _ in
                    let status = item.status
                    guard status != .unknown else { return }
                    let err = (item.error as NSError?).map { "\($0.domain)/\($0.code)" } ?? "-"
                    Task { @MainActor [weak self, weak q] in
                        guard let self, let q, self.player === q else { return }
                        if status == .failed { self.swap(from: url, why: err); return }
                        self.loadTimeout?.cancel()
                        guard q.rate == 0, !self.wantsPlay else { return }
                        q.preroll(atRate: 1) { _ in }
                    }
                }
            }
        }
        rateObs = q.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            guard p.timeControlStatus == .playing else { return }
            Task { @MainActor [weak self] in
                guard let self, let t = self.playRequestedAt else { return }
                self.playRequestedAt = nil
                DYLiveModel.log("DDGALLERY 音乐起播 ms=\(Int((CFAbsoluteTimeGetCurrent() - t) * 1000))")
            }
        }
    }

    private func apply() {
        guard let p = player else { return }
        p.isMuted = mutedNow
        if DYGalleryAudioGate.canPlay(wantsPlay: wantsPlay, userPaused: userPaused, suspended: suspended, uncovered: uncovered) {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try? AVAudioSession.sharedInstance().setActive(true)
            if p.rate == 0 {
                if playRequestedAt == nil { playRequestedAt = CFAbsoluteTimeGetCurrent() }
                p.play()
            }
        } else {
            playRequestedAt = nil
            p.pause()
        }
    }

    func teardown() {
        dropPlayer()
        wantsPlay = false
        gaveUp = false
        attempts = []
        sources = []
    }

    private func dropPlayer() {
        loadTimeout?.cancel()
        loadTimeout = nil
        itemObs = nil
        statusObs = nil
        rateObs = nil
        looperObs = nil
        playRequestedAt = nil
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player = nil
    }
}

/// 图文打开评论后，图片四周那圈接边的光。图是静止的，只算一次
private struct DYGalleryCommentLight: View {
    let url: URL
    let target: CGRect
    @State private var engine = DYAmbientEngine()
    @State private var aspect = 0.0

    var body: some View {
        GeometryReader { g in
            let page = g.frame(in: .global)
            if aspect > 0 {
                let size = DYVideoFit.contentSize(container: target.size, videoAspect: aspect, fillWidth: false)
                DYAmbientLight(engine: engine, item: nil,
                               video: CGRect(x: target.midX - page.minX - size.width / 2, y: target.midY - page.minY - size.height / 2,
                                             width: size.width, height: size.height), running: false)
                    .frame(height: max(1, min(page.height, target.maxY - page.minY + DDTheme.sheetCornerRadius)))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: url) {
            guard let image = await ImageCache.shared.load(url), image.size.height > 0 else { return }
            let art = await DYCoverArt.load(url)
            guard !Task.isCancelled else { return }
            engine.setCover(art?.bright)
            aspect = image.size.width / image.size.height
        }
    }
}

/// 图集上的点按，和左右翻图同时识别。系统点按允许手指挪几十点仍算「点」，短促地翻一下会同时触发，
/// 所以挪动超过翻页的起滑距离就作废；翻页还没停稳时按下（为了按停）也不算。
struct DYStillTap: UIGestureRecognizerRepresentable {
    let taps: Int
    let action: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    func makeUIGestureRecognizer(context: Context) -> Recognizer {
        let tap = Recognizer()
        tap.numberOfTapsRequired = taps
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        return tap
    }
    func updateUIGestureRecognizer(_ tap: Recognizer, context: Context) { tap.numberOfTapsRequired = taps }
    func handleUIGestureRecognizerAction(_ tap: Recognizer, context: Context) {
        if tap.state == .ended { action() }
    }

    final class Recognizer: UITapGestureRecognizer {
        static let slop: CGFloat = 8
        private var start: CGPoint?
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            start = touches.first?.location(in: nil)
            super.touchesBegan(touches, with: event)
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            if moved(touches) { state = .failed } else { super.touchesMoved(touches, with: event) }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            // 极快的一划可能没有 moved，只在抬手时位置变了
            if moved(touches) { state = .failed } else { super.touchesEnded(touches, with: event) }
        }
        private func moved(_ touches: Set<UITouch>) -> Bool {
            guard let start, let p = touches.first?.location(in: nil) else { return false }
            return hypot(p.x - start.x, p.y - start.y) > Self.slop
        }
        override func reset() { super.reset(); start = nil }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !(other is Recognizer)
        }
        /// 单击要等双击落空
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
            guard let g = g as? Recognizer, let other = other as? Recognizer else { return false }
            return g.numberOfTapsRequired < other.numberOfTapsRequired
        }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let v = view {
                if let scroll = v as? UIScrollView, scroll.isDragging || scroll.isDecelerating { return false }
                view = v.superview
            }
            return true
        }
    }
}

/// 图集画面（多图左右翻）+ 背景音乐
struct DYImageGallery: View {
    let images: [String]
    /// 实况照片的短视频，下标与 images 对齐；nil 或越界表示这张是普通照片
    var liveClips: [DYLiveClipStore.Clip?] = []
    /// 同一段配乐的几个地址，按顺序试
    let musicURLs: [URL]
    let isActive: Bool
    let muted: Bool
    var hidesIndex = false
    /// 双击点赞
    var onDoubleTap: (() -> Void)? = nil

    @Environment(\.ddCoverLevel) private var coverLevel
    @Environment(\.dyUnderPushedPage) private var underPushedPage
    @Environment(\.dyCommentVideoFrame) private var commentFrame
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var audio = DYGalleryAudio()
    @State private var playbackID = UUID()
    @State private var prefetchTask: Task<Void, Never>?
    @State private var page = 0
    /// 没加载出来的页；重试次数一变，那一页的图就重新加载
    @State private var failedPages: Set<Int> = []
    @State private var retries: [Int: Int] = [:]

    private var currentURL: URL? { images.indices.contains(page) ? URL(string: images[page]) : nil }

    private func liveClip(at index: Int) -> DYLiveClipStore.Clip? {
        liveClips.indices.contains(index) ? liveClips[index] : nil
    }

    /// 正在看的这一条：后面几张的动态图先下好
    private func prefetchClips() {
        guard isActive else { return }
        DYLiveClipStore.shared.prefetch(DYLiveClipStore.following(liveClips, page: page, cellular: DYNetPath.shared.cellular))
    }

    private func syncAudio(urls: [URL], active: Bool, muted: Bool) {
        audio.sync(urls: urls, active: active, muted: muted, uncovered: DDPlayback.shared.isUncovered(level: coverLevel))
    }

    /// 横划前就把图片下好并解码好：当前页预取全部，相邻页先取前两张。
    private func prefetch() {
        prefetchTask?.cancel()
        let urls = images.compactMap(URL.init(string:))
        let count = isActive ? urls.count : min(2, urls.count)
        guard count > 0 else { return }
        let started = CFAbsoluteTimeGetCurrent()
        prefetchTask = Task {
            for url in urls.prefix(count) {
                if Task.isCancelled { return }
                guard let img = await ImageCache.shared.load(url) else { continue }
                if let ready = await img.byPreparingForDisplay() {
                    let cost = ready.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
                    ImageCache.shared.storeMemory(ready, for: url, cost: cost)
                }
            }
            DYLiveModel.log("DDGALLERY 预取 n=\(count)/\(urls.count) ms=\(Int((CFAbsoluteTimeGetCurrent() - started) * 1000))")
        }
    }

    var body: some View {
        TabView(selection: $page) {
            ForEach(Array(images.enumerated()), id: \.offset) { index, s in
                GeometryReader { g in
                let frame = g.frame(in: .global)
                ZStack {
                    CachedAsyncImage(url: URL(string: s)) { phase in
                        switch phase {
                        case .success(let img): img.resizable().scaledToFit()
                        case .empty: ProgressView()
                        case .failure: Color.clear.onAppear { failedPages.insert(index) }
                        }
                    }
                    .id(retries[index] ?? 0)
                    // 实况照片：当前这一页循环播放配套短视频（静音，背景音乐照常），出画面后淡入盖住静态图
                    if let live = liveClip(at: index), isActive, page == index {
                        DYLiveClipView(clip: live)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 打开评论：图片在评论上方那一块里重新放下，长图宽图都完整
                .padding(.top, isActive ? commentFrame.map { max(0, $0.minY - frame.minY) } ?? 0 : 0)
                .padding(.bottom, isActive ? commentFrame.map { max(0, frame.maxY - $0.maxY) } ?? 0 : 0)
                .animation(reduceMotion ? nil : DYCommentMotion.animation, value: commentFrame != nil)
                }
                .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: hidesIndex ? .never : .always))
        // 打开评论后图片缩小，四周用这张图自己的颜色铺底，不露出页面底色
        .background {
            DYCoverBackdrop(url: isActive ? currentURL : nil)
                .ignoresSafeArea()
                .opacity(isActive && commentFrame != nil ? 1 : 0)
                .animation(reduceMotion ? nil : DYCommentMotion.animation, value: commentFrame != nil)
        }
        .overlay {
            if isActive, let commentFrame, let currentURL {
                DYGalleryCommentLight(url: currentURL, target: commentFrame)
                    // 图片到位后才接边，缩放途中位置对不上
                    .transition(.asymmetric(insertion: reduceMotion ? .identity : .opacity.animation(.easeOut(duration: 0.12).delay(DYCommentMotion.seconds)),
                                            removal: .identity))
            }
        }
        .overlay {
            if isActive && audio.userPaused {
                Image(systemName: "play.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(radius: 12)
                    .allowsHitTesting(false)
            }
        }
        // 双击点赞优先，单击暂停/继续音乐。手指一滑动就不算点，不会一边翻图一边暂停
        .gesture(DYStillTap(taps: 2) { onDoubleTap?() })
        .gesture(DYStillTap(taps: 1) { audio.togglePause() })
        // 放在点按手势外层：点重试不会顺带暂停音乐
        .overlay {
            if failedPages.contains(page) {
                Button {
                    failedPages.remove(page)
                    retries[page, default: 0] += 1
                } label: {
                    Label("图片加载失败，点按重试", systemImage: "arrow.clockwise")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(.black.opacity(0.5), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("douyin.gallery.retry")
            }
        }
        .onChange(of: page) { _, p in
            DYLiveModel.log("DDGALLERY 翻到 \(p + 1)/\(images.count)")
            prefetchClips()
        }
        .accessibilityIdentifier("douyin.gallery")
        .onAppear {
            DYPushedPage.shared.cancel(playbackID)
            let uncovered = DDPlayback.shared.isUncovered(level: coverLevel)
            DYLiveModel.log("DDGALLERY 打开 n=\(images.count) music=\(musicURLs.first?.host ?? "-") active=\(isActive) muted=\(muted) cover=\(coverLevel) uncovered=\(uncovered)")
            DDPlayback.shared.register(
                playbackID,
                stop: { audio.setSuspended(true) },
                start: { audio.resume(uncovered: DDPlayback.shared.isUncovered(level: coverLevel)) },
                coverLevel: coverLevel
            )
            syncAudio(urls: musicURLs, active: isActive, muted: muted)
            prefetch()
            prefetchClips()
        }
        .onDisappear {
            prefetchTask?.cancel()
            let leave = {
                DDPlayback.shared.unregister(playbackID)
                audio.teardown()
            }
            // 作者页推入时先留着：返回后配乐接着放，用户按过的暂停也还在
            if underPushedPage { DYPushedPage.shared.hold(playbackID, cleanup: leave) } else { leave() }
        }
        .onChange(of: isActive) { _, active in
            syncAudio(urls: musicURLs, active: active, muted: muted)
            if active { prefetch(); prefetchClips() }
        }
        .onChange(of: muted) { _, m in
            syncAudio(urls: musicURLs, active: isActive, muted: m)
        }
        .onChange(of: musicURLs) { _, urls in
            syncAudio(urls: urls, active: isActive, muted: muted)
        }
        .onChange(of: images) { _, list in
            failedPages = []
            if !list.isEmpty { prefetch() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            audio.setSuspended(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            let uncovered = DDPlayback.shared.isUncovered(level: coverLevel)
            audio.sync(urls: musicURLs, active: isActive, muted: muted, uncovered: uncovered, clearSuspended: uncovered)
        }
    }
}


/// 实况照片的短视频：静音循环，首帧就绪后淡入；失败时保持静态图，不影响翻页和音乐。
struct DYLiveClipView: View {
    let clip: DYLiveClipStore.Clip
    @StateObject private var model = DYLiveClipModel()

    var body: some View {
        DYLiveClipLayer(player: model.player, onReady: { model.firstFrame() })
            .opacity(model.ready ? 1 : 0)
            .animation(.easeIn(duration: 0.2), value: model.ready)
            .allowsHitTesting(false)
            .onAppear { model.start(clip) }
            .onDisappear { model.stop() }
            .accessibilityIdentifier("douyin.gallery.live")
    }
}

/// 本地有就直接播；正在下就等它一小会儿；都没有才在线播，在线地址不行换备用。
@MainActor
final class DYLiveClipModel: ObservableObject {
    let player = AVQueuePlayer()
    @Published private(set) var ready = false
    private var looper: AVPlayerLooper?
    private var looperObs: NSKeyValueObservation?
    private var waitTask: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var clip: DYLiveClipStore.Clip?
    private var remotes: [URL] = []
    private var playingLocal = false
    private var startedAt: CFAbsoluteTime = 0

    /// 已经在下的那一段多半马上就好，先等这么久再改在线播
    private static let grace = Duration.seconds(1)

    func start(_ clip: DYLiveClipStore.Clip) {
        self.clip = clip
        remotes = clip.urls
        startedAt = CFAbsoluteTimeGetCurrent()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        let store = DYLiveClipStore.shared
        if let file = store.local(clip) { play(file, local: true); return }
        guard store.isLoading(clip) else {
            store.unqueue(clip)
            playRemote()
            return
        }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.grace)
            guard !Task.isCancelled, let self, self.looper == nil else { return }
            self.playRemote()
        }
        waitTask = Task { [weak self] in
            let file = await store.pending(clip)
            timeout.cancel()
            guard !Task.isCancelled, let self, !self.ready else { return }   // 在线那份已经出画面就不换，免得闪一下
            if let file { self.play(file, local: true) } else if self.looper == nil { self.playRemote() }
        }
        self.timeout = timeout
    }

    private func playRemote() {
        guard !remotes.isEmpty else { return }
        play(remotes.removeFirst(), local: false)
    }

    private func play(_ url: URL, local: Bool) {
        dropLoop()
        playingLocal = local
        // 本地文件不用攒缓冲
        player.automaticallyWaitsToMinimizeStalling = !local
        let item = AVPlayerItem(asset: local ? AVURLAsset(url: url) : DYMedia.asset(url))
        let loop = AVPlayerLooper(player: player, templateItem: item)
        looper = loop
        looperObs = loop.observe(\.status, options: [.initial, .new]) { [weak self] loop, _ in
            guard loop.status == .failed else { return }
            Task { @MainActor [weak self] in
                guard let self, self.looper === loop else { return }
                self.failed()
            }
        }
        player.play()
    }

    private func failed() {
        DYLiveModel.log("DDLIVECLIP 播放失败 local=\(playingLocal) left=\(remotes.count)")
        if playingLocal, let clip { DYLiveClipStore.shared.discard(clip) }
        dropLoop()
        playRemote()
    }

    func firstFrame() {
        guard !ready, looper != nil, let clip else { return }
        ready = true
        DYLiveModel.log("DDLIVECLIP 起播 src=\(playingLocal ? "local" : "stream") ms=\(Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000))")
        // 这次是在线播的：Wi-Fi 下补存一份，翻回来直接播
        if !playingLocal, !DYNetPath.shared.cellular { DYLiveClipStore.shared.prefetch([clip]) }
    }

    func stop() {
        waitTask?.cancel(); waitTask = nil
        timeout?.cancel(); timeout = nil
        dropLoop()
        clip = nil
        remotes = []
        ready = false
    }

    private func dropLoop() {
        looperObs = nil
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
    }
}

private struct DYLiveClipLayer: UIViewRepresentable {
    let player: AVPlayer
    let onReady: () -> Void

    func makeUIView(context: Context) -> DYLiveClipUIView {
        let v = DYLiveClipUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        v.onReady = onReady
        return v
    }

    func updateUIView(_ uiView: DYLiveClipUIView, context: Context) {}
}

private final class DYLiveClipUIView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    var onReady: (() -> Void)?
    private var readyObs: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        readyObs = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { self?.onReady?() }
        }
    }

    required init?(coder: NSCoder) { fatalError() }
}
