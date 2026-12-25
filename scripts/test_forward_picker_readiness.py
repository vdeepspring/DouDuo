#!/usr/bin/env python3
"""Exercise the production open loop with independent website and cache readiness."""
from source_files import read_source
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = read_source(ROOT / 'DouDuo/DouyinMessages.swift')
start = source.index('    private func openPanel() {')
end = source.index('    func webView(', start)
opening = source[start:end]
harness = r'''
import Foundation
func CACurrentMediaTime() -> Double { 0 }
enum DYLiveModel { static func log(_ line: String) {} }
struct Contact { let kind: Int; let id: String }
struct Snapshot: Decodable {
    let state: String
    let isDelta: Bool? = nil
    let removed: [String]? = nil
    let revision: String? = nil
    var items: [Contact] { [] }
    enum CodingKeys: String, CodingKey { case state }
}
@MainActor final class DYPeopleCache {
    static let shared = DYPeopleCache()
    let scope = "account"
    let hasContactsSnapshot = false
    var contacts: [Contact] = []
    func mergeContacts(_ contacts: [Contact], scope: String, complete: Bool) {}
}
extension Contact: Equatable {}
@MainActor final class Web {
    var url = URL(string: "https://www.douyin.com/video/123")
    let window: Int? = 1
    let frame = (width: 0, height: 0)
    let isLoading = false
    var state = "ready", read = "ready"
    var onOpen: (() -> Void)?
    var duringCacheRead: (() -> Void)?
    func evaluateJavaScript(_ script: String) async throws -> Any? {
        onOpen?()
        return "{\"state\":\"\(state)\"}"
    }
    enum World { case page }
    func callAsyncJavaScript(_ script: String, arguments: [String: Any], contentWorld: World) async throws -> Any? {
        duringCacheRead?()
        return "{\"state\":\"\(read)\"}"
    }
}
@MainActor final class Model {
    static let openPanelJS = "open"
    var opening: Task<Void, Never>?
    let fullPage = false, nativeOnly = true
    var loading = true, loginRequired = false, bridgeFailed = false, readyForSend = false, captchaAsked = false
    var presented = true
    var message = "", accountScope = "account", expectedID = "123"
    var navigationGeneration = UUID()
    let web: Web? = Web()
    var contacts: [Contact] = []
    let layoutFixture = false
    func onCaptchaPage() async -> Bool { false }
    func passCaptcha(generation: UUID, account: String, work: String) async {}
    func run() { openPanel() }
    // OPENING
}
@main struct Runner {
    @MainActor static func main() async {
        let current = Model()
        current.run()
        await current.opening?.value
        guard current.readyForSend else { print("FAIL: ready page not usable"); exit(1) }
        // 网页壳子好了，但分享组件还绑着上一条：不能算就绪，换过来后才算
        let switching = Model()
        switching.web?.read = "wrong-work"
        var reads = 0
        switching.web?.duringCacheRead = {
            reads += 1
            guard !switching.readyForSend else { print("FAIL: ready while bound to the previous work"); exit(1) }
            if reads == 2 { switching.web?.read = "ready" }
        }
        switching.run()
        await switching.opening?.value
        guard reads == 2, switching.readyForSend else { print("FAIL: work switch never became ready"); exit(1) }
        let stale = Model()
        stale.web?.onOpen = { stale.navigationGeneration = UUID() }
        stale.run()
        await stale.opening?.value
        guard !stale.readyForSend else { print("FAIL: stale navigation can become ready"); exit(1) }
        let previousWork = Model()
        previousWork.web?.url = URL(string: "https://www.douyin.com/video/456")
        previousWork.web?.duringCacheRead = { previousWork.opening?.cancel() }
        previousWork.run()
        await previousWork.opening?.value
        guard !previousWork.readyForSend else { print("FAIL: ready for previous work"); exit(1) }
        let loggedOut = Model()
        loggedOut.web?.state = "login"
        loggedOut.run()
        await loggedOut.opening?.value
        guard !loggedOut.readyForSend && loggedOut.loginRequired else {
            print("FAIL: login state must not be ready"); exit(1)
        }
        print("PASS: ready only for the current work; login and stale navigation rejected")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='forward-picker-') as tmp:
    swift = Path(tmp) / 'Harness.swift'
    exe = Path(tmp) / 'forward-picker'
    swift.write_text(harness.replace('    // OPENING', opening))
    subprocess.run(['swiftc', '-parse-as-library', str(swift), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=10)
