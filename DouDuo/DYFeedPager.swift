import SwiftUI

/// 视频页画面用到的全部外部数据。跟上次一样就不重建整页：
/// 滚动状态、播放进度存盘、补货这些变化每次换条有十来回，跟页面内容无关。
/// ⚠️ 推荐流的 page 闭包新读了会变的数据，要在这里加一项，否则页面不会跟着更新。
struct DYFeedPageKey: Equatable {
    let item: DYAweme
    let active: Bool
    let insets: EdgeInsets
    let resume: Double?
    let liked: Bool
    let collected: Bool
    let localOnly: Bool
    let offlinePosition: Int?
    let offlineTotal: Int
}

/// key 没变就沿用上次的页面。里面的动作闭包只碰 @State 和引用对象，沿用旧闭包读到的仍是最新值。
private struct DYFeedPageGate<Page: View>: View, Equatable {
    let key: DYFeedPageKey
    let build: () -> Page
    nonisolated static func == (a: Self, b: Self) -> Bool { a.key == b.key }
    var body: some View { build() }
}

struct DYFeedPager<Page: View>: View {
    let items: [DYAweme]
    @Binding var currentID: String?
    @Binding var scrollID: String?
    @Binding var userScrolling: Bool
    @Binding var scrollEndTask: Task<Void, Never>?
    var pageAxes: Axis.Set = .vertical
    /// 给了就只在内容变化时重建页面（见 DYFeedPageKey）；不给就每次都重建
    var pageKey: ((DYAweme, Bool) -> DYFeedPageKey)? = nil
    /// 第二个参数 = 这一条是不是当前条，用分页器自己读到的 currentID 算。
    @ViewBuilder let page: (DYAweme, Bool) -> Page

    @State private var mounted: [String] = []
    @State private var shiftTask: Task<Void, Never>?
    @State private var jumpToken = 0
    @State private var scrollMoving = false
    @State private var hideTask: Task<Void, Never>?
    static var shiftDelay: TimeInterval { 0.3 }

    var body: some View {
        GeometryReader { geo in
            let h = max(geo.size.height, 1)
            ScrollView(.vertical) {
                ZStack(alignment: .top) {
                    Color.clear.frame(width: geo.size.width, height: h * CGFloat(max(items.count, 1)))
                    ForEach(slots, id: \.item.id) { slot in
                        Group {
                            if slot.mounted {
                                let isCurrent = slot.item.id == currentID
                                if let pageKey {
                                    DYFeedPageGate(key: pageKey(slot.item, isCurrent)) { page(slot.item, isCurrent) }.equatable()
                                } else {
                                    page(slot.item, isCurrent)
                                }
                            } else {
                                DYPagerPlaceholder(item: slot.item, showsCover: true)
                            }
                        }
                        .frame(width: geo.size.width, height: h)
                        .clipped()
                        .opacity(slot.item.id == currentID || scrollMoving || userScrolling ? 1 : 0)
                        .offset(y: CGFloat(slot.index) * h)
                        .id(slot.item.id)
                    }
                }
                .frame(width: geo.size.width, height: h * CGFloat(max(items.count, 1)), alignment: .top)
                .background(DYPagingSpeedBridge(ids: items.map(\.id), currentID: $currentID, jumpToken: jumpToken))
            }
            .onScrollPhaseChange { _, phase in
                hideTask?.cancel()
                if phase != .idle {
                    if !scrollMoving { scrollMoving = true }
                } else {
                    hideTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        guard !Task.isCancelled else { return }
                        scrollMoving = false
                    }
                }
            }
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.always)
            .ignoresSafeArea()
        }
        .background(Color.black.ignoresSafeArea())
        .ignoresSafeArea()
        .simultaneousGesture(DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                scrollEndTask?.cancel()
                if !userScrolling { userScrolling = true }
            }
            .onEnded { _ in
                scrollEndTask = Task {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    guard !Task.isCancelled else { return }
                    userScrolling = false
                }
            })
        .onAppear {
            scrollID = currentID
            if let id = currentID { DDAudioFloor.commit(id, via: "appear") }
            mounted = window(around: currentID)
            jumpToken &+= 1
        }
        .onChange(of: currentID) { _, id in
            if let id { DDAudioFloor.commit(id, via: "current") }
            if let id, !mounted.contains(id) { mounted.append(id) }
            scheduleShift()
            jumpToken &+= 1
        }
        .onChange(of: items.map(\.id)) { _, _ in
            if let id = currentID, !mounted.contains(id) { mounted.append(id) }
            scheduleShift()
            jumpToken &+= 1
        }
        .onChange(of: scrollID) { _, id in
            guard let id, id == currentID else { return }
            jumpToken &+= 1
        }
    }

    private struct Slot { let item: DYAweme; let index: Int; let mounted: Bool }

    private var slots: [Slot] {
        guard let id = currentID, let i = items.firstIndex(where: { $0.id == id }) else {
            return items.prefix(2).enumerated().map { Slot(item: $1, index: $0, mounted: mounted.contains($1.id)) }
        }
        let lo = max(0, i - 2), hi = min(items.count - 1, i + 2)
        guard lo <= hi else { return [] }
        return (lo...hi).map { k in
            let it = items[k]
            return Slot(item: it, index: k, mounted: k == i || mounted.contains(it.id))
        }
    }

    private func window(around id: String?) -> [String] {
        guard let id, let i = items.firstIndex(where: { $0.id == id }) else { return items.prefix(2).map(\.id) }
        return items[max(0, i - 1)...min(items.count - 1, i + 1)].map(\.id)
    }

    private func scheduleShift() {
        shiftTask?.cancel()
        shiftTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.shiftDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            let next = window(around: currentID)
            if next != mounted { mounted = next }
        }
    }
}
