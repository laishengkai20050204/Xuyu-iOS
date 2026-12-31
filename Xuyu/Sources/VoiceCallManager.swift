import AVFoundation
import Foundation
import UIKit

/// 非 MainActor 的全双工音频管线：
/// - 使用 AVAudioSession(.playAndRecord, mode: .videoChat, options: [.defaultToSpeaker, .allowBluetoothHFP])，
///   未接耳机/蓝牙时强制扬声器输出；
/// - 输入与输出拆分为独立 AVAudioEngine（captureEngine / playEngine），避免 inputNode tap 干扰扬声器路由与采样率；
/// - 输入侧：硬件麦克风 → 16 kHz Int16 单声道 PCM → 300ms 预卷缓冲 + 静音端点检测 (VAD) + 说话打断 (Barge-in) → WAV；
/// - 输出侧：AVAudioPlayerNode 匹配硬件输出采样率与声道数（线性重采样并写入全部声道），支持毫秒级打断。
private final class VoiceDuplexIO: @unchecked Sendable {
    var onUtterance: (@Sendable (Data) -> Void)?
    var onBargeIn: (@Sendable () -> Void)?
    var onSpeechState: (@Sendable (Bool) -> Void)?
    var onLevel: (@Sendable (Float) -> Void)?
    var onPlaybackIdle: (@Sendable () -> Void)?

    private let captureEngine = AVAudioEngine()
    private let playEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let queue = DispatchQueue(label: "app.xuyu.voice.duplex", qos: .userInitiated)
    private let lock = NSLock()

    private var converter: AVAudioConverter?
    private let captureFormat: AVAudioFormat
    private var playbackFormat: AVAudioFormat

    private var isStarted = false
    private var tapInstalled = false
    private var playerAttached = false
    private var muted = false
    private var autoVAD = true
    private var bargeInMode = false
    private var capturingEnabled = true

    // VAD state (only touched on `queue`)
    private var inSpeech = false
    private var speechAccumMs: Double = 0
    private var silenceAccumMs: Double = 0
    private var utteranceMs: Double = 0
    private var bargeAccumMs: Double = 0
    private var preRoll: [Data] = []
    private var preRollBytes = 0
    private var utterancePCM = Data()

    // Playback state (guarded by `lock`)
    private var streamFinished = false
    private var pendingBuffers = 0
    private var playbackGen: UInt64 = 0

    private let speechThreshold: Float = 0.022
    private let silenceThreshold: Float = 0.014
    private let bargeInThreshold: Float = 0.12
    private let speechStartMs: Double = 180
    private let silenceEndMs: Double = 950
    private let bargeStartMs: Double = 350
    private let maxUtteranceMs: Double = 45_000
    private let preRollMaxBytes = 16_000 * 2 * 300 / 1000 // 300ms @ 16kHz Int16 mono

    init() {
        self.captureFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        )!
        self.playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!
    }

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .videoChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP]
        )
        try session.setActive(true, options: [])

        let hasExternalOutput = session.currentRoute.outputs.contains { port in
            switch port.portType {
            case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio, .airPlay:
                return true
            default:
                return false
            }
        }
        if !hasExternalOutput {
            try? session.overrideOutputAudioPort(.speaker)
        }

        // 1. 独立采集引擎
        let inputNode = captureEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(
                domain: "XuyuVoice",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "麦克风输入格式不可用，请重试。"]
            )
        }

        guard let conv = AVAudioConverter(from: hwFormat, to: captureFormat) else {
            throw NSError(
                domain: "XuyuVoice",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "无法初始化音频重采样器。"]
            )
        }

        // 2. 独立播放引擎（显式对齐硬件输出采样率与声道数，确保扬声器必出声）
        let outFormat = playEngine.outputNode.outputFormat(forBus: 0)
        let targetSR = outFormat.sampleRate > 0 ? outFormat.sampleRate : 48_000
        let targetCh = outFormat.channelCount > 0 ? outFormat.channelCount : 2
        let resolvedPlayFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSR,
            channels: targetCh,
            interleaved: false
        ) ?? playbackFormat

        if !playerAttached {
            playEngine.attach(playerNode)
            playerAttached = true
        }
        playEngine.connect(playerNode, to: playEngine.mainMixerNode, format: resolvedPlayFormat)
        playEngine.connect(playEngine.mainMixerNode, to: playEngine.outputNode, format: nil)
        playEngine.mainMixerNode.outputVolume = 1.0
        playerNode.volume = 1.0

        lock.lock()
        converter = conv
        playbackFormat = resolvedPlayFormat
        isStarted = true
        lock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer)
        }
        tapInstalled = true

        captureEngine.prepare()
        playEngine.prepare()
        try captureEngine.start()
        try playEngine.start()
        playerNode.play()
    }

    func setMuted(_ value: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.muted = value
            if value {
                self.resetUtteranceOnQueue()
                self.onLevel?(0)
            }
        }
    }

    func setAutoVAD(_ value: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.autoVAD = value
            if !value { self.silenceAccumMs = 0 }
        }
    }

    func setCapturing(_ value: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.capturingEnabled = value
            if !value { self.resetUtteranceOnQueue() }
        }
    }

    func setBargeInMode(_ value: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.bargeInMode = value
            self.bargeAccumMs = 0
            if value { self.resetUtteranceOnQueue() }
        }
    }

    func forceCommit() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.inSpeech && !self.utterancePCM.isEmpty {
                self.commitUtteranceOnQueue()
            } else if self.preRollBytes > 0 && !self.muted && self.capturingEnabled {
                var merged = Data()
                for chunk in self.preRoll { merged.append(chunk) }
                self.utterancePCM = merged
                self.commitUtteranceOnQueue()
            }
        }
    }

    func beginPlaybackStream() {
        stopPlayback()
        lock.lock()
        streamFinished = false
        let started = isStarted
        lock.unlock()
        if started {
            if !playEngine.isRunning {
                try? playEngine.start()
            }
            if !playerNode.isPlaying {
                playerNode.play()
            }
        }
    }

    func enqueuePCM(_ pcmData: Data, sampleRate: Int = 24_000) {
        let usable = pcmData.count - (pcmData.count % 2)
        guard usable >= 2 else { return }
        let srcFrames = usable / 2
        let srcSR = Double(max(8_000, sampleRate))

        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        let targetFormat = playbackFormat
        let gen = playbackGen
        pendingBuffers += 1
        lock.unlock()

        let dstSR = targetFormat.sampleRate
        let dstCh = Int(targetFormat.channelCount)
        let ratio = dstSR / srcSR
        let dstFrames = max(1, Int((Double(srcFrames) * ratio).rounded()))

        guard let buffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(dstFrames)),
              let channels = buffer.floatChannelData else {
            lock.lock()
            if playbackGen == gen { pendingBuffers = max(0, pendingBuffers - 1) }
            lock.unlock()
            return
        }
        buffer.frameLength = AVAudioFrameCount(dstFrames)

        var monoSrc = [Float](repeating: 0, count: srcFrames)
        var sumSq: Float = 0
        pcmData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let int16Ptr = base.assumingMemoryBound(to: Int16.self)
            for i in 0..<srcFrames {
                let s = Float(Int16(littleEndian: int16Ptr[i])) / 32768.0
                monoSrc[i] = s
                sumSq += s * s
            }
        }
        let rms = sqrt(sumSq / Float(max(1, srcFrames)))
        onLevel?(min(1.0, rms * 4.5))

        // 线性重采样并写入全部输出声道（兼容单声道/双声道硬件路由）
        let ch0 = channels[0]
        if abs(dstSR - srcSR) < 1.0 || srcFrames == 1 {
            let count = min(srcFrames, dstFrames)
            for i in 0..<count { ch0[i] = monoSrc[i] }
            if count < dstFrames {
                for i in count..<dstFrames { ch0[i] = 0 }
            }
        } else {
            let step = Double(srcFrames - 1) / Double(max(1, dstFrames - 1))
            for i in 0..<dstFrames {
                let pos = Double(i) * step
                let idx = Int(pos)
                let next = min(srcFrames - 1, idx + 1)
                let frac = Float(pos - Double(idx))
                ch0[i] = monoSrc[idx] * (1.0 - frac) + monoSrc[next] * frac
            }
        }
        if dstCh > 1 {
            let byteCount = dstFrames * MemoryLayout<Float>.size
            for c in 1..<dstCh {
                memcpy(channels[c], ch0, byteCount)
            }
        }

        if !playEngine.isRunning {
            try? playEngine.start()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            guard self.playbackGen == gen else {
                self.lock.unlock()
                return
            }
            self.pendingBuffers = max(0, self.pendingBuffers - 1)
            let idleNow = (self.pendingBuffers == 0 && self.streamFinished)
            self.lock.unlock()
            if idleNow {
                self.onLevel?(0)
                self.onPlaybackIdle?()
            }
        }
    }

    func markPlaybackStreamFinished() {
        lock.lock()
        streamFinished = true
        let idleNow = (pendingBuffers == 0)
        lock.unlock()
        if idleNow {
            onLevel?(0)
            onPlaybackIdle?()
        }
    }

    func stopPlayback() {
        lock.lock()
        playbackGen &+= 1
        pendingBuffers = 0
        streamFinished = false
        let started = isStarted
        lock.unlock()

        if started {
            playerNode.stop()
            if !playEngine.isRunning {
                try? playEngine.start()
            }
            playerNode.play()
        }
        onLevel?(0)
    }

    func stopAll() {
        lock.lock()
        isStarted = false
        playbackGen &+= 1
        pendingBuffers = 0
        streamFinished = false
        converter = nil
        lock.unlock()

        if tapInstalled {
            captureEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if captureEngine.isRunning {
            captureEngine.stop()
        }
        playerNode.stop()
        if playEngine.isRunning {
            playEngine.stop()
        }
        if playerAttached {
            playEngine.detach(playerNode)
            playerAttached = false
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Capture & VAD

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        guard isStarted, let conv = converter else {
            lock.unlock()
            return
        }
        lock.unlock()

        guard let copy = copyBuffer(buffer) else { return }
        queue.async { [weak self] in
            self?.processOnQueue(copy, converter: conv)
        }
    }

    private func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let dup = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        dup.frameLength = buffer.frameLength
        let srcList = buffer.audioBufferList
        let dstList = dup.mutableAudioBufferList
        let count = Int(srcList.pointee.mNumberBuffers)
        withUnsafePointer(to: srcList.pointee.mBuffers) { sBase in
            withUnsafeMutablePointer(to: &dstList.pointee.mBuffers) { dBase in
                for i in 0..<count {
                    let s = sBase.advanced(by: i).pointee
                    let d = dBase.advanced(by: i).pointee
                    if let sp = s.mData, let dp = d.mData {
                        memcpy(dp, sp, min(Int(s.mDataByteSize), Int(d.mDataByteSize)))
                    }
                }
            }
        }
        return dup
    }

    private func processOnQueue(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        if muted { return }
        let ratio = captureFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        let outCap = max(64, AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: captureFormat, frameCapacity: outCap) else { return }

        var fed = false
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard err == nil, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else { return }

        let frames = Int(outBuf.frameLength)
        let byteCount = frames * 2
        let chunk = Data(bytes: int16Ptr, count: byteCount)
        let blockMs = (Double(frames) / 16_000.0) * 1000.0

        var sumSq: Float = 0
        for i in 0..<frames {
            let s = Float(int16Ptr[i]) / 32768.0
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(max(1, frames)))

        if bargeInMode {
            pushPreRollOnQueue(chunk)
            if rms >= bargeInThreshold {
                bargeAccumMs += blockMs
                if bargeAccumMs >= bargeStartMs {
                    bargeAccumMs = 0
                    bargeInMode = false
                    capturingEnabled = true
                    inSpeech = true
                    utterancePCM = Data()
                    for c in preRoll { utterancePCM.append(c) }
                    utteranceMs = Double(utterancePCM.count / 2) / 16.0
                    silenceAccumMs = 0
                    onBargeIn?()
                    onSpeechState?(true)
                }
            } else {
                bargeAccumMs = max(0, bargeAccumMs - blockMs * 0.5)
            }
            return
        }

        if !capturingEnabled { return }
        onLevel?(min(1.0, rms * 8.0))

        if !inSpeech {
            pushPreRollOnQueue(chunk)
            guard autoVAD else { return }
            if rms >= speechThreshold {
                speechAccumMs += blockMs
                if speechAccumMs >= speechStartMs {
                    inSpeech = true
                    speechAccumMs = 0
                    silenceAccumMs = 0
                    utterancePCM = Data()
                    for c in preRoll { utterancePCM.append(c) }
                    utteranceMs = Double(utterancePCM.count / 2) / 16.0
                    onSpeechState?(true)
                }
            } else {
                speechAccumMs = max(0, speechAccumMs - blockMs * 0.5)
            }
            return
        }

        utterancePCM.append(chunk)
        utteranceMs += blockMs
        if utteranceMs >= maxUtteranceMs {
            commitUtteranceOnQueue()
            return
        }
        guard autoVAD else { return }
        if rms < silenceThreshold {
            silenceAccumMs += blockMs
            if silenceAccumMs >= silenceEndMs {
                commitUtteranceOnQueue()
            }
        } else {
            silenceAccumMs = 0
        }
    }

    private func pushPreRollOnQueue(_ chunk: Data) {
        preRoll.append(chunk)
        preRollBytes += chunk.count
        while preRollBytes > preRollMaxBytes && preRoll.count > 1 {
            preRollBytes -= preRoll.removeFirst().count
        }
    }

    private func resetUtteranceOnQueue() {
        inSpeech = false
        speechAccumMs = 0
        silenceAccumMs = 0
        utteranceMs = 0
        utterancePCM.removeAll(keepingCapacity: false)
        onSpeechState?(false)
    }

    private func commitUtteranceOnQueue() {
        let pcm = utterancePCM
        resetUtteranceOnQueue()
        preRoll.removeAll(keepingCapacity: false)
        preRollBytes = 0
        // 过滤极短杂音 (< 250ms @ 16kHz Int16 mono = 8000 bytes)
        guard pcm.count >= 8000 else { return }
        let wav = Self.wrapWAV(pcm: pcm, sampleRate: 16_000)
        onUtterance?(wav)
    }

    private static func wrapWAV(pcm: Data, sampleRate: UInt32) -> Data {
        var data = Data(capacity: 44 + pcm.count)
        let dataSize = UInt32(pcm.count)
        let fileSize = UInt32(36 + pcm.count)
        let byteRate = sampleRate * 2
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(fileSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))       // PCM
        appendLE(UInt16(1))       // Mono
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(UInt16(2))       // BlockAlign
        appendLE(UInt16(16))      // BitsPerSample
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(pcm)
        return data
    }
}

@MainActor
@Observable
final class VoiceCallManager {
    enum Phase: Equatable {
        case connecting
        case listening
        case transcribing
        case thinking(String)
        case speaking
        case error(String)
    }

    var phase: Phase = .connecting
    var userSpeaking = false
    var muted = false
    var autoVAD = true
    var audioLevel: Float = 0
    var userSubtitle = ""
    var assistantSubtitle = ""
    var errorMessage = ""
    var voices: [VoiceOption] = VoiceOption.defaults

    private var io: VoiceDuplexIO?
    private var streamTask: Task<Void, Never>?
    private var activeRunID: String?
    private weak var store: ChatStore?
    private var settings: SettingsStore?
    private var isActive = false

    func start(store: ChatStore, settings: SettingsStore) {
        guard !isActive else { return }
        isActive = true
        self.store = store
        self.settings = settings
        phase = .connecting
        errorMessage = ""
        userSubtitle = ""
        assistantSubtitle = ""

        Task { [weak self] in
            guard let self else { return }
            if let resp = try? await BackendAPI.listVoices(config: settings.config), !resp.voices.isEmpty {
                self.voices = resp.voices
                if !resp.enabled {
                    self.errorMessage = "后端暂未启用阿里云百炼语音合成，将仅显示实时字幕。"
                }
            }
        }

        Task { [weak self] in
            guard let self else { return }
            let granted = await AVAudioApplication.requestRecordPermission()
            guard self.isActive else { return }
            guard granted else {
                self.errorMessage = "请在系统设置中允许絮语使用麦克风。"
                self.phase = .error(self.errorMessage)
                return
            }

            let duplex = VoiceDuplexIO()
            duplex.onUtterance = { [weak self] wav in
                Task { @MainActor in
                    self?.handleUtterance(wav)
                }
            }
            duplex.onBargeIn = { [weak self] in
                Task { @MainActor in
                    self?.handleBargeIn()
                }
            }
            duplex.onSpeechState = { [weak self] speaking in
                Task { @MainActor in
                    self?.userSpeaking = speaking
                }
            }
            duplex.onLevel = { [weak self] lv in
                Task { @MainActor in
                    guard let self else { return }
                    if self.phase == .listening || self.phase == .speaking {
                        self.audioLevel = lv
                    }
                }
            }
            duplex.onPlaybackIdle = { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if case .speaking = self.phase {
                        self.resumeListening()
                    } else if case .thinking = self.phase {
                        self.resumeListening()
                    }
                }
            }

            do {
                try duplex.start()
                self.io = duplex
                self.phase = .listening
                Haptics.soft()
            } catch {
                self.errorMessage = error.localizedDescription
                self.phase = .error(error.localizedDescription)
            }
        }
    }

    func toggleMute() {
        muted.toggle()
        io?.setMuted(muted)
        if muted { audioLevel = 0 }
        Haptics.selection()
    }

    func toggleAutoVAD() {
        autoVAD.toggle()
        io?.setAutoVAD(autoVAD)
        Haptics.selection()
    }

    func commitCurrentSpeech() {
        io?.forceCommit()
    }

    func interrupt() {
        cancelCurrentTurn(stopBackendRun: true)
        resumeListening()
        Haptics.tap()
    }

    func endCall() {
        guard isActive else { return }
        isActive = false
        cancelCurrentTurn(stopBackendRun: true)
        io?.stopAll()
        io = nil
        audioLevel = 0
        userSpeaking = false
        phase = .connecting
    }

    private func handleBargeIn() {
        guard isActive else { return }
        cancelCurrentTurn(stopBackendRun: true)
        phase = .listening
        Haptics.selection()
    }

    private func resumeListening() {
        guard isActive else { return }
        activeRunID = nil
        io?.setBargeInMode(false)
        io?.setCapturing(true)
        phase = .listening
    }

    private func cancelCurrentTurn(stopBackendRun: Bool) {
        streamTask?.cancel()
        streamTask = nil
        io?.stopPlayback()
        if stopBackendRun, let rid = activeRunID, let cfg = settings?.config {
            activeRunID = nil
            Task { try? await BackendAPI.stop(runID: rid, config: cfg) }
        } else {
            activeRunID = nil
        }
    }

    private func handleUtterance(_ wavData: Data) {
        guard isActive, let store, let settings else { return }
        cancelCurrentTurn(stopBackendRun: false)
        io?.setCapturing(false)
        io?.setBargeInMode(false)
        errorMessage = ""
        assistantSubtitle = ""
        phase = .transcribing

        let config = settings.config
        let voiceID = settings.voiceID

        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await BackendAPI.transcribeAudio(
                    data: wavData,
                    mime: "audio/wav",
                    config: config
                )
                guard !Task.isCancelled, self.isActive else { return }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.resumeListening()
                    return
                }

                self.userSubtitle = trimmed
                self.phase = .thinking("正在思考…")

                let runID = try await store.sendForVoice(trimmed, config: config)
                guard !Task.isCancelled, self.isActive else { return }
                self.activeRunID = runID

                var sawAudio = false
                var sawDone = false
                self.io?.beginPlaybackStream()
                self.io?.setBargeInMode(true)

                let stream = BackendAPI.streamRunVoice(
                    runID: runID,
                    voice: voiceID,
                    rate: 1.0,
                    config: config
                )
                for try await ev in stream {
                    guard !Task.isCancelled, self.isActive else { break }
                    switch ev {
                    case .meta:
                        break
                    case .progress(let label, _):
                        if case .thinking = self.phase, !label.isEmpty {
                            self.phase = .thinking(label)
                        }
                    case .text(_, let full):
                        self.assistantSubtitle = full
                    case .audio(_, let sr, let pcmData):
                        if !sawAudio {
                            sawAudio = true
                            self.phase = .speaking
                        }
                        self.io?.enqueuePCM(pcmData, sampleRate: sr)
                    case .done(_, let content, let err):
                        sawDone = true
                        if !content.isEmpty {
                            self.assistantSubtitle = content
                        }
                        if let err, !err.isEmpty {
                            self.errorMessage = err
                        }
                        if sawAudio {
                            self.io?.markPlaybackStreamFinished()
                        } else {
                            self.resumeListening()
                        }
                    case .error(let msg):
                        self.errorMessage = msg
                    }
                }
                if !sawDone && !Task.isCancelled && self.isActive {
                    if sawAudio {
                        self.io?.markPlaybackStreamFinished()
                    } else {
                        self.resumeListening()
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.isActive else { return }
                self.errorMessage = error.localizedDescription
                self.io?.stopPlayback()
                self.resumeListening()
            }
        }
    }
}
