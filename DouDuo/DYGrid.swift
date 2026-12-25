// 作品封面网格（原来在 DouyinExtras.swift 里）
import SwiftUI
import Combine
import AVFoundation
import Photos

// MARK: - 封面网格（搜索 / 我的 / 作者）

/// 只有传了刷新动作才挂 .refreshable：作者页等没有刷新的列表不出现下拉转圈
private struct DYOptionalRefresh: ViewModifier {
    let action: (() async -> Void)?
    func body(content: Content) -> some View {
        if let action { content.refreshable { await action() } } else { content }
    }
}

/// 列表尾部的报错：翻页断在半路时留一个能点的重试，不然这个列表就永远到头了
struct DYListErrorRow: View {
    let text: String
    let onRetry: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            Text(text).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("点此重试", action: onRetry).font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .accessibilityIdentifier("douyin.list.retry")
        }
        .padding(24)
    }
}

/// 网格里此刻在屏上的格子。只记账不触发重画，不然滚动时每进出一格都要重算整个网格
private final class DYVisibleCells {
    var ids: Set<String> = []
    var settle: Task<Void, Never>?
}

struct DYGrid: View {
    let items: [DYAweme]
    let hasMore: Bool
    let loading: Bool
    let error: String?
    let onLoadMore: () -> Void
    let onOpen: (Int) -> Void
    var showsPlayCount = false
    /// 长按格子出的移除项（例如「移出稍后再看」）。两个都给了才有长按菜单。
    var removeTitle: String? = nil
    var onRemove: ((DYAweme) -> Void)? = nil
    /// 作者主页：刚刚看过的那条（同抖音：格子上标「刚刚看过」，不在屏上时底部给一键定位）
    var focusID: String? = nil
    /// 滚动停稳后报一次屏幕上看得到的作品（从上到下），用来提前下开头
    var onVisible: (([DYAweme]) -> Void)? = nil
    /// 传了就支持下拉刷新（系统下拉转圈，等它返回才收起）
    var onRefresh: (() async -> Void)? = nil
    /// 批量管理：非 nil 时进入多选，点格子切换勾选，不再打开播放
    var selection: Binding<Set<String>>? = nil
    /// 搜索用：只有用户手指拖动过、且底部进入可视区才翻页（不在列表刚出来时自动拉下一页）
    var loadOnlyOnUserScroll = false
    /// 外层已经是滚动页（「我的」整页一起滚）：只出格子和尾部，不再套一层 ScrollView
    var inline = false
    /// 作品固定 3 列，外屏、内屏横竖都一样
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
    @State private var focusVisible = false
    @State private var visible = DYVisibleCells()
    @State private var userScrolled = false

    @ViewBuilder
    private func gridButton(_ i: Int, _ a: DYAweme) -> some View {
        let button = Button {
            if let selection {
                if selection.wrappedValue.contains(a.id) { selection.wrappedValue.remove(a.id) } else { selection.wrappedValue.insert(a.id) }
            } else { onOpen(i) }
        } label: {
            cell(a).overlay(alignment: .topLeading) {
                if let selection {
                    let on = selection.wrappedValue.contains(a.id)
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.title3).symbolRenderingMode(.palette)
                        .foregroundStyle(.white, on ? Color.pink : Color.black.opacity(0.35))
                        .padding(8)
                        .accessibilityIdentifier(on ? "douyin.grid.selected" : "douyin.grid.unselected")
                }
            }
        }
            .buttonStyle(.plain)
            .accessibilityIdentifier("douyin.grid.item.\(a.id)")
            .id(a.id)
            .onAppear {
                visible.ids.insert(a.id)
                reportVisible()
                if a.id == focusID { focusVisible = true }
            }
            .onDisappear {
                visible.ids.remove(a.id)
                if a.id == focusID { focusVisible = false }
            }
        if selection == nil, let onRemove, let removeTitle {
            button.contextMenu {
                Button(removeTitle, systemImage: "minus.circle", role: .destructive) { onRemove(a) }
                    .accessibilityIdentifier("douyin.grid.remove")
            }
        } else {
            button
        }
    }

    /// 还在滚就一直往后推，停下 0.4 秒没有新格子进来才报
    private func reportVisible() {
        guard let onVisible else { return }
        visible.settle?.cancel()
        visible.settle = Task { @MainActor [visible, items] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            onVisible(items.filter { visible.ids.contains($0.id) })
        }
    }

    var body: some View {
        if inline { inlineBody } else { scrollBody }
    }

    /// 放在外层的惰性容器里，尾部快滚到时才 onAppear；加载中换成转圈，拉完再出现，页面没填满会接着拉
    @ViewBuilder private var inlineBody: some View {
        LazyVGrid(columns: Self.columns, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, a in
                gridButton(i, a)
            }
        }
        Group {
            if let error {
                DYListErrorRow(text: error, onRetry: onLoadMore)
            } else if loading {
                ProgressView().tint(.primary).padding(24)
            } else if items.isEmpty {
                Text("这里还没有内容").font(.footnote).foregroundStyle(.secondary).padding(40)
            } else if hasMore {
                Color.clear.frame(height: 40).onAppear(perform: onLoadMore).id(items.count)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var scrollBody: some View {
        // 底部哨兵只在真正滚进可视区时才翻页：ScrollView 的非惰性子视图会立刻 onAppear，
        // 直接 onAppear 会一页接一页把作者作品全拉下来。
        GeometryReader { outer in
          ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Self.columns, spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, a in
                        gridButton(i, a)
                    }
                }
                if let error {
                    DYListErrorRow(text: error, onRetry: onLoadMore)
                } else if loading {
                    ProgressView().tint(.primary).padding(24)
                } else if items.isEmpty {
                    Text("这里还没有内容").font(.footnote).foregroundStyle(.secondary).padding(40)
                } else if hasMore {
                    Color.clear
                        .frame(height: 40)
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(key: DYBottomYKey.self, value: g.frame(in: .named("ddgrid")).minY)
                            }
                        )
                }
            }
            .coordinateSpace(name: "ddgrid")
            .modifier(DYOptionalRefresh(action: onRefresh))
            .onPreferenceChange(DYBottomYKey.self) { y in
                guard y < outer.size.height - 16 else { return }
                if loadOnlyOnUserScroll {
                    guard userScrolled else { return }
                    userScrolled = false
                }
                onLoadMore()
            }
            .onScrollPhaseChange { _, phase in
                if loadOnlyOnUserScroll, phase == .interacting { userScrolled = true }
            }
            .overlay(alignment: .bottom) {
                if let focusID, !focusVisible, items.contains(where: { $0.id == focusID }) {
                    Button {
                        withAnimation(.snappy) { proxy.scrollTo(focusID, anchor: .center) }
                        DYLiveModel.log("DDAUTHOR jump-to-recent id=\(focusID)")
                    } label: {
                        Label("定位到刚刚看过", systemImage: "scope")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityIdentifier("douyin.author.jumpRecent")
                }
            }
            .animation(.snappy, value: focusVisible)
            // 看完一条回来，「刚刚看过」换成了另一格：那一格早就在屏上，不会再报一次出现
            .onChange(of: focusID) { _, id in focusVisible = id.map { visible.ids.contains($0) } ?? false }
          }
        }
    }

    private func cell(_ a: DYAweme) -> some View {
        Color.black.opacity(0.4)
            .aspectRatio(3/4, contentMode: .fit)
            .overlay {
                CachedAsyncImage(url: a.cover.flatMap(URL.init(string:))) { img in img.resizable().scaledToFill() }
                    placeholder: { Color.white.opacity(0.06) }
            }
            .clipped()
            .overlay {
                if a.id == focusID {
                    Rectangle().strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                }
            }
            .overlay(alignment: .topLeading) {
                if a.id == focusID {
                    Text("刚刚看过")
                        .font(.dyBadge)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.black.opacity(0.6), in: .rect(cornerRadius: 4))
                        .padding(4)
                        .accessibilityIdentifier("douyin.grid.recent")
                }
            }
            .overlay(alignment: .topTrailing) {
                if !a.images.isEmpty {
                    Image(systemName: "photo.on.rectangle").font(.caption).foregroundStyle(.white).padding(8)
                        .shadow(radius: 2)
                }
            }
            .overlay(alignment: .bottomLeading) {
                // 封面上不显示文案，只在旁白里读，不然听不出是哪条作品
                let count = showsPlayCount ? "播放量 \(a.stats.play.map(String.init) ?? "未提供")" : "点赞量 \(a.stats.digg)"
                Label(showsPlayCount ? a.stats.play.map(DYFormat.count) ?? "—" : DYFormat.count(a.stats.digg),
                      systemImage: showsPlayCount ? "play" : "heart")
                .font(.caption2.weight(.semibold))
                .accessibilityLabel(a.desc.isEmpty ? count : "\(a.desc)，\(count)")
                .accessibilityIdentifier(showsPlayCount ? "douyin.grid.playCount" : "douyin.grid.likeCount")
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom))
            }
            .clipped()
            .contentShape(Rectangle())
    }
}

private struct DYBottomYKey: PreferenceKey {
    static var defaultValue: CGFloat = .greatestFiniteMagnitude
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}
