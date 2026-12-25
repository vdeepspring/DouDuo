#!/usr/bin/env python3
"""图文配乐第一个地址连不上就换备用。本地起好坏两种服务器，真跑 DYGalleryAudio（静音）。"""
from source_files import read_source
import http.server, math, pathlib, re, socketserver, struct, subprocess, sys, tempfile, threading, time, wave
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
G = (R / "DYGalleryMusic.swift").read_text()
F = read_source(R / "DouyinFeedView.swift")
assert "musicURLs: item.galleryMusicURLs" in F, "备用地址没传给图集"
prop = F[F.index("    var galleryMusicURLs: [URL] {"):]
prop = prop[:prop.index("\n    }\n") + 7]
cls = G[G.index("// BEGIN DYGalleryAudioGate"):G.index("/// 图文打开评论后")]

tmp = tempfile.TemporaryDirectory(prefix="douduo-music-"); d = pathlib.Path(tmp.name)
with wave.open(str(d / "a.wav"), "wb") as w:
    w.setnchannels(1); w.setsampwidth(2); w.setframerate(8000)
    w.writeframes(b"".join(struct.pack("<h", int(3000 * math.sin(i / 5))) for i in range(8000 * 20)))
DATA = (d / "a.wav").read_bytes()
hits = {}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args): pass
    def do_GET(self):
        hits[self.path] = hits.get(self.path, 0) + 1
        try:
            if "drop" in self.path: self.connection.close(); return
            if "hang" in self.path: time.sleep(15); return
            m = re.match(r"bytes=(\d+)-(\d*)", self.headers.get("Range") or "")
            a = int(m[1]) if m else 0; b = min(int(m[2]) if m and m[2] else len(DATA) - 1, len(DATA) - 1)
            self.send_response(206 if m else 200); self.send_header("Content-Type", "audio/wav"); self.send_header("Accept-Ranges", "bytes")
            if m: self.send_header("Content-Range", f"bytes {a}-{b}/{len(DATA)}")
            self.send_header("Content-Length", str(b - a + 1)); self.end_headers(); self.wfile.write(DATA[a:b + 1])
        except Exception: pass
class Srv(socketserver.ThreadingTCPServer):
    allow_reuse_address = True; daemon_threads = True
    def handle_error(self, request, client_address): pass
srv = Srv(("127.0.0.1", 0), H); threading.Thread(target=srv.serve_forever, daemon=True).start()

code = "import AVFoundation\nimport Combine\nimport SwiftUI\n" + r'''
enum DYLiveModel { static func log(_ s: String) {} }
enum DYMedia { static func asset(_ u: URL) -> AVURLAsset { AVURLAsset(url: u) } }
enum DYLaunchMute { static let sessionOptions = 0 }
struct AVAudioSession { enum C { case playback }; enum M { case moviePlayback }
    static func sharedInstance() -> Self { Self() }
    func setCategory(_ c: C, mode: M, options: Int) throws {}; func setActive(_ b: Bool) throws {} }
struct Item { var musicURL, play, playAlt: String?; var images: [String]
''' + prop + "}\n" + cls + r'''
extension DYGalleryAudio {
    var playing: Bool { (player?.currentTime().seconds ?? 0) > 0.2 && player?.rate == 1 }
    var ready: Bool { player?.currentItem?.status == .readyToPlay }
    var host: String { (player?.currentItem?.asset as? AVURLAsset)?.url.lastPathComponent ?? "-" }
    var silent: Bool { player?.isMuted ?? true }
    var stopped: Bool { player == nil && gaveUp }
}
nonisolated(unsafe) var bad = false
func check(_ ok: Bool, _ m: String) { print((ok ? "PASS " : "FAIL ") + m); if !ok { bad = true } }
@MainActor func wait(_ s: Double, _ f: () -> Bool) async -> Double {
    let t = Date(); while !f(), Date().timeIntervalSince(t) < s { try? await Task.sleep(for: .milliseconds(50)) }
    return Date().timeIntervalSince(t)
}
func u(_ s: String) -> URL { URL(string: "http://127.0.0.1:PORT/" + s)! }
@MainActor func drop() async {
    let a = DYGalleryAudio(); a.sync(urls: [u("drop1"), u("ok1")], active: true, muted: true)
    let t = await wait(8) { a.playing }
    check(a.playing && a.host == "ok1" && t < 3 && a.silent, String(format: "首选断开：换备用，仍静音 %.1fs", t)); a.teardown()
}
@MainActor func hang() async {
    let a = DYGalleryAudio(); a.sync(urls: [u("hang2"), u("ok2")], active: true, muted: true)
    let t = await wait(8) { a.playing }
    check(a.playing && a.host == "ok2" && t > 2.5 && t < 5.5, String(format: "首选没数据：3 秒换备用 %.1fs", t)); a.teardown()
}
@MainActor func paused() async {
    let a = DYGalleryAudio(); a.sync(urls: [u("hang3"), u("ok3")], active: true, muted: true); a.togglePause()
    _ = await wait(8) { a.ready }; try? await Task.sleep(for: .milliseconds(600))
    check(a.ready && a.host == "ok3" && !a.playing && a.userPaused, "换地址时暂停着的不会自己出声")
    a.togglePause(); _ = await wait(3) { a.playing }; check(a.playing, "点继续后正常播"); a.teardown()
}
@MainActor func preload() async {
    let a = DYGalleryAudio(); a.sync(urls: [u("drop4"), u("ok4")], active: false, muted: true)
    _ = await wait(6) { a.ready }; check(a.ready && !a.playing, "还没划到就先换好，不出声")
    a.sync(urls: [u("drop4"), u("ok4")], active: true, muted: true); let t = await wait(3) { a.playing }
    check(a.playing && t < 1, String(format: "划到就播 %.1fs", t)); a.teardown()
}
@MainActor func allBad() async {
    let list = [u("drop5"), u("drop6")]; let a = DYGalleryAudio(); a.sync(urls: list, active: true, muted: true)
    _ = await wait(8) { a.stopped }; check(a.stopped, "都不行就停，不一直请求")
    a.sync(urls: list, active: false, muted: true); check(a.player == nil, "划走不重试")
    a.sync(urls: list, active: true, muted: true); check(a.player != nil, "划回来重新试"); a.teardown()
}
@MainActor func normal() async {
    let a = DYGalleryAudio(); a.sync(urls: [u("ok7"), u("spare7")], active: true, muted: true)
    _ = await wait(5) { a.playing }; try? await Task.sleep(for: .seconds(3.5))
    check(a.playing && a.host == "ok7", "首选正常：3 秒后也不换"); a.teardown()
}
@main struct Main { static func main() async {
    let i = Item(musicURL: "http://a/1", play: "http://a/1", playAlt: "http://b/1", images: ["x"])
    check(i.galleryMusicURLs.map(\.absoluteString) == ["http://a/1", "http://b/1"], "地址去重")
    check(Item(musicURL: nil, play: "http://a/v", playAlt: nil, images: ["x"]).galleryMusicURLs.isEmpty, "没配乐的不乱放")
    async let r: Void = drop(); async let s: Void = hang(); async let t: Void = paused()
    async let v: Void = preload(); async let w: Void = allBad(); async let x: Void = normal()
    _ = await (r, s, t, v, w, x); exit(bad ? 1 : 0)
} }
'''.replace("PORT", str(srv.server_address[1]))
# 测试里要看内部状态
code = code.replace("    private var player: AVQueuePlayer?", "    var player: AVQueuePlayer?").replace("    private var gaveUp", "    var gaveUp")
(d / "t.swift").write_text(code)
subprocess.run(["swiftc", "-parse-as-library", "-suppress-warnings", str(R / "DYStreamPlan.swift"), str(d / "t.swift"), "-o", str(d / "t")], check=True)
rc = subprocess.run([str(d / "t")], timeout=60).returncode
if "/spare7" in hits: print("FAIL 首选正常时不该碰备用"); rc = 1
if rc == 0: print("PASS gallery music swap")
sys.exit(rc)
