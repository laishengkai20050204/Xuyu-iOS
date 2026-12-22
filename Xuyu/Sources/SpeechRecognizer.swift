import AVFoundation
import Foundation
import UIKit

/// AI 多模态语音识别录音器：
/// 本地录制 16 kHz 单声道 16-bit PCM WAV + 实时 20Hz 波形采样，
/// 结束后上传至后端 Gemini 原生音频转写（自动注入长期记忆词库与标点纠错）。
/// 网络抖动时保留最近一段音频，支持一键重试转写而无需重录。
@MainActor
final class SpeechRecognizer: ObservableObject {
    enum State: Equatable {
        case idle
        case recording
        case transcribing
    }

    static let barCount = 28
    private static let maxDurationSeconds = 120
    private static let minDurationSeconds: TimeInterval = 0.35
    private static let silencePeakDB: Float = -54.0

    @Published private(set) var state: State = .idle
    @Published private(set) var transcript = ""
    @Published private(set) var resultPulse: Int = 0
    @Published private(set) var levels: [CGFloat] = Array(repeating: 0.08, count: barCount)
    @Published private(set) var elapsedSeconds: Int = 0
    @Published private(set) var canRetryLastAudio = false
    @Published var errorMessage: String?

    var isRecording: Bool { state == .recording }
    var isTranscribing: Bool { state == .transcribing }
    var isActive: Bool { state != .idle }

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var recordingStartedAt: Date?
    private var peakPowerDB: Float = -160.0
    private var meterTask: Task<Void, Never>?
    private var transcribeTask: Task<Void, Never>?
    private var lastAudioData: Data?
    private var lastConfig: APIConfig?
    private var lastHint: String = ""

    func start(config: APIConfig? = nil, hint: String = "") {
        guard state == .idle else { return }
        lastConfig = config
        lastHint = hint
        errorMessage = nil
        lastAudioData = nil
        canRetryLastAudio = false
        levels = Array(repeating: 0.08, count: Self.barCount)
        elapsedSeconds = 0
        peakPowerDB = -160.0

        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await Self.requestMicPermission()
            guard granted else {
                self.errorMessage = "请在 设置 → 絮语 中开启「麦克风」权限。"
                return
            }
            guard self.state == .idle else { return }
            do {
                try self.beginRecording()
            } catch {
                self.cleanupRecorder(removeFile: true)
                self.state = .idle
                self.errorMessage = "无法启动录音：\(error.localizedDescription)"
            }
        }
    }

    func finishAndTranscribe(config: APIConfig, hint: String = "") {
        guard state == .recording else { return }
        lastConfig = config
        lastHint = hint

        let elapsed = recordingStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let peak = peakPowerDB
        let url = recordingURL

        meterTask?.cancel()
        meterTask = nil
        recorder?.stop()
        recorder = nil
        recordingStartedAt = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard let url,
              let data = try? Data(contentsOf: url),
              !data.isEmpty else {
            cleanupRecorder(removeFile: true)
            state = .idle
            errorMessage = "没有读取到录音内容，请重试。"
            return
        }
        try? FileManager.default.removeItem(at: url)
        recordingURL = nil

        if elapsed < Self.minDurationSeconds || peak <= Self.silencePeakDB {
            state = .idle
            errorMessage = "没有检测到清晰人声，请靠近麦克风重试。"
            return
        }

        lastAudioData = data
        canRetryLastAudio = true
        runTranscription(data: data, config: config, hint: hint)
    }

    func retryLastTranscription(config: APIConfig? = nil, hint: String? = nil) {
        guard let data = lastAudioData else { return }
        let useConfig = config ?? lastConfig
        guard let useConfig else { return }
        let useHint = hint ?? lastHint
        errorMessage = nil
        runTranscription(data: data, config: useConfig, hint: useHint)
    }

    func cancel() {
        meterTask?.cancel()
        meterTask = nil
        transcribeTask?.cancel()
        transcribeTask = nil
        cleanupRecorder(removeFile: true)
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

    private func beginRecording() throws {
        let session = AVAudioSession.sharedInstance()
        let btOption: AVAudioSession.CategoryOptions
        if #available(iOS 26.0, *) {
            btOption = .allowBluetoothHFP
        } else {
            btOption = .allowBluetooth
        }
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, btOption])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("xuyu-stt-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
        ]

        let rec = try AVAudioRecorder(url: url, settings: settings)
        rec.isMeteringEnabled = true
        guard rec.prepareToRecord(), rec.record() else {
            throw NSError(domain: "XuyuSTT", code: -1, userInfo: [NSLocalizedDescriptionKey: "麦克风忙或不可用"])
        }

        recorder = rec
        recordingURL = url
        recordingStartedAt = Date()
        peakPowerDB = -160.0
        state = .recording
        startMetering()
    }

    private func startMetering() {
        meterTask?.cancel()
        meterTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.state == .recording, let rec = self.recorder else { return }
                rec.updateMeters()
                let db = rec.averagePower(forChannel: 0)
                let pk = rec.peakPower(forChannel: 0)
                if pk > self.peakPowerDB { self.peakPowerDB = pk }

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

    private func runTranscription(data: Data, config: APIConfig, hint: String) {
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
                self.state = .idle
                if text.isEmpty {
                    self.lastAudioData = nil
                    self.canRetryLastAudio = false
                    self.errorMessage = "没有听清有效人声，请重试。"
                } else {
                    self.lastAudioData = nil
                    self.canRetryLastAudio = false
                    self.transcript = text
                    self.resultPulse &+= 1
                    Haptics.soft()
                }
            } catch is CancellationError {
                self.state = .idle
            } catch {
                guard !Task.isCancelled else { return }
                self.state = .idle
                self.canRetryLastAudio = true
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func cleanupRecorder(removeFile: Bool) {
        if let rec = recorder {
            rec.stop()
            recorder = nil
        }
        if removeFile, let url = recordingURL {
            try? FileManager.default.removeItem(at: url)
        }
        recordingURL = nil
        recordingStartedAt = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated private static func requestMicPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }
}
