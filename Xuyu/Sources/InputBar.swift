import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// iOS 26 原生分体式液态玻璃输入栏：
/// 外层 GlassEffectContainer 包裹三个平级兄弟（左 + 玻璃圆钮 | 中单层液态玻璃输入槽 | 右发送/语音玻璃圆钮），
/// 彻底杜绝玻璃叠玻璃导致的手势拦截，同时支持剪贴板粘贴图片、任意文件上传、模型与思考档位快速切换。
struct InputBar: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @StateObject private var speech = SpeechRecognizer()

    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let openSettings: () -> Void

    @State private var textBeforeSpeech = ""
    @State private var uploads: [PendingUpload] = []
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var photoItems: [PhotosPickerItem] = []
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

    var body: some View {
        AdaptiveGlassContainer(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                // 1. 左侧：独立 iOS 26 液态玻璃「＋」圆钮
                plusMenuButton

                // 2. 中间：单层非交互液态玻璃输入槽（附件条 + 多行输入 + 模型与思考档位）
                VStack(alignment: .leading, spacing: 4) {
                    if !uploads.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(uploads) { item in
                                    pendingChip(item)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                        }
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    TextField(speech.isRecording ? "正在聆听…" : "给絮语发消息…", text: $text, axis: .vertical)
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.ink)
                        .tint(Theme.accent)
                        .lineLimit(1...6)
                        .focused(focused)
                        .padding(.horizontal, 14)
                        .padding(.top, uploads.isEmpty ? 11 : 5)
                        .padding(.bottom, 2)
                        .submitLabel(.return)

                    HStack(spacing: 6) {
                        modelPickerChip
                        effortPickerChip
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
                .frame(maxWidth: .infinity)
                .liquidGlassCard(cornerRadius: 24, focused: focused.wrappedValue)

                // 3. 右侧：独立 iOS 26 液态玻璃语音 / 发送 / 停止圆钮
                rightActionButton
            }
        }
        .animation(.snappy(duration: 0.24), value: canSend)
        .animation(.snappy(duration: 0.24), value: showStop)
        .animation(.snappy(duration: 0.24), value: uploads.count)
        .animation(.easeOut(duration: 0.2), value: speech.isRecording)
        .animation(.easeOut(duration: 0.2), value: focused.wrappedValue)
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems, maxSelectionCount: 5, matching: .any(of: [.images, .videos]))
        .onChange(of: photoItems) { _, picked in
            guard !picked.isEmpty else { return }
            let batch = picked
            photoItems = []
            Task { await handlePhotoItems(batch) }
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

    // MARK: 左侧液态玻璃「＋」菜单

    private var plusMenuButton: some View {
        Menu {
            if UIPasteboard.general.hasImages {
                Button {
                    pasteClipboardImage()
                } label: { Label("粘贴剪贴板图片", systemImage: "photo.badge.plus") }
                Divider()
            }

            Button {
                focused.wrappedValue = false
                showPhotoPicker = true
            } label: { Label("选择照片或视频", systemImage: "photo.on.rectangle.angled") }

            Button {
                focused.wrappedValue = false
                showFilePicker = true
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
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Theme.ink)
                .frame(width: 24, height: 24)
        }
        .liquidGlassButton(prominent: false, circle: true)
        .accessibilityLabel("添加文件或快捷操作")
    }

    // MARK: 右侧独立液态玻璃主按钮（语音 ↔ 陶土橘发送 ↔ 停止）

    @ViewBuilder
    private var rightActionButton: some View {
        if hasUploading {
            Button {} label: {
                ProgressView()
                    .controlSize(.small)
                    .tint(Theme.accent)
                    .frame(width: 24, height: 24)
            }
            .liquidGlassButton(prominent: false, circle: true)
            .disabled(true)
        } else if canSend {
            Button {
                triggerSend()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
            }
            .liquidGlassButton(prominent: true, circle: true)
            .accessibilityLabel("发送")
        } else if showStop {
            Button {
                store.stop()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 24, height: 24)
            }
            .liquidGlassButton(prominent: false, circle: true)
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
                    .frame(width: 24, height: 24)
            }
            .liquidGlassButton(prominent: speech.isRecording, circle: true)
            .accessibilityLabel(speech.isRecording ? "停止语音" : "语音输入")
        }
    }

    // MARK: 输入槽内轻量模型与思考档位胶囊

    private var modelPickerChip: some View {
        Menu {
            if settings.knownModels.isEmpty {
                Text("到设置里填访问密码后自动读取")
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
            HStack(spacing: 3) {
                Text(modelShortName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Theme.surfaceSubtle.opacity(0.75), in: Capsule())
            .frame(maxWidth: 145, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private var effortPickerChip: some View {
        let cur = settings.thinkingEffort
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
            HStack(spacing: 3) {
                Image(systemName: cur.icon)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(cur == .high ? Theme.accent : Theme.secondaryInk)
                Text(cur.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(cur == .high ? Theme.accent : Theme.secondaryInk)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                (cur == .high ? Theme.accentSoft : Theme.surfaceSubtle).opacity(0.8),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("思考强度：\(cur.label)")
    }

    // MARK: 发送与上传处理

    private func triggerSend() {
        guard canSend else { return }
        if speech.isRecording { speech.stop() }
        Haptics.send()
        let payloadText = text
        let payloadAtts = readyAttachments
        withAnimation(.snappy(duration: 0.22)) {
            text = ""
            uploads.removeAll()
        }
        store.send(payloadText, attachments: payloadAtts, config: settings.config)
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
        .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.7)
        }
    }

    private func handlePhotoItems(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                let ut = item.supportedContentTypes.first
                let ext = ut?.preferredFilenameExtension ?? "jpg"
                let mime = ut?.preferredMIMEType ?? "image/jpeg"
                let isImage = ut?.conforms(to: .image) ?? true
                let name = "IMG_\(Int(Date().timeIntervalSince1970) % 100000).\(ext)"
                await enqueueUpload(data: data, filename: name, mime: mime, isImage: isImage)
            } catch {
                uploadAlert = "读取相册文件失败：\(error.localizedDescription)"
            }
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
