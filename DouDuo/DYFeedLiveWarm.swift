import SwiftUI
import UIKit

/// 推荐里下一条是直播时，提前把直播流连上（静音、画在主窗口最底层看不见的地方）。
/// 划到直播那一页时直接把这个已经在出画面的视图搬过去，不用重新连接——跟刷视频一样一划就有画面。
/// 实测之前每次划到直播要等 0.36–1.0 秒（中位 0.44 秒）才出画。
@MainActor
final class DYFeedLiveWarm {
    static let shared = DYFeedLiveWarm()

    /// 退到后台就把预热的那一路停掉（后台没人看，别白下数据；回前台按当前条重新判断）
    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                DYFeedLiveWarm.shared.release(reason: "background")
            }
        }
    }

    struct Handle {
        let roomID: String
        let controller: VLCPlayerController
        let view: VLCPlayerUIView
    }

    private var warm: Handle?
    private var startedAt: CFTimeInterval = 0

    struct EnterHandoff {
        let roomID: String
        let source: DYLiveStream
        let controller: VLCPlayerController
        let view: VLCPlayerUIView
    }
    private var entering: EnterHandoff?
    func handOff(_ h: EnterHandoff) {
        if let old = entering { Self.dispose(Handle(roomID: old.roomID, controller: old.controller, view: old.view)) }
        entering = h
        DYLiveModel.log("DDFEEDLIVE handoff room=\(h.roomID.suffix(6)) q=\(h.source.quality)")
        let c = h.controller
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, let e = self.entering, e.controller === c else { return }
            self.entering = nil
            Self.dispose(Handle(roomID: e.roomID, controller: e.controller, view: e.view))
        }
    }
    func takeEntering(_ roomID: String) -> EnterHandoff? {
        guard let e = entering else { return nil }
        entering = nil
        guard e.roomID == roomID else {
            Self.dispose(Handle(roomID: e.roomID, controller: e.controller, view: e.view))
            return nil
        }
        return e
    }
    private var cap: Task<Void, Never>?
    /// 预热期间一直按住音量 0（见 update 里的说明），还在看上一条时不能漏出直播的声音
    private var muteKeeper: Task<Void, Never>?
    /// 预热最多挂这么久（直播一直在下数据，停在一条长视频上别一直白下）
    static let maxWarm: TimeInterval = 60

    /// 省流量模式用流量时不预热；设置里关了「推荐里插入直播间」也不预热
    static let plain = true

    static var allowed: Bool {
        !plain && DYFeedExtras.liveEnabled && !DYStream.saving
            // 有 VLC 停播卡在后台（≥2 个）或进程线程已经很多：先不预热，划到直播时再现连
            && VLCPlayerCensus.releaseBacklog < 2 && !DYThreadGuard.pressured
    }


    /// 下一条是直播：先把在线人数等统计拉好，划到时直接显示
    func prefetchStats(next: DYAweme?) {
        if let rid = next?.live?.webRid, !rid.isEmpty, DYLiveEnterClient.cachedStats(webRid: rid) == nil {
            Task { _ = await DYLiveEnterClient.stats(webRid: rid) }
        }
    }

    /// 按当前条更新：下一条是直播 → 预热它；否则把已有的预热停掉。
    /// ⚠️ 预热的正好是当前条（刚划到这间直播）时不能停：页面马上要接过去。
    /// 上一版在这里把它停了，导致一次都没接上。
    func update(current: DYAweme?, next: DYAweme?) {
        if Self.plain {
            prefetchStats(next: next)
            // 看视频时不连下一间直播，只记住它；手指开始往它那边划才连（见 intent）
            if let w = warm, w.roomID == current?.live?.roomID { armed = nil; return }
            armed = next?.live != nil ? next : nil
            // 正在往这间划（列表中途刷新也会走到这里）：别断，交给时限或回弹去收
            if let w = warm, w.roomID == next?.live?.roomID { return }
            release(reason: "moved")
            return
        }
        if let w = warm, w.roomID == current?.live?.roomID { return }
        guard let next, let live = next.live, Self.allowed else { release(reason: "next-not-live"); return }
        if warm?.roomID == live.roomID { return }
        release(reason: "switch")
        begin(live, cap: Self.maxWarm)
    }

    /// 下一条是直播时记住它，手指往它那边划才开始连
    private var armed: DYAweme?
    /// 划动意图连上后，这么久还没划过去就断开（弹回 / 犹豫）
    static let intentWarm: TimeInterval = 3

    /// 手指刚开始往下一条划：下一条正好是记住的直播，就趁划动这段时间先连上。
    /// 松手停住时页面直接接过去；没划过去（弹回）就断开，只花了这零点几秒的流量。
    func intent(to id: String) {
        guard Self.plain, let a = armed, a.id == id, let live = a.live, warm?.roomID != live.roomID,
              !DYLiveEnterClient.isEnded(webRid: live.webRid),
              DYFeedExtras.liveEnabled, !DYStream.saving,
              VLCPlayerCensus.releaseBacklog < 2, !DYThreadGuard.pressured else { return }
        release(reason: "switch")
        begin(live, cap: Self.intentWarm)
        DYLiveModel.log("DDLIVEWARM intent room=\(live.roomID.suffix(6))")
    }

    /// 划动回弹：连了但没划过去，立刻断开
    func intentCancelled() {
        guard Self.plain, warm != nil else { return }
        release(reason: "bounce")
    }

    private func begin(_ live: DYAweme.FeedLive, cap limit: TimeInterval) {
        let sources = live.room.liveStreams
        guard let s = sources.first, let window = Self.window else { return }
        let c = VLCPlayerController()
        c.outputMuted = false
        let v = VLCPlayerUIView(frame: window.bounds)
        v.controller = c
        v.fillWidth = true
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // 放在窗口最底层：被整个界面盖住看不见，但在视图树里、有尺寸，VLC 照常解码出画
        window.insertSubview(v, at: 0)
        c.boundSurface = v
        c.mediaPlayer.drawable = v
        c.play(url: s.url, headers: DYMedia.liveHeaders, cachingMs: s.cacheMS)
        c.mediaPlayer.audio?.volume = 0
        warm = Handle(roomID: live.roomID, controller: c, view: v)
        startedAt = CACurrentMediaTime()
        DYLiveModel.log("DDLIVEWARM start room=\(live.roomID.suffix(6)) q=\(s.quality) flv=\(s.isFLV)")
        muteKeeper?.cancel()
        // 用音量 0 而不是静音：iOS 上 VLC 静音 = 暂停音频输出并清空，取消静音要重启输出、重新对时，
        // 声音要晚一会才出来。音量 0 时音频照常在走，划到只把音量拉回来。
        // 音频输出没建好前设音量无效（get 返回 -1），所以前 3 秒每 30ms 盯一次，之后 200ms。
        muteKeeper = Task { @MainActor [weak c] in
            let t0 = CACurrentMediaTime()
            while !Task.isCancelled {
                guard let audio = c?.mediaPlayer.audio else { break }
                if audio.volume != 0 { audio.volume = 0 }
                if audio.isMuted { audio.isMuted = false }
                let fast = CACurrentMediaTime() - t0 < 3
                try? await Task.sleep(for: .milliseconds(fast ? 30 : 200))
            }
        }
        cap?.cancel()
        cap = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled else { return }
            self?.release(reason: "cap")
        }
    }

    /// 划到这间直播：交出已经在播的那一路。拿走后由页面负责停播。
    func take(_ roomID: String) -> Handle? {
        guard let h = warm, h.roomID == roomID else { return nil }
        warm = nil
        cap?.cancel(); cap = nil
        muteKeeper?.cancel(); muteKeeper = nil
        let hasFrame = h.controller.videoSize.width > 0
        let st = h.controller.mediaPlayer.media?.statistics
        DYLiveModel.log("DDLIVEWARM audio-at-take dec=\(st?.decodedAudio ?? -1) played=\(st?.playedAudioBuffers ?? -1) lost=\(st?.lostAudioBuffers ?? -1) track=\(h.controller.mediaPlayer.currentAudioTrackIndex) tracks=\(h.controller.mediaPlayer.audioTrackIndexes.count) video=\(st?.decodedVideo ?? -1)")
        DYLiveModel.log("DDLIVEWARM take room=\(roomID.suffix(6)) warmed=\(Int((CACurrentMediaTime() - startedAt) * 1000))ms frame=\(hasFrame) vol=\(h.controller.mediaPlayer.audio?.volume ?? -9) mute=\(h.controller.mediaPlayer.audio?.isMuted == true)")
        return h
    }

    func release(reason: String) {
        cap?.cancel(); cap = nil
        muteKeeper?.cancel(); muteKeeper = nil
        guard let h = warm else { return }
        warm = nil
        DYLiveModel.log("DDLIVEWARM drop room=\(h.roomID.suffix(6)) reason=\(reason) after=\(Int((CACurrentMediaTime() - startedAt) * 1000))ms")
        Self.dispose(h)
    }

    /// 停播 + 摘掉视图（页面用完也走这里）。
    /// ⚠️ 不能停完立刻放掉控制器：VLC 停播是异步的，排在主线程的回调还拿着播放器，
    /// 最后一次释放就会落在主线程上 → libvlc_media_player_destroy 等线程结束卡死 → 系统杀掉 App
    /// 。先留 10 秒等停播彻底完成，再放（控制器 deinit 会把释放交给后台线程）。
    static func dispose(_ h: Handle) {
        h.controller.onError = nil
        h.controller.stop()
        DDAudioSessionGate.noteVLCStopping()
        h.view.removeFromSuperview()
        retired.append(h)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            if let i = retired.firstIndex(where: { $0.controller === h.controller }) { retired.remove(at: i) }
        }
    }
    private static var retired: [Handle] = []

    /// 离开直播：声音立刻拉到 0，真正停播往后挪这么久。（「立刻」现在是抬手那一刻，见 DYFeedLeaving）
    static let stopDelay: TimeInterval = 0.6
    private static var pendingStops: [ObjectIdentifier: DispatchWorkItem] = [:]
    private static var lingering: [VLCPlayerController] = []

    /// 预热接过来的那一路：先静音，0.6 秒后再停播回收
    static func disposeLater(_ h: Handle) {
        h.controller.onError = nil
        silenceNow(h.controller)
        DispatchQueue.main.asyncAfter(deadline: .now() + stopDelay) { dispose(h) }
    }

    /// 页面自己连的那一路：先静音，0.6 秒后再停播；停完再留 10 秒才放（同 dispose 的说明，防主线程析构卡死）
    static func stopLater(_ c: VLCPlayerController, immediately: Bool = false) {
        c.onError = nil
        if plain || immediately {
            // 静音只是请求，退出还必须立即发出停播。
            cancelPendingStop(c)
            silenceNow(c)
            c.stop()
            DDAudioSessionGate.noteVLCStopping()
            lingering.append(c)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { lingering.removeAll { $0 === c } }
            return
        }
        silenceNow(c)
        let key = ObjectIdentifier(c)
        pendingStops[key]?.cancel()
        let work = DispatchWorkItem {
            pendingStops[key] = nil
            c.stop()
            DDAudioSessionGate.noteVLCStopping()
            lingering.append(c)
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { lingering.removeAll { $0 === c } }
        }
        pendingStops[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + stopDelay, execute: work)
    }

    /// 划走那一刻就没声：只把音量拉到 0 不够——VLC 已把后面一两秒按原音量排进输出（蓝牙还要再晚一截），
    /// 会接着响完。静音会停掉并清空音频输出，立刻无声。
    static func silenceNow(_ c: VLCPlayerController) {
        c.mediaPlayer.audio?.volume = 0
        c.mediaPlayer.audio?.isMuted = true
        // 静音 / 音量是发给音频输出的请求，当场读回来常常还是旧值；隔 120ms 再读一次才是真实结果
        DYLiveModel.log("DDLIVEAUDIO leave-mute sinceLift=\(DDAudioFloor.sinceSwitch)ms")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak c] in
            guard let c else { return }
            DYLiveModel.log("DDLIVEAUDIO leave-check vol=\(c.mediaPlayer.audio?.volume ?? -9) mute=\(c.mediaPlayer.audio?.isMuted == true ? 1 : 0)")
        }
    }

    /// 0.6 秒内又划回这间直播：取消还没执行的停播（否则刚重新开播就被停掉）
    static func cancelPendingStop(_ c: VLCPlayerController) {
        pendingStops.removeValue(forKey: ObjectIdentifier(c))?.cancel()
    }

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }
}

/// 把预热好的直播视图原样搬进页面（不换 drawable，不打断解码）
struct DYWarmLiveSurface: UIViewRepresentable {
    let view: VLCPlayerUIView
    var alwaysFill = false
    var fillWidth = true
    func makeUIView(context: Context) -> UIView {
        view.alwaysFill = alwaysFill
        view.fillWidth = fillWidth
        let box = UIView()
        box.backgroundColor = .clear
        box.clipsToBounds = true
        view.removeFromSuperview()
        view.frame = box.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        box.addSubview(view)
        return box
    }
    func updateUIView(_ box: UIView, context: Context) {
        guard !view.handedOff else { return }
        if view.superview !== box {
            view.removeFromSuperview(); view.frame = box.bounds; box.addSubview(view)
        }
        view.alwaysFill = alwaysFill
        view.fillWidth = fillWidth
        view.applyFill()
    }
}

/// 直播画面：观察控制器出画，出画前透明（底下是黑底，不闪封面）
struct DYFeedLiveVideo: View {
    @ObservedObject var controller: VLCPlayerController
    let warmView: VLCPlayerUIView?
    let portrait: Bool
    var fillWidth = true
    let onFirstFrame: () -> Void
    @Environment(\.dyHingeClosed) private var hingeClosed
    var body: some View {
        // 画面没铺满时把画面层缩到画面本身大小、居中：VLC 渲染层的留边不一定透明，
        // 铺满整屏会把下面的环境光盖成黑边（同视频页 contentSize 的做法）
        GeometryReader { g in
            let vs = controller.videoSize
            // 单列侧栏：外屏竖拿时直播画面也整块放在侧栏左边（同视频页）
            let inColumn = hingeClosed && vs.width > 1 && vs.height > 1
            let place = inColumn ? DYSideColumn.placement(viewport: g.size, videoAspect: vs.width / vs.height, column: DYSideColumn.width)
                                 : (scale: 1, x: 0)
            let shift = hingeClosed || vs.width <= 1 || vs.height <= 1 ? .zero
                : DYSideColumn.openShift(viewport: g.size, videoAspect: vs.width / vs.height, fillWidth: fillWidth)
            let fitted = vs.width > 1 && vs.height > 1
                ? DYVideoFit.contentSize(container: g.size, videoAspect: vs.width / vs.height, fillWidth: fillWidth)
                : g.size
            Group {
                if let warmView { DYWarmLiveSurface(view: warmView, fillWidth: fillWidth) }
                else { VLCPlayerSurface(controller: controller, fillWidth: fillWidth, letterbox: .clear) }
            }
            .frame(width: fitted.width, height: fitted.height)
            .scaleEffect(place.scale)
            .position(x: g.size.width / 2 + (inColumn ? place.x : DYDuoMetrics.closedPortraitVideoOffset(
                          viewport: g.size, videoAspect: vs.width > 1 && vs.height > 1 ? vs.width / vs.height : 0,
                          fills: fillWidth, isDuo: DYDuoMetrics.isDuoHardware, isClosed: hingeClosed)) + shift.width,
                      y: g.size.height / 2 + shift.height)
        }
        .opacity(controller.videoSize.width > 0 ? 1 : 0)
        .allowsHitTesting(false)
        .onAppear { if controller.videoSize.width > 0 { onFirstFrame() } }
        .onChange(of: controller.videoSize.width > 0) { _, has in if has { onFirstFrame() } }
    }
}


/// 竖滑抬手、确定要翻到别的条时发（比新条「停住」早约 0.2–0.3 秒）。userInfo: from / to（条目 id）
enum DYFeedLeaving {
    static let name = Notification.Name("DYFeedLeaving")
}
