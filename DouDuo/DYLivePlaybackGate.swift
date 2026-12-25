// 直播前后台和遮挡时该不该播的判断（原来在 DouyinLiveRoom.swift 里）
import SwiftUI
import UIKit
import Combine
import AVFoundation

// MARK: - live-playback-gate
enum DYLiveSceneSignal: Equatable {
    case active, inactive, background
}

enum DYLiveSceneCommand: Equatable {
    case none, pause, resume
}

enum DYLiveSurfaceMask: Equatable {
    case showVideo, coverPrevious
}

enum DYLiveResumeAction: Equatable {
    case ignore, continueExisting, reconnect
}

enum DYLiveMediaReplacement: Equatable {
    case assignNow, waitUntilStopped
}

/// 「后台直播声音」。默认关闭。和直播间里的静音开关不是同一个偏好。
enum DYLiveBackgroundSound {
    static let storageKey = "douyin_live_background_sound_v1"
}

/// 直播前后台和房间遮挡的纯判断。播放器实例仍只有一个。
/// 后台声音开或关共用 `resume`。设置只决定出声，不另起一套重连。
struct DYLivePlaybackGate {
    enum PlayerState: Equatable {
        case empty, opening, buffering, playing, paused, stopped, failed
    }

    static func sceneCommand(_ signal: DYLiveSceneSignal) -> DYLiveSceneCommand {
        switch signal {
        case .active: .resume
        case .background: .pause
        case .inactive: .none
        }
    }

    /// 已经在前台或后台时，重复回调不再停流、也不再重连。
    static func apply(appIsActive: Bool, command: DYLiveSceneCommand) -> Bool {
        switch command {
        case .none: false
        case .pause: appIsActive
        case .resume: !appIsActive
        }
    }

    static func mask(isCurrent: Bool, ready: Bool, failed: Bool) -> DYLiveSurfaceMask {
        isCurrent && ready && !failed ? .showVideo : .coverPrevious
    }

    /// 播放线程上的时钟比这个更旧，就说明进程已经停过，不能把离开前的缓冲接着播。
    /// 这个时间不是直播前沿距离。VLCKit 3.6 没有那项测量。readBytes 也不证明还在前沿。
    static let continuityWindow: TimeInterval = 3

    /// 后台只改出声。用户本来就静音，或者关掉了后台声音，输出都保持静音。
    static func backgroundOutputMuted(userMuted: Bool, backgroundSound: Bool) -> Bool {
        userMuted || !backgroundSound
    }

    /// 回到前台时恢复进房静音偏好，不把后台策略留下来。
    static func foregroundOutputMuted(userMuted: Bool) -> Bool { userMuted }

    /// 只有确实要播出声音时才保留播放会话。静音会话不拿来保活。
    static func retainsAudioSession(visible: Bool, hasMedia: Bool, userMuted: Bool, backgroundSound: Bool, interrupted: Bool) -> Bool {
        visible && hasMedia && backgroundSound && !userMuted && !interrupted
    }

    /// 开/关后台声音都走这里。播放线程的时钟还新鲜才沿用；否则换新的 VLCMedia。
    /// `inputAdvanced` 只留给诊断。计数停在 0 不能否定一条还在出声的流，增加了也不能证明就在直播前沿。
    static func resume(suspended: Bool, visible: Bool, sameRoom: Bool, hasMedia: Bool, state: PlayerState, backgroundDuration: TimeInterval? = nil, lastAdvanceAge: TimeInterval? = nil, inputAdvanced: Bool = false, interrupted: Bool = false) -> DYLiveResumeAction {
        recovery(suspended: suspended, visible: visible, sameRoom: sameRoom, hasMedia: hasMedia, state: state, backgroundDuration: backgroundDuration, lastAdvanceAge: lastAdvanceAge, inputAdvanced: inputAdvanced, interrupted: interrupted).action
    }

    /// 前台一次已确认的打断重连要换掉已经无法再 opening 的那只 VLC。后台声音开或关都换。
    /// 真正进入后台时，关闭后台声音仍由 `stopsMediaOnBackground` 停媒体，不经过这里。
    /// 没有打断标志的回前台、健康复用、遮罩和已经离房都不换。
    static func shouldRebuildPlayer(backgroundSound: Bool, interrupted: Bool, action: DYLiveResumeAction, coverHold: Bool, visible: Bool, hasRoom: Bool) -> Bool {
        _ = backgroundSound
        return interrupted && action == .reconnect && !coverHold && visible && hasRoom
    }

    static func recovery(suspended: Bool, visible: Bool, sameRoom: Bool, hasMedia: Bool, state: PlayerState, backgroundDuration: TimeInterval? = nil, lastAdvanceAge: TimeInterval? = nil, inputAdvanced: Bool = false, interrupted: Bool = false) -> (action: DYLiveResumeAction, reason: String) {
        guard visible else { return (.ignore, "hidden") }
        guard suspended || interrupted else { return (.ignore, "already-foreground") }
        if interrupted { return (.reconnect, "interrupted") }
        if !sameRoom { return (.reconnect, "different-room") }
        if !hasMedia { return (.reconnect, "no-media") }
        let alive = state == .playing || state == .buffering
        if !alive { return (.reconnect, "not-playing") }
        guard let age = lastAdvanceAge, age <= continuityWindow else { return (.reconnect, "stale-callback") }
        _ = backgroundDuration
        _ = inputAdvanced
        return (.continueExisting, "callbacks-fresh")
    }

    /// 后台声音关闭时，真正的 background 要停掉当前媒体。打开时继续原来的出声路径。
    static func stopsMediaOnBackground(backgroundSound: Bool) -> Bool { !backgroundSound }

    enum DYLiveSilenceResume: Equatable {
        case ignore, reconnect
    }

    /// OFF 回前台只重连一次。离开房间、覆盖层还在、或这次并没有因静音而停止，都不再打开。
    static func silenceResume(visible: Bool, hasRoom: Bool, coverHold: Bool, pending: Bool) -> DYLiveSilenceResume {
        guard pending, visible, hasRoom, !coverHold else { return .ignore }
        return .reconnect
    }

    /// 正在拆掉的流不能马上装新媒体。状态读数已经是 stopped 也不能证明异步 stop 已经返回。
    static func mediaReplacement(state: PlayerState, stopInFlight: Bool) -> DYLiveMediaReplacement {
        if stopInFlight { return .waitUntilStopped }
        switch state {
        case .empty, .stopped, .failed: return .assignNow
        case .opening, .buffering, .playing, .paused: return .waitUntilStopped
        }
    }

    enum LateStopKind: Equatable {
        case stopped, error, ended
    }

    /// 只重开仍属于当前这次换流的 stopped/error。换房、清晰度、手动重连和退房都会换掉 token。
    static func acceptsLateReplay(replayToken: Int?, currentToken: Int, kind: LateStopKind) -> Bool {
        guard let replayToken, replayToken == currentToken else { return false }
        switch kind {
        case .stopped, .error: return true
        case .ended: return false
        }
    }

    /// 渲染层重新挂上时，不能再发一次 play。已经排队的启动，或还没完成的 stop，由它们自己的所有权启动。
    static func surfaceMayStart(stopInFlight: Bool, ownedStartPending: Bool, waitingForSurface: Bool, playingIntent: Bool, state: PlayerState) -> Bool {
        if stopInFlight || ownedStartPending { return false }
        if waitingForSurface { return true }
        return playingIntent && (state == .stopped || state == .paused || state == .failed)
    }

    /// 同一房间还在打开或播放时，不要再 stop 一次。已经停住或失败则重新打开。
    static func shouldRestartSameRoom(state: PlayerState, ready: Bool, hasMedia: Bool) -> Bool {
        guard hasMedia else { return true }
        _ = ready
        switch state {
        case .opening, .buffering, .playing: return false
        case .empty, .paused, .stopped, .failed: return true
        }
    }

    /// 沿用的画面已经在输出时，加载指示可以拿掉。没有画面时不要假装已经播出来。
    static func canShowExistingPicture(state: PlayerState, hasVideoOut: Bool) -> Bool {
        hasVideoOut && (state == .playing || state == .buffering)
    }

    /// 后台或打断关掉音频会话之后，只把静音打开不够，音轨要重新接上。用户自己静音时不动音轨。
    static func foregroundAudio(userMuted: Bool, sessionReleased: Bool) -> (muted: Bool, reopenTrack: Bool) {
        (userMuted, sessionReleased && !userMuted)
    }

    /// 停止回调迟到时，只允许到点后强制装上已经排队的那一条新媒体。
    static let stopCompletionLimit: TimeInterval = 2

    static func shouldForceAssign(stopInFlight: Bool, hasPending: Bool, waited: TimeInterval) -> Bool {
        stopInFlight && hasPending && waited >= stopCompletionLimit
    }

    /// 用户已经回到前台时，登记表上的「仍在后台」不能挡住换房和重试。
    static func acceptsRoomChange(playbackRegisteredActive: Bool, applicationActive: Bool, visible: Bool) -> Bool {
        visible && (playbackRegisteredActive || applicationActive)
    }

    static func acceptEvent(currentGeneration: UUID, eventGeneration: UUID, ownerRoomID: String?, eventRoomID: String?) -> Bool {
        currentGeneration == eventGeneration && ownerRoomID != nil && ownerRoomID == eventRoomID
    }
}
// MARK: - live-playback-gate-end
