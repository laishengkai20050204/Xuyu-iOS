import SwiftUI

struct VoiceCallView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var manager = VoiceCallManager()

    private var currentVoiceName: String {
        manager.voices.first(where: { $0.id == settings.voiceID })?.name ?? "晓夏"
    }

    private var phaseLabel: String {
        if manager.muted && manager.phase == .listening {
            return "已静音"
        }
        switch manager.phase {
        case .connecting:
            return "正在连接麦克风…"
        case .listening:
            if manager.userSpeaking { return "正在聆听你说的话…" }
            return manager.autoVAD ? "聆听中 · 说完自动发送" : "聆听中 · 点中间发送"
        case .transcribing:
            return "正在识别语音…"
        case .thinking(let label):
            return label.isEmpty ? "正在思考…" : label
        case .speaking:
            return manager.hasExternalOutput ? "絮语正在说话 · 开口或轻点打断" : "絮语正在说话 · 轻点打断"
        case .error:
            return "麦克风不可用"
        }
    }

    private var isInterruptible: Bool {
        switch manager.phase {
        case .speaking, .thinking: return true
        default: return false
        }
    }

    private var isThinking: Bool {
        if case .thinking = manager.phase { return true }
        return false
    }

    var body: some View {
        ZStack {
            AmbientBackground()
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶部状态与音色选择
                HStack(spacing: 10) {
                    Menu {
                        ForEach(manager.voices) { v in
                            Button {
                                Haptics.selection()
                                settings.voiceID = v.id
                            } label: {
                                if v.id == settings.voiceID {
                                    Label("\(v.name) · \(v.description)", systemImage: "checkmark")
                                } else {
                                    Text("\(v.name) · \(v.description)")
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "waveform")
                                .font(.system(size: 12, weight: .medium))
                            Text(currentVoiceName)
                                .font(.system(size: 13, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Theme.tertiaryInk)
                        }
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .background(Theme.surfaceSubtle.opacity(0.85), in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7)
                        }
                    }

                    Spacer()

                    Button {
                        manager.toggleAutoVAD()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: manager.autoVAD ? "dot.radiowaves.left.and.right" : "hand.tap")
                                .font(.system(size: 11.5, weight: .medium))
                            Text(manager.autoVAD ? "免提自动" : "手动发送")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(manager.autoVAD ? Theme.ink : Theme.secondaryInk)
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                        .background(Theme.surfaceSubtle.opacity(0.85), in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7)
                        }
                    }
                    .buttonStyle(.plain)

                    Button {
                        manager.endCall()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.secondaryInk)
                            .frame(width: 34, height: 34)
                            .background(Theme.surfaceSubtle.opacity(0.85), in: Circle())
                            .overlay {
                                Circle().strokeBorder(Theme.hairline, lineWidth: 0.7)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭语音通话")
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer()

                // 中心黑白声纹球
                ZStack {
                    Circle()
                        .strokeBorder(Theme.hairline, lineWidth: 1)
                        .frame(width: 212, height: 212)
                        .scaleEffect(1.0 + CGFloat(manager.audioLevel) * 0.36)
                        .opacity(manager.phase == .listening || manager.phase == .speaking ? 0.65 : 0.25)

                    Circle()
                        .strokeBorder(Theme.ink.opacity(0.28), lineWidth: 1)
                        .frame(width: 162, height: 162)
                        .scaleEffect(1.0 + CGFloat(manager.audioLevel) * 0.22)
                        .opacity(manager.userSpeaking || manager.phase == .speaking ? 0.5 : 0.16)

                    Circle()
                        .fill(manager.muted ? Theme.surfaceSubtle : Theme.ink)
                        .frame(width: 112, height: 112)
                        .scaleEffect(1.0 + CGFloat(manager.audioLevel) * 0.24)
                        .overlay {
                            HStack(spacing: 5) {
                                ForEach(0..<5, id: \.self) { idx in
                                    let weights: [Float] = [0.45, 0.85, 1.0, 0.72, 0.5]
                                    let base: Float = isThinking ? 16 : 8
                                    let h = CGFloat(max(6, base + manager.audioLevel * 30 * weights[idx]))
                                    Capsule()
                                        .fill(manager.muted ? Theme.tertiaryInk : Theme.background)
                                        .frame(width: 5, height: h)
                                }
                            }
                        }
                        .shadow(color: Color.black.opacity(0.16), radius: 22, y: 8)
                }
                .animation(.easeOut(duration: 0.09), value: manager.audioLevel)
                .animation(.easeInOut(duration: 0.2), value: manager.muted)

                Text(phaseLabel)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .padding(.top, 22)

                if !manager.errorMessage.isEmpty {
                    Text(manager.errorMessage)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.top, 10)
                }

                // 实时字幕
                VStack(spacing: 12) {
                    if !manager.userSubtitle.isEmpty {
                        HStack {
                            Spacer(minLength: 40)
                            Text(manager.userSubtitle)
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.ink)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                    if !manager.assistantSubtitle.isEmpty {
                        HStack {
                            ScrollView {
                                Text(manager.assistantSubtitle)
                                    .font(.system(size: 14.5))
                                    .foregroundStyle(Theme.ink)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 150)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
                            }
                            Spacer(minLength: 20)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 28)

                Spacer()

                // 底部控制栏
                HStack(spacing: 26) {
                    Button {
                        manager.toggleMute()
                    } label: {
                        Image(systemName: manager.muted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(manager.muted ? Theme.background : Theme.ink)
                            .frame(width: 58, height: 58)
                            .background(manager.muted ? Theme.ink : Theme.surfaceSubtle, in: Circle())
                            .overlay {
                                Circle().strokeBorder(Theme.hairline, lineWidth: 0.7)
                            }
                    }
                    .buttonStyle(PressableStyle(scale: 0.94))
                    .accessibilityLabel(manager.muted ? "取消静音" : "静音")

                    Button {
                        if isInterruptible {
                            manager.interrupt()
                        } else if manager.phase == .listening {
                            manager.commitCurrentSpeech()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isInterruptible ? "hand.raised.fill" : "arrow.up")
                                .font(.system(size: 14, weight: .semibold))
                            Text(isInterruptible ? "打断" : "说完发送")
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 22)
                        .frame(height: 58)
                        .background(Theme.surface, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(Theme.hairline, lineWidth: 0.9)
                        }
                    }
                    .buttonStyle(PressableStyle(scale: 0.95))
                    .disabled(manager.phase == .connecting || manager.phase == .transcribing)
                    .opacity(manager.phase == .connecting || manager.phase == .transcribing ? 0.45 : 1)

                    Button {
                        Haptics.tap()
                        manager.endCall()
                        dismiss()
                    } label: {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .frame(width: 58, height: 58)
                            .background(Color.red.opacity(0.9), in: Circle())
                    }
                    .buttonStyle(PressableStyle(scale: 0.94))
                    .accessibilityLabel("挂断")
                }
                .padding(.bottom, 34)
            }
        }
        .onAppear {
            manager.start(store: store, settings: settings)
        }
        .onDisappear {
            manager.endCall()
        }
    }
}
