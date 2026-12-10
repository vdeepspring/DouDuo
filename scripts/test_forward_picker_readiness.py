#!/usr/bin/env python3
"""Exercise the production open loop with independent website and cache readiness."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT / 'DouDuo/DouyinMessages.swift').read_text()
start = source.index('    private func openPanel() {')
end = source.index('    func webView(', start)
opening = source[start:end]
start = source.index('    func applyPicker() {')
end = source.index('    private struct PickEvent', start)
picker = source[start:end].replace('func applyPicker()', 'func applyPickerImpl()').replace(
    'try? await Task.sleep(for: .milliseconds(300))', 'await Task.yield()')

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
    var state = "ready"
    var onOpen: (() -> Void)?
    var duringCacheRead: (() -> Void)?
    var duringPickerRead: (() -> Void)?
    var pickerChecks = 0
    var rowsAtCheck = 1
    func evaluateJavaScript(_ script: String) async throws -> Any? {
        onOpen?()
        return "{\"state\":\"\(state)\"}"
    }
    enum World { case page }
    func callAsyncJavaScript(_ script: String, arguments: [String: Any], contentWorld: World) async throws -> Any? {
        if arguments["cfg"] != nil {
            pickerChecks += 1
            duringPickerRead?()
            return pickerChecks >= rowsAtCheck ? 1 : 0
        }
        duringCacheRead?()
        return "{\"state\":\"not-ready\"}"
    }
}
@MainActor final class Model {
    static let openPanelJS = "open"
    var opening: Task<Void, Never>?
    let fullPage = false, nativeOnly = true, sending = false
    var loading = true, loginRequired = false, bridgeFailed = false, readyForSend = false, captchaAsked = false
    var message = "", accountScope = "account", expectedID = "123"
    var navigationGeneration = UUID()
    let web: Web? = Web()
    var contacts: [Contact] = []
    var pickerReady = false
    var pickerAttempts = 0
    var pickerApply: Task<Void, Never>?
    var pickerStyle: [String: Any]? = [:]
    func applyPicker() { pickerAttempts += 1; applyPickerImpl() }
    func onCaptchaPage() async -> Bool { false }
    func passCaptcha(generation: UUID, account: String, work: String) async {}
    func run() { openPanel() }
    // OPENING
    // PICKER
}
@main struct Runner {
    @MainActor static func main() async {
        let current = Model()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            current.web?.duringCacheRead = {
                guard current.pickerAttempts == 1 else {
                    print("FAIL: current website picker still waits for native contact cache")
                    exit(1)
                }
                current.web?.duringCacheRead = nil
                current.opening?.cancel()
                done.resume()
            }
            current.run()
        }
        let stale = Model()
        stale.web?.onOpen = { stale.navigationGeneration = UUID() }
        stale.run()
        await stale.opening?.value
        guard stale.pickerAttempts == 0 else { print("FAIL: stale navigation can open the picker"); exit(1) }
        let previousWork = Model()
        previousWork.web?.url = URL(string: "https://www.douyin.com/video/456")
        previousWork.web?.duringCacheRead = { previousWork.opening?.cancel() }
        previousWork.run()
        await previousWork.opening?.value
        guard previousWork.pickerAttempts == 0 else { print("FAIL: picker opened for previous work"); exit(1) }
        let loggedOut = Model()
        loggedOut.web?.state = "login"
        loggedOut.run()
        await loggedOut.opening?.value
        guard loggedOut.pickerAttempts == 0 && loggedOut.loginRequired else {
            print("FAIL: login state must not show the picker"); exit(1)
        }
        let delayed = Model()
        delayed.web?.rowsAtCheck = 25
        delayed.applyPicker()
        await delayed.pickerApply?.value
        let switched = Model()
        switched.web?.duringPickerRead = { [weak switched] in switched?.expectedID = "456" }
        switched.applyPicker()
        await switched.pickerApply?.value
        let redirected = Model()
        redirected.web?.duringPickerRead = { [weak redirected] in
            redirected?.web?.url = URL(string: "https://www.douyin.com/video/456")
        }
        redirected.applyPicker()
        await redirected.pickerApply?.value
        if !delayed.pickerReady { print("FAIL: late website rows never appeared without a cache result") }
        if switched.pickerReady || redirected.pickerReady { print("FAIL: obsolete work result marked picker ready") }
        guard delayed.pickerReady && !switched.pickerReady && !redirected.pickerReady else { exit(1) }
        print("PASS: picker opens before cache scan, accepts late rows, and rejects login and stale work")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='forward-picker-') as tmp:
    swift = Path(tmp) / 'Harness.swift'
    exe = Path(tmp) / 'forward-picker'
    swift.write_text(harness.replace('    // OPENING', opening).replace('    // PICKER', picker))
    subprocess.run(['swiftc', '-parse-as-library', str(swift), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True, timeout=10)
