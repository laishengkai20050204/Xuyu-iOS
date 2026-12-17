import SwiftUI

/// 底部浮动的玻璃输入栏：＋、输入框、麦克风、发送。
struct InputBar: View {
    @EnvironmentObject private var store: ChatStore
    @EnvironmentObject private var settings: SettingsStore
    @StateObject private var speech = SpeechRecognizer()

    @Binding var text: String
    var focused: FocusState<Bool>.Binding

    @State private var textBeforeSpeech = ""

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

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
                    .buttonStyle(.plain)
                }

                Button {
                    if store.isStreaming {
                        store.stop()
                    } else if canSend {
                        if speech.isRecording { speech.stop() }
                        Haptics.tap()
                        store.send(text, config: settings.config)
                        text = ""
                    }
                } label: {
                    Image(systemName: store.isStreaming ? "stop.fill" : "arrow.up")
                        .font(.system(size: store.isStreaming ? 15 : 18, weight: .bold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .frame(width: 42, height: 42)
                        .background(Color.primary.opacity(store.isStreaming || canSend ? 1 : 0.25), in: Circle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .disabled(!store.isStreaming && !canSend)
            }
            .padding(6)
            .padding(.leading, 0)
            .glass(RoundedRectangle(cornerRadius: 27, style: .continuous), interactive: true)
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
