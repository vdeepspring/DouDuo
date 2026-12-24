import SwiftUI
import UIKit

/// A native text responder avoids WKWebView's form-navigation accessory bar.
/// UITextView preserves marked Chinese input, selection, undo and multiline text.
struct DYChatTextEditor: UIViewRepresentable {
    let text: String
    let active: Bool
    let editable: Bool
    @Binding var focused: Bool
    let onEdit: (String, NSRange) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        // 跟随浅/深色：浅色主题黑字、深色主题白字（以前写死 .white，浅色下打字看不见）
        view.textColor = .label
        view.tintColor = UIColor(red: 1, green: 0.17, blue: 0.33, alpha: 1)
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.keyboardAppearance = .default
        view.inputAccessoryView = nil
        view.inputAssistantItem.leadingBarButtonGroups = []
        view.inputAssistantItem.trailingBarButtonGroups = []
        view.accessibilityLabel = "发送消息"
        view.accessibilityIdentifier = "douyin.messages.composer.editor"
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        // 发送中不改 isEditable：UITextView 设成不可编辑会立刻丢焦点收键盘（每发一条都要重点输入框）。
        // 改成拦住输入（shouldChangeTextIn 返回 false），键盘留着，发完接着打
        if view.isFirstResponder || editable { if !view.isEditable { view.isEditable = true } }
        else if view.isEditable { view.isEditable = false }
        // 拼音没选字就点发送：输入框该清空了，未上屏的字母却还占着，先让它落定再清
        let cleared = text.isEmpty && !context.coordinator.shown.isEmpty
        let changed = text != context.coordinator.shown
        context.coordinator.shown = text
        if view.text != text, view.markedTextRange != nil, !cleared {
            // 正在选拼音，先不动输入框，不然候选会断；记下还回来的那段，打完再拼上。
            // 模型的字没变就不算还回来的：那是这次输入没被收下
            if changed { context.coordinator.waiting = DYChatTextMerge.insertion(from: view.text, to: text) }
        } else {
            context.coordinator.waiting = nil
            if view.text != text {
                context.coordinator.updating = true
                if view.markedTextRange != nil { view.unmarkText() }
                let caret = DYChatTextMerge.caret(old: view.text, at: view.selectedRange.location, new: text)
                view.text = text
                view.selectedRange = NSRange(location: caret, length: 0)
                context.coordinator.updating = false
            }
        }
        if !active || !focused {
            if view.isFirstResponder {
                context.coordinator.updating = true
                view.resignFirstResponder()
                context.coordinator.updating = false
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        let fitted = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        // Let the HStack center a single line beside the 44 pt actions. Giving
        // UITextView a taller minimum leaves its glyphs pinned to the top.
        let height = max(ceil(uiView.font?.lineHeight ?? 20), min(112, fitted.height))
        uiView.isScrollEnabled = fitted.height > 112
        return CGSize(width: width, height: height)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: DYChatTextEditor
        var updating = false
        /// 上一次按模型画出来的字：用来认出「刚被清空」
        var shown = ""
        /// 选拼音时还回来的字：输入框里还没有，报给模型时补上
        var waiting: (at: Int, text: String)?
        init(_ parent: DYChatTextEditor) { self.parent = parent }
        private func report(_ view: UITextView) {
            let text = view.text ?? "", selection = view.selectedRange
            guard let waiting, waiting.at <= (text as NSString).length else { return parent.onEdit(text, selection) }
            let full = (text as NSString).replacingCharacters(in: NSRange(location: waiting.at, length: 0), with: waiting.text)
            let shift = selection.location >= waiting.at ? (waiting.text as NSString).length : 0
            parent.onEdit(full, NSRange(location: selection.location + shift, length: selection.length))
        }
        func textViewDidBeginEditing(_ textView: UITextView) { parent.focused = true }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            parent.editable
        }
        func textViewDidEndEditing(_ textView: UITextView) {
            if !updating && parent.focused { parent.focused = false }
        }
        func textViewDidChange(_ textView: UITextView) {
            guard !updating else { return }
            report(textView)
            textView.invalidateIntrinsicContentSize()
        }
        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !updating, textView.isFirstResponder, textView.markedTextRange == nil else { return }
            report(textView)
        }
    }
}
