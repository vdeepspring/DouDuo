import SwiftUI
import UIKit

/// 在标签栏外面用系统导航推入一整页（作者主页）：右侧栏的按钮和标签栏由系统跟页面一起过渡。
/// 不用 SwiftUI 的 NavigationStack 包：信息页自己是分栏导航，套进去后外屏收成一栏时整页空白，
/// 合上手机后标签栏也不回来。UIKit 这一层把两边的导航隔开
struct DYPagePush<Item: Identifiable, Root: View, Page: View>: UIViewControllerRepresentable {
    let item: Item?
    /// 系统自己退回来了（不是我们改的状态）
    let onPop: () -> Void
    /// 推入动画走完，页面已经盖严
    let onShown: () -> Void
    let root: Root
    let page: (Item) -> Page

    init(item: Item?, onPop: @escaping () -> Void, onShown: @escaping () -> Void = {},
         @ViewBuilder root: () -> Root, @ViewBuilder page: @escaping (Item) -> Page) {
        self.item = item
        self.onPop = onPop
        self.onShown = onShown
        self.root = root()
        self.page = page
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UINavigationController {
        let c = context.coordinator
        let host = UIHostingController(rootView: hosted(root, context))
        let nav = UINavigationController(rootViewController: host)
        nav.setNavigationBarHidden(true, animated: false)
        nav.delegate = c
        c.root = host
        c.nav = nav
        return nav
    }

    func updateUIViewController(_ nav: UINavigationController, context: Context) {
        let c = context.coordinator
        c.onPop = onPop
        c.onShown = onShown
        // 隔了一层 UIKit，环境值和动画都不会自己传进去
        withTransaction(context.transaction) {
            c.root?.rootView = hosted(root, context)
            // 返回时 item 已经空了，页面保持原样滑出去
            if let item {
                let view = AnyView(hosted(page(item).id(item.id), context))
                if let shown = c.page { shown.rootView = view } else { c.page = UIHostingController(rootView: view) }
            }
        }
        c.wantsPage = item != nil
        c.sync()
    }

    private func hosted<V: View>(_ view: V, _ context: Context) -> DYHostedPage<V> {
        DYHostedPage(content: view, values: context.environment)
    }

    @MainActor final class Coordinator: NSObject, UINavigationControllerDelegate {
        weak var nav: UINavigationController?
        var root: UIHostingController<DYHostedPage<Root>>?
        var page: UIHostingController<AnyView>?
        var wantsPage = false
        var onPop: () -> Void = {}
        var onShown: () -> Void = {}
        private var pushed = false
        private var edge: DYEdgeBackDrag?

        func sync() {
            // 上一次推入 / 返回还没走完就先等着，走完在 didShow 里补
            guard let nav, wantsPage != pushed, nav.transitionCoordinator == nil else { return }
            if wantsPage {
                guard let page else { return }
                pushed = true
                addEdgeBack(to: page)
                nav.setNavigationBarHidden(false, animated: true)
                nav.pushViewController(page, animated: true)
            } else {
                pushed = false
                nav.setNavigationBarHidden(true, animated: true)
                nav.popViewController(animated: true)
            }
        }

        /// 返回键是自己画的，系统会顺带关掉它的左边缘返回，自己接一个跟手的
        private func addEdgeBack(to page: UIViewController) {
            edge = DYEdgeBackDrag(on: page.view, allowed: { [weak self] in
                guard let self, let nav else { return false }
                return pushed && nav.viewControllers.count > 1 && nav.transitionCoordinator == nil
            }, begin: { [weak self] in _ = self?.nav?.popViewController(animated: true) })
        }

        // 只有跟手返回用自己的转场，推入和点返回键仍是系统的
        func navigationController(_ nav: UINavigationController, animationControllerFor operation: UINavigationController.Operation,
                                  from: UIViewController, to: UIViewController) -> UIViewControllerAnimatedTransitioning? {
            operation == .pop ? edge?.transition : nil
        }

        func navigationController(_ nav: UINavigationController,
                                  interactionControllerFor animator: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
            edge?.transition
        }

        func navigationController(_ nav: UINavigationController, didShow shown: UIViewController, animated: Bool) {
            if shown === root {
                if pushed {
                    pushed = false
                    wantsPage = false
                    nav.setNavigationBarHidden(true, animated: false)
                    onPop()
                }
                if !wantsPage { page = nil }
            } else {
                onShown()
            }
            // 这一刻转场还没完全收尾，下一轮再看有没有欠着的
            DispatchQueue.main.async { [weak self] in self?.sync() }
        }
    }
}

/// 把外面的环境值带过 UIKit 那一层
struct DYHostedPage<Content: View>: View {
    let content: Content
    let values: EnvironmentValues
    var body: some View { content.environment(\.self, values) }
}
