import SwiftUI

/// 全屏极简曜石黑白语音陪伴界面（灵感源自 Claude / ChatGPT Voice Mode）：
/// 顶部轻量音色与字幕开关，中央有机呼吸单色声波球（支持轻点发送/打断），
/// 底部平级液态玻璃通话控制条。
struct VoiceCompanionView: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let initialConvID: String?
    let onClose: (String?) -> Void

    @State private var session = VoiceSessionManager()
    @State private var voices: [VoiceOption] = VoiceOption.defaults
    @State private var personas: [VoicePersonaOption] = VoicePersonaOption.defaults
    @State private var showVoiceSheet = false

    private var currentVoice: VoiceOption {
        voices.first(where: { $0.id == settings.voiceID }) ?? voices.first ?? VoiceOption.defaults[0]
    }

    private var currentPersona: VoicePersonaOption {
        personas.first(where: { $0.id == settings.voicePersona }) ?? personas.first ?? VoicePersonaOption.defaults[0]
    }

    private var durationText: String {
        let m = session.elapsedSeconds / 60
        let s = session.elapsedSeconds % 60
        return String(format: "%02d:%02d", m, s)
    }

    private var orbHint: String {
        switch session.state {
        case .listening:
            return session.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "直接开口说话就行"
                : "轻点立即发送 · 说完自动发送"
        case .speaking:
            return "轻点即可打断"
        case .thinking:
            return "正在想怎么回复…"
        case .muted:
            return "已静音 · 轻点恢复聆听"
        case .connecting:
            return "正在准备麦克风…"
        case .error:
            return "轻点重试"
        case .idle:
            return ""
        }
    }

    var body: some View {
        ZStack {
            AmbientBackground()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 18)
                    .padding(.top, 14)

                Spacer(minLength: 20)

                orbSection

                Spacer(minLength: 16)

                if settings.voiceShowCaptions {
                    captionSection
                        .padding(.horizontal, 28)
                        .frame(minHeight: 96, maxHeight: 170)
                        .transition(.opacity)
                } else {
                    Color.clear
                        .frame(height: 60)
                }

                Spacer(minLength: 18)

                bottomControls
                    .padding(.bottom, 34)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: settings.voiceShowCaptions)
        .animation(.snappy(duration: 0.24), value: session.state)
        .task {
            if let loaded = try? await BackendAPI.voiceVoices(config: settings.config) {
                voices = loaded.voices
                personas = loaded.personas
            }
        }
        .onAppear {
            session.start(
                config: settings.config,
                convID: initialConvID,
                voiceID: settings.voiceID,
                persona: settings.voicePersona
            )
        }
        .onDisappear {
            session.end()
        }
        .onChange(of: settings.voiceID) { _, newID in
            session.updatePreferences(voiceID: newID, persona: settings.voicePersona)
        }
        .onChange(of: settings.voicePersona) { _, newPersona in
            session.updatePreferences(voiceID: settings.voiceID, persona: newPersona)
        }
        .sheet(isPresented: $showVoiceSheet) {
            VoiceSettingsSheet(
                voices: voices,
                personas: personas,
                session: session
            )
            .environment(settings)
            .tint(Theme.accent)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                Haptics.selection()
                showVoiceSheet = true
            } label: {
                HStack(spacing: 5) {
                    Text(currentVoice.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text("·")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Theme.tertiaryInk)
                    Text(currentPersona.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Theme.secondaryInk)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .liquidGlassCapsuleSurface()
            }
            .buttonStyle(PressableStyle(scale: 0.96))
            .accessibilityLabel("切换音色与风格")

            Spacer(minLength: 4)

            VStack(spacing: 2) {
                Text(session.state.label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                if session.elapsedSeconds > 0 {
                    Text(durationText)
                        .font(.system(size: 11, weight: .regular).monospacedDigit())
                        .foregroundStyle(Theme.tertiaryInk)
                }
            }

            Spacer(minLength: 4)

            Button {
                Haptics.selection()
                settings.voiceShowCaptions.toggle()
            } label: {
                Image(systemName: settings.voiceShowCaptions ? "captions.bubble.fill" : "captions.bubble")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(settings.voiceShowCaptions ? Theme.ink : Theme.secondaryInk)
                    .frame(width: 24, height: 24)
            }
            .liquidGlassButton(prominent: false, circle: true)
            .accessibilityLabel(settings.voiceShowCaptions ? "隐藏字幕" : "显示字幕")
        }
    }

    // MARK: - 中央呼吸声波球

    private var orbSection: some View {
        VStack(spacing: 24) {
            Button {
                handleOrbTap()
            } label: {
                VoiceOrbView(state: session.state, level: session.audioLevel)
                    .frame(width: 260, height: 260)
                    .contentShape(Circle())
            }
            .buttonStyle(PressableStyle(scale: 0.96))
            .accessibilityLabel(orbHint.isEmpty ? "语音互动" : orbHint)

            VStack(spacing: 6) {
                if case .error(let msg) = session.state {
                    Text(msg)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.destructive)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                if !orbHint.isEmpty {
                    Text(orbHint)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.tertiaryInk)
                }
            }
            .frame(minHeight: 28)
        }
    }

    private func handleOrbTap() {
        switch session.state {
        case .speaking:
            session.interruptAndListen()
        case .listening:
            session.sendNowIfListening()
        case .muted:
            session.toggleMute()
        case .error:
            session.retryListening()
        default:
            break
        }
    }

    // MARK: - 极简无气泡字幕区

    private var captionSection: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 12) {
                switch session.state {
                case .listening:
                    let text = session.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        Text(text)
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .multilineTextAlignment(.center)
                            .lineSpacing(5)
                    } else if !session.lastAssistantText.isEmpty {
                        Text(session.lastAssistantText)
                            .font(.system(size: 15.5, weight: .regular))
                            .foregroundStyle(Theme.tertiaryInk)
                            .multilineTextAlignment(.center)
                            .lineSpacing(4)
                    }
                case .thinking:
                    if !session.lastUserText.isEmpty {
                        Text(session.lastUserText)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Theme.secondaryInk)
                            .multilineTextAlignment(.center)
                            .lineSpacing(4)
                    }
                case .speaking:
                    if !session.lastUserText.isEmpty {
                        Text(session.lastUserText)
                            .font(.system(size: 13.5))
                            .foregroundStyle(Theme.tertiaryInk)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                    if !session.lastAssistantText.isEmpty {
                        Text(session.lastAssistantText)
                            .font(.system(size: 17.5, weight: .medium))
                            .foregroundStyle(Theme.ink)
                            .multilineTextAlignment(.center)
                            .lineSpacing(5)
                    }
                default:
                    if !session.lastAssistantText.isEmpty {
                        Text(session.lastAssistantText)
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.secondaryInk)
                            .multilineTextAlignment(.center)
                            .lineSpacing(4)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
    }

    // MARK: - 底部平级控制坞

    private var bottomControls: some View {
        let isMuted = session.state == .muted
        return AdaptiveGlassContainer(spacing: 22) {
            HStack(spacing: 22) {
                Button {
                    session.toggleMute()
                } label: {
                    Image(systemName: isMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(isMuted ? Theme.onAccent : Theme.ink)
                        .frame(width: 44, height: 44)
                }
                .liquidGlassButton(prominent: isMuted, circle: true)
                .accessibilityLabel(isMuted ? "取消静音" : "静音")

                Button {
                    Haptics.selection()
                    showVoiceSheet = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Theme.ink)
                        .frame(width: 44, height: 44)
                }
                .liquidGlassButton(prominent: false, circle: true)
                .accessibilityLabel("音色与陪伴风格")

                Button {
                    Haptics.tap()
                    let syncedID = session.convID
                    session.end()
                    onClose(syncedID)
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 58, height: 58)
                        .background(Theme.destructive, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(PressableStyle(scale: 0.92))
                .accessibilityLabel("结束语音陪伴")
            }
        }
    }
}

// MARK: - 有机单色呼吸声波球

private struct VoiceOrbView: View {
    let state: VoiceState
    let level: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let t = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate
            let clampedLevel = max(0, min(1, Double(level)))

            let modeSpeed: Double = {
                switch state {
                case .speaking: return 2.8
                case .thinking: return 2.1
                case .listening: return 1.35
                case .connecting: return 1.6
                case .muted, .error, .idle: return 0.55
                }
            }()

            let modeScale: Double = {
                switch state {
                case .speaking: return 1.0 + clampedLevel * 0.22 + 0.03 * sin(t * 2.4)
                case .listening: return 0.97 + clampedLevel * 0.16 + 0.02 * sin(t * 1.6)
                case .thinking: return 0.95 + 0.045 * sin(t * 2.6)
                case .connecting: return 0.92 + 0.03 * sin(t * 1.8)
                case .muted, .error, .idle: return 0.88
                }
            }()

            let ringOpacity: Double = {
                switch state {
                case .muted, .error, .idle: return 0.10
                case .speaking: return 0.22 + clampedLevel * 0.22
                case .listening: return 0.16 + clampedLevel * 0.18
                case .thinking, .connecting: return 0.18
                }
            }()

            ZStack {
                // 三层极简有机谐波光环
                Canvas { ctx, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let baseR = min(size.width, size.height) * 0.30

                    // 柔光外晕
                    let auraR = baseR * (1.42 + clampedLevel * 0.36 + 0.04 * sin(t * modeSpeed))
                    let auraRect = CGRect(x: center.x - auraR, y: center.y - auraR, width: auraR * 2, height: auraR * 2)
                    ctx.fill(
                        Path(ellipseIn: auraRect),
                        with: .radialGradient(
                            Gradient(colors: [
                                Theme.ink.opacity(ringOpacity * 0.42),
                                Theme.ink.opacity(0)
                            ]),
                            center: center,
                            startRadius: baseR * 0.5,
                            endRadius: auraR
                        )
                    )

                    let ringCount = 3
                    let segments = 96
                    for idx in 0..<ringCount {
                        let layerFactor = Double(idx + 1)
                        let r0 = baseR * (1.06 + layerFactor * 0.15 + clampedLevel * (0.08 + layerFactor * 0.05))
                        let amp = (state == .muted || state == .error || state == .idle)
                            ? 0.8
                            : (2.2 + clampedLevel * (5.5 + layerFactor * 3.0))
                        let freq = Double(idx + 2) * 1.4
                        let phase = t * modeSpeed * (idx % 2 == 0 ? 1.0 : -0.82) + layerFactor * 1.3

                        var path = Path()
                        for s in 0...segments {
                            let angle = (Double(s) / Double(segments)) * .pi * 2.0
                            let wave = sin(angle * freq + phase) * 0.65 + cos(angle * (freq + 1) - phase * 0.7) * 0.35
                            let r = r0 + wave * amp
                            let pt = CGPoint(
                                x: center.x + CGFloat(cos(angle) * r),
                                y: center.y + CGFloat(sin(angle) * r)
                            )
                            if s == 0 {
                                path.move(to: pt)
                            } else {
                                path.addLine(to: pt)
                            }
                        }
                        path.closeSubpath()
                        let strokeAlpha = ringOpacity * (1.0 - Double(idx) * 0.28)
                        ctx.stroke(path, with: .color(Theme.ink.opacity(strokeAlpha)), lineWidth: idx == 0 ? 1.4 : 0.9)
                    }
                }

                // 中央曜石 / 象牙实心呼吸球 + 品牌几何 L
                Circle()
                    .fill(Theme.accent)
                    .frame(width: 132, height: 132)
                    .opacity(state == .muted ? 0.42 : 1.0)
                    .overlay {
                        if state == .thinking {
                            HStack(spacing: 7) {
                                ForEach(0..<3, id: \.self) { i in
                                    let bounce = 0.5 + 0.5 * sin(t * 5.2 - Double(i) * 0.85)
                                    Capsule()
                                        .fill(Theme.onAccent)
                                        .frame(width: 6, height: 10 + CGFloat(bounce * 18))
                                }
                            }
                        } else if state == .muted {
                            Image(systemName: "mic.slash.fill")
                                .font(.system(size: 30, weight: .medium))
                                .foregroundStyle(Theme.onAccent)
                        } else {
                            ArchitecturalLShape()
                                .fill(Theme.onAccent)
                                .frame(width: 44, height: 44)
                        }
                    }
                    .scaleEffect(modeScale)
            }
        }
    }
}

// MARK: - 音色与陪伴风格选择面板

private struct VoiceSettingsSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let voices: [VoiceOption]
    let personas: [VoicePersonaOption]
    let session: VoiceSessionManager

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("陪伴风格")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .padding(.horizontal, 4)

                        VStack(spacing: 8) {
                            ForEach(personas) { p in
                                let selected = settings.voicePersona == p.id
                                Button {
                                    Haptics.selection()
                                    settings.voicePersona = p.id
                                } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(p.name)
                                                .font(.system(size: 15.5, weight: .semibold))
                                                .foregroundStyle(Theme.ink)
                                            Text(p.subtitle)
                                                .font(.system(size: 12.5))
                                                .foregroundStyle(Theme.secondaryInk)
                                        }
                                        Spacer()
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 20))
                                            .foregroundStyle(selected ? Theme.accent : Theme.tertiaryInk)
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .background(selected ? Theme.accentSoft : Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .strokeBorder(selected ? Theme.accent.opacity(0.3) : Theme.hairline, lineWidth: 0.8)
                                    }
                                }
                                .buttonStyle(PressableStyle(scale: 0.98))
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("声音音色")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .padding(.horizontal, 4)

                        VStack(spacing: 8) {
                            ForEach(voices) { v in
                                let selected = settings.voiceID == v.id
                                let isPreviewing = session.previewingVoiceID == v.id
                                HStack(spacing: 12) {
                                    Button {
                                        Haptics.selection()
                                        settings.voiceID = v.id
                                    } label: {
                                        HStack(spacing: 12) {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(v.name)
                                                    .font(.system(size: 15.5, weight: .semibold))
                                                    .foregroundStyle(Theme.ink)
                                                Text(v.subtitle)
                                                    .font(.system(size: 12.5))
                                                    .foregroundStyle(Theme.secondaryInk)
                                            }
                                            Spacer()
                                            if selected {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 14, weight: .bold))
                                                    .foregroundStyle(Theme.accent)
                                            }
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        Haptics.tap()
                                        session.previewVoice(v.id, config: settings.config)
                                    } label: {
                                        Image(systemName: isPreviewing ? "stop.fill" : "play.fill")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(isPreviewing ? Theme.onAccent : Theme.ink)
                                            .frame(width: 32, height: 32)
                                            .background(isPreviewing ? Theme.accent : Theme.surfaceSubtle, in: Circle())
                                    }
                                    .buttonStyle(PressableStyle(scale: 0.92))
                                    .accessibilityLabel(isPreviewing ? "停止试听\(v.name)" : "试听\(v.name)")
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 11)
                                .background(selected ? Theme.accentSoft : Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(selected ? Theme.accent.opacity(0.3) : Theme.hairline, lineWidth: 0.8)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
            .background(Theme.background)
            .navigationTitle("语音设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(.system(size: 15, weight: .semibold))
                }
            }
        }
    }
}
