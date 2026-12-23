import SwiftUI
import UIKit

/// 「更多」菜单的一项。SwiftUI 菜单和长按视频的系统菜单共用同一份内容
struct DYMoreAction: Identifiable {
    struct Choice: Identifiable {
        let id: String
        let title: String
        let isOn: Bool
        let action: () -> Void
    }
    let id: String
    let title: String
    let icon: String
    /// nil 是普通动作，非 nil 是开关（开着时系统打勾）
    var isOn: Bool? = nil
    /// 有选项时是子菜单（如倍速）
    var choices: [Choice] = []
    /// 并成一排图标（系统的紧凑样式），给最常用的几个动作
    var compact = false
    /// 同组的放一起，组之间系统画分隔线
    var group = 0
    var action: () -> Void = {}

    /// 开关点完菜单就收起了，补一句提示说明新状态；屏幕方向自己会弹
    @MainActor func run() {
        action()
        if let isOn, id != DYOrientationLock.moreIdentifier { DYActionHUD.toggled(title, !isOn) }
    }
}

enum DYMoreMenu {
    static func groups(_ items: [DYMoreAction]) -> [[DYMoreAction]] {
        Dictionary(grouping: items, by: \.group).sorted { $0.key < $1.key }.map(\.value)
    }

    /// 长按视频弹的系统菜单
    @MainActor static func uiMenu(_ items: [DYMoreAction]) -> UIMenu {
        UIMenu(children: groups(items).map { group in
            UIMenu(options: .displayInline, preferredElementSize: group.allSatisfy(\.compact) ? .medium : .large,
                   children: group.map(element))
        })
    }

    @MainActor private static func element(_ item: DYMoreAction) -> UIMenuElement {
        let image = UIImage(systemName: item.icon)
        if !item.choices.isEmpty {
            return UIMenu(title: item.title, image: image, options: .singleSelection, children: item.choices.map { c in
                UIAction(title: c.title, identifier: .init(c.id), state: c.isOn ? .on : .off) { _ in c.action() }
            })
        }
        return UIAction(title: item.title, image: image, identifier: .init(item.id), state: item.isOn == true ? .on : .off) { _ in item.run() }
    }
}

/// 「更多」菜单内容，放进系统 Menu 里用
struct DYMoreMenuContent: View {
    let items: [DYMoreAction]

    var body: some View {
        ForEach(DYMoreMenu.groups(items), id: \.first?.id) { group in
            if group.allSatisfy(\.compact) {
                ControlGroup { ForEach(group) { row($0) } }.controlGroupStyle(.menu)
            } else {
                Section { ForEach(group) { row($0) } }
            }
        }
    }

    @ViewBuilder private func row(_ item: DYMoreAction) -> some View {
        if !item.choices.isEmpty {
            Menu(item.title, systemImage: item.icon) {
                ForEach(item.choices) { c in
                    Toggle(c.title, isOn: Binding(get: { c.isOn }, set: { _ in c.action() }))
                }
            }
            .accessibilityIdentifier(item.id)
        } else if let on = item.isOn {
            Toggle(item.title, systemImage: item.icon, isOn: Binding(get: { on }, set: { _ in item.run() }))
                .accessibilityIdentifier(item.id)
        } else {
            Button(item.title, systemImage: item.icon) { item.run() }
                .accessibilityIdentifier(item.id)
        }
    }
}
