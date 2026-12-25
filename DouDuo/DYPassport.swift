// 旧版「原生登录」留下的会话：cookie 罐、票据和绑定的 EC 密钥。
// App 里已经没有这种登录入口；以前这样登录过的账号还在用，写接口用这把密钥签名（sign-type 0）。
// 网页登录的会话走 DYTicketGuard（HMAC(ecdh_key) sign-type 1）。
import CryptoKit
import Foundation
import WebKit

// MARK: - 自己的 cookie 罐（原生请求用）

@MainActor
final class DYCookieJar {
    static let shared = DYCookieJar()
    private static let key = "douduo_native_cookie_jar_v1"
    private(set) var cookies: [String: String]

    private init() {
        cookies = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    func value(_ name: String) -> String? { cookies[name] }
    func set(_ name: String, _ value: String) { cookies[name] = value; save() }
    func clear() { cookies = [:]; UserDefaults.standard.removeObject(forKey: Self.key) }
    /// 切换账号：整罐换成那个账号存着的
    func replaceAll(_ c: [String: String]) { cookies = c; save() }

    /// 作废原生登录留下的整套会话（cookie 罐 + 票据 + 绑定的 EC 密钥）。
    /// 网页登录 / 切换账号 / 退出时必须调：否则 DYNativeTicket.hasTicket 还是 true，
    /// 读接口拿罐里的旧 sessionid、写接口用旧密钥签名，跟网页里新登录的账号对不上（服务端会作废登录）。
    static func dropNativeSession(reason: String) {
        let had = DYNativeTicket.hasTicket || !shared.cookies.isEmpty
        shared.clear()
        DYNativeTicket.clear()
        DYNativeCookies.invalidate()
        DYTicketStore.invalidate()
        if had { DYLiveModel.log("DDNATIVE session dropped reason=\(reason)") }
    }
    private func save() { UserDefaults.standard.set(cookies, forKey: Self.key); UserDefaults.standard.synchronize() }

    var header: String {
        cookies.filter { !$0.key.hasPrefix("__dd_") }.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
    }

    func pullFromWebKit(tag: String) async {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        var web: [String: String] = [:]
        for c in all where c.domain == "www.douyin.com" { web[c.name] = c.value }
        for c in all where c.domain == ".douyin.com" || c.domain == "douyin.com" { web[c.name] = c.value }
        let identity: Set<String> = ["sessionid", "sessionid_ss", "sid_tt", "sid_guard", "uid_tt", "uid_tt_ss", "sid_ucp_v1", "ssid_ucp_v1"]
        let sameUser = (web["sessionid"] ?? "") == (cookies["sessionid"] ?? "") || (web["sessionid"] ?? "").isEmpty
        var changed: [String] = []
        for (k, v) in web where !v.isEmpty && cookies[k] != v {
            if identity.contains(k) && !sameUser { continue }
            cookies[k] = v
            changed.append(k)
        }
        if !changed.isEmpty { save() }
        DYNativeCookies.invalidate()
        DYTicketStore.invalidate()
        DYLiveModel.log("DDVERIFY cookies-pulled tag=\(tag) same=\(sameUser ? 1 : 0) n=\(changed.count) names=\(changed.sorted().joined(separator: ","))")
    }

}

// MARK: - 调试种子（只在 DEBUG 包；用于把跑通了的会话灌进模拟器做回归，不参与 Release）

@MainActor
enum DYDebugSeed {
    /// Documents/ddseed.json：{"cookies":{...},"ec_priv":"...","ticket":"...","ts_sign":"..."}
    static func applyIfPresent() {
        #if DEBUG
        let fm = FileManager.default
        let url = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddseed.json")
        guard let d = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if let jar = o["cookies"] as? [String: String] {
            for (k, v) in jar { DYCookieJar.shared.set(k, v) }
        }
        if let priv = o["ec_priv"] as? String { UserDefaults.standard.set(priv, forKey: "douduo_native_ec_key_v1") }
        if let tk = o["ticket"] as? String, let ts = o["ts_sign"] as? String,
           let data = try? JSONSerialization.data(withJSONObject: ["ticket": tk, "tsSign": ts]) {
            UserDefaults.standard.set(data, forKey: "douduo_native_ticket_v1")
        }
        try? fm.removeItem(at: url)
        DYLiveModel.log("DDSEED applied jar=\(DYCookieJar.shared.cookies.count) ticket=\(DYNativeTicket.hasTicket)")
        #endif
    }
}

// MARK: - 原生登录账号的浏览器标识

enum DYPassport {
    /// 原生登录时报给抖音的是 Windows Chrome，后面的请求要一直用同一个，换掉会被判环境异常。
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
}

// MARK: - 自己的票据（原生登录后写接口用 ECDSA sign-type 0）

@MainActor
enum DYNativeTicket {
    private static let keyTag = "douduo_native_ec_key_v1"
    private static let ticketTag = "douduo_native_ticket_v1"

    struct Ticket: Codable {
        var ticket: String
        var tsSign: String
        var serverCert: String?
        var clientCert: String?
        var session: String?
    }

    private static var cachedKey: P256.Signing.PrivateKey?

    /// 本机自己生成的 P-256 密钥（登录时交给抖音绑定；PKCS#8 base64 存本地）
    static func key() -> P256.Signing.PrivateKey? {
        if let k = cachedKey { return k }
        if let b64 = UserDefaults.standard.string(forKey: keyTag), let d = Data(base64Encoded: b64),
           let k = try? P256.Signing.PrivateKey(derRepresentation: d) {
            cachedKey = k
            return k
        }
        let k = P256.Signing.PrivateKey()
        UserDefaults.standard.set(k.derRepresentation.base64EncodedString(), forKey: keyTag)
        UserDefaults.standard.synchronize()
        cachedKey = k
        return k
    }

    static var publicPoint: String { key()?.publicKey.x963Representation.base64EncodedString() ?? "" }

    private static func parse(_ raw: String) -> (String, String)? {
        let decoded = raw.replacingOccurrences(of: "+", with: "%2B").removingPercentEncoding ?? raw
        guard let d = Data(base64Encoded: decoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/"))
            ?? Data(base64Encoded: decoded),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let ticket = o["ticket"] as? String, !ticket.isEmpty,
              let ts = o["ts_sign"] as? String, !ts.isEmpty else { return nil }
        return (ticket, ts)
    }

    private static func save(_ t: Ticket) {
        if let d = try? JSONEncoder().encode(t) { UserDefaults.standard.set(d, forKey: ticketTag); UserDefaults.standard.synchronize() }
    }

    static var saved: Ticket? {
        let raw = UserDefaults.standard.object(forKey: ticketTag)
        // 正常存的是 Data；早期调试种子/外部写入可能留下 JSON 字符串，两种都认，认出后统一改存 Data
        let d: Data? = (raw as? Data) ?? (raw as? String).flatMap { $0.data(using: .utf8) }
        if let d, let t = try? JSONDecoder().decode(Ticket.self, from: d) {
            if raw is String { save(t); DYLiveModel.log("DDNATIVE ticket migrated string→data") }
            return t
        }
        if raw != nil { DYLiveModel.log("DDNATIVE ticket unreadable type=\(String(describing: type(of: raw!)))") }
        // 兜底：重装/更新后偏好设置偶尔没及时读到，但 cookie 罐里还留着抖音回的票据，从罐里恢复（密钥也必须还在）
        guard UserDefaults.standard.string(forKey: keyTag) != nil,
              let raw = DYCookieJar.shared.value("bd_ticket_guard_server_data"), let p = parse(raw) else { return nil }
        let t = Ticket(ticket: p.0, tsSign: p.1)
        save(t)
        DYLiveModel.log("DDNATIVE ticket restored-from-jar")
        return t
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: ticketTag)
        UserDefaults.standard.removeObject(forKey: keyTag)
        cachedKey = nil
    }

    static var hasTicket: Bool { saved != nil }

    /// 切换账号：导出这次原生登录的票据（原样 JSON）和私钥。没有完整的一份返回 nil。
    static func exportState() -> (ticket: Data, key: String)? {
        guard let t = saved, let d = try? JSONEncoder().encode(t),
              let k = UserDefaults.standard.string(forKey: keyTag), !k.isEmpty else { return nil }
        return (d, k)
    }

    /// 切换账号：换成那个账号存着的票据和私钥
    static func importState(ticket: Data, key: String) {
        cachedKey = nil
        UserDefaults.standard.set(key, forKey: keyTag)
        UserDefaults.standard.set(ticket, forKey: ticketTag)
        UserDefaults.standard.synchronize()
    }

    /// 票据/密钥不可用时的原因（只用于日志，不含密钥内容）
    static var debugWhy: String {
        guard let t = saved else { return "no-ticket" }
        guard let k = key() else { return "no-key" }
        return t.ticket.isEmpty ? "empty-ticket" : "ok:\(k.publicKey.x963Representation.count)"
    }

    /// path 的写签名头（sign-type 0：用登录时绑定的私钥签 ticket+path+timestamp，DER 格式）
    static func headers(path: String, now: Int = Int(Date().timeIntervalSince1970)) -> [String: String]? {
        guard let t = saved, let k = key() else { return nil }
        let payload = "ticket=\(t.ticket)&path=\(path)&timestamp=\(now)"
        guard let sig = try? k.signature(for: Data(payload.utf8)).derRepresentation.base64EncodedString() else { return nil }
        let client = #"{"ts_sign":"\#(t.tsSign)","req_content":"ticket,path,timestamp","req_sign":"\#(sig)","timestamp":\#(now)}"#
        return [
            "bd-ticket-guard-ree-public-key": publicPoint,
            "bd-ticket-guard-version": "2",
            "bd-ticket-guard-iteration-version": "1",
            "bd-ticket-guard-web-version": t.tsSign.hasPrefix("ts.1") ? "1" : "2",
            "bd-ticket-guard-web-sign-type": "0",
            "bd-ticket-guard-client-data": Data(client.utf8).base64EncodedString(),
        ]
    }
}
