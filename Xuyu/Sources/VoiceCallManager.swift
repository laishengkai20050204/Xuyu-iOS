import AVFoundation
import Foundation
import UIKit

/// 非 MainActor 的全双工音频管线（单引擎 + 硬件级 VoiceProcessingIO AEC）：
/// - 所有 AVAudioEngine / AVAudioPlayerNode / AVAudioSession 操作严格串行化在共享 audioControlQueue；
/// - AVAudioPlayerNode.scheduleBuffer(.dataPlayedBack) 回调内零锁、零 stop()，仅异步投递回 audioControlQueue，
///   彻底消除语音播完瞬间的 CoreAudio/libdispatch 死锁与闪退；
/// - 单一 AVAudioEngine 同时承载麦克风输入与 AVAudioPlayerNode 输出，使 iOS 17+ 硬件 AEC
///   拿到准确的扬声器参考信号，实现外放与耳机双场景的自然开口打断（Barge-in）；
/// - 输入侧：无状态线性重采样（硬件格式 → 16 kHz Int16 单声道 PCM）+ 自适应底噪 VAD + 播放后冷却防回声；
/// - 输出侧：4 点 Catmull-Rom 三次插值重采样（24 kHz → 硬件采样率）+ 时长 watchdog 确保每轮必回调 onPlaybackIdle；
/// - 完整监听 AVAudioEngineConfigurationChange（120ms 防抖）/ routeChange / interruption 自动恢复。
private final class VoiceDuplexIO: @unchecked Sendable {
    private static let audioControlQueue = DispatchQueue(label: "app.xuyu.voice.audio.control", qos: .userInitiated)
    // 仅在 audioControlQueue 上读写，确保旧实例异步收尾不会误关新实例的 AVAudioSession
    private static var activeSessionCounter: UInt64 = 0

    var onUtterance: (@Sendable (Data) -> Void)?
    var onPCMFrame: (@Sendable (Data) -> Void)?
    var onBargeIn: (@Sendable () -> Void)?
    var onSpeechState: (@Sendable (Bool) -> Void)?
    var onLevel: (@Sendable (Float) -> Void)?
    var onPlaybackIdle: (@Sendable () -> Void)?
    var onRouteChange: (@Sendable (Bool) -> Void)?

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let vadQueue = DispatchQueue(label: "app.xuyu.voice.vad", qos: .userInitiated)
    private let lock = NSLock()

    // Small cross-thread state (guarded ONLY by `lock`)
    private var isStarted = false
    private var playbackGen: UInt64 = 0
    private var hasExternalOutput = false
    private var aecEnabled = false
    private var playbackStartUptime: TimeInterval = 0
    private var observers: [NSObjectProtocol] = []
    private var lastLevelEmitUptime: TimeInterval = 0

    // Audio-control-queue-only state (ONLY touched on `Self.audioControlQueue`)
    private var sessionToken: UInt64 = 0
    private var playbackFormat: AVAudioFormat
    private var tapInstalled = false
    private var installedCaptureSR: Double = 0
    private var installedCaptureCh: AVAudioChannelCount = 0
    private var playerAttached = false
    private var isReconfiguring = false
    private var configChangeWorkItem: DispatchWorkItem?
    private var streamFinished = false
    private var pendingBuffers = 0
    private var idleDispatched = true
    private var scheduledEndUptime: TimeInterval = 0
    private var idleWatchdog: DispatchWorkItem?

    // VAD state (ONLY touched on `vadQueue`)
    private var muted = false
    private var autoVAD = true
    private var bargeInMode = false
    private var capturingEnabled = true
    private var musicPlaying = false
    private var streamAllPCM = false
    private var pcmOutBuf = Data()
    private var inSpeech = false
    private var speechAccumMs: Double = 0
    private var silenceAccumMs: Double = 0
    private var utteranceMs: Double = 0
    private var bargeAccumMs: Double = 0
    private var cooldownRemainingMs: Double = 0
    private var noiseFloor: Float = 0.008
    private var peakUtteranceRMS: Float = 0
    private var preRoll: [Data] = []
    private var preRollBytes = 0
    private var utterancePCM = Data()

    private let targetCaptureSR: Double = 16_000
    private let speechStartMs: Double = 200
    private let silenceEndMs: Double = 850
    private let maxUtteranceMs: Double = 30_000
    private let cooldownMs: Double = 450
    private let aecGraceSeconds: TimeInterval = 0.45
    private let levelEmitInterval: TimeInterval = 0.05
    private let preRollMaxBytes = 16_000 * 2 * 300 / 1000 // 300ms @ 16kHz Int16 mono

    private var isPlayerAttachedAndReady: Bool {
        playerAttached && playerNode.engine === engine && engine.isRunning
    }

    init() {
        self.playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!
    }

    deinit {
        removeObservers()
    }

    @discardableResult
    func start() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            Self.audioControlQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(
                        throwing: NSError(
                            domain: "XuyuVoice",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "语音模块已释放。"]
                        )
                    )
                    return
                }
                do {
                    let hasExt = try self.startOnAudioQueue()
                    continuation.resume(returning: hasExt)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func startOnAudioQueue() throws -> Bool {
        Self.activeSessionCounter &+= 1
        sessionToken = Self.activeSessionCounter

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .videoChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
        )
        try? session.setPreferredIOBufferDuration(0.010)
        try session.setActive(true, options: [])

        let hasExternal = Self.detectExternalOutput(session: session)
        if !hasExternal {
            try? session.overrideOutputAudioPort(.speaker)
        }

        lock.lock()
        isStarted = true
        hasExternalOutput = hasExternal
        lock.unlock()

        configureGraphAndAECOnAudioQueue()
        installObservers()

        let hwFormat = engine.inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            cleanupFailedStartOnAudioQueue()
            throw NSError(
                domain: "XuyuVoice",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "麦克风输入格式不可用，请重试。"]
            )
        }

        installCaptureTapIfNeededOnAudioQueue(force: true)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            cleanupFailedStartOnAudioQueue()
            throw error
        }

        onRouteChange?(hasExternal)
        return hasExternal
    }

    private func cleanupFailedStartOnAudioQueue() {
        removeObservers()
        lock.lock()
        isStarted = false
        playbackGen &+= 1
        playbackStartUptime = 0
        lock.unlock()

        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
            installedCaptureSR = 0
            installedCaptureCh = 0
        }
        if playerAttached && playerNode.engine === engine && playerNode.isPlaying {
            playerNode.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
        if playerAttached {
            engine.detach(playerNode)
            playerAttached = false
        }
        if Self.activeSessionCounter == sessionToken {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func setMuted(_ value: Bool) {
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.muted = value
            if value {
                self.resetUtteranceOnQueue()
                self.emitLevel(0, force: true)
            }
        }
    }

    func setAutoVAD(_ value: Bool) {
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.autoVAD = value
            if !value { self.silenceAccumMs = 0 }
        }
    }

    func setCapturing(_ value: Bool) {
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.capturingEnabled = value
            if !value { self.resetUtteranceOnQueue() }
        }
    }

    func setBargeInMode(_ value: Bool) {
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.bargeInMode = value
            self.bargeAccumMs = 0
            if value { self.resetUtteranceOnQueue() }
        }
    }

    func setMusicPlaying(_ value: Bool) {
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.musicPlaying = value
        }
    }

    func setFullDuplexStreaming(_ value: Bool) {
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.streamAllPCM = value
            self.pcmOutBuf.removeAll(keepingCapacity: false)
        }
    }

    func resumeListeningWithCooldown() {
        vadQueue.async { [weak self] in
            guard let self else { return }
            self.bargeInMode = false
            self.bargeAccumMs = 0
            self.capturingEnabled = true
            self.cooldownRemainingMs = self.cooldownMs
            self.resetUtteranceOnQueue()
            self.preRoll.removeAll(keepingCapacity: false)
            self.preRollBytes = 0
        }
        Self.audioControlQueue.async { [weak self] in
            self?.ensureEngineRunningOnAudioQueue()
        }
    }

    func forceCommit() {
        vadQueue.async { [weak self] in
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
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        playbackGen &+= 1
        let gen = playbackGen
        lock.unlock()

        Self.audioControlQueue.async { [weak self] in
            self?.beginPlaybackOnAudioQueue(gen: gen)
        }
    }

    private func beginPlaybackOnAudioQueue(gen: UInt64) {
        lock.lock()
        let active = isStarted && playbackGen == gen
        if active {
            playbackStartUptime = 0
        }
        lock.unlock()
        guard active else { return }

        idleWatchdog?.cancel()
        idleWatchdog = nil
        pendingBuffers = 0
        streamFinished = false
        idleDispatched = false
        scheduledEndUptime = 0

        ensureEngineRunningOnAudioQueue()
        if isPlayerAttachedAndReady && !playerNode.isPlaying {
            playerNode.play()
        }
    }

    func enqueuePCM(_ pcmData: Data, sampleRate: Int = 24_000) {
        let usable = pcmData.count - (pcmData.count % 2)
        guard usable >= 2 else { return }

        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        let gen = playbackGen
        lock.unlock()

        Self.audioControlQueue.async { [weak self] in
            self?.enqueuePCMOnAudioQueue(pcmData, sampleRate: sampleRate, gen: gen)
        }
    }

    private func enqueuePCMOnAudioQueue(_ pcmData: Data, sampleRate: Int, gen: UInt64) {
        let usable = pcmData.count - (pcmData.count % 2)
        guard usable >= 2 else { return }
        let srcFrames = usable / 2
        let srcSR = Double(max(8_000, sampleRate))

        lock.lock()
        let active = isStarted && playbackGen == gen
        lock.unlock()
        guard active else { return }

        let targetFormat = playbackFormat
        let dstSR = targetFormat.sampleRate
        let dstCh = Int(targetFormat.channelCount)
        let ratio = dstSR / srcSR
        let dstFrames = max(1, Int((Double(srcFrames) * ratio).rounded()))

        guard let buffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(dstFrames)),
              let channels = buffer.floatChannelData else {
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
        emitLevel(min(1.0, rms * 4.5), force: false)

        // 4 点 Catmull-Rom 三次插值重采样（比线性插值更顺滑自然），并写入全部输出声道
        let ch0 = channels[0]
        if abs(dstSR - srcSR) < 1.0 || srcFrames == 1 {
            let count = min(srcFrames, dstFrames)
            for i in 0..<count { ch0[i] = monoSrc[i] }
            if count < dstFrames {
                for i in count..<dstFrames { ch0[i] = 0 }
            }
        } else {
            let step = Double(srcFrames - 1) / Double(max(1, dstFrames - 1))
            let lastIdx = srcFrames - 1
            for i in 0..<dstFrames {
                let pos = Double(i) * step
                let idx = Int(pos)
                let t = Float(pos - Double(idx))
                let p0 = monoSrc[max(0, idx - 1)]
                let p1 = monoSrc[idx]
                let p2 = monoSrc[min(lastIdx, idx + 1)]
                let p3 = monoSrc[min(lastIdx, idx + 2)]
                let t2 = t * t
                let t3 = t2 * t
                let val = 0.5 * (
                    (2.0 * p1) +
                    (-p0 + p2) * t +
                    (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2 +
                    (-p0 + 3.0 * p1 - 3.0 * p2 + p3) * t3
                )
                ch0[i] = max(-1.0, min(1.0, val))
            }
        }
        if dstCh > 1 {
            let byteCount = dstFrames * MemoryLayout<Float>.size
            for c in 1..<dstCh {
                memcpy(channels[c], ch0, byteCount)
            }
        }

        ensureEngineRunningOnAudioQueue()

        lock.lock()
        let stillActive = isStarted && playbackGen == gen
        lock.unlock()
        guard stillActive, isPlayerAttachedAndReady else { return }

        if !playerNode.isPlaying {
            playerNode.play()
        }

        let chunkDuration = Double(dstFrames) / max(1.0, dstSR)
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if playbackGen == gen && playbackStartUptime == 0 {
            playbackStartUptime = now
        }
        lock.unlock()

        pendingBuffers += 1
        let baseStart = max(now, scheduledEndUptime)
        scheduledEndUptime = baseStart + chunkDuration

        // 严禁在 CoreAudio completion 回调内加锁或调用 AVAudioPlayerNode API，仅异步投递回 audioControlQueue
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Self.audioControlQueue.async {
                self?.handleBufferPlayedOnAudioQueue(forGen: gen)
            }
        }
    }

    private func handleBufferPlayedOnAudioQueue(forGen gen: UInt64) {
        lock.lock()
        let valid = isStarted && playbackGen == gen
        lock.unlock()
        guard valid else { return }

        pendingBuffers = max(0, pendingBuffers - 1)
        if pendingBuffers == 0 && streamFinished {
            completePlaybackOnAudioQueue(forGen: gen, fromWatchdog: false)
        }
    }

    func markPlaybackStreamFinished() {
        lock.lock()
        guard isStarted else {
            lock.unlock()
            return
        }
        let gen = playbackGen
        lock.unlock()

        Self.audioControlQueue.async { [weak self] in
            self?.markPlaybackStreamFinishedOnAudioQueue(forGen: gen)
        }
    }

    private func markPlaybackStreamFinishedOnAudioQueue(forGen gen: UInt64) {
        lock.lock()
        let valid = isStarted && playbackGen == gen
        lock.unlock()
        guard valid else { return }

        streamFinished = true
        idleWatchdog?.cancel()
        idleWatchdog = nil

        if pendingBuffers == 0 {
            completePlaybackOnAudioQueue(forGen: gen, fromWatchdog: false)
        } else {
            let now = ProcessInfo.processInfo.systemUptime
            let delay = max(0.25, scheduledEndUptime - now + 0.50)
            let item = DispatchWorkItem { [weak self] in
                self?.completePlaybackOnAudioQueue(forGen: gen, fromWatchdog: true)
            }
            idleWatchdog = item
            Self.audioControlQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    /// 仅停止 playerNode 播放队列，保持共享 engine 与麦克风采集不中断（支持无缝插嘴打断）。
    func stopPlayback() {
        lock.lock()
        playbackGen &+= 1
        playbackStartUptime = 0
        lock.unlock()

        Self.audioControlQueue.async { [weak self] in
            self?.stopPlaybackOnAudioQueue()
        }
    }

    private func stopPlaybackOnAudioQueue() {
        idleWatchdog?.cancel()
        idleWatchdog = nil
        let hadPending = pendingBuffers > 0
        pendingBuffers = 0
        streamFinished = false
        idleDispatched = true
        scheduledEndUptime = 0

        lock.lock()
        let started = isStarted
        playbackStartUptime = 0
        lock.unlock()

        if started && playerAttached && playerNode.engine === engine && (playerNode.isPlaying || hadPending) {
            playerNode.stop()
        }
        emitLevel(0, force: true)
    }

    func stopAll(keepAudioSessionActive: Bool = false) {
        removeObservers()

        lock.lock()
        isStarted = false
        playbackGen &+= 1
        playbackStartUptime = 0
        lock.unlock()

        // 强捕获 self，确保 endCall() 置空 io 后引擎清理与会话释放仍完整执行
        Self.audioControlQueue.async {
            self.stopAllOnAudioQueue(keepAudioSessionActive: keepAudioSessionActive)
        }
    }

    private func stopAllOnAudioQueue(keepAudioSessionActive: Bool) {
        idleWatchdog?.cancel()
        idleWatchdog = nil
        configChangeWorkItem?.cancel()
        configChangeWorkItem = nil
        pendingBuffers = 0
        streamFinished = false
        idleDispatched = true
        scheduledEndUptime = 0

        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
            installedCaptureSR = 0
            installedCaptureCh = 0
        }
        if playerAttached && playerNode.engine === engine && playerNode.isPlaying {
            playerNode.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
        if playerAttached {
            engine.detach(playerNode)
            playerAttached = false
        }
        if !keepAudioSessionActive && Self.activeSessionCounter == sessionToken {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Playback completion & AEC graph (audioControlQueue only)

    private func completePlaybackOnAudioQueue(forGen gen: UInt64, fromWatchdog: Bool) {
        lock.lock()
        let valid = isStarted && playbackGen == gen
        lock.unlock()
        guard valid, !idleDispatched else { return }

        idleDispatched = true
        streamFinished = false
        idleWatchdog?.cancel()
        idleWatchdog = nil
        let hadPending = pendingBuffers > 0
        pendingBuffers = 0
        scheduledEndUptime = 0

        lock.lock()
        playbackStartUptime = 0
        playbackGen &+= 1
        let started = isStarted
        lock.unlock()

        // 正常播完绝不调用 playerNode.stop()，避免打断/死锁 CoreAudio 内部管线；
        // 仅在 watchdog 兜底且仍有挂起缓冲时才强制清理 playerNode 队列。
        if fromWatchdog && hadPending && started && playerAttached && playerNode.engine === engine && playerNode.isPlaying {
            playerNode.stop()
        }
        emitLevel(0, force: true)
        onPlaybackIdle?()
    }

    /// 严格按照 Apple VoiceProcessingIO 顺序：
    /// 移除 tap -> 停机 -> attach -> 仅在未启用时开启 setVoiceProcessingEnabled(true) -> 读取对齐格式 -> connect。
    private func configureGraphAndAECOnAudioQueue() {
        isReconfiguring = true
        defer { isReconfiguring = false }

        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
            installedCaptureSR = 0
            installedCaptureCh = 0
        }
        if engine.isRunning {
            engine.stop()
        }

        let needAttach = !playerAttached
        if needAttach {
            engine.attach(playerNode)
            playerAttached = true
        }

        let enabled: Bool
        do {
            if !engine.inputNode.isVoiceProcessingEnabled {
                try engine.inputNode.setVoiceProcessingEnabled(true)
            }
            engine.inputNode.isVoiceProcessingBypassed = false
            engine.inputNode.isVoiceProcessingAGCEnabled = true
            engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false,
                duckingLevel: .min
            )
            enabled = true
        } catch {
            enabled = false
        }

        let mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        let targetSR = mixerFormat.sampleRate > 0 ? mixerFormat.sampleRate : 48_000
        let targetCh = mixerFormat.channelCount > 0 ? mixerFormat.channelCount : 2
        let resolvedPlayFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSR,
            channels: targetCh,
            interleaved: false
        ) ?? AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!

        lock.lock()
        aecEnabled = enabled
        lock.unlock()
        playbackFormat = resolvedPlayFormat

        if !needAttach {
            engine.disconnectNodeOutput(playerNode)
        }
        engine.connect(playerNode, to: engine.mainMixerNode, format: resolvedPlayFormat)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)
        engine.mainMixerNode.outputVolume = 1.0
        playerNode.volume = 1.0
    }

    private func installCaptureTapIfNeededOnAudioQueue(force: Bool) {
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else { return }

        let formatChanged = abs(hwFormat.sampleRate - installedCaptureSR) > 1.0 || hwFormat.channelCount != installedCaptureCh
        let needInstall = force || !tapInstalled || formatChanged
        guard needInstall else { return }

        if tapInstalled {
            inputNode.removeTap(onBus: 0)
        }
        tapInstalled = true
        installedCaptureSR = hwFormat.sampleRate
        installedCaptureCh = hwFormat.channelCount
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer)
        }
    }

    private func ensureEngineRunningOnAudioQueue() {
        lock.lock()
        let started = isStarted
        lock.unlock()
        guard started else { return }

        let hwFormat = engine.inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else { return }

        if !playerAttached {
            configureGraphAndAECOnAudioQueue()
        }
        installCaptureTapIfNeededOnAudioQueue(force: false)
        if !engine.isRunning {
            engine.prepare()
            try? engine.start()
        }
    }

    // MARK: - Observers

    private func installObservers() {
        removeObservers()
        let nc = NotificationCenter.default

        let cfgObs = nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Self.audioControlQueue.async { [weak self] in
                self?.scheduleConfigChangeOnAudioQueue()
            }
        }

        let routeObs = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Self.audioControlQueue.async { [weak self] in
                self?.handleRouteChangeOnAudioQueue()
            }
        }

        let intObs = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let typeRaw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? UInt.max
            guard let self else { return }
            Self.audioControlQueue.async { [weak self] in
                self?.handleInterruptionOnAudioQueue(typeRaw: typeRaw)
            }
        }

        lock.lock()
        observers = [cfgObs, routeObs, intObs]
        lock.unlock()
    }

    private func removeObservers() {
        lock.lock()
        let list = observers
        observers.removeAll()
        lock.unlock()
        let nc = NotificationCenter.default
        for o in list { nc.removeObserver(o) }
    }

    private func scheduleConfigChangeOnAudioQueue() {
        lock.lock()
        let started = isStarted
        lock.unlock()
        guard started, !isReconfiguring else { return }

        configChangeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.handleConfigChangeOnAudioQueue()
        }
        configChangeWorkItem = item
        Self.audioControlQueue.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    private func handleConfigChangeOnAudioQueue() {
        lock.lock()
        let started = isStarted
        lock.unlock()
        guard started else { return }

        let playing = !idleDispatched && (pendingBuffers > 0 || !streamFinished)
        configureGraphAndAECOnAudioQueue()
        installCaptureTapIfNeededOnAudioQueue(force: true)
        engine.prepare()
        try? engine.start()
        if playing && isPlayerAttachedAndReady && !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func handleRouteChangeOnAudioQueue() {
        lock.lock()
        let started = isStarted
        lock.unlock()
        guard started else { return }
        let session = AVAudioSession.sharedInstance()
        let hasExternal = Self.detectExternalOutput(session: session)
        if !hasExternal {
            try? session.overrideOutputAudioPort(.speaker)
        }
        lock.lock()
        hasExternalOutput = hasExternal
        lock.unlock()
        onRouteChange?(hasExternal)
        ensureEngineRunningOnAudioQueue()
    }

    private func handleInterruptionOnAudioQueue(typeRaw: UInt) {
        lock.lock()
        let started = isStarted
        lock.unlock()
        guard started else { return }
        guard let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            stopPlaybackOnAudioQueue()
            onPlaybackIdle?()
        case .ended:
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(true, options: [])
            let hasExternal = Self.detectExternalOutput(session: session)
            if !hasExternal {
                try? session.overrideOutputAudioPort(.speaker)
            }
            lock.lock()
            hasExternalOutput = hasExternal
            lock.unlock()
            onRouteChange?(hasExternal)
            ensureEngineRunningOnAudioQueue()
        @unknown default:
            break
        }
    }

    private func emitLevel(_ value: Float, force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if !force && value > 0 && (now - lastLevelEmitUptime) < levelEmitInterval {
            lock.unlock()
            return
        }
        lastLevelEmitUptime = now
        lock.unlock()
        onLevel?(value)
    }

    private static func detectExternalOutput(session: AVAudioSession) -> Bool {
        session.currentRoute.outputs.contains { port in
            switch port.portType {
            case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .carAudio, .airPlay:
                return true
            default:
                return false
            }
        }
    }

    // MARK: - Capture & Adaptive VAD

    private func handleTapBuffer(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let started = isStarted
        lock.unlock()
        guard started else { return }

        guard let resampled = Self.resampleTo16kInt16Mono(buffer, targetSR: targetCaptureSR),
              !resampled.pcm.isEmpty else {
            return
        }
        vadQueue.async { [weak self] in
            self?.processOnQueue(pcm: resampled.pcm, rms: resampled.rms, blockMs: resampled.blockMs)
        }
    }

    /// 无状态线性重采样：直接读取 Float32 / Int16 缓冲并降采样至 16kHz Int16 单声道。
    private static func resampleTo16kInt16Mono(
        _ buffer: AVAudioPCMBuffer,
        targetSR: Double
    ) -> (pcm: Data, rms: Float, blockMs: Double)? {
        let srcFrames = Int(buffer.frameLength)
        let srcSR = buffer.format.sampleRate
        guard srcFrames > 0, srcSR > 0 else { return nil }

        let chCount = max(1, Int(buffer.format.channelCount))
        let isInterleaved = buffer.format.isInterleaved

        var mono = [Float](repeating: 0, count: srcFrames)
        if let floatCh = buffer.floatChannelData {
            if isInterleaved {
                let ptr = floatCh[0]
                for i in 0..<srcFrames {
                    var sum: Float = 0
                    let base = i * chCount
                    for c in 0..<chCount { sum += ptr[base + c] }
                    mono[i] = sum / Float(chCount)
                }
            } else {
                for c in 0..<chCount {
                    let ptr = floatCh[c]
                    for i in 0..<srcFrames { mono[i] += ptr[i] }
                }
                if chCount > 1 {
                    let inv = 1.0 / Float(chCount)
                    for i in 0..<srcFrames { mono[i] *= inv }
                }
            }
        } else if let int16Ch = buffer.int16ChannelData {
            if isInterleaved {
                let ptr = int16Ch[0]
                for i in 0..<srcFrames {
                    var sum: Float = 0
                    let base = i * chCount
                    for c in 0..<chCount { sum += Float(ptr[base + c]) / 32768.0 }
                    mono[i] = sum / Float(chCount)
                }
            } else {
                for c in 0..<chCount {
                    let ptr = int16Ch[c]
                    for i in 0..<srcFrames { mono[i] += Float(ptr[i]) / 32768.0 }
                }
                if chCount > 1 {
                    let inv = 1.0 / Float(chCount)
                    for i in 0..<srcFrames { mono[i] *= inv }
                }
            }
        } else {
            return nil
        }

        let dstFrames = max(1, Int((Double(srcFrames) * (targetSR / srcSR)).rounded()))
        var outSamples = [Int16](repeating: 0, count: dstFrames)
        var sumSq: Float = 0

        if abs(srcSR - targetSR) < 1.0 || srcFrames == 1 {
            let count = min(srcFrames, dstFrames)
            for i in 0..<count {
                let s = max(-1.0, min(1.0, mono[i]))
                sumSq += s * s
                outSamples[i] = Int16((s * 32767.0).rounded())
            }
        } else {
            let step = Double(srcFrames - 1) / Double(max(1, dstFrames - 1))
            for i in 0..<dstFrames {
                let pos = Double(i) * step
                let idx = Int(pos)
                let next = min(srcFrames - 1, idx + 1)
                let frac = Float(pos - Double(idx))
                let s = max(-1.0, min(1.0, mono[idx] * (1.0 - frac) + mono[next] * frac))
                sumSq += s * s
                outSamples[i] = Int16((s * 32767.0).rounded())
            }
        }

        let rms = sqrt(sumSq / Float(max(1, dstFrames)))
        let blockMs = (Double(dstFrames) / targetSR) * 1000.0
        let pcm = outSamples.withUnsafeBytes { Data($0) }
        return (pcm, rms, blockMs)
    }

    private func processOnQueue(pcm chunk: Data, rms: Float, blockMs: Double) {
        if muted { return }

        // 全双工 WebSocket 模式：100% 永不停麦，持续按 40ms (1280B) 帧推流至服务器 Silero VAD + 流式 ASR
        if streamAllPCM {
            let normalizedLevel = min(1.0, max(0, (rms - 0.004) * 10.0))
            emitLevel(normalizedLevel, force: false)
            pcmOutBuf.append(chunk)
            let frameBytes = 1280
            while pcmOutBuf.count >= frameBytes {
                let frame = pcmOutBuf.prefix(frameBytes)
                onPCMFrame?(Data(frame))
                pcmOutBuf.removeFirst(frameBytes)
            }
            return
        }

        if bargeInMode {
            lock.lock()
            let hasExt = hasExternalOutput
            let aec = aecEnabled
            let pbStart = playbackStartUptime
            lock.unlock()

            let now = ProcessInfo.processInfo.systemUptime
            // 播放刚起音的 450ms 内让硬件 AEC 完成回声收敛，避免自激误打断
            if pbStart > 0 && (now - pbStart) < aecGraceSeconds {
                pushPreRollOnQueue(chunk)
                bargeAccumMs = 0
                return
            }

            let threshold: Float
            let requiredMs: Double
            if hasExt {
                threshold = max(0.032, noiseFloor * 2.6 + 0.012)
                requiredMs = 220
            } else if aec {
                threshold = max(0.052, noiseFloor * 3.0 + 0.018)
                requiredMs = 260
            } else {
                threshold = 0.11
                requiredMs = 320
            }

            pushPreRollOnQueue(chunk)
            if rms >= threshold {
                bargeAccumMs += blockMs
                if bargeAccumMs >= requiredMs {
                    bargeAccumMs = 0
                    bargeInMode = false
                    capturingEnabled = true
                    inSpeech = true
                    peakUtteranceRMS = max(rms, threshold)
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

        // 播放结束后冷却 300ms：丢弃扬声器余音并重新估计环境底噪
        if cooldownRemainingMs > 0 {
            cooldownRemainingMs = max(0, cooldownRemainingMs - blockMs)
            if rms < 0.06 {
                let alpha: Float = rms < noiseFloor ? 0.20 : 0.05
                noiseFloor = min(0.055, max(0.002, noiseFloor * (1 - alpha) + rms * alpha))
            }
            emitLevel(0, force: true)
            return
        }

        lock.lock()
        let hasExt = hasExternalOutput
        lock.unlock()
        let speechStartThreshold: Float = (musicPlaying && !hasExt)
            ? max(0.036, min(0.11, noiseFloor * 2.8 + 0.016))
            : max(0.015, min(0.085, noiseFloor * 2.4 + 0.008))
        let silenceFloorThreshold = max(0.009, min(0.065, noiseFloor * 1.45 + 0.004))
        let normalizedLevel = min(1.0, max(0, (rms - noiseFloor * 0.8) * 10.0))
        emitLevel(normalizedLevel, force: false)

        if !inSpeech {
            if rms < speechStartThreshold {
                let alpha: Float = rms < noiseFloor ? 0.14 : 0.03
                noiseFloor = min(0.055, max(0.002, noiseFloor * (1 - alpha) + rms * alpha))
            }
            pushPreRollOnQueue(chunk)
            guard autoVAD else { return }
            if rms >= speechStartThreshold {
                speechAccumMs += blockMs
                if speechAccumMs >= speechStartMs {
                    inSpeech = true
                    speechAccumMs = 0
                    silenceAccumMs = 0
                    peakUtteranceRMS = max(rms, speechStartThreshold)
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
        peakUtteranceRMS = max(peakUtteranceRMS * 0.995, rms)
        if utteranceMs >= maxUtteranceMs {
            commitUtteranceOnQueue()
            return
        }
        guard autoVAD else { return }

        let dynamicSilenceThreshold = max(silenceFloorThreshold, min(0.055, peakUtteranceRMS * 0.30))
        if rms < dynamicSilenceThreshold {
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
        peakUtteranceRMS = 0
        utterancePCM.removeAll(keepingCapacity: false)
        onSpeechState?(false)
    }

    private func commitUtteranceOnQueue() {
        let pcm = utterancePCM
        resetUtteranceOnQueue()
        preRoll.removeAll(keepingCapacity: false)
        preRollBytes = 0
        // 过滤极短杂音 (< 400ms @ 16kHz Int16 mono = 12800 bytes)
        guard pcm.count >= 12_800 else { return }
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

    var phase: Phase = .connecting {
        didSet {
            let speakingNow = (phase == .speaking)
            PhoneMediaPlayer.shared.setVoiceAISpeaking(speakingNow)
        }
    }
    var userSpeaking = false
    var muted = false
    var autoVAD = true
    var hasExternalOutput = false
    var isCallActive = false
    var lastTurnRunID: String? = nil
    var audioLevel: Float = 0
    var userSubtitle = ""
    var assistantSubtitle = ""
    var errorMessage = ""
    var voices: [VoiceOption] = VoiceOption.defaults

    private var io: VoiceDuplexIO?
    private var wsClient: VoiceWSClient?
    private var activeTurnID: Int = 0
    private var playbackTurnID: Int = 0
    private var streamTask: Task<Void, Never>?
    private var activeRunID: String?
    private weak var store: ChatStore?
    private var settings: SettingsStore?
    private var isActive: Bool {
        get { isCallActive }
        set { isCallActive = newValue }
    }

    func start(store: ChatStore, settings: SettingsStore) {
        guard !isActive else { return }
        isActive = true
        self.store = store
        self.settings = settings
        phase = .connecting
        errorMessage = ""
        userSubtitle = ""
        assistantSubtitle = ""
        lastTurnRunID = nil
        activeTurnID = 0
        playbackTurnID = 0
        UIApplication.shared.isIdleTimerDisabled = true
        PhoneMediaPlayer.shared.setVoiceCallActive(true)

        let config = settings.config
        let ws = VoiceWSClient(config: config)
        ws.onEvent = { [weak self] event in
            Task { @MainActor in
                self?.handleWSEvent(event)
            }
        }
        self.wsClient = ws

        Task { [weak self] in
            guard let self else { return }
            if let resp = try? await BackendAPI.listVoices(config: config), !resp.voices.isEmpty {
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
            duplex.setFullDuplexStreaming(true)
            duplex.onPCMFrame = { [weak ws] pcm in
                ws?.sendPCM(pcm)
            }
            duplex.onLevel = { [weak self] lv in
                Task { @MainActor in
                    guard let self else { return }
                    if self.phase == .listening || self.phase == .speaking || self.userSpeaking {
                        self.audioLevel = lv
                    }
                }
            }
            duplex.onPlaybackIdle = { [weak self] in
                Task { @MainActor in
                    guard let self, self.isActive else { return }
                    let doneTurn = self.playbackTurnID
                    self.wsClient?.sendPlaybackDone(turnID: doneTurn)
                    if case .speaking = self.phase {
                        self.phase = .listening
                    }
                }
            }
            duplex.onRouteChange = { [weak self] hasExternal in
                Task { @MainActor in
                    self?.hasExternalOutput = hasExternal
                }
            }

            do {
                try ws.connect()
                ws.sendConfig(
                    convID: store.currentID ?? "",
                    model: settings.model,
                    voice: settings.voiceID,
                    autoVAD: self.autoVAD,
                    muted: self.muted,
                    musicPlaying: PhoneMediaPlayer.shared.isPlaying,
                    clientDevice: "iOS"
                )
            } catch {
                self.errorMessage = error.localizedDescription
                self.phase = .error(error.localizedDescription)
                return
            }

            do {
                let hasExt = try await duplex.start()
                guard self.isActive else {
                    duplex.stopAll()
                    ws.disconnect()
                    return
                }
                duplex.setMusicPlaying(PhoneMediaPlayer.shared.isPlaying)
                PhoneMediaPlayer.shared.onPlayingStateChanged = { [weak self] playing in
                    self?.io?.setMusicPlaying(playing)
                    self?.wsClient?.sendConfig(musicPlaying: playing)
                }
                self.hasExternalOutput = hasExt
                self.io = duplex
                self.phase = .listening
                Haptics.soft()
            } catch {
                guard self.isActive else { return }
                ws.disconnect()
                self.wsClient = nil
                self.errorMessage = error.localizedDescription
                self.phase = .error(error.localizedDescription)
            }
        }
    }

    func updateVoice(_ voiceID: String) {
        wsClient?.sendConfig(voice: voiceID)
    }

    func toggleMute() {
        muted.toggle()
        io?.setMuted(muted)
        wsClient?.sendMute(muted)
        if muted { audioLevel = 0 }
        Haptics.selection()
    }

    func toggleAutoVAD() {
        autoVAD.toggle()
        io?.setAutoVAD(autoVAD)
        wsClient?.sendConfig(autoVAD: autoVAD)
        Haptics.selection()
    }

    func commitCurrentSpeech() {
        wsClient?.sendCommit()
    }

    func interrupt() {
        wsClient?.sendInterrupt()
        io?.stopPlayback()
        activeRunID = nil
        if isActive {
            phase = .listening
        }
        Haptics.tap()
    }

    func endCall() {
        guard isActive else { return }
        isActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        PhoneMediaPlayer.shared.onPlayingStateChanged = nil
        let keepMusic = PhoneMediaPlayer.shared.isPlaying
        wsClient?.disconnect()
        wsClient = nil
        streamTask?.cancel()
        streamTask = nil
        io?.stopAll(keepAudioSessionActive: keepMusic)
        io = nil
        PhoneMediaPlayer.shared.setVoiceCallActive(false)
        activeRunID = nil
        lastTurnRunID = nil
        activeTurnID = 0
        playbackTurnID = 0
        audioLevel = 0
        userSpeaking = false
        hasExternalOutput = false
        phase = .connecting
    }

    private func handleWSEvent(_ event: VoiceWSEvent) {
        guard isActive else { return }
        let baseURL = settings?.config.baseURL ?? SettingsStore.defaultServer
        switch event {
        case .ready(_, let ttsEnabled, _, _):
            if !ttsEnabled {
                errorMessage = "后端暂未启用阿里云百炼语音合成，将仅显示实时字幕。"
            }
        case .vad(let speaking):
            userSpeaking = speaking
        case .userPartial(let text):
            if !text.isEmpty {
                userSubtitle = text
            }
        case .userFinal(let turnID, let convID, let runID, let text, _):
            errorMessage = ""
            userSubtitle = text
            assistantSubtitle = ""
            activeTurnID = turnID
            playbackTurnID = turnID
            activeRunID = runID
            lastTurnRunID = runID
            phase = .thinking("正在思考…")
            io?.beginPlaybackStream()
            if let store, !convID.isEmpty {
                if store.currentID != convID {
                    store.select(convID)
                }
                Task { await store.reload(convID) }
            }
        case .bargeIn(let turnID):
            if turnID == 0 || turnID == activeTurnID {
                io?.stopPlayback()
                activeRunID = nil
                phase = .listening
                Haptics.selection()
            }
        case .progress(let turnID, let label, _):
            guard turnID == activeTurnID else { return }
            if case .thinking = phase, !label.isEmpty {
                phase = .thinking(label)
            }
        case .assistantText(let turnID, _, let full):
            guard turnID == activeTurnID else { return }
            assistantSubtitle = full
        case .audio(let turnID, let sr, let pcmData):
            guard turnID == activeTurnID else { return }
            if phase != .speaking {
                phase = .speaking
                playbackTurnID = turnID
            }
            io?.enqueuePCM(pcmData, sampleRate: sr)
        case .media(let cmds):
            PhoneMediaPlayer.shared.applyCommands(cmds, baseURL: baseURL)
        case .assistantDone(let turnID, _, let convID, _, let content, let err):
            guard turnID == activeTurnID else { return }
            activeRunID = nil
            if !content.isEmpty {
                assistantSubtitle = content
            }
            if let err, !err.isEmpty {
                errorMessage = err
            }
            if case .speaking = phase {
                io?.markPlaybackStreamFinished()
            } else {
                wsClient?.sendPlaybackDone(turnID: turnID)
                phase = .listening
            }
            if let store, !convID.isEmpty {
                Task {
                    await store.reload(convID)
                    await store.refreshList()
                }
            }
        case .error(let msg):
            if !msg.isEmpty {
                errorMessage = msg
            }
        case .closed(let reason):
            if isActive {
                errorMessage = reason.map { "全双工连接已断开：\($0)" } ?? "全双工连接已断开，请挂断重拨。"
                phase = .error(errorMessage)
            }
        }
    }
}
