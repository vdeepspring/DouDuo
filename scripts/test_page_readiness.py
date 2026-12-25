#!/usr/bin/env python3
"""Exercise DouyinBridge navigation callbacks without WebKit, network or wall-clock delays."""
from source_files import read_source
from pathlib import Path
import subprocess
import tempfile

feed = read_source(Path(__file__).resolve().parents[1] / "DouDuo/DouyinFeedView.swift")
start = feed.index("    func webView(_ webView: WKWebView, didCommit navigation:")
end = feed.index("    #if DEBUG\n    private static var hookProbeStarted", start)
pending = feed.index("    private func markSignPending()")
methods = feed[start:end] + feed[pending:feed.index("\n    }", pending) + len("\n    }")]

swift = r"""
import Foundation
import CoreGraphics

class WKNavigation {}
class WKWebView {
    var frame = CGRect.zero
    var evaluations = 0
    func evaluateJavaScript(_ script: String, completionHandler: (Any?, Error?) -> Void) {
        evaluations += 1
    }
}
enum DDPerfExperiment { static func on(_ key: String) -> Bool { false } }
enum DYChatWebSession { static let freezeJS = "" }
enum DYLiveModel { static func log(_ message: String) {} }

@MainActor final class Bridge {
    let startURL: URL
    let web = WKWebView()
    static let quietPageJS = "quiet"
    var ready = true, signReady = true, signGen = 1, pageFailCount = 0
    var signStartedAt = Date()
    var released = 0
    var duringHooks: () -> Void = {}
    var duringSigning: () -> Void = {}

    // Drive the delayed block and the following task independently.
    var delayed: () -> Void = {}
    var work: @MainActor () async -> Void = {}
    var DispatchQueue: Bridge { self }
    var main: Bridge { self }
    func asyncAfter(deadline: DispatchTime, execute: @escaping () -> Void) { delayed = execute }
    func Task(_ action: @escaping @MainActor () async -> Void) { work = action }
    func releaseReadyWaiters() { released += 1 }
    func waitWriteHooks(seconds: Double) async -> Bool { duringHooks(); return true }
    func writeHookState() async -> String { "ready" }
    func finishSigning(gen: Int) async {
        duringSigning()
        if gen == signGen { signReady = true }
    }
    init(_ host: String = "www.douyin.com") { startURL = URL(string: "https://" + host)! }
    func commit() { webView(web, didCommit: WKNavigation()) }
    func finish() { webView(web, didFinish: WKNavigation()) }
""" + methods + r"""
}

@main struct Tests {
    @MainActor static func main() async {
        let page = Bridge()
        page.commit()
        precondition(!page.ready && !page.signReady && page.signGen == 2)
        page.finish()
        page.commit()
        page.delayed()
        precondition(!page.ready && !page.signReady && page.released == 0)
        page.finish()
        page.delayed()
        await page.work()
        precondition(page.ready && page.signReady && page.released == 1 && page.web.evaluations == 1)

        for stage in ["scheduled", "hooks", "signing"] {
            let race = Bridge()
            race.commit()
            race.finish()
            race.delayed()
            if stage == "scheduled" { race.commit() }
            if stage == "hooks" { race.duringHooks = { race.commit() } }
            if stage == "signing" { race.duringSigning = { race.commit() } }
            await race.work()
            precondition(!race.ready && !race.signReady && race.web.evaluations == 0, stage)
        }
        let live = Bridge("live.douyin.com")
        live.commit()
        precondition(live.ready && live.signGen == 1)
    }
}
"""
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "Readiness.swift"
    binary = Path(directory) / "readiness"
    source.write_text(swift)
    subprocess.run(["swiftc", "-parse-as-library", str(source), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
print("PASS: page replacement, stale callbacks, current document and live page")
