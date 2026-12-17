import AVFoundation
import Foundation
import Speech

/// 语音转文字（中文），结果实时写进输入框。
@MainActor
final class SpeechRecognizer: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var transcript = ""
    @Published var errorMessage: String?

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))

    func start() {
        guard !isRecording else { return }
        transcript = ""
        Task {
            guard await Self.requestSpeechPermission() else {
                errorMessage = "请在 设置 > 絮语 里打开“语音识别”权限。"
                return
            }
            guard await Self.requestMicPermission() else {
                errorMessage = "请在 设置 > 絮语 里打开“麦克风”权限。"
                return
            }
            guard let recognizer, recognizer.isAvailable else {
                errorMessage = "语音识别暂时不可用，请检查网络后再试。"
                return
            }
            do {
                try begin(with: recognizer)
            } catch {
                errorMessage = error.localizedDescription
                stop()
            }
        }
    }

    func stop() {
        if engine.isRunning {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.finish()
        request = nil
        task = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func begin(with recognizer: SFSpeechRecognizer) throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        request = req

        Self.installTap(on: engine.inputNode, request: req)
        engine.prepare()
        try engine.start()

        task = Self.recognize(recognizer, request: req) { [weak self] text, done in
            Task { @MainActor in
                guard let self else { return }
                if let text { self.transcript = text }
                if done { self.stop() }
            }
        }
        isRecording = true
    }

    // 下面这些回调在后台线程执行，所以放在不属于主线程的静态函数里。

    nonisolated private static func installTap(on node: AVAudioInputNode, request: SFSpeechAudioBufferRecognitionRequest) {
        let format = node.outputFormat(forBus: 0)
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    nonisolated private static func recognize(_ recognizer: SFSpeechRecognizer,
                                              request: SFSpeechAudioBufferRecognitionRequest,
                                              update: @escaping @Sendable (String?, Bool) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            update(result?.bestTranscription.formattedString, error != nil || (result?.isFinal ?? false))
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
