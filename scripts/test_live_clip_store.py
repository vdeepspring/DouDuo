#!/usr/bin/env python3
"""图文动态图提前下载：选哪几段、换备用地址、不存坏文件。本地起服务器，真跑 DYLiveClipStore。"""
from source_files import read_source
import http.server, pathlib, socketserver, subprocess, sys, tempfile, threading
R = pathlib.Path(__file__).resolve().parent.parent / "DouDuo"
G = (R / "DYGalleryMusic.swift").read_text()
F = read_source(R / "DouyinFeedView.swift")
assert "DYLiveClipStore.shared.prefetch(DYLiveClipStore.upcoming(" in F, "预热器没有提前下动态图"
assert "liveClips: DYLiveClipStore.clips(item.liveVideos, alts: item.liveVideoAlts)" in F, "动态图没传给图集"
assert G.count("prefetchClips()") >= 4, "打开、划到、翻页都要备后面几张"
assert '"dd-live-clips"' in (R / "DYStorageFiles.swift").read_text(), "没算进储存空间"
assert "DYLiveClipStore.shared.clear()" in (R / "DYStorageScreen.swift").read_text(), "清理缓存没清动态图"

CLIP = b"\0\0\0\x18ftypmp42" + b"x" * 5000
hits = {}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args): pass
    def do_GET(self):
        name = self.path.split("?")[0].strip("/"); hits[name] = hits.get(name, 0) + 1
        code, body = (403, b"no") if "deny" in name else (200, b"<html>blocked</html>") if "html" in name else (200, CLIP)
        self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
class Srv(socketserver.ThreadingTCPServer):
    allow_reuse_address = True; daemon_threads = True
srv = Srv(("127.0.0.1", 0), H); threading.Thread(target=srv.serve_forever, daemon=True).start()

code = "import Foundation\n" + r'''
enum DYLiveModel { static func log(_ s: String) {} }
enum DYMedia { static let headers = ["Referer": "https://example.org/"] }
nonisolated(unsafe) var bad = false
func check(_ ok: Bool, _ m: String) { print((ok ? "PASS " : "FAIL ") + m); if !ok { bad = true } }
typealias S = DYLiveClipStore
func clip(_ s: String...) -> S.Clip { S.Clip(urls: s.map { URL(string: "http://127.0.0.1:PORT/" + $0)! }) }
@MainActor func settle(_ s: S, _ c: S.Clip) async {
    let t = Date(); while s.isLoading(c), Date().timeIntervalSince(t) < 8 { try? await Task.sleep(for: .milliseconds(30)) }
}
@main struct Main { @MainActor static func main() async {
    let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let all = S.clips(["", "https://a/1", "https://a/2", "", "https://a/4", "https://a/5"], alts: ["", "https://b/1", "", "", "", ""])
    check(all.count == 6 && all[0] == nil && all[1]?.urls.count == 2 && all[2]?.urls.count == 1, "与图片对齐，备用地址跟上")
    check(S.clips(nil, alts: nil).isEmpty, "普通图文没有动态图")
    check(S.following(all, page: 1, cellular: false) == [all[2]!, all[4]!, all[5]!], "Wi-Fi 备后面三段")
    check(S.following(all, page: 1, cellular: true) == [all[2]!], "流量只备下一张")
    check(S.following(all, page: 2, cellular: true).isEmpty && S.following(all, page: 5, cellular: false).isEmpty, "下一张是照片或已到末尾就不下")
    check(S.upcoming(all, next: true, cellular: false).count == 2 && S.upcoming(all, next: false, cellular: false).count == 1, "Wi-Fi 下一条两段、再后面一段")
    check(S.upcoming(all, next: true, cellular: true).isEmpty && S.upcoming(Array(all.dropFirst()), next: true, cellular: true).count == 1
          && S.upcoming(Array(all.dropFirst()), next: false, cellular: true).isEmpty, "流量只备下一条的第一张")
    func k(_ s: String) -> String { S.key(URL(string: s)!) }
    check(k("https://a/aweme/v1/play/?video_id=x&sign=1") == k("https://b/aweme/v1/play/?video_id=x&sign=2")
          && k("https://a/aweme/v1/play/?video_id=x") != k("https://a/aweme/v1/play/?video_id=y"), "签名变了还认得是同一段")

    let s = S(directory: dir), good = clip("good"), spare = clip("deny1", "spare"), fake = clip("html"), none = clip("deny2")
    s.prefetch([good]); s.prefetch([good]); await settle(s, good)
    check(s.local(good) != nil, "下好存在本地")
    s.prefetch([good]); check(!s.isLoading(good), "有了就不再下")
    s.prefetch([spare]); await settle(s, spare); check(s.local(spare) != nil, "首选被拒：换备用")
    s.prefetch([fake, none]); await settle(s, fake); await settle(s, none)
    check(s.local(fake) == nil && s.local(none) == nil, "网页和被拒的不存")
    s.prefetch([none]); check(!s.isLoading(none), "刚失败的先不重试")
    s.discard(good); check(s.local(good) == nil, "坏文件能删")
    check(await s.clear() && s.local(spare) == nil, "清理缓存")
    let many = (0..<12).map { clip("many\($0)") }; s.prefetch(many)
    for c in many { await settle(s, c) }; try? await Task.sleep(for: .milliseconds(500))
    check(many.filter { s.local($0) != nil }.count == S.maxWaiting && s.local(many[11]) != nil, "排队只留最近几段")
    S.trim(dir, keep: 12_000)
    check(many.filter { s.local($0) != nil }.count == 1, "超过上限从旧的删起")
    exit(bad ? 1 : 0)
} }
'''.replace("PORT", str(srv.server_address[1]))
with tempfile.TemporaryDirectory(prefix="douduo-clips-") as t:
    d = pathlib.Path(t); (d / "t.swift").write_text(code)
    subprocess.run(["swiftc", "-parse-as-library", "-suppress-warnings", str(R / "DYLiveClipStore.swift"), str(R / "DYStorageFiles.swift"),
                    str(d / "t.swift"), "-o", str(d / "t")], check=True)
    rc = subprocess.run([str(d / "t"), str(d / "clips")], timeout=90).returncode
if hits.get("good") != 1: print("FAIL 同一段重复下载", hits.get("good")); rc = 1
print("PASS live clip store" if rc == 0 else "FAIL live clip store"); sys.exit(rc)
