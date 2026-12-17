import SwiftUI

/// 底部浮动的玻璃输入栏：＋、输入框、麦克风、发送。
struct InputBar: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore
    @StateObject private var speech = SpeechRecognizer()

    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    @State private var textBeforeSpeech = ""
    @State private var sendTick = 0

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 正在回复、输入框又是空的：按钮变成停止。输入了新内容就还是发送（排在后面处理）。
    private var showStop: Bool { store.isStreaming && !canSend }

    var body: some View {
        GlassGroup(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button {
                        if let s = UIPasteboard.general.string { text += s }
                    } label: { Label("粘贴", systemImage: "doc.on.clipboard") }
                    Button {
                        store.startNewConversation()
                    } label: { Label("新对话", systemImage: "plus.bubble") }
                    if !text.isEmpty {
                        Button(role: .destructive) { text = "" } label: { Label("清空输入", systemImage: "xmark.circle") }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(.primary)
                        .frame(width: 42, height: 42)
                        .background(Color.primary.opacity(0.05), in: Circle())
                }
                .buttonStyle(.plain)

                TextField(speech.isRecording ? "正在听…" : "问点什么", text: $text, axis: .vertical)
                    .font(.body)
                    .lineLimit(1...6)
                    .focused(focused)
                    .padding(.vertical, 10)
                    .submitLabel(.return)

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
                            .font(.system(size: 19, weight: .regular))
                            .foregroundStyle(speech.isRecording ? Color.white : Color.primary)
                            .symbolEffect(.variableColor.iterative, isActive: speech.isRecording)
                            .frame(width: 42, height: 42)
                            .background(speech.isRecording ? AnyShapeStyle(Color.red) : AnyShapeStyle(Color.primary.opacity(0.05)),
                                        in: Circle())
                    }
                    .buttonStyle(PressableStyle(scale: 0.88))
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
                }

                Button {
                    if showStop {
                        store.stop()
                    } else if canSend {
                        if speech.isRecording { speech.stop() }
                        Haptics.tap()
                        sendTick += 1
                        store.send(text, config: settings.config)
                        text = ""
                    }
                } label: {
                    Image(systemName: showStop ? "stop.fill" : "arrow.up")
                        .font(.system(size: showStop ? 15 : 18, weight: .bold))
                        .foregroundStyle(canSend ? Color.white : Color(uiColor: .systemBackground))
                        .frame(width: 42, height: 42)
                        .background {
                            ZStack {
                                Circle().fill(Color.primary.opacity(showStop ? 1 : 0.22))
                                Circle().fill(Theme.accentGradient)
                                    .opacity(canSend ? 1 : 0)
                                    .scaleEffect(canSend ? 1 : 0.4)
                            }
                        }
                        .shadow(color: Theme.accent.opacity(canSend ? 0.35 : 0), radius: 8, y: 3)
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.bounce.up, value: sendTick)
                }
                .buttonStyle(PressableStyle(scale: 0.88))
                .disabled(!showStop && !canSend)
                .accessibilityLabel(showStop ? "停止" : "发送")
            }
            .padding(6)
            .padding(.leading, 0)
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: canSend)
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: showStop)
            .glass(RoundedRectangle(cornerRadius: 27, style: .continuous), interactive: true)
            .overlay {
                RoundedRectangle(cornerRadius: 27, style: .continuous)
                    .strokeBorder(Theme.accent.opacity(focused.wrappedValue ? 0.35 : 0), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .animation(.easeOut(duration: 0.2), value: focused.wrappedValue)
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
    }
}
