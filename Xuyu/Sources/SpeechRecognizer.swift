import AVFoundation
import Foundation
import Speech
import UIKit

/// 非 MainActor 的音频采集与转码管线：
/// 在音频渲染线程中安全地：
/// 1. 实时计算 RMS / 峰值 dB 供波形展示与静音判定；
/// 2. 将原始采样直接送入 Apple 端侧 `SFSpeechAudioBufferRecognitionRequest`（<50ms 逐字上屏）；
/// 3. 将采样副本派发到串行队列，经 `AVAudioConverter` 转为 16 kHz 单声道 16-bit PCM WAV 落盘，
///    供松手后上传后端 SenseVoice 精修标点与中英文术语。
private final class LiveAudioCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let writeQueue = DispatchQueue(label: "app.xuyu.speech.wav", qos: .userInitiated)
    private let lock = NSLock()

    private var audioFile: AVAudioFile?
    private var converter: AVAudioConverter?
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var latestDB: Float = -160.0
    private var peakDB: Float = -160.0
    private var isStopped = false
    private var tapInstalled = false

    func start(url: URL, speechRequest: SFSpeechAudioBufferRecognitionRequest?) throws {
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "XuyuSTT",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "麦克风输入格式不可用，请重试。"]
            )
        }

        let wavSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: wavSettings,
            commonFormat: .pcmFormatInt16,
            interleaved: true
        )
        guard let conv = AVAudioConverter(from: hwFormat, to: file.processingFormat) else {
            throw NSError(
                domain: "XuyuSTT",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "无法初始化音频重采样器。"]
            )
        }

        lock.lock()
        self.audioFile = file
        self.converter = conv
        self.speechRequest = speechRequest
        self.latestDB = -160.0
        self.peakDB = -160.0
        self.isStopped = false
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

    func currentMeters() -> (averageDB: Float, peakDB: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (latestDB, peakDB)
    }

    @discardableResult
    func stop() -> Float {
        lock.lock()
        isStopped = true
        let req = speechRequest
        speechRequest = nil
        let capturedPeak = peakDB
        lock.unlock()

        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        req?.endAudio()

        writeQueue.sync {
            self.audioFile = nil
            self.converter = nil
        }
        return capturedPeak
    }

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        let frameCount = buffer.frameLength
        guard frameCount > 0 else { return }

        let (avgDB, pktPeakDB) = Self.computePowerDB(buffer)

        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        latestDB = avgDB
        if pktPeakDB > peakDB {
            peakDB = pktPeakDB
        }
        let req = speechRequest
        lock.unlock()

        // 路径 1：端侧实时逐字上屏
        req?.append(buffer)

        // 路径 2：复制采样帧并异步转码写入 16kHz 单声道 WAV
        guard let copy = Self.copyBuffer(buffer) else { return }
        writeQueue.async { [weak self] in
            self?.convertAndWrite(copy)
        }
    }

    private func convertAndWrite(_ inputBuffer: AVAudioPCMBuffer) {
        guard let file = audioFile, let conv = converter else { return }
        let ratio = file.processingFormat.sampleRate / max(1.0, inputBuffer.format.sampleRate)
        let capacity = max(64, AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32)
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: capacity) else {
            return
        }

        var didSupplyInput = false
        var convError: NSError?
        let status = conv.convert(to: outputBuffer, error: &convError) { _, outStatus in
            if didSupplyInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didSupplyInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        if status != .error, convError == nil, outputBuffer.frameLength > 0 {
            try? file.write(from: outputBuffer)
        }
    }

    private static func copyBuffer(_ src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let dst = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: src.frameLength) else {
            return nil
        }
        dst.frameLength = src.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(src.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(dst.mutableAudioBufferList)
        let count = min(srcList.count, dstList.count)
        for i in 0..<count {
            let bytes = min(srcList[i].mDataByteSize, dstList[i].mDataByteSize)
            if let sData = srcList[i].mData, let dData = dstList[i].mData, bytes > 0 {
                memcpy(dData, sData, Int(bytes))
                dstList[i].mDataByteSize = bytes
            }
        }
        return dst
    }

    private static func computePowerDB(_ buffer: AVAudioPCMBuffer) -> (Float, Float) {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return (-160.0, -160.0) }

        var sumSquares: Float = 0
        var maxSample: Float = 0

        if let floatData = buffer.floatChannelData {
            let ch = floatData[0]
            for i in 0..<frames {
                let s = ch[i]
                let a = abs(s)
                if a > maxSample { maxSample = a }
                sumSquares += s * s
            }
        } else if let int16Data = buffer.int16ChannelData {
            let ch = int16Data[0]
            let scale: Float = 1.0 / 32768.0
            for i in 0..<frames {
                let s = Float(ch[i]) * scale
                let a = abs(s)
                if a > maxSample { maxSample = a }
                sumSquares += s * s
            }
        } else {
            return (-160.0, -160.0)
        }

        let rms = sqrtf(sumSquares / Float(frames))
        let avgDB = 20.0 * log10f(max(rms, 1e-7))
        let pkDB = 20.0 * log10f(max(maxSample, 1e-7))
        return (avgDB, pkDB)
    }
}

/// 混合实时语音识别器：
/// 说话时单路 `AVAudioEngine` 同步驱动：
/// - 端侧 `SFSpeechAudioBufferRecognitionRequest` 逐字上屏（<50ms）；
/// - 16 kHz 单声道 16-bit PCM WAV 落盘 + 20Hz 波形采样；
/// 松手后上传 WAV 至后端 SenseVoice 精修标点与中英文术语（失败时无缝保留端侧实时稿）。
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
    @Published private(set) var canRetryLastAudio = false
    @Published var errorMessage: String?

    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }
    var isActive: Bool { state != .idle }

    private var sessionToken: Int = 0
    private var capture: LiveAudioCapture?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var recordingURL: URL?
    private var recordingStartedAt: Date?
    private var meterTask: Task<Void, Never>?
    private var transcribeTask: Task<Void, Never>?
    private var lastAudioData: Data?
    private var lastConfig: APIConfig?
    private var lastHint: String = ""
    private var isStarting = false
    private var ownsAudioSession = false
    private var pendingFinish: (config: APIConfig, hint: String)?

    func start(config: APIConfig? = nil, hint: String = "") {
        guard state == .idle && !isStarting else { return }
        sessionToken &+= 1
        let token = sessionToken

        lastConfig = config
        lastHint = hint
        errorMessage = nil
        liveTranscript = ""
        lastAudioData = nil
        canRetryLastAudio = false
        pendingFinish = nil
        levels = Array(repeating: 0.08, count: Self.barCount)
        elapsedSeconds = 0

        // 快速同步路径：已授麦克风权限且语音权限非未决定时，零延迟立刻启动录音
        let micPermission = AVAudioApplication.shared.recordPermission
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        if micPermission == .granted && speechStatus != .notDetermined {
            do {
                try beginRecording(token: token, enableLivePreview: speechStatus == .authorized)
            } catch {
                cleanupCapture(removeFile: true)
                state = .idle
                errorMessage = "无法启动录音：\(error.localizedDescription)"
            }
            return
        }

        isStarting = true
        Task { @MainActor [weak self] in
            guard let self, self.sessionToken == token, self.state == .idle else { return }
            let granted = await Self.requestMicPermission()
            guard self.sessionToken == token, self.state == .idle else {
                if self.sessionToken == token { self.isStarting = false }
                return
            }
            guard granted else {
                self.isStarting = false
                self.pendingFinish = nil
                self.errorMessage = "请在 设置 → 絮语 中开启「麦克风」权限。"
                return
            }

            let speechAllowed = await Self.requestSpeechPermissionIfNeeded()
            guard self.sessionToken == token, self.state == .idle else {
                if self.sessionToken == token { self.isStarting = false }
                return
            }

            do {
                try self.beginRecording(token: token, enableLivePreview: speechAllowed)
                self.isStarting = false
                if let pf = self.pendingFinish {
                    self.pendingFinish = nil
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard self.sessionToken == token, self.state == .recording else { return }
                    self.finishAndTranscribe(config: pf.config, hint: pf.hint)
                }
            } catch {
                self.isStarting = false
                self.pendingFinish = nil
                self.cleanupCapture(removeFile: true)
                self.state = .idle
                self.errorMessage = "无法启动录音：\(error.localizedDescription)"
            }
        }
    }

    func finishAndTranscribe(config: APIConfig, hint: String = "") {
        guard state == .recording else {
            if isStarting {
                pendingFinish = (config, hint)
                return
            }
            cancel()
            return
        }
        lastConfig = config
        lastHint = hint

        let draft = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let elapsed = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let url = recordingURL

        sessionToken &+= 1
        meterTask?.cancel()
        meterTask = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        let peak = capture?.stop() ?? -160.0
        capture = nil
        recordingStartedAt = nil
        releaseAudioSessionIfOwned()

        guard let url,
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            cleanupCapture(removeFile: true)
            if !draft.isEmpty {
                commitFinalText(draft)
            } else {
                liveTranscript = ""
                state = .idle
                errorMessage = "没有读取到录音内容，请重试。"
            }
            return
        }
        try? FileManager.default.removeItem(at: url)
        recordingURL = nil

        if draft.isEmpty && (elapsed < Self.minDurationSeconds || peak <= Self.silencePeakDB) {
            liveTranscript = ""
            state = .idle
            errorMessage = "没有检测到清晰人声，请靠近麦克风重试。"
            return
        }

        lastAudioData = data
        canRetryLastAudio = true
        runTranscription(data: data, config: config, hint: hint, fallbackDraft: draft)
    }

    func retryLastTranscription(config: APIConfig? = nil, hint: String? = nil) {
        guard let data = lastAudioData else { return }
        let useConfig = config ?? lastConfig
        guard let useConfig else { return }
        let useHint = hint ?? lastHint
        errorMessage = nil
        runTranscription(data: data, config: useConfig, hint: useHint, fallbackDraft: "")
    }

    func cancel() {
        sessionToken &+= 1
        isStarting = false
        pendingFinish = nil
        meterTask?.cancel()
        meterTask = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        cleanupCapture(removeFile: true)
        liveTranscript = ""
        lastAudioData = nil
        canRetryLastAudio = false
        elapsedSeconds = 0
        levels = Array(repeating: 0.08, count: Self.barCount)
        state = .idle
    }

    /// 兼容旧调用方（发送或清理时立即终止录音/转写）
    func stop() {
        cancel()
    }

    // MARK: - 内部实现

    private func beginRecording(token: Int, enableLivePreview: Bool) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        ownsAudioSession = true

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("xuyu-stt-\(UUID().uuidString).wav")

        // 可选端侧实时识别请求（权限拒绝或不支持时无缝降级为纯录音 + SenseVoice 精修）
        var speechRequest: SFSpeechAudioBufferRecognitionRequest?
        if enableLivePreview {
            let preferredLocale: Locale = {
                let id = Locale.current.identifier.lowercased()
                return id.hasPrefix("zh") ? Locale.current : Locale(identifier: "zh-Hans")
            }()
            if let recognizer = SFSpeechRecognizer(locale: preferredLocale) ?? SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")),
               recognizer.isAvailable {
                let req = SFSpeechAudioBufferRecognitionRequest()
                req.shouldReportPartialResults = true
                req.addsPunctuation = true
                req.taskHint = .dictation
                if recognizer.supportsOnDeviceRecognition {
                    req.requiresOnDeviceRecognition = true
                }
                speechRequest = req
                recognitionTask = recognizer.recognitionTask(with: req) { [weak self] result, _ in
                    guard let result else { return }
                    let partial = result.bestTranscription.formattedString
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionToken == token, self.state == .recording else { return }
                        if partial != self.liveTranscript {
                            self.liveTranscript = partial
                        }
                    }
                }
            }
        }

        let liveCapture = LiveAudioCapture()
        try liveCapture.start(url: url, speechRequest: speechRequest)

        capture = liveCapture
        recordingURL = url
        recordingStartedAt = Date()
        state = .recording
        startMetering()
    }

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.state == .recording, let cap = self.capture else { return }
                let (db, _) = cap.currentMeters()
                let norm = max(0.08, min(1.0, CGFloat((db + 50.0) / 40.0)))
                self.levels.append(norm)
                if self.levels.count > Self.barCount {
                    self.levels.removeFirst(self.levels.count - Self.barCount)
                }

                if let started = self.recordingStartedAt {
                    let secs = max(0, Int(Date().timeIntervalSince(started)))
                    if secs != self.elapsedSeconds {
                        self.elapsedSeconds = secs
                    }
                    if secs >= Self.maxDurationSeconds, let cfg = self.lastConfig {
                        self.finishAndTranscribe(config: cfg, hint: self.lastHint)
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    private func runTranscription(data: Data, config: APIConfig, hint: String, fallbackDraft: String) {
        transcribeTask?.cancel()
        state = .transcribing
        transcribeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let text = try await BackendAPI.transcribeAudio(
                    data: data,
                    mime: "audio/wav",
                    hint: hint,
                    config: config
                )
                guard !Task.isCancelled else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    self.commitFinalText(trimmed)
                } else if !fallbackDraft.isEmpty {
                    self.commitFinalText(fallbackDraft)
                } else {
                    self.state = .idle
                    self.liveTranscript = ""
                    self.lastAudioData = nil
                    self.canRetryLastAudio = false
                    self.errorMessage = "没有听清有效人声，请重试。"
                }
            } catch is CancellationError {
                self.state = .idle
            } catch {
                guard !Task.isCancelled else { return }
                if !fallbackDraft.isEmpty {
                    self.commitFinalText(fallbackDraft)
                } else {
                    self.state = .idle
                    self.liveTranscript = ""
                    self.canRetryLastAudio = true
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func commitFinalText(_ text: String) {
        state = .idle
        liveTranscript = ""
        lastAudioData = nil
        canRetryLastAudio = false
        transcript = text
        resultPulse &+= 1
        Haptics.soft()
    }

    private func cleanupCapture(removeFile: Bool) {
        if let cap = capture {
            _ = cap.stop()
            capture = nil
        }
        if removeFile, let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        recordingURL = nil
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

    nonisolated private static func requestMicPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    nonisolated private static func requestSpeechPermissionIfNeeded() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { newStatus in
                    continuation.resume(returning: newStatus == .authorized)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}
