import AVFoundation
import Foundation
import SwiftUI

/// 轻量 16 kHz Int16 单声道 PCM 麦克风采集器（仅用于输入框听写 `mode: "dictate"`）：
/// - 零临时 WAV 文件落盘、零 Apple Speech framework；
/// - 每 40ms (1280B) 直接输出一帧 PCM 给统一的全双工 WebSocket (`VoiceWSClient`)，并实时回传音量电平。
private final class DictateMicStreamer: @unchecked Sendable {
    var onPCMFrame: (@Sendable (Data) -> Void)?
    var onLevelDB: (@Sendable (Float) -> Void)?

    private let engine = AVAudioEngine()
    private let targetSR: Double = 16_000
    private let lock = NSLock()
    private var tapInstalled = false
    private var isStopped = false
    private var pcmBuf = Data()
    private var peakDB: Float = -160.0

    func start() throws {
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "XuyuVoice",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "麦克风输入格式不可用，请重试。"]
            )
        }

        lock.lock()
        isStopped = false
        peakDB = -160.0
        pcmBuf.removeAll(keepingCapacity: true)
        lock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer)
        }
        tapInstalled = true

        engine.prepare()
        do {
            try engine.start()
        } catch {
            _ = stop()
            throw error
        }
    }

    @discardableResult
    func stop() -> Float {
        lock.lock()
        isStopped = true
        let capturedPeak = peakDB
        let remainder = pcmBuf
        pcmBuf.removeAll(keepingCapacity: false)
        lock.unlock()

        if !remainder.isEmpty {
            let usable = remainder.count - (remainder.count % 2)
            if usable >= 2 {
                onPCMFrame?(Data(remainder.prefix(usable)))
            }
        }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        return capturedPeak
    }

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let stopped = isStopped
        lock.unlock()
        if stopped { return }

        let frames = Int(buffer.frameLength)
        let srcSR = buffer.format.sampleRate
        guard frames > 0, srcSR > 0 else { return }

        let chCount = max(1, Int(buffer.format.channelCount))
        let isInterleaved = buffer.format.isInterleaved
        var mono = [Float](repeating: 0, count: frames)
        var sumSq: Float = 0
        var maxSample: Float = 0

        if let floatCh = buffer.floatChannelData {
            if isInterleaved {
                let ptr = floatCh[0]
                for i in 0..<frames {
                    var sum: Float = 0
                    let base = i * chCount
                    for c in 0..<chCount { sum += ptr[base + c] }
                    let s = sum / Float(chCount)
                    mono[i] = s
                    sumSq += s * s
                    let a = abs(s)
                    if a > maxSample { maxSample = a }
                }
            } else {
                for c in 0..<chCount {
                    let ptr = floatCh[c]
                    for i in 0..<frames { mono[i] += ptr[i] }
                }
                let inv = chCount > 1 ? (1.0 / Float(chCount)) : 1.0
                for i in 0..<frames {
                    let s = mono[i] * inv
                    mono[i] = s
                    sumSq += s * s
                    let a = abs(s)
                    if a > maxSample { maxSample = a }
                }
            }
        } else if let int16Ch = buffer.int16ChannelData {
            let scale: Float = 1.0 / 32768.0
            if isInterleaved {
                let ptr = int16Ch[0]
                for i in 0..<frames {
                    var sum: Float = 0
                    let base = i * chCount
                    for c in 0..<chCount { sum += Float(ptr[base + c]) * scale }
                    let s = sum / Float(chCount)
                    mono[i] = s
                    sumSq += s * s
                    let a = abs(s)
                    if a > maxSample { maxSample = a }
                }
            } else {
                for c in 0..<chCount {
                    let ptr = int16Ch[c]
                    for i in 0..<frames { mono[i] += Float(ptr[i]) * scale }
                }
                let inv = chCount > 1 ? (1.0 / Float(chCount)) : 1.0
                for i in 0..<frames {
                    let s = mono[i] * inv
                    mono[i] = s
                    sumSq += s * s
                    let a = abs(s)
                    if a > maxSample { maxSample = a }
                }
            }
        } else {
            return
        }

        let rms = sqrtf(sumSq / Float(frames))
        let avgDB = 20.0 * log10f(max(rms, 1e-7))
        let pkDB = 20.0 * log10f(max(maxSample, 1e-7))

        let dstFrames = max(1, Int((Double(frames) * (targetSR / srcSR)).rounded()))
        var outSamples = [Int16](repeating: 0, count: dstFrames)
        if abs(srcSR - targetSR) < 1.0 || frames == 1 {
            let count = min(frames, dstFrames)
            for i in 0..<count {
                let s = max(-1.0, min(1.0, mono[i]))
                outSamples[i] = Int16((s * 32767.0).rounded())
            }
        } else {
            let step = Double(frames - 1) / Double(max(1, dstFrames - 1))
            for i in 0..<dstFrames {
                let pos = Double(i) * step
                let idx = Int(pos)
                let next = min(frames - 1, idx + 1)
                let frac = Float(pos - Double(idx))
                let s = max(-1.0, min(1.0, mono[idx] * (1.0 - frac) + mono[next] * frac))
                outSamples[i] = Int16((s * 32767.0).rounded())
            }
        }

        let chunk = outSamples.withUnsafeBytes { Data($0) }
        var framesToSend: [Data] = []

        lock.lock()
        if !isStopped {
            if pkDB > peakDB { peakDB = pkDB }
            pcmBuf.append(chunk)
            let frameBytes = 1280 // 40ms @ 16kHz Int16 mono
            while pcmBuf.count >= frameBytes {
                framesToSend.append(Data(pcmBuf.prefix(frameBytes)))
                pcmBuf.removeFirst(frameBytes)
            }
        }
        lock.unlock()

        onLevelDB?(avgDB)
        for f in framesToSend {
            onPCMFrame?(f)
        }
    }
}

/// 统一输入框语音听写器：直接复用服务器全双工 WebSocket (`mode: "dictate"`)：
/// - 说话时由服务器流式 Zipformer INT8 逐字返回实时字幕 (`user_partial`)；
/// - 松手时由常驻 `SenseVoiceSmall INT8` 精修标点/术语并回传 `dictate_final`；
/// - 完整保持音乐后台播放不断播，支持同步零延迟起录。
@MainActor
final class SpeechRecognizer: ObservableObject {
    enum State: Equatable {
        case idle
        case recording
        case transcribing
    }

    static let barCount = 28
    private static let maxDurationSeconds = 120
    private static let minDurationSeconds: TimeInterval = 0.18
    private static let silencePeakDB: Float = -60.0

    @Published private(set) var state: State = .idle
    @Published private(set) var liveTranscript = ""
    @Published private(set) var transcript = ""
    @Published private(set) var resultPulse: Int = 0
    @Published private(set) var levels: [CGFloat] = Array(repeating: 0.08, count: barCount)
    @Published private(set) var elapsedSeconds: Int = 0
    @Published var errorMessage: String?

    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }
    var isActive: Bool { state != .idle }

    private var sessionToken: Int = 0
    private var streamer: DictateMicStreamer?
    private var wsClient: VoiceWSClient?
    private var recordingStartedAt: Date?
    private var meterTask: Task<Void, Never>?
    private var finalizeTimeoutTask: Task<Void, Never>?
    private var isStarting = false
    private var ownsAudioSession = false
    private var pendingFinish: (config: APIConfig, hint: String)?
    private var lastConfig: APIConfig?
    private var lastHint: String = ""

    func start(config: APIConfig? = nil, hint: String = "") {
        guard state == .idle && !isStarting else { return }
        guard let cfg = config, cfg.hasAccessCode else {
            errorMessage = "请先登录后再使用语音输入。"
            return
        }

        sessionToken &+= 1
        let token = sessionToken
        lastConfig = cfg
        lastHint = hint
        errorMessage = nil
        liveTranscript = ""
        elapsedSeconds = 0
        levels = Array(repeating: 0.08, count: Self.barCount)

        // 麦克风权限已授权时同步零延迟起录，彻底消除按住说话首字吞字
        if AVAudioApplication.sharedInstance().recordPermission == .granted {
            beginStreamingSync(token: token, config: cfg)
            return
        }

        isStarting = true
        Task { @MainActor [weak self] in
            let micOK = await AVAudioApplication.requestRecordPermission()
            guard let self, self.sessionToken == token else { return }
            self.isStarting = false
            guard micOK else {
                self.pendingFinish = nil
                self.errorMessage = "请在系统设置里允许絮语访问麦克风。"
                return
            }
            self.beginStreamingSync(token: token, config: cfg)
        }
    }

    private func beginStreamingSync(token: Int, config: APIConfig) {
        let ws = VoiceWSClient(config: config)
        ws.onEvent = { [weak self] ev in
            Task { @MainActor in
                self?.handleWSEvent(ev, token: token)
            }
        }
        do {
            try ws.connect()
            ws.sendConfig(mode: "dictate", clientDevice: "iOS")
        } catch {
            errorMessage = "无法连接语音服务，请检查网络。"
            return
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
            )
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            ownsAudioSession = true

            let mic = DictateMicStreamer()
            mic.onPCMFrame = { [weak ws] frame in
                ws?.sendPCM(frame)
            }
            mic.onLevelDB = { [weak self] avgDB in
                Task { @MainActor in
                    guard let self, self.sessionToken == token, self.state == .recording else { return }
                    let normalized = max(0.08, min(1.0, CGFloat((avgDB + 52.0) / 40.0)))
                    self.levels.removeFirst()
                    self.levels.append(normalized)
                }
            }
            try mic.start()

            wsClient = ws
            streamer = mic
            recordingStartedAt = Date()
            state = .recording
            Haptics.soft()

            meterTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard let self, self.sessionToken == token, self.state == .recording else { break }
                    let sec = self.recordingStartedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
                    self.elapsedSeconds = sec
                    if sec >= Self.maxDurationSeconds, let cfg = self.lastConfig {
                        self.finishAndTranscribe(config: cfg, hint: self.lastHint)
                        break
                    }
                }
            }

            if let pending = pendingFinish {
                pendingFinish = nil
                finishAndTranscribe(config: pending.config, hint: pending.hint)
            }
        } catch {
            ws.disconnect()
            cleanupSession()
            errorMessage = error.localizedDescription
            state = .idle
        }
    }

    func finishAndTranscribe(config: APIConfig, hint: String = "") {
        if isStarting {
            pendingFinish = (config, hint)
            return
        }
        guard state == .recording else { return }

        lastConfig = config
        lastHint = hint
        let draft = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let elapsed = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let token = sessionToken

        meterTask?.cancel()
        meterTask = nil
        let peak = streamer?.stop() ?? -160.0
        streamer = nil
        recordingStartedAt = nil
        releaseAudioSessionIfOwned()

        if draft.isEmpty && (elapsed < Self.minDurationSeconds || peak <= Self.silencePeakDB) {
            wsClient?.sendCancel()
            wsClient?.disconnect()
            wsClient = nil
            liveTranscript = ""
            state = .idle
            errorMessage = "没有检测到清晰人声，请靠近麦克风重试。"
            return
        }

        state = .transcribing
        wsClient?.sendCommit()
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, self.sessionToken == token, self.state == .transcribing else { return }
            self.finishWithText(draft, token: token)
        }
    }

    func cancel() {
        sessionToken &+= 1
        isStarting = false
        pendingFinish = nil
        meterTask?.cancel()
        meterTask = nil
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        if let mic = streamer {
            _ = mic.stop()
            streamer = nil
        }
        wsClient?.sendCancel()
        wsClient?.disconnect()
        wsClient = nil
        recordingStartedAt = nil
        releaseAudioSessionIfOwned()
        liveTranscript = ""
        elapsedSeconds = 0
        levels = Array(repeating: 0.08, count: Self.barCount)
        state = .idle
    }

    func stop() {
        cancel()
    }

    private func handleWSEvent(_ ev: VoiceWSEvent, token: Int) {
        guard sessionToken == token else { return }
        switch ev {
        case .userPartial(let text):
            if !text.isEmpty && state == .recording {
                liveTranscript = text
            }
        case .dictateFinal(let text):
            let fallback = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            finishWithText(cleaned.isEmpty ? fallback : cleaned, token: token)
        case .error(let msg):
            if state == .transcribing {
                finishWithText(liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines), token: token)
            } else if state == .recording {
                errorMessage = msg
            }
        case .closed:
            if state == .transcribing {
                finishWithText(liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines), token: token)
            }
        default:
            break
        }
    }

    private func finishWithText(_ raw: String, token: Int) {
        guard sessionToken == token else { return }
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        wsClient?.disconnect()
        wsClient = nil
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        liveTranscript = ""
        state = .idle
        if text.isEmpty {
            errorMessage = "没有识别到清晰内容，请重试。"
            return
        }
        transcript = text
        resultPulse &+= 1
        Haptics.soft()
    }

    private func cleanupSession() {
        meterTask?.cancel()
        meterTask = nil
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        if let mic = streamer {
            _ = mic.stop()
            streamer = nil
        }
        wsClient?.disconnect()
        wsClient = nil
        recordingStartedAt = nil
        releaseAudioSessionIfOwned()
    }

    private func releaseAudioSessionIfOwned() {
        guard ownsAudioSession else { return }
        ownsAudioSession = false
        if PhoneMediaPlayer.shared.isPlaying {
            PhoneMediaPlayer.shared.restorePlaybackSessionIfNeeded()
        } else {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
