import AVFoundation
import Foundation
import Observation
import Speech
import UIKit

enum VoiceState: Equatable {
    case idle
    case connecting
    case listening
    case thinking
    case speaking
    case muted
    case error(String)

    var label: String {
        switch self {
        case .idle: return "准备就绪"
        case .connecting: return "连接中"
        case .listening: return "聆听中"
        case .thinking: return "思考中"
        case .speaking: return "说话中"
        case .muted: return "已静音"
        case .error: return "出了点小问题"
        }
    }
}

/// 实时语音陪伴会话管理器：
/// 免提持续聆听（AVAudioEngine + SFSpeechRecognizer）→ 静音自动断句 →
/// 后端快模型 + 神经语音分段预取播放（AVAudioPlayer，异常自动降级本地 AVSpeechSynthesizer）→
/// 轻点即时打断（Barge-in）并自动回到聆听。
@MainActor
@Observable
final class VoiceSessionManager: NSObject {
    private(set) var state: VoiceState = .idle
    private(set) var audioLevel: CGFloat = 0
    private(set) var liveTranscript: String = ""
    private(set) var lastUserText: String = ""
    private(set) var lastAssistantText: String = ""
    private(set) var convID: String?
    private(set) var turnCount: Int = 0
    private(set) var elapsedSeconds: Int = 0
    private(set) var previewingVoiceID: String?
    private(set) var errorDetail: String?

    @ObservationIgnored private var config: APIConfig?
    @ObservationIgnored private var voiceID: String = "zh-CN-XiaoxiaoNeural"
    @ObservationIgnored private var persona: String = "warm"
    @ObservationIgnored private var sessionActive = false
    @ObservationIgnored private var generation: UInt64 = 0

    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    @ObservationIgnored private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var isTapInstalled = false

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private var playbackContinuation: CheckedContinuation<Void, Never>?

    @ObservationIgnored private var silenceTask: Task<Void, Never>?
    @ObservationIgnored private var turnTask: Task<Void, Never>?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var callTimerTask: Task<Void, Never>?
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var stateBeforePreview: VoiceState?
    @ObservationIgnored private var committedThisUtterance = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    // MARK: - 配置同步

    func updatePreferences(voiceID: String, persona: String) {
        self.voiceID = voiceID
        self.persona = persona
    }

    // MARK: - 生命周期

    func start(config: APIConfig, convID: String?, voiceID: String, persona: String) {
        guard !sessionActive else { return }
        self.config = config
        self.convID = convID
        self.voiceID = voiceID
        self.persona = persona
        self.sessionActive = true
        self.errorDetail = nil
        self.liveTranscript = ""
        self.lastUserText = ""
        self.lastAssistantText = ""
        self.turnCount = 0
        self.elapsedSeconds = 0
        self.state = .connecting
        generation &+= 1
        let gen = generation

        UIApplication.shared.isIdleTimerDisabled = true
        startCallTimer()

        Task { @MainActor [weak self] in
            guard let self, self.sessionActive, self.generation == gen else { return }
            guard config.hasAccessCode else {
                self.fail("请先登录账号后再使用语音陪伴。")
                return
            }
            guard await Self.requestSpeechPermission() else {
                self.fail("请在系统设置 → 絮语中开启「语音识别」权限。")
                return
            }
            guard await Self.requestMicPermission() else {
                self.fail("请在系统设置 → 絮语中开启「麦克风」权限。")
                return
            }
            guard self.sessionActive, self.generation == gen else { return }
            guard let recognizer = self.recognizer, recognizer.isAvailable else {
                self.fail("语音识别暂时不可用，请检查网络后再试。")
                return
            }
            do {
                try self.configureAudioSession()
                self.beginListening()
            } catch {
                self.fail("音频设备启动失败：\(error.localizedDescription)")
            }
        }
    }

    func end() {
        sessionActive = false
        generation &+= 1
        cancelAllTasks()
        stopListeningInternal()
        stopPlaybackInternal()
        finishPlaybackContinuation()
        previewingVoiceID = nil
        stateBeforePreview = nil
        audioLevel = 0
        liveTranscript = ""
        state = .idle
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - 交互控制

    func toggleMute() {
        guard sessionActive else { return }
        Haptics.selection()
        if state == .muted {
            errorDetail = nil
            beginListening()
        } else {
            generation &+= 1
            cancelInteractionTasks()
            stopListeningInternal()
            stopPlaybackInternal()
            finishPlaybackContinuation()
            liveTranscript = ""
            audioLevel = 0
            state = .muted
        }
    }

    func sendNowIfListening() {
        guard sessionActive, state == .listening else { return }
        let txt = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !txt.isEmpty else { return }
        Haptics.soft()
        commitTranscript(txt)
    }

    func interruptAndListen() {
        guard sessionActive else { return }
        Haptics.soft()
        generation &+= 1
        cancelInteractionTasks()
        stopPlaybackInternal()
        finishPlaybackContinuation()
        errorDetail = nil
        beginListening()
    }

    func retryListening() {
        guard sessionActive else { return }
        Haptics.soft()
        errorDetail = nil
        beginListening()
    }

    func previewVoice(_ id: String, config: APIConfig) {
        if previewingVoiceID == id {
            previewTask?.cancel()
            previewTask = nil
            stopPlaybackInternal()
            finishPlaybackContinuation()
            previewingVoiceID = nil
            restoreAfterPreview()
            return
        }

        previewTask?.cancel()
        if stateBeforePreview == nil {
            stateBeforePreview = state
        }
        generation &+= 1
        cancelInteractionTasks()
        stopListeningInternal()
        stopPlaybackInternal()
        finishPlaybackContinuation()
        previewingVoiceID = id
        let gen = generation

        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let sample = "你好呀，我是你的语音搭档，今天想聊点什么？"
            do {
                try? self.configureAudioSession()
                let audioData = try await BackendAPI.voiceTTS(text: sample, voice: id, config: config)
                guard !Task.isCancelled, self.generation == gen else { return }
                await self.playAudioData(audioData, gen: gen, driveSpeakingState: false)
            } catch {
                guard !Task.isCancelled, self.generation == gen else { return }
                await self.speakFallback(sample, gen: gen, driveSpeakingState: false)
            }
            guard self.generation == gen else { return }
            self.previewingVoiceID = nil
            self.audioLevel = 0
            self.restoreAfterPreview()
        }
    }

    private func restoreAfterPreview() {
        let prev = stateBeforePreview
        stateBeforePreview = nil
        guard sessionActive else { return }
        if prev == .muted {
            state = .muted
        } else {
            beginListening()
        }
    }

    // MARK: - 音频会话与权限

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
        )
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func startCallTimer() {
        callTimerTask?.cancel()
        callTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.sessionActive else { return }
                self.elapsedSeconds += 1
            }
        }
    }

    private func fail(_ message: String) {
        errorDetail = message
        stopListeningInternal()
        stopPlaybackInternal()
        audioLevel = 0
        state = .error(message)
    }

    // MARK: - 免提聆听与静音自动断句

    private func beginListening() {
        guard sessionActive else { return }
        guard let recognizer, recognizer.isAvailable else {
            fail("语音识别暂时不可用，请稍后重试。")
            return
        }

        stopPlaybackInternal()
        finishPlaybackContinuation()
        stopListeningInternal()
        committedThisUtterance = false
        liveTranscript = ""
        audioLevel = 0
        state = .listening

        do {
            try configureAudioSession()
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if #available(iOS 16.0, *) {
                req.addsPunctuation = true
            }
            recognitionRequest = req

            let node = audioEngine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                fail("麦克风采样格式异常，请重试。")
                return
            }
            Self.installMeteringTap(on: node, format: format, request: req) { [weak self] level in
                Task { @MainActor in
                    guard let self, self.state == .listening else { return }
                    self.audioLevel = self.audioLevel * 0.65 + level * 0.35
                }
            }
            isTapInstalled = true
            audioEngine.prepare()
            try audioEngine.start()

            let gen = generation
            recognitionTask = Self.runRecognition(recognizer, request: req) { [weak self] text, isFinal, hasError in
                Task { @MainActor in
                    guard let self, self.sessionActive, self.generation == gen, self.state == .listening else { return }
                    if let text, !text.isEmpty {
                        self.liveTranscript = text
                        self.scheduleSilenceEndpoint(for: text, gen: gen)
                    }
                    if isFinal {
                        let trimmed = self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            self.commitTranscript(trimmed)
                        } else {
                            self.scheduleRecognitionRestart(gen: gen)
                        }
                    } else if hasError {
                        let trimmed = self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            self.commitTranscript(trimmed)
                        } else {
                            self.scheduleRecognitionRestart(gen: gen)
                        }
                    }
                }
            }
        } catch {
            fail("麦克风启动失败：\(error.localizedDescription)")
        }
    }

    private func scheduleSilenceEndpoint(for text: String, gen: UInt64) {
        silenceTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let endsWithPunctuation = trimmed.last.map { "。！？!?.…".contains($0) } ?? false
        let waitNs: UInt64 = (endsWithPunctuation || trimmed.count > 24) ? 950_000_000 : 1_350_000_000
        silenceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: waitNs)
            guard !Task.isCancelled, let self, self.sessionActive, self.generation == gen, self.state == .listening else { return }
            let latest = self.liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !latest.isEmpty {
                self.commitTranscript(latest)
            }
        }
    }

    private func scheduleRecognitionRestart(gen: UInt64) {
        restartTask?.cancel()
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self, self.sessionActive, self.generation == gen, self.state == .listening else { return }
            self.beginListening()
        }
    }

    private func commitTranscript(_ text: String) {
        guard !committedThisUtterance, sessionActive, let config else { return }
        committedThisUtterance = true
        silenceTask?.cancel()
        restartTask?.cancel()
        stopListeningInternal()

        lastUserText = text
        liveTranscript = ""
        audioLevel = 0
        state = .thinking

        generation &+= 1
        let gen = generation
        let currentConv = convID
        let currentVoice = voiceID
        let currentPersona = persona

        turnTask?.cancel()
        turnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let res = try await BackendAPI.voiceTurn(
                    convID: currentConv,
                    text: text,
                    voice: currentVoice,
                    persona: currentPersona,
                    config: config
                )
                guard self.sessionActive, self.generation == gen else { return }
                self.convID = res.convID
                self.lastAssistantText = res.reply
                self.turnCount += 1
                self.errorDetail = nil
                self.state = .speaking

                let firstData = Data(base64Encoded: res.firstAudioB64)
                let remaining = (!res.firstAudioCoversAll && res.sentences.count > 1)
                    ? Array(res.sentences.dropFirst())
                    : []

                // 并发预取后续分段音频，消除句间停顿
                var prefetchTasks: [Int: Task<Data?, Never>] = [:]
                for (offset, sentence) in remaining.enumerated() {
                    let s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !s.isEmpty else { continue }
                    prefetchTasks[offset] = Task {
                        try? await BackendAPI.voiceTTS(text: s, voice: currentVoice, config: config)
                    }
                }

                if let firstData, !firstData.isEmpty {
                    let played = await self.playAudioData(firstData, gen: gen, driveSpeakingState: true)
                    if !played && self.sessionActive && self.generation == gen {
                        await self.speakFallback(res.reply, gen: gen, driveSpeakingState: true)
                        self.cancelPrefetches(prefetchTasks)
                        self.finishSpeakingTurn(gen: gen)
                        return
                    }
                } else {
                    await self.speakFallback(res.reply, gen: gen, driveSpeakingState: true)
                    self.cancelPrefetches(prefetchTasks)
                    self.finishSpeakingTurn(gen: gen)
                    return
                }

                for (offset, sentence) in remaining.enumerated() {
                    guard self.sessionActive, self.generation == gen else {
                        self.cancelPrefetches(prefetchTasks)
                        return
                    }
                    if let chunkData = await prefetchTasks[offset]?.value, !chunkData.isEmpty {
                        let ok = await self.playAudioData(chunkData, gen: gen, driveSpeakingState: true)
                        if !ok {
                            await self.speakFallback(sentence, gen: gen, driveSpeakingState: true)
                        }
                    } else {
                        await self.speakFallback(sentence, gen: gen, driveSpeakingState: true)
                    }
                }

                self.finishSpeakingTurn(gen: gen)
            } catch is CancellationError {
                return
            } catch {
                guard self.sessionActive, self.generation == gen else { return }
                self.errorDetail = error.localizedDescription
                self.state = .error(error.localizedDescription)
            }
        }
    }

    private func cancelPrefetches(_ tasks: [Int: Task<Data?, Never>]) {
        for task in tasks.values { task.cancel() }
    }

    private func finishSpeakingTurn(gen: UInt64) {
        guard sessionActive, generation == gen else { return }
        audioLevel = 0
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, self.sessionActive, self.generation == gen, self.state != .muted else { return }
            self.beginListening()
        }
    }

    // MARK: - 音频播放与本地兜底朗读

    @discardableResult
    private func playAudioData(_ data: Data, gen: UInt64, driveSpeakingState: Bool) async -> Bool {
        guard generation == gen else { return false }
        do {
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            p.isMeteringEnabled = true
            p.prepareToPlay()
            player = p
            if driveSpeakingState {
                state = .speaking
            }
            guard p.play() else {
                player = nil
                return false
            }
            startPlayerMetering(gen: gen)
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.playbackContinuation = cont
            }
            meterTask?.cancel()
            meterTask = nil
            audioLevel = 0
            return true
        } catch {
            player = nil
            return false
        }
    }

    private func startPlayerMetering(gen: UInt64) {
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == gen, let p = self.player, p.isPlaying else { return }
                p.updateMeters()
                let db = p.averagePower(forChannel: 0)
                let normalized = max(0, min(1, (db + 48) / 42))
                self.audioLevel = self.audioLevel * 0.5 + CGFloat(normalized) * 0.5
                try? await Task.sleep(nanoseconds: 33_000_000)
            }
        }
    }

    private func speakFallback(_ text: String, gen: UInt64, driveSpeakingState: Bool) async {
        guard generation == gen else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if driveSpeakingState {
            state = .speaking
        }
        let utterance = AVSpeechUtterance(string: trimmed)
        utterance.voice = Self.bestChineseVoice()
        utterance.rate = 0.51
        utterance.pitchMultiplier = 1.03
        startSyntheticPulse(gen: gen)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.playbackContinuation = cont
            self.synthesizer.speak(utterance)
        }
        meterTask?.cancel()
        meterTask = nil
        audioLevel = 0
    }

    private func startSyntheticPulse(gen: UInt64) {
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            var phase = 0.0
            while !Task.isCancelled {
                guard let self, self.generation == gen else { return }
                phase += 0.35
                let val = 0.35 + 0.28 * sin(phase) + 0.14 * sin(phase * 2.3)
                self.audioLevel = CGFloat(max(0.1, min(0.95, val)))
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private static func bestChineseVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix("zh-cn") }
        if #available(iOS 16.0, *) {
            if let premium = voices.first(where: { $0.quality == .premium }) { return premium }
        }
        if let enhanced = voices.first(where: { $0.quality == .enhanced }) { return enhanced }
        return voices.first ?? AVSpeechSynthesisVoice(language: "zh-CN")
    }

    private func finishPlaybackContinuation() {
        if let cont = playbackContinuation {
            playbackContinuation = nil
            cont.resume()
        }
    }

    // MARK: - 清理辅助

    private func stopListeningInternal() {
        silenceTask?.cancel()
        silenceTask = nil
        restartTask?.cancel()
        restartTask = nil
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        if isTapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func stopPlaybackInternal() {
        meterTask?.cancel()
        meterTask = nil
        if let p = player {
            p.stop()
            player = nil
        }
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    private func cancelInteractionTasks() {
        silenceTask?.cancel()
        silenceTask = nil
        restartTask?.cancel()
        restartTask = nil
        turnTask?.cancel()
        turnTask = nil
    }

    private func cancelAllTasks() {
        cancelInteractionTasks()
        callTimerTask?.cancel()
        callTimerTask = nil
        previewTask?.cancel()
        previewTask = nil
        meterTask?.cancel()
        meterTask = nil
    }

    // MARK: - 后台线程安全回调

    nonisolated private static func installMeteringTap(
        on node: AVAudioInputNode,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest,
        onLevel: @escaping @Sendable (CGFloat) -> Void
    ) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<frameLength {
                let s = channelData[i]
                sum += s * s
            }
            let rms = sqrt(sum / Float(frameLength))
            let scaled = max(0, min(1, (rms - 0.008) * 14.0))
            onLevel(CGFloat(scaled))
        }
    }

    nonisolated private static func runRecognition(
        _ recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        handler: @escaping @Sendable (String?, Bool, Bool) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let txt = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            handler(txt, isFinal, error != nil)
        }
    }

    nonisolated private static func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
    }

    nonisolated private static func requestMicPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}

// MARK: - 播放代理（nonisolated 回调回主线程）

extension VoiceSessionManager: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.player = nil
            self.finishPlaybackContinuation()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.player = nil
            self.finishPlaybackContinuation()
        }
    }
}

extension VoiceSessionManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.finishPlaybackContinuation()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.finishPlaybackContinuation()
        }
    }
}
