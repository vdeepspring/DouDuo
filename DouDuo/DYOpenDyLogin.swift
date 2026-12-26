import Combine
import CryptoKit
import SwiftUI
import WebKit

/// App 推荐（OpenDy）和消息、关注共用同一份抖音登录，跟 MyDouyin 一样。
/// 旧登录页产生的登录交给 OpenDy 后，真机上会很快被抖音作废（见 docs/opendy-login-revoked.md），
/// 所以只交在现在的登录页（DYAppLoginScreen）上登录的；之前的登录照常用，推荐不带账号。
@MainActor
final class DYOpenDyLogin: ObservableObject {
    static let shared = DYOpenDyLogin()
    private static let approvedKey = "douduo_opendy_sessions_v1"

    /// 会交给 OpenDy 的几项，与 SDK 的 authCookieNames 一致
    nonisolated static let names = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard", "uid_tt", "uid_tt_ss",
                                    "passport_csrf_token", "passport_csrf_token_default", "odin_tt", "ttwid",
                                    "passport_fe_beating_status", "store-region", "store-region-src"]

    /// 刚发现登录失效
    let expired = PassthroughSubject<Void, Never>()
    /// 已登录，但这份登录是旧登录页留下的，推荐还没按账号来
    @Published private(set) var stale = false
    private var checkedSession = ""
    private var checks = 0
    private var nextCheck = Date.distantPast

    /// 只记摘要，不存登录本身；多账号各有一份，留最近 20 个
    private var approved: [String] {
        get { UserDefaults.standard.stringArray(forKey: Self.approvedKey) ?? [] }
        set {
            UserDefaults.standard.set(Array(newValue.suffix(20)), forKey: Self.approvedKey)
        }
    }

    nonisolated private static func digest(_ session: String) -> String {
        SHA256.hash(data: Data(session.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func approve(_ session: String) {
        let id = Self.digest(session)
        approved = approved.filter { $0 != id } + [id]
    }

    func allows(_ session: String) -> Bool { !session.isEmpty && approved.contains(Self.digest(session)) }

    /// 当前登录。没登录、旧登录或已失效就是空的，OpenDy 按不带账号请求
    func cookies() async -> [String: String] {
        let map = await DYNativeCookies.load(maxAge: 0).map
        let session = map["sessionid"] ?? "", allowed = allows(session)
        if stale != (!session.isEmpty && !allowed) { stale.toggle() }
        return allowed ? map : [:]
    }

    /// 服务端通过 Set-Cookie 换发了新认证 Cookie 时，放行新 sessionid 并写回共享 Cookie 存储
    func applyRenewed(_ renewed: [String: String]) async {
        let filtered = renewed.filter { Self.names.contains($0.key) && !$0.value.isEmpty }
        guard !filtered.isEmpty else { return }
        if let newSession = filtered["sessionid"], !newSession.isEmpty {
            approve(newSession)
        }
        await DYNativeCookies.setCookies(filtered)
    }

    /// 登录失效后推荐照样能翻，只是不再按账号推荐，看回包发现不了，要单独问。
    /// 刚登录时几秒一次，稳定后十分钟一次；`now` 表示回包已经不对劲，马上问。
    func verify(_ cookies: [String: String], now: Bool) {
        let session = cookies["sessionid"] ?? ""
        guard allows(session) else { return }
        if checkedSession != session { (checkedSession, checks, nextCheck) = (session, 0, .distantPast) }
        guard now || Date() >= nextCheck else { return }
        checks += 1
        nextCheck = Date().addingTimeInterval(checks < 6 ? 5 : 600)
        Task {
            var answer = await DYNative.account(cookies)
            if answer == "login" {  // 偶尔答错，隔两秒再确认
                try? await Task.sleep(for: .seconds(2))
                answer = await DYNative.account(cookies)
            }
            let lost = answer == "login"
            DYLiveModel.log("DDOPENDY login=\(lost ? "LOST" : answer.hasPrefix("account:") ? "ok" : answer) check=\(checks)")
            guard lost, allows(session) else { return }
            approved = approved.filter { $0 != Self.digest(session) }
            DYOpenDy.resume()
            expired.send()
        }
    }

    /// 抖音的全部 Cookie。www 与根域同名时以根域为准，跟 DYNativeCookies 同一套规则
    nonisolated static func pick(_ jar: [HTTPCookie]) -> [String: String] {
        var map: [String: String] = [:]
        for domains in [["www.douyin.com"], [".douyin.com", "douyin.com"]] {
            for c in jar where domains.contains(c.domain) && !c.value.isEmpty { map[c.name] = c.value }
        }
        return map
    }
}
