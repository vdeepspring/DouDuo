import SwiftUI
import PhotosUI

struct DYChatComposer: View {
    @ObservedObject var model: DYChatComposerModel
    var active: Bool
    var bridge: DouyinBridge? = nil
    @State private var focused = false
    @State private var emojiOpen = false
    @State private var pickedPhoto: PhotosPickerItem?
    /// 选图时生成一次，id 不变。放进 Binding 里现建的话每次重画都是新 id，点「发送」卡片会先掉下去再弹一次
    @State private var photoItem: DYChatPhotoConfirm.Item?
    @State private var photoLoading = false
    @State private var photoError: String?

    var body: some View {
        VStack(spacing: 8) {
            if let error = model.error {
                HStack(spacing: 12) {
                    Text(error)
                    // 只有结果没确认时才需要「恢复」；别的提示看完关掉就行
                    if model.needsRecovery {
                        Button("复制输入并恢复") { Task { await model.copyAndRecover() } }
                    } else {
                        Button("关闭提示", systemImage: "xmark") { model.dismissError() }.labelStyle(.iconOnly)
                    }
                }
                    .font(.footnote)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityIdentifier("douyin.messages.composer.error")
            }
            if emojiOpen {
                DYChatEmojiPanel(onInsert: model.insert, onDelete: model.deleteBackward,
                                 onRetry: { if let bridge { Task { await DYEmojiStore.shared.load(bridge: bridge) } } })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            // 图片单独一颗圆玻璃，文字、表情、发送在胶囊里；放同一个容器，靠近时玻璃才会融合
            GlassEffectContainer(spacing: 8) { HStack(alignment: .bottom, spacing: 8) {
            photoButton
                .glassEffect(.regular.interactive(), in: .circle)
            HStack(alignment: .bottom, spacing: 0) {
                if focused {
                    // 系统键盘和多数第三方键盘没有「收起」键：输入时给一个写明「收起」的按钮
                    Button { focused = false } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                            Text("收起").font(.caption)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8).frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 8)
                    .accessibilityLabel("收起键盘")
                    .accessibilityIdentifier("douyin.messages.composer.hideKeyboard")
                    .transition(.opacity)
                }
                DYChatTextEditor(text: model.text, active: active, editable: !model.working, focused: $focused, onEdit: model.edit)
                    .padding(.vertical, 8)
                    .overlay(alignment: .topLeading) {
                        if model.text.isEmpty {
                            Text("发送消息").font(.body).foregroundStyle(.secondary)
                                .padding(.top, 8).allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.leading, focused ? 2 : 16).padding(.trailing, 8)
                    .frame(minHeight: 44)   // 单行时跟图标同一条中线
                emojiButton
                if model.canSend {
                    action(.send, label: "发送", image: "MessageSend", size: 32)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.trailing, 4)
            .frame(minHeight: 44)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
            } }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.height = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("douyin.messages.composer")
        }
        .animation(.easeOut(duration: 0.15), value: focused)
        .animation(.easeOut(duration: 0.15), value: model.canSend)
        .animation(.easeOut(duration: 0.2), value: emojiOpen)
        .onChange(of: active) { _, active in if !active { focused = false; emojiOpen = false } }
        .onChange(of: focused) { _, focused in
            model.isEditing = focused
            if focused { emojiOpen = false }
        }
        .task(id: emojiOpen) {
            if emojiOpen, let bridge { await DYEmojiStore.shared.load(bridge: bridge) }
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task { await loadPhoto(item) }
        }
        .sheet(item: $photoItem) { item in
            DYChatPhotoConfirm(image: item.draft.preview, sending: model.working,
                onCancel: { photoItem = nil },
                onSend: {
                    let draft = item.draft
                    Task {
                        _ = await model.sendImage(draft)
                        photoItem = nil
                    }
                })
                .presentationDetents([.height(380)])
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled(model.working)
        }
        .alert("图片不能发送", isPresented: Binding(get: { photoError != nil }, set: { if !$0 { photoError = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(photoError ?? "") }
        .onDisappear { model.isEditing = false }
    }

    private var photoButton: some View {
        PhotosPicker(selection: $pickedPhoto, matching: .images) {
            Group {
                if photoLoading { ProgressView() }
                else { Image(systemName: "photo").font(.title3).foregroundStyle(.primary) }
            }
            .frame(width: 44, height: 44).contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("发送图片")
        .accessibilityIdentifier("douyin.messages.composer.attachment")
        .disabled(model.working || !active || photoLoading)
        .simultaneousGesture(TapGesture().onEnded { focused = false; emojiOpen = false })
    }

    private func loadPhoto(_ item: PhotosPickerItem) async {
        photoLoading = true
        defer { photoLoading = false; pickedPhoto = nil }
        guard let raw = try? await item.loadTransferable(type: Data.self) else {
            photoError = "没能读取这张图片"
            return
        }
        let prepared = await Task.detached(priority: .userInitiated) { DYCommentImagePrep.prepare(raw) }.value
        if let prepared { photoItem = .init(draft: prepared) } else { photoError = "这张图片用不了（格式不支持或太大）" }
    }

    private var emojiButton: some View {
        Button {
            focused = false
            emojiOpen.toggle()
        } label: {
            Group {
                Image(systemName: emojiOpen ? "keyboard" : "face.smiling")
                    .font(.title3).foregroundStyle(.primary)
            }
            .frame(width: 40, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(emojiOpen ? "收起表情" : "表情")
        .accessibilityIdentifier("douyin.messages.composer.emoji")
        .disabled(model.working || !active)
    }

    private func action(_ action: DYChatComposerBridge.Action, label: String, image: String, size: CGFloat) -> some View {
        Button {
            if action != .send { focused = false }
            Task { await model.perform(action) }
        } label: {
            Image(image).resizable().scaledToFit().frame(width: size, height: size)
                .frame(width: 40, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier("douyin.messages.composer." + action.rawValue)
        .disabled(model.working || !active)
    }
}

private struct DYChatEmojiPanel: View {
    @ObservedObject private var store = DYEmojiStore.shared
    let onInsert: (String) -> Void
    let onDelete: () -> Void
    let onRetry: () -> Void
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 8)

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(store.names, id: \.self) { name in
                    Button { onInsert(name) } label: {
                        if let img = store.images[name] {
                            Image(uiImage: img).resizable().scaledToFit()
                                .frame(width: 30, height: 30)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .contentShape(.rect)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(name)
                }
            }
            .padding(8)
            .padding(.bottom, 36)
        }
        .frame(height: 220)
        .overlay {
            if store.names.isEmpty {
                if store.failed { Button("表情没加载出来，点此重试", action: onRetry).font(.footnote) }
                else { ProgressView() }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            Button(action: onDelete) {
                Image(systemName: "delete.left").font(.title3)
                    .frame(width: 52, height: 36).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular, in: .capsule)
            .padding(8)
            .accessibilityLabel("删除")
            .accessibilityIdentifier("douyin.messages.composer.emoji.delete")
        }
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("douyin.messages.composer.emojiPanel")
    }
}

private struct DYChatPhotoConfirm: View {
    struct Item: Identifiable {
        let id = UUID()
        let draft: DYCommentImageDraft
    }
    let image: UIImage
    let sending: Bool
    let onCancel: () -> Void
    let onSend: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("发送图片").font(.headline)
            Image(uiImage: image)
                .resizable().scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 220)
                .clipShape(.rect(cornerRadius: 12))
            HStack(spacing: 12) {
                Button(role: .cancel, action: onCancel) { Text("取消").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered).controlSize(.large)
                    .disabled(sending)
                Button(action: onSend) {
                    Group { if sending { ProgressView() } else { Text("发送") } }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(sending)
                .accessibilityIdentifier("douyin.messages.photo.send")
            }
        }
        .padding(16)
        .accessibilityIdentifier("douyin.messages.photo.confirm")
    }
}
