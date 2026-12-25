// 直播分类页（原来在 DouyinLiveRoom.swift 里）
import SwiftUI
import UIKit
import Combine
import AVFoundation

struct DYLiveCategories: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    let selection: DYLiveZone?
    let onSelect: (DYLiveZone?) -> Void
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130))], spacing: 16) {
                    ForEach([nil] + DYLiveZone.all.map(Optional.some), id: \.self) { zone in
                        Button { onSelect(zone) } label: {
                            HStack {
                                Text(zone?.name ?? "推荐直播").font(.subheadline)
                                if selection == zone { Image(systemName: "checkmark").font(.caption) }
                            }
                            .frame(maxWidth: .infinity).frame(height: 46)
                            .foregroundStyle(Color.primary)
                            .ddGlassCapsule()
                        }.buttonStyle(.plain)
                    }
                }.padding(16)
            }
            .navigationTitle("直播分类").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("live.categories.close")
                }
            }
        }
    }
}

#if DEBUG
extension DYLiveRoom {
    static func debugRoom(_ id: String, owner: String, title: String, viewers: String) -> DYLiveRoom {
        DYLiveRoom(id: id, webRid: id, title: title, owner: owner, avatar: nil, cover: nil, viewers: viewers,
                   hls: ["HD1": "https://example.com/\(id).m3u8"], portrait: true, def: "HD1")
    }

    /// 本机假直播间（配合 DOUDUO_LIVEMOCK=1）：DOUDUO_LIVE_FIXTURE=http://127.0.0.1:端口，画面和图片都从那里取。
    /// 评论、人数由 DYLiveChat.openFixture 填，不加载官网页面，也不碰真实直播间。
    nonisolated static var fixtureBase: String? { ProcessInfo.processInfo.environment["DOUDUO_LIVE_FIXTURE"] }
    private static func fixtureRoom(_ name: String, base: String, portrait: Bool) -> DYLiveRoom {
        DYLiveRoom(id: "fixture-\(name)", webRid: "fixture-\(name)", title: "测试直播间", owner: portrait ? "竖屏主播" : "横屏游戏主播名字很长很长",
                   avatar: base + "/face.png", cover: base + "/\(name).jpg", viewers: "1.2万",
                   hls: ["HD1": base + "/\(name).mp4"], portrait: portrait, def: "HD1", ownerSec: "fixture")
    }

    static func debugFeed() -> [DYLiveRoom] {
        if let base = fixtureBase {
            let rooms = [fixtureRoom("wide", base: base, portrait: false), fixtureRoom("tall", base: base, portrait: true)]
            return ProcessInfo.processInfo.environment["DOUDUO_LIVE_FIXTURE_FIRST"] == "tall" ? rooms.reversed() : rooms
        }
        return [debugRoom("rec-a", owner: "推荐甲", title: "推荐直播甲", viewers: "10"),
         debugRoom("rec-b", owner: "推荐乙", title: "推荐直播乙", viewers: "20")]
    }
}
#endif
