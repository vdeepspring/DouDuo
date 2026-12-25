// 直播的数据、播放、预加载和换线路（原来在 DouyinLiveRoom.swift 里）
import SwiftUI
import UIKit
import Combine
import AVFoundation

@MainActor
final class DYLiveModel: ObservableObject {
    @Published var rooms: [DYLiveRoom] = []
    @Published var currentID: String?
    @Published var error: String?
    @Published var playbackError: String?
    @Published var loading = false
    private(set) var fetchedAt = Date.distantPast
    @Published var ready = false
    /// 当前这一路解码出的画面尺寸。只在尺寸变化时更新，用来重新判断横屏分屏。
    @Published var playbackVideoSize: CGSize = .zero
    @Published var zone: DYLiveZone?
    /// 关注的主播里正在开播的（网页版直播首页顶上那排头像，复用同一个接口）
    @Published var followLive: [DYLiveRoom] = []
    /// 最近一次关注列表的分类。空数组本身不能当成未登录。
    @Published var followLiveKind: DYFollowLiveKind?
    private var followLiveFetchedAt = Date.distantPast
    private var loadedFollowSession = -1
    @Published var clean = false
    /// 「铺满」：开着时画面和屏幕同方向就裁剪铺满（横对横、竖对竖），关掉一律完整显示。
    /// 默认开（跟以前竖屏直播在竖屏上默认铺满一致）；记住偏好，预览、进房、换直播间都沿用
    @Published var fillScreen: Bool = DYVideoFit.storedFillWidth(in: .standard) {
        didSet { if DYVideoFit.storedFillWidth(in: .standard) != fillScreen { DYVideoFit.setFillWidth(fillScreen, in: .standard) } }
    }
    @Published var entered = false
    /// 手动选的清晰度（nil = 自动，用抖音给的默认）；全局记住，换直播间也沿用
    @Published var quality: String? = UserDefaults.standard.string(forKey: "douyin_live_quality_v1")
    /// 这个直播间有的清晰度，高到低
    var qualityOptions: [String] {
        let have = Set((roomRef?.liveStreams ?? []).map(\.quality))
        return ["ORIGION", "FULL_HD1", "HD1", "SD1", "SD2"].filter(have.contains)
    }
    static func qualityName(_ q: String) -> String {
        ["ORIGION": "原画", "FULL_HD1": "蓝光", "HD1": "超清", "SD1": "高清", "SD2": "标清"][q] ?? q
    }
    /// 卡顿降档用：数字越小码率越低。未知档位按最低处理。
    static func qualityRank(_ q: String?) -> Int {
        let order = ["ORIGION", "FULL_HD1", "HD1", "SD1", "SD2"]
        guard let q, let i = order.firstIndex(of: q) else { return 0 }
        return order.count - i
    }
    func setQuality(_ q: String?) {
        quality = q
        UserDefaults.standard.set(q, forKey: "douyin_live_quality_v1")
        retry()
    }
    @Published var muted: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["DOUDUO_TEST_MUTE"] == "1"
        #else
        false
        #endif
    }() {
        didSet {
            vlc.outputMuted = muted
            if !muted, sessionReleased {
                if activatePlaybackSession() {
                    vlc.reopenAudioOutput()
                    sessionReleased = false
                }
            } else {
                vlc.mediaPlayer.audio?.isMuted = muted
            }
        }
    }
    /// 当前这一路。切到预加载好的下一间时会换成那一路（见「预加载下一间」），所以不是常量。
    @Published private(set) var vlc = VLCPlayerController()
    /// 当前这一路自己的画面视图：界面只负责把它挂上去，换台时连视图一起换，已经在出画的画面不用重连
    private(set) var videoView = VLCPlayerUIView()
    private var requestGeneration = UUID()
    private var loadedRoom: String?
    private var roomRef: DYLiveRoom?
    private var sources: [DYLiveStream] = []
    private var retryTask: Task<Void, Never>?
    // 弱网自适应：每秒看一次时钟走没走；线路首包探测结果用来卡顿时挑最快的
    private var stallTask: Task<Void, Never>?
    private var lastStreamTime: Double = 0
    private var stallTicks = 0
    private var lastStallActionAt: Double = 0
    private var probeResults: [URL: Double] = [:]
    /// 首包探测本身也吃流量。20 秒内的结果复用，切线路时不再重复打 4 个 1KB 请求。
    private var lastProbeAt: Double = 0
    private var startedAt = ProcessInfo.processInfo.systemUptime
    private var streamGeneration = UUID()
    private let lifecycleID = UUID()
    private var visible = false { didSet { syncScreenAwake() } }
    /// 前后台过渡已经开始。重复回调不能再改策略，也不能再重连一次。
    private var suspended = false { didSet { syncScreenAwake() } }
    /// 后台声音关闭时，这次进后台已经停掉媒体。回前台必须重开，不能复用。
    private var stoppedForBackground = false
    /// 这次离开前台的墙钟时间。不用会在睡眠中停住的 systemUptime。
    private var suspendedAt: Date?
    /// 系统打断了音频。恢复时不能把打断前的缓冲接着播。
    private var audioInterrupted = false
    /// 音频会话被交还过。视频可能还在，但 VLC 的音频输出已经拆掉。
    private var sessionReleased = false
    private var interruptionObserver: NSObjectProtocol?
    /// 进入后台时输入模块已读字节。demux 计数会消化旧缓冲，不能当作新数据。
    private var inputReadAtBackground: Int64 = 0
    private var visit = DYLiveVisit()
    private var savedFeed: SavedLiveFeed?
    var isFollowedVisit: Bool { visit.followed }

    private struct SavedLiveFeed {
        var rooms: [DYLiveRoom]
        var currentID: String?
        var zone: DYLiveZone?
        var error: String?
        var fetchedAt: Date
    }

    func activate() {
        visible = true
        if interruptionObserver == nil {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                queue: .main
            ) { [weak self] note in
                Task { @MainActor in
                    self?.handleAudioInterruption(note)
                }
            }
        }
        DDPlayback.shared.register(lifecycleID, stop: { [weak self] in self?.suspendForBackground() }, start: { [weak self] in
            self?.resumeFromBackground()
        }, retainsAudioSession: { [weak self] in
            self?.wantsBackgroundAudioSession ?? false
        })
        play(roomRef)
    }
    func deactivate() {
        visible = false
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        DDPlayback.shared.unregister(lifecycleID)
        stop()
    }

    /// 写日志不占主线程：时间戳在调用处取，落盘在后台串行队列（滑动起播那一帧不能做磁盘 IO）
    nonisolated static func log(_ s: String) {
        let now = Date()
        DDLogWriter.queue.async {
            let line = DDLogWriter.formatter.string(from: now) + " " + s + "\n"
            DDLogWriter.append(line)
        }
    }

    init() {
        bind(vlc)
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let v = DYVideoFit.storedFillWidth(in: .standard)
                if self.fillScreen != v { self.fillScreen = v }
            }
        }
        // 低电量模式 / 发热状态变了：马上按新方式重新安排下一间（两路同时播 ↔ 只截一帧）
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateWarmNext() }
            }
        }
    }

    /// 回调只认当前这一路：换台后旧的那一路还要 0.6 秒才停，它的就绪 / 出错不能算到新的这一间头上
    private func bind(_ c: VLCPlayerController) {
        c.onProgress = { [weak self, weak c] time in
            guard let self, let c, c === self.vlc else { return }
            if self.suspended {
                self.reapplyBackgroundMuteIfNeeded()
            } else if self.vlc.mediaPlayer.audio?.isMuted != DYLivePlaybackGate.foregroundOutputMuted(userMuted: self.muted) {
                self.vlc.mediaPlayer.audio?.isMuted = DYLivePlaybackGate.foregroundOutputMuted(userMuted: self.muted)
            }
            guard !self.ready, self.loadedRoom != nil, time > 0,
                  self.liveCanProgress,
                  // 语音直播没有画面，等画面会一直转圈、反复换线路
                  self.vlc.mediaPlayer.hasVideoOut || self.roomRef?.isAudioOnly == true else { return }
            self.ready = true
            self.retryTask?.cancel()
            Self.log("DDLIVE_READY room=\(self.loadedRoom ?? "-") elapsed=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - self.startedAt)) videoOut=true")
            // 这一间出画了再预加载下一间，不跟它抢起播带宽
            self.updateWarmNext()
        }
        c.onVideoSize = { [weak self, weak c] size in
            guard let self, let c, c === self.vlc, self.loadedRoom != nil, self.playbackVideoSize != size else { return }
            self.playbackVideoSize = size
        }
        c.onError = { [weak self, weak c] in
            guard let self, let c, c === self.vlc, self.loadedRoom != nil, self.liveCanProgress else { return }
            self.tryNextSource(reason: "decoder/network error", generation: self.streamGeneration)
        }
        c.onEnd = { [weak self, weak c] in
            guard let self, let c, c === self.vlc, self.loadedRoom != nil, self.liveCanProgress else { return }
            self.playbackError = "直播已结束或连接中断，可重试或上滑换台"
            self.ready = false
        }
    }

    private func unbind(_ c: VLCPlayerController) {
        c.onProgress = nil; c.onVideoSize = nil; c.onError = nil; c.onEnd = nil; c.onMediaAssigned = nil
    }

    func load(_ bridge: DouyinBridge, reset: Bool = false) async {
        guard visit.acceptsRecommendation else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_LIVEMOCK"] == "1" {
            guard reset || rooms.isEmpty else { return }
            let seeded = DYLiveRoom.debugFeed()
            rooms = seeded
            currentID = seeded.first?.id
            error = nil
            fetchedAt = .distantFuture
            visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
            return
        }
        #endif
        guard !loading else { return }
        let generation = requestGeneration, requestedZone = zone
        let start = ProcessInfo.processInfo.systemUptime
        loading = true
        defer { if requestGeneration == generation { loading = false } }
        do {
            let r = try await bridge.fetchLive(reset: reset, zone: requestedZone)
            guard requestGeneration == generation, zone == requestedZone else { return }
            if reset { rooms = [] }
            var seen = Set(rooms.map(\.id))
            rooms.append(contentsOf: r.filter { seen.insert($0.id).inserted })
            if !rooms.contains(where: { $0.id == currentID }) { noteVisibleRoom(rooms.first?.id) }
            fetchedAt = Date()
            error = rooms.isEmpty ? (zone == nil ? "暂时没有直播" : "这个分类暂时没有直播") : nil
            visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
            Self.log("DDLIVE_FEED count=\(r.count) elapsed=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start))")
        } catch {
            guard requestGeneration == generation else { return }
            if rooms.isEmpty { self.error = error.localizedDescription }
        }
    }

    func play(_ room: DYLiveRoom?) {
        guard var room else { return }
        // 列表里同一间可能还是 H.265 的旧数据（重新拉列表、从推荐卡片进来）：用换好的 H.264 版本
        if !room.hasFLV, let upgraded = h264.upgraded(room.id, now: Date()) { room = upgraded }
        roomRef = room
        let restart = loadedRoom != room.id || DYLivePlaybackGate.shouldRestartSameRoom(
            state: playbackState(), ready: ready, hasMedia: vlc.mediaPlayer.media != nil)
        let applicationActive = UIApplication.shared.applicationState == .active
        if DYLivePlaybackGate.acceptsRoomChange(playbackRegisteredActive: DDPlayback.shared.appIsActive, applicationActive: applicationActive, visible: visible), restart {
            suspended = false
            suspendedAt = nil
            audioInterrupted = false
        }
        guard DYLivePlaybackGate.acceptsRoomChange(playbackRegisteredActive: DDPlayback.shared.appIsActive, applicationActive: applicationActive, visible: visible), !suspended else {
            if loadedRoom != room.id {
                ready = false
                playbackError = nil
            }
            return
        }
        guard restart else { return }
        // 下一间已经预加载好：直接接过那一路（画面已经在出），跟刷视频一样一划就有
        if warm?.roomID == room.id, adoptWarm(room) { return }
        // 只有 H.265 线路：先问进房接口要 H.264 FLV（约 0.3 秒），比直接起 H.265 HLS（4–7 秒）快得多
        switch h264.next(room.id, wanted: needsH264(room), now: Date()) {
        case .play: break
        case .request:
            requestH264(room)
            holdForH264(room)
            return
        case .wait:
            holdForH264(room)
            return
        }
        holdingH264 = nil
        loadedRoom = room.id
        sources = orderedSources(room)
        startCurrentSource()
    }

    /// 选了清晰度就把它排最前，起不来才退回其他档。全局清晰度跨直播间保留。
    private func orderedSources(_ room: DYLiveRoom) -> [DYLiveStream] {
        let all = room.liveStreams
        guard let q = quality, all.contains(where: { $0.quality == q }) else { return all }
        return all.filter { $0.quality == q } + all.filter { $0.quality != q }
    }

    // MARK: 预加载下一间（同推荐流里的 DYFeedLiveWarm）

    /// 官方直播划过去几乎零延迟：下一间早就连上、解码好了。这里也一样——当前这间出画后，
    /// 用第二个播放器把下一间静音（音量 0）播在窗口最底层看不见的地方；划过去时把那一路连同画面视图一起接过来。
    /// 以前只有一个播放器，每划一次都要停掉重连（H.264 FLV 也要 0.4–1.8 秒）。
    private struct WarmSlot {
        let roomID: String
        let source: DYLiveStream
        let controller: VLCPlayerController
        let view: VLCPlayerUIView
        let startedAt: CFTimeInterval
        /// preview 模式：只播到第一帧截图就停，不留着给划过去接手
        let preview: Bool
    }
    private var warm: WarmSlot?
    private var warmKeeper: Task<Void, Never>?
    private var warmCap: Task<Void, Never>?
    /// 现在用哪种预加载（见 DYLivePreloadPolicy）：低电量 / 用流量 / 发热时只截一帧，其余两路同时播
    var preloadMode: DYLivePreloadMode {
        #if DEBUG
        if let m = ProcessInfo.processInfo.environment["DOUDUO_LIVE_PRELOAD"].flatMap(DYLivePreloadMode.init(rawValue:)) { return m }
        #endif
        return DYLivePreloadPolicy.mode(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                        cellular: DYNetPath.shared.cellular,
                                        thermal: ProcessInfo.processInfo.thermalState.rawValue)
    }

    /// preview 模式截到的各间画面：划过去（以及划的过程中）先显示它，出画后由真画面盖过
    @Published private(set) var previewFrames: [String: UIImage] = [:]
    private var previewAt: [String: Date] = [:]

    func previewFrame(for id: String) -> UIImage? {
        guard let at = previewAt[id], Date().timeIntervalSince(at) < DYLivePreloadPolicy.previewShowSeconds else { return nil }
        return previewFrames[id]
    }

    private func previewFresh(_ id: String) -> Bool {
        previewAt[id].map { Date().timeIntervalSince($0) < DYLivePreloadPolicy.previewFreshSeconds } ?? false
    }

    /// 省流量用流量时、VLC 停播积压、线程吃紧时都不预加载（同推荐流）
    private var warmAllowed: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["DOUDUO_LIVE_NOWARM"] == "1" { return false }
        #endif
        return !DYStream.saving && VLCPlayerCensus.releaseBacklog < 2 && !DYThreadGuard.pressured
    }

    /// 下一间（往上滑看到的那间）。还在等进房接口换 H.264 的先不预加载，换好后 warmNeighbors 会再叫一次。
    private func warmTarget() -> (DYLiveRoom, DYLiveStream)? {
        guard visible, !suspended, ready, warmAllowed,
              UIApplication.shared.applicationState == .active,
              let id = currentID, loadedRoom == id,
              let i = rooms.firstIndex(where: { $0.id == id }), rooms.indices.contains(i + 1) else { return nil }
        var next = rooms[i + 1]
        if !next.hasFLV, let up = h264.upgraded(next.id, now: Date()) { next = up }
        if needsH264(next) { return nil }
        guard let source = orderedSources(next).first else { return nil }
        return (next, source)
    }

    func updateWarmNext() {
        guard let (room, source) = warmTarget() else {
            // 当前这间还在起播时别丢掉已经预加载好的（可能马上就划过去）；其余情况才放掉
            if !ready || !visible || suspended { return }
            releaseWarm(reason: "no-target")
            return
        }
        let mode = preloadMode
        if let w = warm, w.roomID == room.id, w.preview == (mode == .preview) { return }
        if mode == .preview, previewFresh(room.id) {
            if warm != nil { releaseWarm(reason: "preview-fresh") }
            return
        }
        releaseWarm(reason: "switch")
        guard let window = Self.keyWindow else { return }
        let c = VLCPlayerController()
        c.outputMuted = false
        let v = VLCPlayerUIView(frame: window.bounds)
        v.controller = c
        v.fillWidth = fillScreen   // 跟当前这一路同一个铺满设置，接手时画面不跳
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 窗口最底层：被整个界面盖住看不见，但在视图树里、有尺寸，VLC 照常解码出画
        window.insertSubview(v, at: 0)
        c.boundSurface = v
        c.mediaPlayer.drawable = v
        c.play(url: source.url, headers: DYMedia.liveHeaders, cachingMs: source.cacheMS)
        c.mediaPlayer.audio?.volume = 0
        warm = WarmSlot(roomID: room.id, source: source, controller: c, view: v, startedAt: CACurrentMediaTime(),
                        preview: mode == .preview)
        Self.log("DDLIVEWARM2 start room=\(room.id.suffix(6)) q=\(source.quality) flv=\(source.isFLV) mode=\(mode.rawValue)")
        // 音量 0 而不是静音：静音会停掉音频输出，接过来时要重开、声音晚一截（同 DYFeedLiveWarm）。
        // 音频输出建好前设音量无效，前 3 秒每 30ms 盯一次
        warmKeeper?.cancel()
        warmKeeper = Task { @MainActor [weak c] in
            let t0 = CACurrentMediaTime()
            while !Task.isCancelled {
                guard let audio = c?.mediaPlayer.audio else { break }
                if audio.volume != 0 { audio.volume = 0 }
                if audio.isMuted { audio.isMuted = false }
                try? await Task.sleep(for: .milliseconds(CACurrentMediaTime() - t0 < 3 ? 30 : 200))
            }
        }
        warmCap?.cancel()
        let roomID = room.id
        if mode == .preview {
            warmCap = Task { @MainActor [weak self] in await self?.capturePreview(roomID: roomID, controller: c) }
        } else {
            warmCap = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(DYLivePreloadPolicy.fullMaxSeconds))
                guard !Task.isCancelled else { return }
                self?.releaseWarm(reason: "cap")
            }
        }
    }

    /// preview：等到第一帧，截一张就停（每间只播约 1 秒，不再持续下载、解码）。
    /// 停在这间久了画面会变旧，过一阵再叫一次 updateWarmNext，旧了就重截。
    private func capturePreview(roomID: String, controller c: VLCPlayerController) async {
        let t0 = CACurrentMediaTime()
        while !Task.isCancelled, warm?.controller === c, CACurrentMediaTime() - t0 < DYLivePreloadPolicy.previewProbeSeconds {
            if c.mediaPlayer.hasVideoOut, c.videoSize.width > 0, c.current > 0 { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled, warm?.controller === c else { return }
        guard c.mediaPlayer.hasVideoOut, c.videoSize.width > 0 else {
            releaseWarm(reason: "preview-timeout")
            return
        }
        let image = await Self.snapshot(c)
        guard warm?.controller === c else { return }
        let ms = Int((CACurrentMediaTime() - t0) * 1000)
        if let image {
            previewFrames[roomID] = image
            previewAt[roomID] = Date()
            // 只留最近几间
            while previewAt.count > 8, let oldest = previewAt.min(by: { $0.value < $1.value })?.key {
                previewAt[oldest] = nil
                previewFrames[oldest] = nil
            }
        }
        Self.log("DDLIVEWARM2 preview room=\(roomID.suffix(6)) ok=\(image != nil ? 1 : 0) after=\(ms)ms")
        releaseWarm(reason: image == nil ? "preview-miss" : "preview-done")
        guard image != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DYLivePreloadPolicy.previewFreshSeconds + 1))
            self?.updateWarmNext()
        }
    }

    /// 进房后留边的环境光
    let ambient = DYAmbientEngine()
    /// 当前画面的小图，只给环境光取色
    func ambientFrame() async -> CGImage? {
        guard ready, vlc.mediaPlayer.hasVideoOut, vlc.videoSize.width > 0 else { return nil }
        #if DEBUG
        let t0 = CACurrentMediaTime()
        defer { Self.log("DDLIVEAMBIENT shot=\(Int((CACurrentMediaTime() - t0) * 1000))ms") }
        #endif
        return await Self.snapshot(vlc, width: 96)?.cgImage
    }

    private static let snapshotQueue = DispatchQueue(label: "douduo.live.preview", qos: .userInitiated)

    /// 截当前画面。VLCKit 截不到图时会直接 @throw NSException（见 DYLiveAmbient），交给 DDTryObjC 接住当没截到。
    private static func snapshot(_ c: VLCPlayerController, width: Int32 = 720) async -> UIImage? {
        guard let mp = c.mediaPlayer else { return nil }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("dd-live-preview-\(UUID().uuidString).png").path
        return await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
            snapshotQueue.async {
                var reason: NSString?
                let ok = DDTryObjC({ mp.saveVideoSnapshot(at: path, withWidth: width, andHeight: 0) }, &reason)
                // 先整份读进内存再删文件（UIImage(contentsOfFile:) 是延迟读的）；解码也放在后台
                let image = ok ? (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap(UIImage.init(data:)).map { $0.preparingForDisplay() ?? $0 } : nil
                try? FileManager.default.removeItem(atPath: path)
                cont.resume(returning: image)
            }
        }
    }

    func releaseWarm(reason: String) {
        warmKeeper?.cancel(); warmKeeper = nil
        warmCap?.cancel(); warmCap = nil
        guard let w = warm else { return }
        warm = nil
        Self.log("DDLIVEWARM2 drop room=\(w.roomID.suffix(6)) reason=\(reason) after=\(Int((CACurrentMediaTime() - w.startedAt) * 1000))ms")
        DYFeedLiveWarm.dispose(DYFeedLiveWarm.Handle(roomID: w.roomID, controller: w.controller, view: w.view))
    }

    /// 划到预加载好的那间：接过那一路当当前播放器。那一路坏了（出错 / 已结束）返回 false，照常现连。
    private func adoptWarm(_ room: DYLiveRoom) -> Bool {
        guard let w = warm, w.roomID == room.id else { return false }
        warm = nil
        warmKeeper?.cancel(); warmKeeper = nil
        warmCap?.cancel(); warmCap = nil
        let state = w.controller.mediaPlayer.state
        let warmHasFrame = w.controller.mediaPlayer.hasVideoOut && w.controller.current > 0
        // preview 那一路本来马上就要停，还没出画就不接，照常现连（屏幕上先垫着截到的画面）
        guard state != .error, state != .ended, state != .stopped, !(w.preview && !warmHasFrame) else {
            Self.log("DDLIVEWARM2 drop room=\(w.roomID.suffix(6)) reason=broken state=\(state.rawValue)")
            DYFeedLiveWarm.dispose(DYFeedLiveWarm.Handle(roomID: w.roomID, controller: w.controller, view: w.view))
            return false
        }
        retryTask?.cancel()
        holdingH264 = nil
        // 旧的那一路：立刻无声，0.6 秒后再停、停完再留 10 秒才放（防主线程析构卡死，见 DYFeedLiveWarm）
        let old = vlc
        unbind(old)
        old.cancelInterruptionRebuild()
        DYFeedLiveWarm.stopLater(old)
        w.view.removeFromSuperview()
        vlc = w.controller
        videoView = w.view
        bind(vlc)
        loadedRoom = room.id
        sources = [w.source] + orderedSources(room).filter { $0.url != w.source.url }
        streamGeneration = UUID()
        startedAt = ProcessInfo.processInfo.systemUptime
        playbackError = nil
        playbackVideoSize = vlc.videoSize
        if activatePlaybackSession() { sessionReleased = false }
        let mute = DYLivePlaybackGate.foregroundOutputMuted(userMuted: muted)
        vlc.outputMuted = mute
        vlc.mediaPlayer.audio?.isMuted = mute
        vlc.mediaPlayer.audio?.volume = mute ? 0 : 100
        let hasFrame = vlc.mediaPlayer.hasVideoOut && vlc.current > 0
        ready = hasFrame
        if !hasFrame { armSourceTimeout(generation: streamGeneration, flv: w.source.isFLV) }
        // 接手的这一路也要有人盯着：不重新挂，中途卡死不会自动换线路
        stallTicks = 0
        lastStreamTime = 0
        armStallWatch(generation: streamGeneration)
        Self.log("DDLIVEPLAY room=\(room.id) protocol=\(w.source.isFLV ? "FLV" : "HLS") q=\(w.source.quality) warm=1 warmed=\(Int((CACurrentMediaTime() - w.startedAt) * 1000))ms frame=\(hasFrame)")
        if hasFrame { Self.log("DDLIVE_READY room=\(room.id) elapsed=0.000 videoOut=true warm=1") }
        return true
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    // MARK: H.265 → H.264（见 DYLiveH264Upgrade）

    private var h264 = DYLiveH264Upgrade<DYLiveRoom>()
    /// 正在等进房接口的那一间：期间不起任何线路
    private var holdingH264: String?

    private func needsH264(_ room: DYLiveRoom) -> Bool {
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["DOUDUO_LIVEMOCK"] == "1" || env["DOUDUO_LIVE_HLS"] == "1" { return false }
        #endif
        return DYLiveH264Upgrade<DYLiveRoom>.wanted(hasFLV: room.hasFLV, hasHLS: !room.hls.isEmpty, webRid: room.webRid)
    }

    private func requestH264(_ room: DYLiveRoom) {
        let id = room.id, rid = room.webRid
        h264.begin(id)
        let start = ProcessInfo.processInfo.systemUptime
        Task { [weak self] in
            let streams = await DYLiveEnterClient.streams(webRid: rid)
            guard let self else { return }
            // 只认同一间、确实给了 H.264 FLV 的结果；其余照原线路播
            let merged = streams.flatMap { s -> DYLiveRoom? in
                guard s.id == id, !s.flv.isEmpty else { return nil }
                var r = room
                r.flv = s.flv
                r.hls = s.hls.isEmpty ? room.hls : s.hls
                r.def = s.def ?? room.def
                return r
            }
            self.h264.finish(id, room: merged, now: Date())
            Self.log("DDLIVE_H264 room=\(id) ok=\(merged != nil ? 1 : 0) elapsed=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start))")
            let wasHolding = self.holdingH264 == id
            if wasHolding { self.holdingH264 = nil }
            guard let merged else {
                // 换不到：照原来的 H.265 线路播
                if wasHolding, self.roomRef?.id == id { self.play(self.roomRef) }
                return
            }
            if let i = self.rooms.firstIndex(where: { $0.id == id }), !self.rooms[i].hasFLV { self.rooms[i] = merged }
            if self.roomRef?.id == id {
                // 还在等，或等超时先起了 HLS 但还没出画：换成 FLV。已经出画就不打断。
                if wasHolding || !self.ready {
                    self.loadedRoom = nil
                    self.play(merged)
                }
            } else {
                self.warmNeighbors()
            }
        }
    }

    /// 停掉上一间、先不起这一间，等进房接口；最多等 `waitLimit`，超时照原线路播。
    private func holdForH264(_ room: DYLiveRoom) {
        guard holdingH264 != room.id else { return }
        retryTask?.cancel()
        streamGeneration = UUID()
        loadedRoom = nil
        vlc.stop()
        ready = false
        playbackError = nil
        holdingH264 = room.id
        let id = room.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(DYLiveH264Upgrade<DYLiveRoom>.waitLimit))
            guard let self, self.holdingH264 == id, self.h264.giveUp(id) else { return }
            self.holdingH264 = nil
            Self.log("DDLIVE_H264 room=\(id) wait-timeout")
            if self.roomRef?.id == id { self.play(self.roomRef) }
        }
    }

    /// 滑到另一间时先撤掉上一间的就绪状态，避免旧画面被当成这一间已经播出。
    func noteVisibleRoom(_ id: String?) {
        guard id != currentID else { return }
        currentID = id
        if loadedRoom != id {
            ready = false
            playbackError = nil
        }
    }

    /// 人已经在前台时，清掉过期的后台锁，让超时和换源还能继续。
    private var liveCanProgress: Bool {
        let applicationActive = UIApplication.shared.applicationState == .active
        let allowed = DYLivePlaybackGate.acceptsRoomChange(
            playbackRegisteredActive: DDPlayback.shared.appIsActive,
            applicationActive: applicationActive,
            visible: visible)
        if allowed, applicationActive { suspended = false }
        return allowed && !suspended
    }

    private var backgroundSoundEnabled: Bool {
        UserDefaults.standard.bool(forKey: DYLiveBackgroundSound.storageKey)
    }

    /// 只有真正要播出直播声音时才占着播放会话。静音或被打断时不拿它保活。
    private var wantsBackgroundAudioSession: Bool {
        guard DDPlayback.shared.pauseReason == .background, !audioInterrupted else { return false }
        return DYLivePlaybackGate.retainsAudioSession(
            visible: visible,
            hasMedia: vlc.mediaPlayer.media != nil,
            userMuted: muted,
            backgroundSound: backgroundSoundEnabled,
            interrupted: audioInterrupted)
    }

    /// 直播间在前台出画时保持屏幕常亮
    private func syncScreenAwake() {
        DDScreenAwake.set(lifecycleID, awake: visible && !suspended)
    }

    private func suspendForBackground() {
        releaseWarm(reason: "background")
        let reason = DDPlayback.shared.pauseReason
        if reason == .inactive || !visible { return }
        if reason == .cover {
            guard !suspended else { return }
            suspended = true
            suspendedAt = Date()
            retryTask?.cancel()
            sessionReleased = true
            if loadedRoom != nil, vlc.mediaPlayer.media != nil { vlc.pause() }
            return
        }
        let first = !suspended
        if first {
            suspended = true
            suspendedAt = Date()
            retryTask?.cancel()
        }
        // 只有「后台直播声音」关闭、并且已经进了真正的 background，才停媒体。
        if DYLivePlaybackGate.stopsMediaOnBackground(backgroundSound: backgroundSoundEnabled) {
            guard loadedRoom != nil, !stoppedForBackground else {
                if loadedRoom == nil, first {
                    suspended = false
                    suspendedAt = nil
                }
                return
            }
            stoppedForBackground = true
            sessionReleased = true
            streamGeneration = UUID()
            vlc.stop()
            return
        }
        guard first else { return }
        captureBackgroundInput()
        let outputMuted = audioInterrupted || DYLivePlaybackGate.backgroundOutputMuted(
            userMuted: muted, backgroundSound: backgroundSoundEnabled)
        vlc.outputMuted = outputMuted
        vlc.mediaPlayer.audio?.isMuted = outputMuted
        if wantsBackgroundAudioSession {
            if activatePlaybackSession() { sessionReleased = false }
        } else {
            sessionReleased = true
        }
    }

    private func resumeFromBackground() {
        if DDPlayback.shared.coverHold { return }
        if stoppedForBackground {
            let action = DYLivePlaybackGate.silenceResume(
                visible: visible, hasRoom: roomRef != nil, coverHold: false, pending: true)
            stoppedForBackground = false
            suspended = false
            suspendedAt = nil
            audioInterrupted = false
            guard action == .reconnect else { return }
            let room = roomRef
            loadedRoom = nil
            play(room)
            return
        }
        let away = suspendedAt.map { Date().timeIntervalSince($0) }
        let age = vlc.lastAdvanceAge
        let inputAdvanced = inputAdvancedSinceBackground()
        let decision = DYLivePlaybackGate.recovery(
            suspended: suspended,
            visible: visible,
            sameRoom: loadedRoom != nil && loadedRoom == roomRef?.id,
            hasMedia: vlc.mediaPlayer.media != nil,
            state: playbackState(),
            backgroundDuration: away,
            lastAdvanceAge: age,
            inputAdvanced: inputAdvanced,
            interrupted: audioInterrupted)
        let interrupted = audioInterrupted
        let awayText = String(format: "%.0f", away ?? -1)
        let ageText = age.map { String(format: "%.1f", $0) } ?? "-"
        Self.log("DDLIVE_RESUME action=\(decision.action == .continueExisting ? "reuse" : decision.action == .reconnect ? "reconnect" : "ignore") reason=\(decision.reason) away=\(awayText) age=\(ageText) input=\(inputAdvanced ? 1 : 0) gen=\(streamGeneration.uuidString.prefix(4))")
        guard decision.action != .ignore else { return }
        audioInterrupted = false
        suspendedAt = nil
        suspended = false
        switch decision.action {
        case .ignore:
            break
        case .continueExisting:
            let reopen = sessionReleased
            _ = activatePlaybackSession()
            applyForegroundAudio(reopenTrack: reopen)
            let age = vlc.lastAdvanceAge ?? .infinity
            let pictureReady = DYLivePlaybackGate.canShowExistingPicture(state: playbackState(), hasVideoOut: vlc.mediaPlayer.hasVideoOut)
            if pictureReady || age <= DYLivePlaybackGate.continuityWindow {
                ready = true
                playbackError = nil
                retryTask?.cancel()
            }
            armResumeWatch()
        case .reconnect:
            if DYLivePlaybackGate.shouldRebuildPlayer(
                backgroundSound: backgroundSoundEnabled,
                interrupted: interrupted,
                action: decision.action,
                coverHold: DDPlayback.shared.coverHold,
                visible: visible,
                hasRoom: roomRef != nil) {
                ready = false
                retryTask?.cancel()
                vlc.onInterruptionPlayerReady = { [weak self] in
                    guard let self, self.visible, self.roomRef != nil, !DDPlayback.shared.coverHold else { return }
                    let room = self.roomRef
                    self.loadedRoom = nil
                    self.play(room)
                }
                vlc.onInterruptionRebuildFailed = { [weak self] in
                    guard let self, self.visible, self.roomRef != nil else { return }
                    self.ready = false
                    self.playbackError = "直播连接失败，请重试或上滑换台"
                }
                vlc.rebuildPlayerAfterInterruption()
                return
            }
            let room = roomRef
            loadedRoom = nil
            play(room)
        }
    }

    /// 回到前台时只恢复进房静音。会话被释放过且用户没静音时，重开音轨，不换媒体。
    private func applyForegroundAudio(reopenTrack: Bool) {
        let output = DYLivePlaybackGate.foregroundAudio(userMuted: muted, sessionReleased: reopenTrack)
        vlc.outputMuted = output.muted
        if output.reopenTrack {
            vlc.reopenAudioOutput()
            sessionReleased = false
        } else if sessionReleased {
            vlc.mediaPlayer.audio?.isMuted = true
        } else {
            vlc.mediaPlayer.audio?.isMuted = output.muted
            if !output.muted { vlc.mediaPlayer.audio?.volume = 100 }
        }
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard visible, loadedRoom != nil else { return }
            audioInterrupted = true
            sessionReleased = true
            // 系统已经拿走音频。只静音的话，VLC 仍可能把播放会话抢回来。
            vlc.pause()
            vlc.outputMuted = true
            vlc.mediaPlayer.audio?.isMuted = true
            DDAudioSessionGuard.allowDeactivate {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        case .ended:
            let applicationActive = UIApplication.shared.applicationState == .active
            guard audioInterrupted, DDPlayback.shared.appIsActive || applicationActive else { return }
            resumeFromBackground()
        default:
            break
        }
    }

    private func captureBackgroundInput() {
        inputReadAtBackground = Int64(vlc.mediaPlayer.media?.statistics.readBytes ?? 0)
    }

    /// 只看输入模块的 readBytes。demux 字节增加只表示在消化已经读入的缓冲。
    private func inputAdvancedSinceBackground() -> Bool {
        guard let media = vlc.mediaPlayer.media else { return false }
        return Int64(media.statistics.readBytes) > inputReadAtBackground
    }

    /// 音轨对象可能晚于进后台才出现。进度回调上把后台静音再写一次。
    private func reapplyBackgroundMuteIfNeeded() {
        guard suspended, DDPlayback.shared.pauseReason == .background else { return }
        let shouldMute = audioInterrupted || DYLivePlaybackGate.backgroundOutputMuted(
            userMuted: muted, backgroundSound: backgroundSoundEnabled)
        guard vlc.mediaPlayer.audio?.isMuted != shouldMute else { return }
        vlc.mediaPlayer.audio?.isMuted = shouldMute
    }

    private func playbackState() -> DYLivePlaybackGate.PlayerState {
        guard vlc.mediaPlayer.media != nil else { return .empty }
        switch vlc.mediaPlayer.state {
        case .opening, .esAdded: return .opening
        case .buffering: return .buffering
        case .playing: return .playing
        case .paused: return .paused
        case .stopped: return .stopped
        case .ended, .error: return .failed
        @unknown default: return .failed
        }
    }

    private func startCurrentSource() {
        retryTask?.cancel()
        streamGeneration = UUID()
        let generation = streamGeneration
        ready = false; playbackError = nil; playbackVideoSize = .zero
        guard let source = sources.first else {
            playbackError = "没有可用直播线路，请重试或换一个直播间"
            vlc.stop()
            return
        }
        startedAt = ProcessInfo.processInfo.systemUptime
        let sessionOK = activatePlaybackSession()
        if sessionOK { sessionReleased = false }
        vlc.outputMuted = DYLivePlaybackGate.foregroundOutputMuted(userMuted: muted)
        let flv = source.isFLV
        vlc.onMediaAssigned = { [weak self] in
            self?.armSourceTimeout(generation: generation, flv: flv)
        }
        vlc.replace(url: source.url, headers: DYMedia.liveHeaders, cachingMs: source.cacheMS)
        Self.log("DDLIVEPLAY room=\(loadedRoom ?? "-") protocol=\(source.isFLV ? "FLV" : "HLS") q=\(source.quality) cache=\(source.cacheMS) drawable=\(vlc.mediaPlayer.drawable != nil) session=\(sessionOK ? 1 : 0)")
        stallTicks = 0
        lastStreamTime = 0
        armStallWatch(generation: generation)
        probeSources(generation: generation)
    }

    @discardableResult
    private func activatePlaybackSession() -> Bool {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: DYLaunchMute.sessionOptions)
            try AVAudioSession.sharedInstance().setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func armSourceTimeout(generation: UUID, flv: Bool) {
        retryTask?.cancel()
        // 已经探到最快首包 >1s，说明这条网确实慢：起播预算放宽 2 秒。
        // 否则慢但能出的线路会被硬超时掐掉，再切下一条只会更抢带宽。
        let slowNetwork = (probeResults.values.min() ?? 0) > 1.0
        let budget = flv ? (slowNetwork ? 8 : 6) : (slowNetwork ? 12 : 10)
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(budget)) } catch { return }
            guard let self else { return }
            guard DYLivePlaybackGate.acceptEvent(currentGeneration: self.streamGeneration, eventGeneration: generation, ownerRoomID: self.loadedRoom, eventRoomID: self.loadedRoom),
                  !self.ready, self.liveCanProgress else { return }
            self.tryNextSource(reason: "startup timeout", generation: generation)
        }
    }

    /// 弱网看门狗：播放中时钟连续 3 秒不走（缓冲见底），就按探测结果切最快的低档线路。
    /// 上面那套起播超时只管开头，这里管播放中途；只认仍在播放的当前路。
    private func armStallWatch(generation: UUID) {
        stallTask?.cancel()
        stallTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                self.checkStall(generation: generation)
            }
        }
    }

    private func checkStall(generation: UUID) {
        guard generation == streamGeneration, ready, liveCanProgress else {
            stallTicks = 0
            return
        }
        // 补一个原来看不见的死法：卡在 buffering 时 state 不是 playing，
        // 上面的时钟检测直接返回，播放器能一直转圈。时钟 6 秒不前进就按卡顿处理。
        if vlc.mediaPlayer.state == .buffering,
           let age = vlc.lastAdvanceAge, age > 6 {
            stallTicks = 0
            handleStall()
            return
        }
        guard vlc.mediaPlayer.state == .playing else {
            stallTicks = 0
            return
        }
        let t = Double(vlc.mediaPlayer.time.intValue) / 1000.0
        guard t > 0 else { return }   // 个别流不报时间，不能拿它判活
        if lastStreamTime > 0, t - lastStreamTime < 0.25 {
            stallTicks += 1
            Self.log("DDSTALL tick=\(stallTicks) t=\(String(format: "%.1f", t)) q=\(sources.first?.quality ?? "-")")
            if stallTicks >= 3 {
                stallTicks = 0
                handleStall()
            }
        } else {
            stallTicks = 0
        }
        lastStreamTime = t
    }

    /// 卡顿时换线路：优先同档或更低档里首包最快的；15 秒冷却，防止来回抖。
    private func handleStall() {
        guard liveCanProgress, sources.count > 1 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastStallActionAt > 15 else { return }
        lastStallActionAt = now
        let currentRank = Self.qualityRank(sources.first?.quality)
        var candidates = Array(sources.dropFirst()).filter { Self.qualityRank($0.quality) <= currentRank }
        if candidates.isEmpty { candidates = Array(sources.dropFirst()) }
        candidates.sort { a, b in
            let pa = probeResults[a.url] ?? 9
            let pb = probeResults[b.url] ?? 9
            // 首包时间只差 0.2s 内，优先 FLV：HLS 还得再拉一次分片才出画。
            if abs(pa - pb) <= 0.2, a.isFLV != b.isFLV { return a.isFLV }
            return pa < pb
        }
        guard let pick = candidates.first else { return }
        sources.removeAll { $0 == pick }
        sources.insert(pick, at: 0)
        Self.log("DDSTALL → switch q=\(pick.quality) flv=\(pick.isFLV) probe=\(String(format: "%.2f", probeResults[pick.url] ?? -1))s")
        startCurrentSource()
    }

    /// 后台量各线路首包耗时：只读 1KB 就取消，不改变起播顺序；卡顿时才知道哪条更快。
    private func probeSources(generation: UUID) {
        let candidates = Array(sources.prefix(4))
        guard !candidates.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 20 秒内的探测结果还有效，别在弱网里反复用探测请求跟正片抢带宽。
        guard now - lastProbeAt > 20 || probeResults.count < 2 else { return }
        lastProbeAt = now
        for source in candidates {
            var req = URLRequest(url: source.url, timeoutInterval: 2.5)
            for (k, v) in DYMedia.liveHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            let start = ProcessInfo.processInfo.systemUptime
            let task = Self.warmSession.dataTask(with: req) { [weak self] data, resp, _ in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard (code == 200 || code == 206), let data, !data.isEmpty else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, generation == self.streamGeneration else { return }
                        self.probeResults[source.url] = elapsed
                        Self.log("DDPROBE q=\(source.quality) flv=\(source.isFLV) \(String(format: "%.2f", elapsed))s")
                    }
                }
            }
            task.resume()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { task.cancel() }
        }
    }

    /// 沿用当前会话之后，时钟停住才整段重连。这只发现卡死，不证明还在直播前沿。
    private func armResumeWatch() {
        retryTask?.cancel()
        let generation = streamGeneration
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self else { return }
            guard DYLivePlaybackGate.acceptEvent(currentGeneration: self.streamGeneration, eventGeneration: generation, ownerRoomID: self.loadedRoom, eventRoomID: self.loadedRoom),
                  self.liveCanProgress else { return }
            let age = self.vlc.lastAdvanceAge ?? .infinity
            if age <= DYLivePlaybackGate.continuityWindow { return }
            self.loadedRoom = nil
            self.play(self.roomRef)
        }
    }

    private func tryNextSource(reason: String, generation: UUID) {
        guard DYLivePlaybackGate.acceptEvent(currentGeneration: streamGeneration, eventGeneration: generation, ownerRoomID: loadedRoom, eventRoomID: loadedRoom),
              liveCanProgress else { return }
        retryTask?.cancel()
        Self.log("DDLIVE_FALLBACK reason=\(reason) remaining=\(sources.count)")
        if !sources.isEmpty { sources.removeFirst() }
        guard !sources.isEmpty else {
            playbackError = "直播连接失败，请重试或上滑换台"; ready = false; vlc.stop(); return
        }
        startCurrentSource()
    }

    func retry() {
        guard let room = roomRef else { return }
        loadedRoom = nil; play(room)
    }
    func enterRoom() {
        entered = true; clean = false
        Self.log("DDLIVE_ENTER room=\(currentID ?? "-") reused=true")
    }
    func leaveRoom() {
        // 退出直播间就把方向锁收回竖屏：横屏是直播间的局部状态，不能跟到推荐页。
        // 没锁过横屏就别动：内屏横着拿时系统不让转，会莫名弹一句「把手机竖过来就能竖屏看」
        if DYLiveOrientation.shared.landscape { DYLiveOrientation.shared.exit() }
        guard visit.followed, let saved = savedFeed else {
            entered = false; clean = false
            Self.log("DDLIVE_LEAVE room=\(currentID ?? "-") reused=true")
            return
        }
        visit.leave()
        savedFeed = nil
        requestGeneration = UUID()
        loading = false
        stop()
        rooms = saved.rooms
        currentID = visit.currentID
        if currentID == nil || !rooms.contains(where: { $0.id == currentID }) { currentID = rooms.first?.id }
        zone = saved.zone
        error = saved.error
        fetchedAt = saved.fetchedAt
        entered = false
        clean = false
        playbackError = nil
        visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
        Self.log("DDLIVE_LEAVE followed=1 restored=\(rooms.count)")
        play(rooms.first { $0.id == currentID })
    }
    func stop() {
        suspended = false
        suspendedAt = nil
        stoppedForBackground = false
        audioInterrupted = false
        sessionReleased = false
        retryTask?.cancel(); stallTask?.cancel(); streamGeneration = UUID()
        probeResults.removeAll(); lastProbeAt = 0; stallTicks = 0; lastStreamTime = 0; lastStallActionAt = 0
        holdingH264 = nil
        releaseWarm(reason: "stop")
        vlc.cancelInterruptionRebuild()
        loadedRoom = nil; vlc.stop(); ready = false
    }
    func reset() {
        requestGeneration = UUID(); loading = false
        stop(); rooms = []; currentID = nil; error = nil; playbackError = nil
        entered = false; clean = false
        visit.clear(); savedFeed = nil
    }
    func select(_ z: DYLiveZone?, _ bridge: DouyinBridge) {
        guard z != zone || rooms.isEmpty else { return }
        zone = z; reset()
        Task { await load(bridge, reset: true) }
    }
    func open(_ room: DYLiveRoom) {
        if !visit.followed {
            savedFeed = SavedLiveFeed(rooms: rooms, currentID: currentID, zone: zone, error: error, fetchedAt: fetchedAt)
            visit.replaceFeed(ids: rooms.map(\.id), currentID: currentID, zoneID: zone?.id)
        }
        visit.open(room.id)
        requestGeneration = UUID()
        loading = false
        stop()
        playbackError = nil
        error = nil
        rooms = [room]
        currentID = room.id
        entered = true
        clean = false
        fetchedAt = Date()
        if let h = DYFeedLiveWarm.shared.takeEntering(room.id) {
            warm = WarmSlot(roomID: room.id, source: h.source, controller: h.controller, view: h.view,
                            startedAt: CACurrentMediaTime(), preview: false)
            Self.log("DDLIVE_ENTER handoff room=\(room.id.suffix(6))")
        }
        play(room)
    }

    /// 提前暖一下下一两间（和上一间）的直播线路：触发 DNS 解析、CDN 回源和边缘缓存。
    /// 只读前 1KB 就取消，不占带宽；VLC 自己的连接不能复用，收益在 DNS 与 CDN 首包。
    private var warmed = Set<URL>()
    func warmNeighbors() {
        guard let id = currentID, let i = rooms.firstIndex(where: { $0.id == id }) else { return }
        let ids = [i + 1, i + 2, i - 1].filter { rooms.indices.contains($0) }
        // 相邻几间提前换好 H.264 FLV：滑过去时不用再等进房接口
        let now = Date()
        for idx in [i] + ids where h264.next(rooms[idx].id, wanted: needsH264(rooms[idx]), now: now) == .request {
            requestH264(rooms[idx])
        }
        for idx in ids {
            guard let source = rooms[idx].liveStreams.first, warmed.insert(source.url).inserted else { continue }
            if warmed.count > 40 { warmed.removeAll() }
            var req = URLRequest(url: source.url, timeoutInterval: 6)
            for (k, v) in DYMedia.liveHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            let start = ProcessInfo.processInfo.systemUptime
            let task = Self.warmSession.dataTask(with: req) { data, resp, _ in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                Self.log("DDLIVE_WARM idx=\(idx) proto=\(source.isFLV ? "FLV" : "HLS") code=\(code) bytes=\(data?.count ?? 0) elapsed=\(String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start))")
            }
            task.resume()
            // FLV 是无尽流：拿到首包就够，最多 3 秒后取消，别一直占着 CDN 连接。
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { task.cancel() }
        }
        updateWarmNext()
    }
    private static let warmSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 6
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    func invalidateFollowLive() {
        followLive = []
        followLiveKind = nil
        followLiveFetchedAt = .distantPast
        loadedFollowSession = -1
    }

    /// 关注列表按账号代际隔离。同一账号 2 分钟内不重复请求；换账号立刻丢掉上一份。
    /// `refresh` 只在用户点重试时绕过这两分钟，仍走原来的关注列表请求。
    func loadFollowLive(_ bridge: DouyinBridge, refresh: Bool = false) async {
        let session = bridge.followSession
        let sessionChanged = session != loadedFollowSession
        guard refresh || sessionChanged || Date().timeIntervalSince(followLiveFetchedAt) > 120 else { return }
        if sessionChanged {
            followLive = []
            followLiveKind = nil
        } else if refresh, followLive.isEmpty {
            // 点了重试先换回「正在查看」，不然字和按钮都不变，像没点上
            followLiveKind = nil
        }
        followLiveFetchedAt = Date()
        loadedFollowSession = session
        let result = await bridge.followLiveResult(ignoreCache: refresh)
        guard session == bridge.followSession else { return }
        followLiveKind = result.kind
        switch result.kind {
        case .rooms:
            followLive = result.items
        case .nobodyLive, .filtered:
            followLive = []
        case .notLoggedIn, .requestFailed, .decodeFailed, .unexpectedShape:
            break
        }
    }

    /// 一级分类「精选」：不论之前是关注列表还是游戏专区，都回到推荐直播流
    func backToFeatured(_ bridge: DouyinBridge) {
        zone = nil; reset()
        Task { await load(bridge, reset: true) }
    }
}
