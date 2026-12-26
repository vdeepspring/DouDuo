import Combine
import Foundation
import Security

/// App 推荐（OpenDy）专用独立登录。
/// 登录态单独存在 Keychain（与主 App 的关注、私信、评论、点赞完全隔离），
/// 即使 OpenDy 专用登录被抖音风控作废，也不会影响主账号。
@MainActor
final class DYOpenDyLogin: ObservableObject {
    static let shared = DYOpenDyLogin()

    /// 会交给 OpenDy 的几项，与 SDK 的 authCookieNames 一致
    nonisolated static let names = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard", "uid_tt", "uid_tt_ss",
                                    "passport_csrf_token", "passport_csrf_token_default", "odin_tt", "ttwid",
                                    "passport_fe_beating_status", "store-region", "store-region-src"]

    struct Store {
        var load: () -> Data?
        var save: (Data) -> Void
        var delete: () -> Void

        private static let service = "com.douduo.opendy.login"
        private static let account = "session"

        private static var baseQuery: [String: Any] {
            [kSecClass as String: kSecClassGenericPassword,
             kSecAttrService as String: service,
             kSecAttrAccount as String: account]
        }

        static let keychain = Store(
            load: {
                var q = baseQuery
                q[kSecReturnData as String] = true
                q[kSecMatchLimit as String] = kSecMatchLimitOne
                var out: CFTypeRef?
                let st = SecItemCopyMatching(q as CFDictionary, &out)
                return st == errSecSuccess ? out as? Data : nil
            },
            save: { data in
                let q = baseQuery
                let attrs: [String: Any] = [
                    kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]
                var st = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
                if st == errSecItemNotFound {
                    st = SecItemAdd(q.merging(attrs) { $1 } as CFDictionary, nil)
                }
                if st != errSecSuccess { DYLiveModel.log("DDOPENDY keychain save status=\(st)") }
            },
            delete: {
                SecItemDelete(baseQuery as CFDictionary)
            }
        )
    }

    private struct SavedSession: Codable {
        var cookies: [String: String]
        var uid: String
    }

    /// 专用登录刚发现失效
    let expired = PassthroughSubject<Void, Never>()
    /// 专用登录刚登录或退出，通知推荐流刷新
    let changed = PassthroughSubject<Void, Never>()
    /// 是否已登录 App 推荐专用账号
    @Published private(set) var signedIn = false
    /// 专用账号 UID（可选，用于设置页展示）
    @Published private(set) var uid = ""

    private var store: Store
    private var stored: [String: String] = [:]
    private var checkedSession = ""
    private var checks = 0
    private var nextCheck = Date.distantPast

    init(store: Store = .keychain) {
        self.store = store
        reloadFromStore()
    }

    /// 测试用：替换持久化存储并重新加载
    func useStore(_ store: Store) {
        self.store = store
        reloadFromStore()
    }

    private func reloadFromStore() {
        checkedSession = ""
        checks = 0
        nextCheck = .distantPast
        if let data = store.load(),
           let saved = try? JSONDecoder().decode(SavedSession.self, from: data) {
            let filtered = Self.filter(saved.cookies)
            if !(filtered["sessionid"] ?? "").isEmpty {
                stored = filtered
                uid = saved.uid
                signedIn = true
                return
            }
        }
        stored = [:]
        uid = ""
        signedIn = false
    }

    private static func filter(_ raw: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for name in names {
            if let v = raw[name]?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
                out[name] = v
            }
        }
        return out
    }

    private func persist() {
        guard !stored.isEmpty, !(stored["sessionid"] ?? "").isEmpty else {
            store.delete()
            return
        }
        if let data = try? JSONEncoder().encode(SavedSession(cookies: stored, uid: uid)) {
            store.save(data)
        }
    }

    /// 当前专用登录 Cookie。未登录专用账号时返回空（OpenDy 按访客请求，绝不碰主账号登录）
    func cookies() async -> [String: String] {
        guard signedIn, !(stored["sessionid"] ?? "").isEmpty else { return [:] }
        return stored
    }

    /// 保存独立登录页拿到的专用 Cookie
    func save(cookies raw: [String: String], uid: String = "") {
        let filtered = Self.filter(raw)
        guard !(filtered["sessionid"] ?? "").isEmpty else { return }
        stored = filtered
        self.uid = uid
        signedIn = true
        checkedSession = ""
        checks = 0
        nextCheck = .distantPast
        persist()
        DYOpenDy.reset()
        changed.send()
    }

    /// 退出专用登录（不影响主 App 的关注、私信、评论）
    func signOut(notify: Bool = true) {
        stored = [:]
        uid = ""
        signedIn = false
        checkedSession = ""
        checks = 0
        nextCheck = .distantPast
        store.delete()
        DYOpenDy.reset()
        if notify { changed.send() }
    }

    /// 服务端通过 Set-Cookie 换发了新认证 Cookie 时，仅更新 OpenDy 专用存储
    func applyRenewed(_ renewed: [String: String]) async {
        guard signedIn else { return }
        let filtered = Self.filter(renewed)
        guard !filtered.isEmpty else { return }
        var updated = false
        for (k, v) in filtered where stored[k] != v {
            stored[k] = v
            updated = true
        }
        guard updated else { return }
        if let newSession = filtered["sessionid"], !newSession.isEmpty, checkedSession != newSession {
            checkedSession = newSession
        }
        persist()
    }

    /// 登录失效后推荐照样能翻，只是不再按账号推荐，看回包发现不了，要单独问。
    /// 刚登录时几秒一次，稳定后十分钟一次；`now` 表示回包已经不对劲，马上问。
    func verify(_ cookies: [String: String], now: Bool) {
        let session = cookies["sessionid"] ?? ""
        guard signedIn, !session.isEmpty, stored["sessionid"] == session else { return }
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
            if answer.hasPrefix("account:"), uid.isEmpty, stored["sessionid"] == session {
                uid = String(answer.dropFirst("account:".count))
                persist()
            }
            guard lost, signedIn, stored["sessionid"] == session else { return }
            signOut(notify: false)
            DYOpenDy.resume()
            expired.send()
        }
    }

    /// 抖音的全部 Cookie。www 与根域同名时以根域为准
    nonisolated static func pick(_ jar: [HTTPCookie]) -> [String: String] {
        var map: [String: String] = [:]
        for domains in [["www.douyin.com"], [".douyin.com", "douyin.com"]] {
            for c in jar where domains.contains(c.domain) && !c.value.isEmpty { map[c.name] = c.value }
        }
        return map
    }
}
