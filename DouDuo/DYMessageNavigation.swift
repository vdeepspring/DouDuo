/// 左栏里推进去的页
enum DYMessagePage: Hashable { case notices, strangers }

/// 信息页的导航状态：左栏推到哪一页、右边开着哪条聊天，互不影响。
/// 外屏（单栏）时聊天盖在左栏上面，返回先关聊天，再退左栏。
struct DYMessageNavigation: Equatable {
    var path: [DYMessagePage] = []
    private(set) var chatID: String?
    var isChat: Bool { chatID != nil }
    mutating func show(_ page: DYMessagePage) { path = [page] }
    mutating func openChat(_ id: String) { chatID = id }
    mutating func closeChat() { chatID = nil }
}
