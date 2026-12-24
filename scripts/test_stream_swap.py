#!/usr/bin/env python3
"""分到坏节点就换：3 秒没数据换地址，都不行重新要一次节点；换地址从断的地方接着下，不重复喂。
本地起几种坏节点，真跑 DYStreamLoader.download 和 DYChunkStream。"""
import http.server, pathlib, socketserver, subprocess, sys, tempfile, threading, time
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
S = (R / "DYStreamCache.swift").read_text()
P = (R / "ShortVideoPlayer.swift").read_text()

# --- 播放器：确认失败马上重试，最多 2 次 ---
retry = P[P.index("private func retryOnFailure("):P.index("/// 首帧看门狗：每条接管起播都记")]
for need in ("status == .failed", "fastRetries < 2", "player === p", "offlineContext == nil", "rebuild()"):
    assert need in retry, f"快速重试缺条件: {need}"
dog = P[P.index("private func watchdog("):P.index("private func retryOnFailure(")]
assert "retryOnFailure(p" in dog and ".now() + 5.0" in dog, "5 秒看门狗还在兜底"

SIZE = 1024 * 1024
DATA = bytes((i * 7 + i // 256) % 256 for i in range(SIZE))
hits, lock = {}, threading.Lock()
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args): pass
    def do_GET(self):
        _, case, kind = self.path.split("/")
        with lock:
            n = hits[self.path] = hits.get(self.path, 0) + 1
        a, b = (int(x) for x in self.headers["Range"].split("=")[1].split("-"))
        body = DATA[a:b + 1]
        def head(code=206):
            self.send_response(code)
            if code == 206:
                self.send_header("Content-Range", f"bytes {a}-{b}/{SIZE}"); self.send_header("Content-Length", str(len(body)))
            else: self.send_header("Content-Length", "0")
            self.end_headers(); self.wfile.flush()
        def bad(): time.sleep(12)
        try:
            if kind == "alt":
                if case == "alt": head(); self.wfile.write(body)
                elif case in ("denied", "mixed"): head(403)
                else: bad()
            elif case == "denied": head(403)
            elif case == "slow": time.sleep(4); head(); self.wfile.write(body)
            elif case == "trickle":
                head()
                for i in range(9): self.wfile.write(body[i * 1000:(i + 1) * 1000]); self.wfile.flush(); time.sleep(0.5)
                self.wfile.write(body[9000:])
            elif n > 1: head(); self.wfile.write(body)
            elif case == "headers": head(); bad()
            elif case == "cut": head(); self.wfile.write(body[:300000]); self.wfile.flush(); time.sleep(0.3)
            else: bad()
        except Exception: pass
        self.close_connection = True
class Srv(socketserver.ThreadingTCPServer): allow_reuse_address = True; daemon_threads = True
srv = Srv(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()

down = S[S.index("    private func download("):S.index("/// 快进排查日志（DDSEEKNET）")]
stub = r'''import Foundation
enum DYLiveModel { static func log(_ s: String) {} }
enum DYMedia { static let headers: [String: String] = [:] }
enum DYNetThrottle { static func take(_ n: Int, kbps: Double) async throws {} }
actor DYStreamGate { static let shared = DYStreamGate(); func tryAcquirePreload() -> Bool { true }; func releasePreload() {} }
final class DYStreamStore: @unchecked Sendable {
    static let shared = DYStreamStore()
    func isCurrent(_ id: String) -> Bool { true }
    func currentNeedsBandwidth() -> Bool { false }
    func noteFetched(_ n: Int64) {}
    func finishIfComplete(_ e: DYStreamEntry) {}
}
final class DYStreamEntry: @unchecked Sendable {
    let id: String; let sources: [URL]; let lock = NSLock()
    var source: URL?, resolved: URL?, total: Int64?, file = Data(count: SIZE)
    init(_ id: String, _ s: [URL]) { self.id = id; sources = s }
    func write(_ d: Data, at o: Int64) { file.replaceSubrange(Int(o)..<Int(o) + d.count, with: d) }
    func saveMeta() {}; func closeWriter() {}
}
final class Box: @unchecked Sendable { var fed = Data() }
final class DYStreamLoader: @unchecked Sendable {
    let session: URLSession = { let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 25; c.httpMaximumConnectionsPerHost = 40; return URLSession(configuration: c) }()
    func track(_ c: DYChunkStream) {}
    func untrack(_ c: ObjectIdentifier) {}
    func run(_ name: String) async -> (sec: Double, ok: Bool, code: Int) {
        let base = "http://127.0.0.1:PORT/\(name)/"
        let e = DYStreamEntry(name, name == "slow" || name == "trickle" ? [URL(string: base + "play")!] : [URL(string: base + "play")!, URL(string: base + "alt")!])
        let box = Box(), t0 = Date(), want = Data((0..<SIZE).map { UInt8(($0 * 7 + $0 / 256) % 256) })
        do {
            try await download(e, 0..<Int64(SIZE), sink: { box.fed.append($0) })
            return (Date().timeIntervalSince(t0), box.fed == want && e.file == want, 0)
        } catch { return (Date().timeIntervalSince(t0), false, (error as NSError).code) }
    }
'''.replace("SIZE", str(SIZE)).replace("PORT", str(srv.server_address[1]))
main = r'''
@main struct Verify {
    static func main() async {
        // 名字, 说明, 最长秒数, 该成功
        let cases: [(String, String, Double, Bool)] = [
            ("alt", "首选连上不给数据：3 秒换备用", 4.5, true),
            ("again", "首选和备用都没数据：重新要一次节点", 7.5, true),
            ("headers", "只给响应头不给内容，也算没数据", 7.5, true),
            ("mixed", "首选没数据、备用 403：仍会重新要一次", 4.5, true),
            ("cut", "下到一半断开：接着下，不重复喂", 4.5, true),
            ("trickle", "一直有数据但很慢：不掐", 6.5, true),
            ("slow", "4 秒才来第一个字节：最后一次耐心等", 8.5, true),
            ("denied", "服务器明确拒绝：不再重试", 1.5, false)]
        let loader = DYStreamLoader()
        let bad = await withTaskGroup(of: Bool.self) { g in
            for c in cases { g.addTask {
                let r = await loader.run(c.0)
                let ok = r.ok == c.3 && r.sec < c.2
                print((ok ? "PASS " : "FAIL ") + c.1 + String(format: " %.1fs code=%d", r.sec, r.code)); return !ok
            } }
            return await g.reduce(false) { $0 || $1 }
        }
        exit(bad ? 1 : 0)
    }
}
'''
with tempfile.TemporaryDirectory(prefix="douduo-swap-") as d:
    d = pathlib.Path(d)
    (d / "v.swift").write_text(stub + down + S[S.index("/// 用 dataTask + delegate 按块收数据"):] + main)
    subprocess.run(["swiftc", "-parse-as-library", "-module-cache-path", str(d / "m"), str(R / "DYStreamPlan.swift"), str(d / "v.swift"), "-o", str(d / "v")], check=True)
    code = subprocess.run([str(d / "v")], timeout=40).returncode
assert hits["/denied/play"] == 1, "403 不该重新要节点"
assert hits["/cut/play"] == 1 or hits["/cut/play"] == 2, hits
if code == 0: print("PASS stream swap")
sys.exit(code)
