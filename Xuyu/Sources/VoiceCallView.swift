import SwiftUI

struct VoiceCallView: View {
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    var manager: VoiceCallManager
    let onMinimize: () -> Void
    let onHangUp: () -> Void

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

    private var currentTurnMessage: ChatMessage? {
        guard let rid = manager.lastTurnRunID, !rid.isEmpty else { return nil }
        return store.current?.messages.last(where: { $0.runID == rid })
    }

    private var toolSteps: [ToolStep] {
        currentTurnMessage?.effectiveTrace.filter { $0.kind == "step" }.map(\.asToolStep) ?? []
    }

    private var turnCards: [ArtifactCard] {
        currentTurnMessage?.cards ?? []
    }

    private var turnArtifacts: [FileAttachment] {
        currentTurnMessage?.artifacts ?? []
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
                        Haptics.selection()
                        onMinimize()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("对话")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 11)
                        .frame(height: 34)
                        .background(Theme.surfaceSubtle.opacity(0.85), in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(Theme.hairline, lineWidth: 0.7)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("最小化到对话界面，保持通话")
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer(minLength: 12)

                // 中心黑白声纹球
                ZStack {
                    Circle()
                        .strokeBorder(Theme.hairline, lineWidth: 1)
                        .frame(width: 192, height: 192)
                        .scaleEffect(1.0 + CGFloat(manager.audioLevel) * 0.34)
                        .opacity(manager.phase == .listening || manager.phase == .speaking ? 0.65 : 0.25)

                    Circle()
                        .strokeBorder(Theme.ink.opacity(0.28), lineWidth: 1)
                        .frame(width: 146, height: 146)
                        .scaleEffect(1.0 + CGFloat(manager.audioLevel) * 0.20)
                        .opacity(manager.userSpeaking || manager.phase == .speaking ? 0.5 : 0.16)

                    Circle()
                        .fill(manager.muted ? Theme.surfaceSubtle : Theme.ink)
                        .frame(width: 102, height: 102)
                        .scaleEffect(1.0 + CGFloat(manager.audioLevel) * 0.22)
                        .overlay {
                            HStack(spacing: 5) {
                                ForEach(0..<5, id: \.self) { idx in
                                    let weights: [Float] = [0.45, 0.85, 1.0, 0.72, 0.5]
                                    let base: Float = isThinking ? 16 : 8
                                    let h = CGFloat(max(6, base + manager.audioLevel * 28 * weights[idx]))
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
                    .padding(.top, 16)

                if !manager.errorMessage.isEmpty {
                    Text(manager.errorMessage)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .padding(.top, 8)
                }

                // 工具调用与交互卡片实时提示（点击直达对话界面查看与操作，通话不断）
                if !toolSteps.isEmpty || !turnCards.isEmpty || !turnArtifacts.isEmpty {
                    VStack(spacing: 8) {
                        if !toolSteps.isEmpty {
                            Button {
                                Haptics.selection()
                                onMinimize()
                            } label: {
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "wrench.and.screwdriver")
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(Theme.secondaryInk)
                                        Text("工具调用 · \(toolSteps.count) 步")
                                            .font(.system(size: 12.5, weight: .semibold))
                                            .foregroundStyle(Theme.ink)
                                        Spacer()
                                        HStack(spacing: 2) {
                                            Text("去对话查看")
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 9.5, weight: .semibold))
                                        }
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(Theme.secondaryInk)
                                    }

                                    ForEach(Array(toolSteps.suffix(3))) { step in
                                        HStack(spacing: 7) {
                                            if step.running {
                                                ProgressView()
                                                    .controlSize(.mini)
                                                    .frame(width: 13, height: 13)
                                            } else if step.failed {
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.system(size: 12))
                                                    .foregroundStyle(Color.red)
                                            } else {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 12))
                                                    .foregroundStyle(Color.green)
                                            }

                                            Text(step.name)
                                                .font(.system(size: 12, weight: .medium))
                                                .foregroundStyle(Theme.ink)
                                                .lineLimit(1)

                                            if !step.detail.isEmpty {
                                                Text(step.detail)
                                                    .font(.system(size: 11.5))
                                                    .foregroundStyle(Theme.tertiaryInk)
                                                    .lineLimit(1)
                                            }
                                            Spacer(minLength: 0)
                                        }
                                    }
                                }
                                .padding(.horizontal, 13)
                                .padding(.vertical, 10)
                                .background(Theme.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                                }
                            }
                            .buttonStyle(.plain)
                        }

                        if !turnCards.isEmpty {
                            Button {
                                Haptics.selection()
                                onMinimize()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "rectangle.stack.badge.play")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Theme.accent)
                                    let firstTitle = turnCards.first?.title ?? "卡片"
                                    let suffix = turnCards.count > 1 ? " 等 \(turnCards.count) 张" : ""
                                    Text("交互卡片：\(firstTitle)\(suffix) · 去对话操作")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Theme.tertiaryInk)
                                }
                                .padding(.horizontal, 13)
                                .padding(.vertical, 10)
                                .background(Theme.surface.opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Theme.accent.opacity(0.35), lineWidth: 0.9)
                                }
                            }
                            .buttonStyle(.plain)
                        } else if !turnArtifacts.isEmpty {
                            Button {
                                Haptics.selection()
                                onMinimize()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.richtext")
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(Theme.accent)
                                    Text("已生成 \(turnArtifacts.count) 个工件 · 去对话查看")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Theme.tertiaryInk)
                                }
                                .padding(.horizontal, 13)
                                .padding(.vertical, 10)
                                .background(Theme.surface.opacity(0.95), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Theme.accent.opacity(0.35), lineWidth: 0.9)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // 实时字幕
                VStack(spacing: 10) {
                    if !manager.userSubtitle.isEmpty {
                        HStack {
                            Spacer(minLength: 40)
                            Text(manager.userSubtitle)
                                .font(.system(size: 14))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(3)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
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
                            .frame(maxHeight: toolSteps.isEmpty && turnCards.isEmpty ? 150 : 105)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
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
                .padding(.top, 16)

                Spacer(minLength: 12)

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
                        onHangUp()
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
                .padding(.bottom, 30)
            }
        }
        .animation(.easeOut(duration: 0.2), value: toolSteps.count)
        .animation(.easeOut(duration: 0.2), value: turnCards.count)
        .animation(.easeOut(duration: 0.2), value: turnArtifacts.count)
    }
}

/// 最小化到对话界面时悬浮于输入框上方的实时语音通话条（边聊边看工具调用与交互卡片）。
struct VoiceCallMiniBar: View {
    var manager: VoiceCallManager
    let onExpand: () -> Void
    let onHangUp: () -> Void

    private var statusText: String {
        if manager.muted && manager.phase == .listening {
            return "已静音"
        }
        switch manager.phase {
        case .connecting:
            return "正在连接…"
        case .listening:
            return manager.userSpeaking ? "正在聆听你说的话…" : "语音通话中 · 聆听中"
        case .transcribing:
            return "正在识别…"
        case .thinking(let label):
            return label.isEmpty ? "正在思考…" : label
        case .speaking:
            return "絮语正在说话"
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

    var body: some View {
        HStack(spacing: 10) {
            Button {
                Haptics.selection()
                onExpand()
            } label: {
                HStack(spacing: 9) {
                    Circle()
                        .fill(manager.muted ? Theme.surfaceSubtle : Theme.ink)
                        .frame(width: 32, height: 32)
                        .overlay {
                            HStack(spacing: 2.5) {
                                ForEach(0..<3, id: \.self) { idx in
                                    let w: [Float] = [0.6, 1.0, 0.7]
                                    let h = CGFloat(max(4, 5 + manager.audioLevel * 12 * w[idx]))
                                    Capsule()
                                        .fill(manager.muted ? Theme.tertiaryInk : Theme.background)
                                        .frame(width: 2.5, height: h)
                                }
                            }
                        }
                        .animation(.easeOut(duration: 0.08), value: manager.audioLevel)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(statusText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        Text("轻点展开通话")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 6) {
                Button {
                    manager.toggleMute()
                } label: {
                    Image(systemName: manager.muted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(manager.muted ? Theme.background : Theme.ink)
                        .frame(width: 32, height: 32)
                        .background(manager.muted ? Theme.ink : Theme.surfaceSubtle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(manager.muted ? "取消静音" : "静音")

                Button {
                    if isInterruptible {
                        manager.interrupt()
                    } else if manager.phase == .listening {
                        manager.commitCurrentSpeech()
                    }
                } label: {
                    Image(systemName: isInterruptible ? "hand.raised.fill" : "arrow.up")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 32, height: 32)
                        .background(Theme.surfaceSubtle, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(manager.phase == .connecting || manager.phase == .transcribing)
                .opacity(manager.phase == .connecting || manager.phase == .transcribing ? 0.45 : 1)
                .accessibilityLabel(isInterruptible ? "打断" : "说完发送")

                Button {
                    Haptics.tap()
                    onHangUp()
                } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 32, height: 32)
                        .background(Color.red.opacity(0.9), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("挂断")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .shadow(color: Color.black.opacity(0.08), radius: 12, y: 4)
    }
}
