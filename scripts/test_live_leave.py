#!/usr/bin/env python3
"""直播离开 / 进直播出声 / 直播后视频起播：静态检查关键改动没被回退。"""
import os, pathlib, re, subprocess, sys, tempfile
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
page = (R / "DYFeedLivePage.swift").read_text()
warm = (R / "DYFeedLiveWarm.swift").read_text()
stream = (R / "DYStreamCache.swift").read_text()
cache = (R / "DouyinVideoCache.swift").read_text()
fails = []
def check(ok, msg):
    print(("PASS " if ok else "FAIL ") + msg)
    if not ok: fails.append(msg)

stop = page[page.index("private func stop(immediately:"):]
stop = stop[:stop.index("\n    }\n") + 6]
check("DYFeedLiveWarm.disposeLater(w)" in stop and "DYFeedLiveWarm.stopLater(player, immediately: immediately)" in stop, "离开直播走延后停播")
check("if immediately {" in stop and "DYFeedLiveWarm.dispose(w)" in stop, "退出时预热接管的直播也立即停播")
check(re.search(r"static let stopDelay: TimeInterval = 0\.[4-9]", warm) is not None, "停播延后 0.4–0.9 秒")
check("audio?.volume = 0" in warm[warm.index("static func stopLater"):], "延后停播前先把音量拉到 0")
check("cancelPendingStop(player)" in page, "0.6 秒内划回来会取消停播")
check("currentAudioTrackIndex = -1" not in page, "接过预热直播时不再关开音轨")
check("func fillHead(" in stream, "有只下开头的 fillHead")
job = cache[cache.index("let heads = DYStream.enabled"):]
check(job.index("fillHead") < job.index("for id in plan"), "整条预下前先下后面两条的开头")
probe = (R / "DYSwipeProbe.swift").read_text()
check("audio?.isMuted = true" in warm[warm.index("static func silenceNow"):], "离开直播立刻静音（清空已排好的音频）")
check("silenceNow(h.controller)" in warm and "silenceNow(c)" in warm, "两条离开路径都立刻静音")
check("a.isMuted = false" in page, "0.6 秒内划回来会取消静音")
check("enum DDAudioKeepAlive" in probe and "AVAudioSourceNode" in probe, "有静音保活（参照 GuoDuo）")
check("DDAudioKeepAlive.start()" in probe[probe.index("static func ensureActive"):], "起播激活会话时拉起保活")
check("DDAudioKeepAlive.release()" in (R / "ShortVideoPlayer.swift").read_text(), "交还音频会话时停保活")

# Compile the production startup gate up to the point where it touches the audio engine.
keepalive = probe[probe.index("@MainActor enum DDAudioKeepAlive"):]
startup = keepalive[keepalive.index("    static func start() {"):keepalive.index("        if let engine {")]
startup = startup.split("        let gen =", 1)[0]
policy = re.search(r"    private static var canRun: Bool \{.*?\n    \}\n", keepalive, re.S)
route_change = re.search(r"    private static func reconcileRoute\(\) \{.*?\n    \}\n", keepalive, re.S)
worker_gates = "".join(re.findall(r"    private nonisolated static (?:var hasBluetoothOutput|func mayStart).*?\n    \}\n", keepalive, re.S)).replace("private nonisolated ", "")
swift = r'''
import Foundation
enum UIApplication {
    enum State { case active, background }
    final class App { var applicationState = State.active }
    static let shared = App()
}
final class AVAudioSession {
    enum Port { case builtInSpeaker, receiver, headphones, airPlay, bluetoothA2DP, bluetoothHFP, bluetoothLE }
    struct Output { var portType: Port }
    struct Route { var outputs: [Output] = [] }
    var currentRoute = Route()
    private static let shared = AVAudioSession()
    static func sharedInstance() -> AVAudioSession { shared }
}
@MainActor enum DDAudioKeepAlive {
    static var wanted = false
    static let lifecycle = 0
    static var reachedEngine = false
    static var engine: Bool?
    static var starting = false
    static var generation = Generation()
    struct Generation {
        var value = 0
        func withLock<T>(_ action: (Int) -> T) -> T { action(value) }
    }
    static func stop() { engine = nil; generation.value += 1 }
    static func testRouteChange() { reconcileRoute() }
''' + (policy[0] if policy else "") + (route_change[0] if route_change else "    static func reconcileRoute() {}\n") + (worker_gates or "    static func mayStart(_ gen: Int) -> Bool { true }\n") + startup + r'''
        reachedEngine = true
    }
}
@main struct Test {
    @MainActor static func main() {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            print("\(ok ? "PASS" : "FAIL") \(label)")
            if !ok { failures += 1 }
        }
        func setRoute(_ outputs: [AVAudioSession.Port]) {
            AVAudioSession.sharedInstance().currentRoute.outputs = outputs.map { .init(portType: $0) }
        }
        func expect(_ outputs: [AVAudioSession.Port], _ state: UIApplication.State, _ starts: Bool) {
            setRoute(outputs)
            UIApplication.shared.applicationState = state
            DDAudioKeepAlive.reachedEngine = false
            DDAudioKeepAlive.start()
            check(DDAudioKeepAlive.reachedEngine == starts, "silent engine route=\(outputs) state=\(state) starts=\(DDAudioKeepAlive.reachedEngine) expected=\(starts)")
        }
        for output in [AVAudioSession.Port.builtInSpeaker, .receiver, .headphones, .airPlay] { expect([output], .active, false) }
        expect([], .active, false)
        for output in [AVAudioSession.Port.bluetoothA2DP, .bluetoothHFP, .bluetoothLE] { expect([output], .active, true) }
        expect([.bluetoothA2DP], .background, false)
        UIApplication.shared.applicationState = .active
        DDAudioKeepAlive.testRouteChange()
        check(DDAudioKeepAlive.reachedEngine, "connecting Bluetooth allows the requested silent engine")
        let current = DDAudioKeepAlive.generation.value
        check(DDAudioKeepAlive.mayStart(current), "queued startup accepts current Bluetooth output")
        DDAudioKeepAlive.engine = true
        setRoute([.builtInSpeaker])
        check(!DDAudioKeepAlive.mayStart(current), "queued startup rejects speaker before route notification")
        DDAudioKeepAlive.testRouteChange()
        check(DDAudioKeepAlive.engine == nil, "switching to speaker stops the silent engine")
        DDAudioKeepAlive.starting = true
        let pending = DDAudioKeepAlive.generation.value
        DDAudioKeepAlive.testRouteChange()
        check(DDAudioKeepAlive.generation.value != pending, "route loss invalidates pending engine startup")
        DDAudioKeepAlive.starting = false
        DDAudioKeepAlive.wanted = false
        DDAudioKeepAlive.reachedEngine = false
        setRoute([.bluetoothA2DP])
        check(!DDAudioKeepAlive.mayStart(pending), "returning to Bluetooth does not authorize stale startup")
        DDAudioKeepAlive.testRouteChange()
        check(!DDAudioKeepAlive.reachedEngine, "a route change cannot restore released keepalive")
        exit(failures == 0 ? 0 : 1)
    }
}
'''
with tempfile.TemporaryDirectory(prefix="audio-route-", dir=os.environ.get("TMPDIR")) as t:
    source, test = pathlib.Path(t) / "main.swift", pathlib.Path(t) / "test"
    source.write_text(swift)
    subprocess.run(["swiftc", "-parse-as-library", str(source), "-o", str(test)], check=True)
    check(subprocess.run([str(test)]).returncode == 0, "silent audio is limited to foreground Bluetooth routes")

pager = (R / "DYPagingSpeed.swift").read_text()
check("DDAudioFloor.revoke(from:" in pager, "抬手确定翻页时统一撤出声权")
check("DDAudioFloor.changed" in page and "lift-mute" in page, "直播卡收到撤权立刻静音")
check("bounce-unmute" in page and "Phase.cancel" in page, "只有明确的回弹/取消才把声音还回来")
check("asyncAfter(deadline: .now() + 0.9)" not in page, "不再靠 900ms 定时器猜手势取消")
rv = page[page.index("private func restoreVolume"):]
rv = rv[:rv.index("\n    }\n") + 6]
check("DDAudioFloor.valid(token)" in rv and "c === (warm?.controller ?? player)" in rv and "restoreTask?.cancel()" in rv,
      "恢复音量循环校验切页编号 + 播放器实例，并可被取消")
check(page.count("restoreTask?.cancel(); restoreTask = nil") >= 2, "撤权 / 离开时取消恢复任务")
sl = warm[warm.index("static func stopLater"):]
check(sl.index("silenceNow(c)") < sl.index("c.stop()"), "直接停播前也先静音清空已排好的声音")
lifecycle = page[page.index("UIApplication.willResignActiveNotification"):page.index("DDAudioFloor.changed")]
check(lifecycle.count("suspendForInactivity()") == 2, "失去焦点就停播，进后台补漏")
suspend = page[page.index("private func suspendForInactivity()"):page.index("private func stop(immediately:")]
check(suspend.index("guard !DDPlayback.bgPlay") < suspend.index("stop(immediately: true)"), "听书开启时不打断直播")
check(suspend.index("stop(immediately: true)") < suspend.index("setActive(false"), "先停流再释放音频会话")
check("if plain || immediately" in sl, "冷启动的直播退出不走延迟停播")
check("guard suspendedForInactivity" in lifecycle and "guard !suspendedForInactivity else { return }" in page, "非活跃期间不重启，回来重开")
sys.exit(1 if fails else 0)
