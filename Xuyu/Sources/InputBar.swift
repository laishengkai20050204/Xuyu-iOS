import SwiftUI

/// Claude 风格 + iOS 26 原生液态玻璃的双层圆角悬浮输入卡片：
/// 上层多行自适应输入，下层左置「＋」与模型切换胶囊，右置语音与陶土橘发送/停止流体变形按钮。
struct InputBar: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @StateObject private var speech = SpeechRecognizer()

    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    let openSettings: () -> Void

    @State private var textBeforeSpeech = ""
    @Namespace private var actionNS

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showStop: Bool { store.isStreaming && !canSend }

    private var modelShortName: String {
        settings.model.isEmpty ? "选择模型" : settings.label(settings.model)
    }

    var body: some View {
        AdaptiveGlassContainer(spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                TextField(speech.isRecording ? "正在聆听…" : "给絮语发消息…", text: $text, axis: .vertical)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.ink)
                    .tint(Theme.accent)
                    .lineLimit(1...6)
                    .focused(focused)
                    .padding(.horizontal, 16)
                    .padding(.top, 13)
                    .padding(.bottom, 2)
                    .submitLabel(.return)

                HStack(spacing: 6) {
                    // 左侧：「+」快捷菜单 + 模型切换胶囊
                    Menu {
                        Button {
                            if let s = UIPasteboard.general.string { text += s }
                        } label: { Label("粘贴剪贴板", systemImage: "doc.on.clipboard") }
                        Button {
                            Haptics.selection()
                            store.startNewConversation()
                            text = ""
                        } label: { Label("新建对话", systemImage: "square.and.pencil") }
                        if !text.isEmpty {
                            Divider()
                            Button(role: .destructive) { text = "" } label: {
                                Label("清空输入", systemImage: "xmark.circle")
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.secondaryInk)
                            .frame(width: 34, height: 34)
                            .background(Theme.surfaceSubtle.opacity(0.65), in: Circle())
                    }
                    .buttonStyle(.plain)

                    modelPickerMenu

                    Spacer(minLength: 4)

                    // 右侧：语音输入 ↔ 陶土橘发送/停止（同一 GlassEffectContainer 内液态形变）
                    if !canSend || speech.isRecording {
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
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(speech.isRecording ? Color.white : Theme.secondaryInk)
                                .symbolEffect(.variableColor.iterative, isActive: speech.isRecording)
                                .frame(width: 36, height: 36)
                        }
                        .liquidGlassCircle(tint: speech.isRecording ? Theme.accent : nil, interactive: true)
                        .liquidGlassID("micAction", in: actionNS)
                        .buttonStyle(PressableStyle(scale: 0.92))
                        .transition(.scale(scale: 0.72).combined(with: .opacity))
                        .accessibilityLabel(speech.isRecording ? "停止语音" : "语音输入")
                    }

                    Button {
                        if showStop {
                            store.stop()
                        } else if canSend {
                            if speech.isRecording { speech.stop() }
                            Haptics.send()
                            let payload = text
                            withAnimation(.snappy(duration: 0.24)) {
                                text = ""
                            }
                            store.send(payload, config: settings.config)
                        }
                    } label: {
                        Image(systemName: showStop ? "stop.fill" : "arrow.up")
                            .font(.system(size: showStop ? 12 : 15, weight: .bold))
                            .foregroundStyle(sendForeground)
                            .frame(width: 36, height: 36)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .liquidGlassCircle(tint: sendTint, interactive: canSend || showStop)
                    .liquidGlassID("primaryAction", in: actionNS)
                    .buttonStyle(PressableStyle(scale: 0.9))
                    .disabled(!showStop && !canSend)
                    .accessibilityLabel(showStop ? "停止" : "发送")
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .liquidGlassCard(cornerRadius: 26, interactive: false, focused: focused.wrappedValue)
        }
        .animation(.snappy(duration: 0.28), value: canSend)
        .animation(.snappy(duration: 0.26), value: showStop)
        .animation(.easeOut(duration: 0.2), value: speech.isRecording)
        .animation(.easeOut(duration: 0.2), value: focused.wrappedValue)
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
    }

    private var sendForeground: Color {
        if canSend { return .white }
        if showStop { return Theme.background }
        return Theme.tertiaryInk
    }

    private var sendTint: Color? {
        if canSend { return Theme.accent }
        if showStop { return Theme.ink }
        return nil
    }

    private var modelPickerMenu: some View {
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
            HStack(spacing: 4) {
                Text(modelShortName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.tertiaryInk)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.surfaceSubtle.opacity(0.65), in: Capsule())
            .frame(maxWidth: 175, alignment: .leading)
        }
        .buttonStyle(.plain)
    }
}
