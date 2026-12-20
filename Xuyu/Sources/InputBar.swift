import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Claude iOS 风格一体化液态玻璃输入卡片（方案 A）：
/// 整张宽幅单层 Liquid Glass 卡片（上排附件+多行输入，下排通透工具条：左 + / 模型 / 思考 ｜ 右 语音/陶土橘发送/停止），
/// 内部控件均不叠加 .glass，既通透协调、重心均衡，又 100% 避免玻璃叠玻璃导致的点击失效。
struct InputBar: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @StateObject private var speech = SpeechRecognizer()

    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let openSettings: () -> Void

    @State private var textBeforeSpeech = ""
    @State private var uploads: [PendingUpload] = []
    @State private var showCamera = false
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var uploadAlert: String?

    private var hasUploading: Bool {
        uploads.contains { if case .uploading = $0.state { return true }; return false }
    }

    private var readyAttachments: [FileAttachment] {
        uploads.compactMap(\.uploaded)
    }

    private var canSend: Bool {
        !hasUploading && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !readyAttachments.isEmpty)
    }

    private var showStop: Bool { store.isBusy && !canSend }

    private var modelShortName: String {
        settings.model.isEmpty ? "选择模型" : settings.label(settings.model)
    }

    private var hasTopBarChips: Bool {
        !uploads.isEmpty || !store.referencedArtifacts.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // 1. 待上传附件与关联账号工件横滑条（仅在有内容时显示）
            if hasTopBarChips {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(store.referencedArtifacts) { art in
                            referencedArtifactChip(art)
                        }
                        ForEach(uploads) { item in
                            pendingChip(item)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 4)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 2. 上排：干净的多行输入区
            TextField(speech.isRecording ? "正在聆听…" : "给絮语发消息…", text: $text, axis: .vertical)
                .font(.system(size: 16.5))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .lineLimit(1...6)
                .focused(focused)
                .padding(.horizontal, 16)
                .padding(.top, hasTopBarChips ? 6 : 13)
                .padding(.bottom, 6)
                .submitLabel(.return)

            // 3. 下排：通透无底色工具条（左 + / 模型 / 思考 ｜ 右 语音 / 陶土橘发送 / 停止）
            HStack(spacing: 6) {
                plusMenuButton
                modelPickerButton
                effortPickerButton
                Spacer(minLength: 4)
                rightActionButton
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 9)
        }
        .frame(maxWidth: .infinity)
        .liquidGlassCard(cornerRadius: 26, focused: focused.wrappedValue, interactive: true)
        .animation(.snappy(duration: 0.24), value: canSend)
        .animation(.snappy(duration: 0.24), value: showStop)
        .animation(.snappy(duration: 0.24), value: uploads.count)
        .animation(.snappy(duration: 0.24), value: store.referencedArtifacts.count)
        .animation(.easeOut(duration: 0.2), value: speech.isRecording)
        .animation(.easeOut(duration: 0.2), value: focused.wrappedValue)
        .sheet(isPresented: $showPhotoPicker) {
            SystemPhotoPicker(maxSelectionCount: 5) { picked in
                Task {
                    for item in picked {
                        await enqueueUpload(data: item.data, filename: item.filename, mime: item.mime, isImage: item.isImage)
                    }
                }
            } onError: { msg in
                uploadAlert = msg
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                guard let data = image.jpegData(compressionQuality: 0.88) ?? image.pngData() else { return }
                let isPNG = image.jpegData(compressionQuality: 0.88) == nil
                let name = "Camera_\(Int(Date().timeIntervalSince1970) % 100000).\(isPNG ? "png" : "jpg")"
                let mime = isPNG ? "image/png" : "image/jpeg"
                Task {
                    await enqueueUpload(data: data, filename: name, mime: mime, isImage: true)
                }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await handleFileURLs(urls) }
            case .failure(let err):
                uploadAlert = err.localizedDescription
            }
        }
        .onChange(of: speech.transcript) { _, t in
            guard speech.isRecording || !t.isEmpty else { return }
            let sep = textBeforeSpeech.isEmpty || textBeforeSpeech.hasSuffix(" ") ? "" : " "
            text = textBeforeSpeech + sep + t
        }
        .alert("没法使用语音输入", isPresented: Binding(get: { speech.errorMessage != nil },
                                                set: { if !$0 { speech.errorMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(speech.errorMessage ?? "")
        }
        .alert("文件上传提示", isPresented: Binding(get: { uploadAlert != nil },
                                            set: { if !$0 { uploadAlert = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(uploadAlert ?? "")
        }
    }

    // MARK: 工具条左侧：通透「＋」菜单

    private var plusMenuButton: some View {
        Menu {
            if UIPasteboard.general.hasImages {
                Button {
                    pasteClipboardImage()
                } label: { Label("粘贴剪贴板图片", systemImage: "photo.badge.plus") }
                Divider()
            }

            Button {
                presentAfterMenuDismiss {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        showCamera = true
                    } else {
                        uploadAlert = "当前设备无法使用相机。"
                    }
                }
            } label: { Label("拍照", systemImage: "camera") }

            Button {
                presentAfterMenuDismiss {
                    showPhotoPicker = true
                }
            } label: { Label("选择照片或视频", systemImage: "photo.on.rectangle.angled") }

            Button {
                presentAfterMenuDismiss {
                    showFilePicker = true
                }
            } label: { Label("选择任意文件", systemImage: "doc") }

            Divider()

            Button {
                if UIPasteboard.general.hasImages {
                    pasteClipboardImage()
                } else if let s = UIPasteboard.general.string {
                    text += s
                }
            } label: { Label("粘贴剪贴板", systemImage: "doc.on.clipboard") }

            Button {
                Haptics.selection()
                store.startNewConversation()
                text = ""
                uploads.removeAll()
            } label: { Label("新建对话", systemImage: "square.and.pencil") }

            if !text.isEmpty || !uploads.isEmpty {
                Divider()
                Button(role: .destructive) {
                    text = ""
                    uploads.removeAll()
                } label: {
                    Label("清空输入", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16.5, weight: .medium))
                .foregroundStyle(Theme.ink)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("添加文件或快捷操作")
    }

    // MARK: 工具条左侧：通透模型与思考强度选择

    private var modelPickerButton: some View {
        Menu {
            if settings.knownModels.isEmpty {
                Text("登录后在设置里刷新模型列表")
            }
            ForEach(settings.modelGroups, id: \.0) { group, items in
                Section(group) {
                    ForEach(Array(items.prefix(8))) { m in
                        Button {
                            Haptics.selection()
                            settings.model = m.id
                        } label: {
                            if m.id == settings.model {
                                Label(m.label, systemImage: "checkmark")
                            } else {
                                Text(m.label)
                            }
                        }
                    }
                }
            }
            Divider()
            Button { openSettings() } label: { Label("全部模型和设置", systemImage: "gearshape") }
        } label: {
            HStack(spacing: 4) {
                Text(modelShortName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .padding(.horizontal, 8)
            .frame(height: 34)
            .frame(maxWidth: 148, alignment: .leading)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var effortPickerButton: some View {
        let cur = settings.thinkingEffort
        let isDeep = (cur == .high)
        return Menu {
            ForEach(ThinkingEffort.allCases) { level in
                Button {
                    Haptics.selection()
                    settings.thinkingEffort = level
                } label: {
                    if level == cur {
                        Label("\(level.label) · \(level.subtitle)", systemImage: "checkmark")
                    } else {
                        Label(level.label, systemImage: level.icon)
                    }
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: cur.icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isDeep ? Theme.accent : Theme.secondaryInk)
                Text(cur.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isDeep ? Theme.accent : Theme.secondaryInk)
            }
            .padding(.horizontal, 8)
            .frame(height: 34)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("思考强度：\(cur.label)")
    }

    // MARK: 工具条右侧：语音 ↔ 陶土橘实心发送圆钮 ↔ 停止（无嵌套玻璃）

    @ViewBuilder
    private var rightActionButton: some View {
        if hasUploading {
            ProgressView()
                .controlSize(.small)
                .tint(Theme.accent)
                .frame(width: 34, height: 34)
        } else if canSend {
            Button {
                triggerSend()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Theme.accent, in: Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel("发送")
        } else if showStop {
            Button {
                store.stop()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Theme.surface)
                    .frame(width: 34, height: 34)
                    .background(Theme.ink, in: Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel("停止")
        } else {
            Button {
                Haptics.tap()
                if speech.isRecording {
                    speech.stop()
                } else {
                    textBeforeSpeech = text
                    speech.start()
                }
            } label: {
                Image(systemName: speech.isRecording ? "waveform" : "mic")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(speech.isRecording ? .white : Theme.ink)
                    .symbolEffect(.variableColor.iterative, isActive: speech.isRecording)
                    .frame(width: 34, height: 34)
                    .background(
                        speech.isRecording ? Theme.accent : Color.clear,
                        in: Circle()
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.92))
            .accessibilityLabel(speech.isRecording ? "停止语音" : "语音输入")
        }
    }

    // MARK: 发送与上传处理

    private func triggerSend() {
        guard canSend else { return }
        if speech.isRecording { speech.stop() }
        Haptics.send()
        // 发送消息后自动收起键盘
        focused.wrappedValue = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        let payloadText = text
        let payloadAtts = readyAttachments
        withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
            text = ""
            uploads.removeAll()
            store.send(payloadText, attachments: payloadAtts, config: settings.config)
        }
    }

    private func referencedArtifactChip(_ art: AccountArtifact) -> some View {
        HStack(spacing: 6) {
            Image(systemName: art.iconName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.accent)
            Text(art.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .leading)
            Button {
                Haptics.tap()
                store.removeReferencedArtifact(art.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.accentSoft.opacity(0.85), in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(Theme.accent.opacity(0.32), lineWidth: 0.7)
        }
    }

    private func pasteClipboardImage() {
        guard let img = UIPasteboard.general.image else { return }
        let data = img.jpegData(compressionQuality: 0.88) ?? img.pngData()
        guard let data else { return }
        let isPNG = img.jpegData(compressionQuality: 0.88) == nil
        let name = "Paste_\(Int(Date().timeIntervalSince1970) % 100000).\(isPNG ? "png" : "jpg")"
        let mime = isPNG ? "image/png" : "image/jpeg"
        Haptics.tap()
        Task {
            await enqueueUpload(data: data, filename: name, mime: mime, isImage: true)
        }
    }

    private func pendingChip(_ item: PendingUpload) -> some View {
        HStack(spacing: 8) {
            if item.isImage, let d = item.thumbnailData, let img = UIImage(data: d) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image(systemName: "doc.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28, height: 28)
                    .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(item.filename)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .frame(maxWidth: 100, alignment: .leading)
                switch item.state {
                case .uploading:
                    Text("上传中…")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.accent)
                case .ready(let att):
                    Text(att.formattedSize)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.secondaryInk)
                case .failed:
                    Text("上传失败")
                        .font(.system(size: 10))
                        .foregroundStyle(.red)
                }
            }

            if case .uploading = item.state {
                ProgressView().controlSize(.mini).tint(Theme.accent)
            }

            Button {
                Haptics.tap()
                uploads.removeAll { $0.id == item.id }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Theme.surfaceSubtle.opacity(0.75), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.7)
        }
    }

    private func presentAfterMenuDismiss(_ action: @escaping @MainActor () -> Void) {
        focused.wrappedValue = false
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 180_000_000)
            action()
        }
    }

    private func handleFileURLs(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let filename = url.lastPathComponent
                let ut = UTType(filenameExtension: url.pathExtension)
                let mime = ut?.preferredMIMEType ?? "application/octet-stream"
                let isImage = (ut?.conforms(to: .image) ?? false) && url.pathExtension.lowercased() != "svg"
                await enqueueUpload(data: data, filename: filename, mime: mime, isImage: isImage)
            } catch {
                uploadAlert = "读取文件失败：\(error.localizedDescription)"
            }
        }
    }

    private func enqueueUpload(data: Data, filename: String, mime: String, isImage: Bool) async {
        if data.count > 95 * 1024 * 1024 {
            uploadAlert = "「\(filename)」超过 95 MB 上传上限。"
            return
        }
        let thumb: Data? = isImage ? data : nil
        let pending = PendingUpload(filename: filename, size: data.count, isImage: isImage, thumbnailData: thumb)
        uploads.append(pending)
        do {
            let att = try await BackendAPI.uploadFile(
                data: data,
                filename: filename,
                mime: mime,
                conversationID: store.currentID,
                config: settings.config
            )
            if let idx = uploads.firstIndex(where: { $0.id == pending.id }) {
                uploads[idx].state = .ready(att)
            }
        } catch {
            if let idx = uploads.firstIndex(where: { $0.id == pending.id }) {
                uploads[idx].state = .failed(error.localizedDescription)
            }
            uploadAlert = "上传「\(filename)」失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 原生相册选择器（PHPickerViewController，规避 SwiftUI .photosPicker 在 Menu/safeAreaInset 下无响应）

private struct PickedMediaItem: Sendable {
    let data: Data
    let filename: String
    let mime: String
    let isImage: Bool
}

private struct SystemPhotoPicker: UIViewControllerRepresentable {
    var maxSelectionCount: Int = 5
    let onPick: ([PickedMediaItem]) -> Void
    let onError: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.selectionLimit = maxSelectionCount
        config.filter = .any(of: [.images, .videos])
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: SystemPhotoPicker

        init(parent: SystemPhotoPicker) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            guard !results.isEmpty else { return }

            let group = DispatchGroup()
            let lock = NSLock()
            var collected: [PickedMediaItem] = []
            var firstError: String?

            for (idx, res) in results.enumerated() {
                let provider = res.itemProvider
                let targetType: UTType
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    targetType = .movie
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    targetType = .image
                } else if let first = provider.registeredTypeIdentifiers.first, let ut = UTType(first) {
                    targetType = ut
                } else {
                    continue
                }

                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: targetType.identifier) { url, err in
                    defer { group.leave() }
                    if let err {
                        lock.lock()
                        if firstError == nil { firstError = "读取相册文件失败：\(err.localizedDescription)" }
                        lock.unlock()
                        return
                    }
                    guard let url else { return }
                    do {
                        var data = try Data(contentsOf: url)
                        var ext = url.pathExtension.lowercased()
                        if ext.isEmpty {
                            ext = targetType.preferredFilenameExtension ?? (targetType.conforms(to: .movie) ? "mov" : "jpg")
                        }
                        let ut = UTType(filenameExtension: ext) ?? targetType
                        let isImage = ut.conforms(to: .image)
                        var mime = ut.preferredMIMEType ?? (isImage ? "image/jpeg" : "video/quicktime")
                        var filename = url.lastPathComponent
                        if filename.isEmpty {
                            filename = "Media_\(Int(Date().timeIntervalSince1970) % 100000)_\(idx).\(ext)"
                        }

                        // 将 iPhone HEIC/HEIF 自动转为通用 JPEG，确保多模态视觉模型 100% 可读
                        if isImage && !["jpg", "jpeg", "png", "gif", "webp"].contains(ext),
                           let uiImg = UIImage(data: data),
                           let jpg = uiImg.jpegData(compressionQuality: 0.88) {
                            data = jpg
                            ext = "jpg"
                            mime = "image/jpeg"
                            let stem = (filename as NSString).deletingPathExtension
                            filename = "\(stem.isEmpty ? "IMG_\(idx)" : stem).jpg"
                        }

                        lock.lock()
                        collected.append(PickedMediaItem(data: data, filename: filename, mime: mime, isImage: isImage))
                        lock.unlock()
                    } catch {
                        lock.lock()
                        if firstError == nil { firstError = "读取相册文件失败：\(error.localizedDescription)" }
                        lock.unlock()
                    }
                }
            }

            group.notify(queue: .main) {
                if !collected.isEmpty {
                    self.parent.onPick(collected)
                }
                if let err = firstError {
                    self.parent.onError(err)
                }
            }
        }
    }
}

// MARK: - 原生相机拍照（UIImagePickerController）

private struct CameraPicker: UIViewControllerRepresentable {
    let onCapture: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CameraPicker

        init(parent: CameraPicker) {
            self.parent = parent
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage
            parent.dismiss()
            if let image {
                parent.onCapture(image)
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}
