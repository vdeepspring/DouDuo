// 统一通知（抖多 / 果多 / 一键签 / 音多共用一份 dl.oneduo.app/oneduo/notices.json，发布用 oneduo-release/notice.py）。
// 规则跟音多一致：新通知（popup 不为 false、没弹过、没读过）打开 App 时弹一次；设置 →「通知」看历史，未读有红点。
// 只在屏幕上没有别的弹窗 / 全屏页时才弹（不打断更新提示、播放），这次没弹成下次打开再弹。
import SwiftUI
import UIKit

struct ODNotice: Codable, Identifiable, Equatable {
    let id: String
    let title: String
    let body: String
    var date: String?
    /// 点按钮去哪：抖音视频 / 主页链接、网页；空 = 只看文字
    var url: String?
    /// 按钮文字，默认「去看看」
    var action: String?
    /// 打开 App 弹一次（默认是）；false 只进列表、亮红点
    var popup: Bool?
    /// 只发给哪些 App（douduo / guoduo / oneduo / yinduo）；空 = 全部
    var apps: [String]?
    /// 按 App 限版本，如 {"douduo": "<2.3.0"}；没写 = 全部版本
    var versions: [String: String]?

    var link: URL? { url.flatMap { URL(string: $0.trimmingCharacters(in: .whitespaces)) } }
    var bodyText: AttributedString {
        (try? AttributedString(markdown: body, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(body)
    }
}

@MainActor
final class ODNoticeStore: ObservableObject {
    static let shared = ODNoticeStore()
    /// 本 App 在通知里的名字
    static let app = "douduo"
    static let url = URL(string: "https://dl.oneduo.app/oneduo/notices.json")!
    /// App 自己能打开的链接（抖多：抖音视频 / 主页在抖多里开），返回 false 再交给系统
    static var openInApp: ((URL) -> Bool)?

    @Published private(set) var items: [ODNotice] = []
    @Published var popup: ODNotice?
    @Published private var readIDs: [String]

    private static let readKey = "od_notice_read_v1"
    private static let shownKey = "od_notice_shown_v1"
    private static let cacheKey = "od_notice_cache_v1"
    private static let fetchedKey = "od_notice_fetched_at"
    private var loading = false

    var unread: Int { items.filter { !readIDs.contains($0.id) }.count }
    func isRead(_ n: ODNotice) -> Bool { readIDs.contains(n.id) }

    private init() {
        readIDs = UserDefaults.standard.stringArray(forKey: Self.readKey) ?? []
        if let d = UserDefaults.standard.data(forKey: Self.cacheKey),
           let list = try? JSONDecoder().decode([ODNotice].self, from: d) {
            items = list
        }
    }

    func markRead(_ n: ODNotice) { markRead([n.id]) }
    func markAllRead() { markRead(items.map(\.id)) }
    private func markRead(_ ids: [String]) {
        let add = ids.filter { !readIDs.contains($0) }
        guard !add.isEmpty else { return }
        readIDs = Array((readIDs + add).suffix(300))
        UserDefaults.standard.set(readIDs, forKey: Self.readKey)
    }

    /// 拉一次（最多 10 分钟一次，force 不限）
    func refresh(force: Bool = false) async {
        var source = Self.url
        var force = force
        #if DEBUG
        // 调试：OD_NOTICE_URL 指到本机文件服务，每次都拉
        if let s = ProcessInfo.processInfo.environment["OD_NOTICE_URL"], let u = URL(string: s) { source = u; force = true }
        #endif
        let last = UserDefaults.standard.double(forKey: Self.fetchedKey)
        guard !loading, force || Date().timeIntervalSince1970 - last > 600 else { return }
        loading = true
        defer { loading = false }
        var req = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.fetchedKey)
        // 404 = 还没发过任何通知
        let list = code == 200 ? Self.parse(data) : (code == 404 ? [] : nil)
        guard let list else { return }
        let mine = list.filter { Self.applies($0, app: Self.app, version: Self.version) }
        if mine != items { items = mine }
        if let d = try? JSONEncoder().encode(mine) { UserDefaults.standard.set(d, forKey: Self.cacheKey) }
    }

    /// 该弹的下一条（没弹过、没读过、popup 不为 false）
    var pending: ODNotice? {
        let shown = UserDefaults.standard.stringArray(forKey: Self.shownKey) ?? []
        return items.first { $0.popup != false && !shown.contains($0.id) && !readIDs.contains($0.id) }
    }

    func present(_ n: ODNotice) {
        var shown = UserDefaults.standard.stringArray(forKey: Self.shownKey) ?? []
        shown = Array((shown + [n.id]).suffix(300))
        UserDefaults.standard.set(shown, forKey: Self.shownKey)
        popup = n
    }

    func open(_ n: ODNotice) {
        markRead(n)
        guard let u = n.link else { return }
        if Self.openInApp?(u) == true { return }
        UIApplication.shared.open(u)
    }

    static var version: String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0" }

    nonisolated static func parse(_ data: Data) -> [ODNotice] {
        struct Box: Decodable { let notices: [ODNotice] }
        return (try? JSONDecoder().decode(Box.self, from: data))?.notices ?? []
    }

    nonisolated static func applies(_ n: ODNotice, app: String, version: String) -> Bool {
        if let apps = n.apps, !apps.isEmpty, !apps.contains(app) { return false }
        return matches(n.versions?[app], version)
    }

    /// 版本条件："<2.3.0" / "<=…" / ">=…" / ">…" / "=…"，多个用空格隔开（同时满足）
    nonisolated static func matches(_ rule: String?, _ version: String) -> Bool {
        guard let rule, !rule.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
        for part in rule.split(separator: " ") {
            let s = String(part)
            guard let op = ["<=", ">=", "<", ">", "="].first(where: { s.hasPrefix($0) }) else { continue }
            let c = compare(version, String(s.dropFirst(op.count)))
            let ok: Bool = switch op {
            case "<=": c <= 0
            case ">=": c >= 0
            case "<": c < 0
            case ">": c > 0
            default: c == 0
            }
            if !ok { return false }
        }
        return true
    }

    nonisolated static func compare(_ a: String, _ b: String) -> Int {
        func parts(_ s: String) -> [Int] { s.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }
}

/// 挂在根视图上：启动 / 回前台拉通知，有新通知且屏幕上没别的弹窗就弹一张卡片。
struct ODNoticeHost: ViewModifier {
    var accent: Color = .accentColor
    @ObservedObject private var store = ODNoticeStore.shared
    @Environment(\.scenePhase) private var phase
    @State private var ready = false

    func body(content: Content) -> some View {
        content
            .task {
                // 等首屏和更新提示先走，免得两个弹窗抢
                try? await Task.sleep(for: .seconds(6))
                ready = true
                await check(force: true)
            }
            .onChange(of: phase) { _, p in
                if ready, p == .active { Task { await check(force: false) } }
            }
            .sheet(item: $store.popup) { n in
                ODNoticePopup(notice: n, accent: accent)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
    }

    private func check(force: Bool) async {
        if ProcessInfo.processInfo.environment["OD_NOTICE_OFF"] == "1" { return }
        await store.refresh(force: force)
        guard store.popup == nil, let n = store.pending, !Self.busy() else { return }
        store.present(n)
    }

    /// 屏幕上已有弹窗 / 全屏页（更新提示、播放器……）就先不弹
    private static func busy() -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let root = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else { return true }
        return root.presentedViewController != nil
    }
}

/// 新通知弹窗
struct ODNoticePopup: View {
    let notice: ODNotice
    var accent: Color = .accentColor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "bell.badge.fill").foregroundStyle(.orange)
                Text("通知").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let d = notice.date { Text(d).font(.footnote).foregroundStyle(.tertiary) }
            }
            Text(notice.title).font(.title2.bold())
            ScrollView {
                Text(notice.bodyText).font(.body).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 12) {
                Button { ODNoticeStore.shared.markRead(notice); dismiss() } label: {
                    Text("知道了").font(.headline).frame(maxWidth: .infinity).frame(height: 46)
                        .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("notice.ok")
                if notice.link != nil {
                    Button { dismiss(); ODNoticeStore.shared.open(notice) } label: {
                        Text(notice.action ?? "去看看").font(.headline).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .background(accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("notice.action")
                }
            }
        }
        .padding(24)
        .frame(maxWidth: 640, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity)
        // 划掉也算看过
        .onDisappear { ODNoticeStore.shared.markRead(notice) }
    }
}

/// 设置 →「通知」：历史通知，未读红点，点开即已读
struct ODNoticesScreen: View {
    var accent: Color = .accentColor
    var rowBackground: Color? = nil
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    @ObservedObject private var store = ODNoticeStore.shared
    @State private var loading = false

    var body: some View {
        List {
            if store.items.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "bell.slash").font(.title).foregroundStyle(subtitleColor)
                        Text(loading ? "正在获取…" : "暂时没有通知").foregroundStyle(subtitleColor)
                        Text("新功能、使用教程会在这里发").font(.footnote).foregroundStyle(subtitleColor.opacity(0.8))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 36)
                }
                .listRowBackground(rowBackground)
            } else {
                ForEach(store.items) { n in
                    Section { card(n) }.listRowBackground(rowBackground)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("通知")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if store.unread > 0 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("全部已读") { store.markAllRead() }.tint(accent)
                }
            }
        }
        .refreshable { await store.refresh(force: true) }
        .task { loading = true; await store.refresh(force: true); loading = false }
    }

    private func card(_ n: ODNotice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if !store.isRead(n) { Circle().fill(Color.red).frame(width: 8, height: 8) }
                Text(n.title).font(.headline).foregroundStyle(titleColor)
                Spacer()
                if let d = n.date { Text(d).font(.caption).foregroundStyle(subtitleColor) }
            }
            Text(n.bodyText).font(.subheadline).foregroundStyle(subtitleColor).fixedSize(horizontal: false, vertical: true)
            if n.link != nil {
                Button { store.open(n) } label: {
                    HStack(spacing: 4) {
                        Text(n.action ?? "去看看").font(.subheadline.weight(.semibold))
                        Image(systemName: "arrow.up.right").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { store.markRead(n) }
        .accessibilityIdentifier("notice.item.\(n.id)")
    }
}
