import Combine
import SwiftUI
import WebKit

/// App 推荐（OpenDy）单独用的一份抖音登录，按账号存在钥匙串里。
/// 真机上抖音会作废交给 OpenDy 的那份登录，但不动同一账号的其他登录（见 docs/opendy-login-revoked.md），
/// 所以 OpenDy 只能用这里的，任何时候都不能改用网页那份。
@MainActor
final class DYOpenDyLogin: ObservableObject {
    static let shared = DYOpenDyLogin()

    struct Saved: Codable, Equatable {
        var cookies: [String: String] = [:]
        var lost = false
    }
    enum State { case none, ready, lost }

    /// 与 SDK 的 authCookieNames 一致
    nonisolated static let names = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard", "uid_tt", "uid_tt_ss",
                                    "passport_csrf_token", "passport_csrf_token_default", "odin_tt", "ttwid",
                                    "passport_fe_beating_status", "store-region", "store-region-src"]

    /// 刚发现登录失效
    let expired = PassthroughSubject<Void, Never>()
    private var checkedSession = ""
    private var checks = 0
    private var nextCheck = Date.distantPast

    nonisolated static func key(_ uid: String) -> String { uid + "#opendy" }

    func state(_ uid: String?) -> State {
        guard let saved = uid.flatMap(load) else { return .none }
        return saved.lost ? .lost : .ready
    }

    /// 没登录或已失效就是空的，OpenDy 按不带账号请求
    func cookies(_ uid: String?) -> [String: String] {
        guard let saved = uid.flatMap(load), !saved.lost else { return [:] }
        return saved.cookies
    }

    /// 单独的登录页登录成功后存下来。返回 nil 表示存好了，否则是给用户看的原因。
    func adopt(_ jar: [HTTPCookie]) async -> String? {
        guard let uid = DYAccountStore.shared.currentID else { return "请先登录抖音，再登录 App 推荐" }
        let cookies = Self.pick(jar)
        let session = cookies["sessionid"] ?? ""
        guard !session.isEmpty, await DYLoginState.sessionValue() != session else { return "没有拿到单独的登录，请重试" }
        switch await DYOpenDy.account(cookies) {
        case "account:" + uid: break
        case let other where other.hasPrefix("account:"): return "这不是当前的抖音账号，请用同一个账号登录"
        case "login": return "抖音没有认可这次登录，请重试"
        default: break  // 网络不好没问到：先存下，用的时候还会核对
        }
        store(Saved(cookies: cookies), uid)
        DYOpenDy.reset()
        DYLiveModel.log("DDOPENDY login saved fields=\(cookies.count)")
        return nil
    }

    func clear(_ uid: String) {
        DYAccountStore.keychainDelete(account: Self.key(uid))
        objectWillChange.send()
        DYOpenDy.reset()
    }

    /// 抖音回包换了哪些 Cookie，照着存。已经换过登录的旧回包不算。
    func update(_ uid: String, session: String, received: [String: String]) {
        guard var saved = load(uid), !saved.lost, saved.cookies["sessionid"] == session else { return }
        let merged = saved.cookies.merging(received.filter { Self.names.contains($0.key) && !$0.value.isEmpty }) { $1 }
        guard merged != saved.cookies else { return }
        saved.cookies = merged
        store(saved, uid)
    }

    /// 登录失效后推荐照样能翻，只是不再按账号推荐，看回包发现不了，要单独问。
    /// 刚登录时几秒一次，稳定后十分钟一次；`now` 表示回包已经不对劲，马上问。
    func verify(_ uid: String, now: Bool) {
        let cookies = cookies(uid), session = cookies["sessionid"] ?? ""
        guard !session.isEmpty else { return }
        if checkedSession != session { (checkedSession, checks, nextCheck) = (session, 0, .distantPast) }
        guard now || Date() >= nextCheck else { return }
        checks += 1
        nextCheck = Date().addingTimeInterval(checks < 6 ? 5 : 600)
        Task {
            var answer = await DYOpenDy.account(cookies)
            if Self.rejected(answer, uid) {  // 偶尔答错，隔两秒再确认
                try? await Task.sleep(for: .seconds(2))
                answer = await DYOpenDy.account(cookies)
            }
            let lost = Self.rejected(answer, uid)
            DYLiveModel.log("DDOPENDY login=\(lost ? "LOST" : answer.hasPrefix("account:") ? "ok" : answer) check=\(checks)")
            guard lost, load(uid)?.cookies["sessionid"] == session else { return }
            store(Saved(lost: true), uid)
            DYOpenDy.resume()
            expired.send()
        }
    }

    nonisolated static func rejected(_ answer: String, _ uid: String) -> Bool {
        answer == "login" || answer.hasPrefix("account:") && answer != "account:" + uid
    }

    /// www 与根域同名时以根域为准，跟网页登录同一套规则
    nonisolated static func pick(_ jar: [HTTPCookie]) -> [String: String] {
        var map: [String: String] = [:]
        for domains in [["www.douyin.com"], [".douyin.com", "douyin.com"]] {
            for c in jar where domains.contains(c.domain) && names.contains(c.name) && !c.value.isEmpty { map[c.name] = c.value }
        }
        return map
    }

    private func load(_ uid: String) -> Saved? {
        DYAccountStore.keychainGet(account: Self.key(uid), quiet: true).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
    }

    private func store(_ saved: Saved, _ uid: String) {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        DYAccountStore.keychainSet(data, account: Self.key(uid))
        objectWillChange.send()
    }
}
