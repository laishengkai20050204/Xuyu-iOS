import AVFoundation
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

enum MediaPlayMode: String, CaseIterable, Sendable {
    case listLoop = "list_loop"
    case sequence = "sequence"
    case singleLoop = "single_loop"
    case shuffle = "shuffle"

    var label: String {
        switch self {
        case .listLoop: return "列表循环"
        case .sequence: return "顺序播放"
        case .singleLoop: return "单曲循环"
        case .shuffle: return "随机播放"
        }
    }

    var icon: String {
        switch self {
        case .listLoop: return "repeat"
        case .sequence: return "arrow.right.to.line"
        case .singleLoop: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }

    static func parse(_ raw: String?) -> MediaPlayMode? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch s {
        case "list_loop", "list", "loop", "repeat_all", "all", "cycle", "列表循环", "循环":
            return .listLoop
        case "sequence", "sequential", "order", "ordered", "in_order", "顺序", "顺序播放":
            return .sequence
        case "single_loop", "single", "repeat_one", "one", "单曲", "单曲循环":
            return .singleLoop
        case "shuffle", "random", "rand", "随机", "随机播放":
            return .shuffle
        default:
            return nil
        }
    }
}

/// 絮语内置流媒体音乐播放器（Option A）：
/// - 支持智能体通过 `play_music` / `control_music` 直接下发单曲、播放列表、播放模式、切歌/暂停/调音量指令；
/// - 支持后台熄屏播放（UIBackgroundModes: audio）+ 锁屏封面/进度条/AirPods 切歌；
/// - 通话期间与 VoiceCallManager 协同：不抢占 `.playAndRecord` 会话，说话期间自动压低音量（ducking）。
@MainActor
@Observable
final class PhoneMediaPlayer {
    static let shared = PhoneMediaPlayer()
    private static let playModeKey = "xuyu_media_play_mode"

    var currentTrack: MediaTrackDTO? = nil
    var queue: [MediaTrackDTO] = []
    var currentIndex: Int = -1
    var playMode: MediaPlayMode = .listLoop
    var isPlaying: Bool = false {
        didSet {
            if oldValue != isPlaying {
                onPlayingStateChanged?(isPlaying)
            }
        }
    }
    var position: Double = 0
    var duration: Double = 0
    var volume: Float = 0.85
    var showSheet: Bool = false
    var errorMessage: String = ""
    var onPlayingStateChanged: ((Bool) -> Void)?
    var isVoiceCallActive: Bool { voiceCallActive }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var remoteConfigured = false
    private var voiceCallActive = false
    private var voiceAISpeaking = false
    private var deferredTrack: MediaTrackDTO? = nil
    private var deferredBaseURL: String = ""
    private var playHistory: [String] = []

    private var lastAppliedSeq: Int = -1
    private var syncTask: Task<Void, Never>?
    private var activeConfig: APIConfig?
    private var lastReportAt: Date = .distantPast
    fileprivate var currentBaseURL: String { activeConfig?.baseURL ?? SettingsStore.defaultServer }

    private init() {
        if let saved = UserDefaults.standard.string(forKey: Self.playModeKey),
           let parsed = MediaPlayMode(rawValue: saved) {
            playMode = parsed
        }
        setupRemoteCommandsIfNeeded()
    }

    // MARK: - 生命周期与语音通话协同

    func setSyncActive(_ active: Bool, config: APIConfig?) {
        activeConfig = config
        syncTask?.cancel()
        syncTask = nil
        guard active, let config, config.hasAccessCode else { return }

        syncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 首次同步只对齐最新 seq，避免重登后补放很久之前的历史指令
            if self.lastAppliedSeq < 0 {
                if let resp = try? await BackendAPI.pollMediaCommands(after: 0, config: config) {
                    self.lastAppliedSeq = resp.seq
                } else {
                    self.lastAppliedSeq = 0
                }
            }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { break }
                guard let cfg = self.activeConfig, cfg.hasAccessCode else { continue }
                if let resp = try? await BackendAPI.pollMediaCommands(after: self.lastAppliedSeq, config: cfg) {
                    if !resp.commands.isEmpty {
                        self.applyCommands(resp.commands, baseURL: cfg.baseURL)
                    } else if resp.seq > self.lastAppliedSeq {
                        self.lastAppliedSeq = resp.seq
                    }
                }
            }
        }
    }

    func setVoiceCallActive(_ active: Bool) {
        let wasActive = voiceCallActive
        voiceCallActive = active
        applyEffectiveVolume()
        if !active {
            voiceAISpeaking = false
            flushDeferredPlayIfReady()
            if wasActive && isPlaying {
                restorePlaybackSessionIfNeeded()
            }
        }
    }

    func restorePlaybackSessionIfNeeded() {
        guard !voiceCallActive, isPlaying else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true, options: [])
        applyEffectiveVolume()
        if player?.timeControlStatus != .playing {
            player?.play()
        }
        updateNowPlayingInfo()
    }

    func setVoiceAISpeaking(_ speaking: Bool) {
        voiceAISpeaking = speaking
        applyEffectiveVolume()
        if !speaking {
            flushDeferredPlayIfReady()
        }
    }

    private func flushDeferredPlayIfReady() {
        guard let track = deferredTrack, !voiceAISpeaking else { return }
        let base = deferredBaseURL
        deferredTrack = nil
        deferredBaseURL = ""
        playNow(track: track, baseURL: base)
    }

    private func applyEffectiveVolume() {
        guard let player else { return }
        let base = max(0.0, min(1.0, volume))
        if base <= 0.005 {
            player.isMuted = true
            player.volume = 0
            return
        }
        player.isMuted = false
        // 通话中 AI 说话时按比例闪避，保证拖动音量条任何时候都有明显实时变化
        let scaled = (voiceCallActive && voiceAISpeaking) ? (base * 0.28) : base
        let perceptual = powf(scaled, 1.5)
        player.volume = max(0.01, min(1.0, perceptual))
    }

    // MARK: - 指令执行总线（支持 SSE 内联与轮询去重）

    func applyCommands(_ commands: [MediaCommandDTO], baseURL: String) {
        for cmd in commands.sorted(by: { $0.seq < $1.seq }) {
            if cmd.seq <= lastAppliedSeq { continue }
            lastAppliedSeq = cmd.seq
            if let pm = MediaPlayMode.parse(cmd.play_mode) {
                playMode = pm
                UserDefaults.standard.set(pm.rawValue, forKey: Self.playModeKey)
            }
            switch cmd.action {
            case "play":
                if let track = cmd.track {
                    if !queue.contains(where: { $0.id == track.id }) {
                        queue.append(track)
                    }
                    if voiceCallActive && voiceAISpeaking {
                        deferredTrack = track
                        deferredBaseURL = baseURL
                        currentTrack = track
                        if let idx = queue.firstIndex(where: { $0.id == track.id }) {
                            currentIndex = idx
                        }
                    } else {
                        playNow(track: track, baseURL: baseURL)
                    }
                }
            case "enqueue":
                if let track = cmd.track {
                    if !queue.contains(where: { $0.id == track.id }) {
                        queue.append(track)
                    }
                    if currentTrack == nil {
                        playNow(track: track, baseURL: baseURL)
                    } else {
                        maybeReportState(force: true)
                    }
                }
            case "set_playlist":
                if let tracks = cmd.tracks, !tracks.isEmpty {
                    queue = tracks
                    playHistory.removeAll()
                    let targetIdx: Int
                    if let idx = cmd.index, idx >= 0, idx < tracks.count {
                        targetIdx = idx
                    } else if playMode == .shuffle && tracks.count > 1 {
                        targetIdx = Int.random(in: 0..<tracks.count)
                    } else {
                        targetIdx = 0
                    }
                    let startTrack = tracks[targetIdx]
                    if voiceCallActive && voiceAISpeaking {
                        deferredTrack = startTrack
                        deferredBaseURL = baseURL
                        currentTrack = startTrack
                        currentIndex = targetIdx
                        maybeReportState(force: true)
                    } else {
                        playNow(track: startTrack, baseURL: baseURL, recordHistory: false)
                    }
                }
            case "enqueue_batch":
                if let tracks = cmd.tracks, !tracks.isEmpty {
                    let wasEmpty = (currentTrack == nil)
                    for t in tracks where !queue.contains(where: { $0.id == t.id }) {
                        queue.append(t)
                    }
                    if wasEmpty, let first = queue.first {
                        playNow(track: first, baseURL: baseURL, recordHistory: false)
                    } else {
                        maybeReportState(force: true)
                    }
                }
            case "set_mode":
                maybeReportState(force: true)
            case "play_index":
                if let idx = cmd.index {
                    playAt(index: idx, baseURL: baseURL)
                }
            case "remove_track":
                if let idx = cmd.index, idx >= 0, idx < queue.count {
                    removeTrack(at: idx)
                } else if let q = cmd.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !q.isEmpty {
                    let matches = queue.enumerated().filter {
                        $0.element.title.lowercased().contains(q) || $0.element.artist.lowercased().contains(q)
                    }.map(\.offset)
                    for i in matches.reversed() {
                        removeTrack(at: i)
                    }
                }
            case "clear_queue":
                clearQueue()
            case "pause":
                pause()
            case "resume":
                resume()
            case "stop":
                stopAndDismiss()
            case "next":
                next()
            case "prev":
                prev()
            case "volume":
                if let v = cmd.volume {
                    setVolume(Float(max(0.0, min(1.0, v))))
                }
            case "seek":
                if let pos = cmd.position {
                    seek(to: pos)
                }
            default:
                break
            }
        }
    }

    // MARK: - 播放控制

    func setPlayMode(_ mode: MediaPlayMode) {
        playMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.playModeKey)
        maybeReportState(force: true)
    }

    func playAt(index: Int, baseURL: String) {
        guard index >= 0, index < queue.count else { return }
        playNow(track: queue[index], baseURL: baseURL)
    }

    func removeTrack(at index: Int) {
        guard index >= 0, index < queue.count else { return }
        let removed = queue.remove(at: index)
        playHistory.removeAll { $0 == removed.id }
        if queue.isEmpty {
            stopAndDismiss()
            return
        }
        if index == currentIndex {
            let nextIdx = min(index, queue.count - 1)
            let base = activeConfig?.baseURL ?? SettingsStore.defaultServer
            if isPlaying {
                playNow(track: queue[nextIdx], baseURL: base, recordHistory: false)
            } else {
                currentIndex = nextIdx
                currentTrack = queue[nextIdx]
                maybeReportState(force: true)
            }
        } else if index < currentIndex {
            currentIndex -= 1
            maybeReportState(force: true)
        } else {
            maybeReportState(force: true)
        }
    }

    func clearQueue() {
        queue.removeAll()
        playHistory.removeAll()
        currentIndex = -1
        stopAndDismiss()
    }

    private func pickRandomIndex(excluding current: Int) -> Int {
        guard queue.count > 1 else { return 0 }
        let candidates = queue.indices.filter { $0 != current }
        return candidates.randomElement() ?? 0
    }

    func playNow(track: MediaTrackDTO, baseURL: String, recordHistory: Bool = true) {
        guard let url = resolveStreamURL(track.stream_path, baseURL: baseURL) else {
            errorMessage = "音频地址无效。"
            return
        }
        errorMessage = ""

        if recordHistory, let prev = currentTrack, prev.id != track.id {
            playHistory.append(prev.id)
            if playHistory.count > 40 {
                playHistory.removeFirst(playHistory.count - 40)
            }
        }

        if !voiceCallActive {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [])
            try? session.setActive(true, options: [])
        }

        if let idx = queue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
        } else {
            queue.append(track)
            currentIndex = queue.count - 1
        }
        currentTrack = track
        duration = Double(max(0, track.duration))
        position = 0

        let item = AVPlayerItem(url: url)
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
            endObserver = nil
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleTrackEnded()
            }
        }

        if let existing = player {
            existing.replaceCurrentItem(with: item)
        } else {
            let p = AVPlayer(playerItem: item)
            player = p
            let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
            timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
                Task { @MainActor in
                    guard let self else { return }
                    let sec = CMTimeGetSeconds(cmTime)
                    if sec.isFinite && sec >= 0 {
                        self.position = sec
                    }
                    if let d = self.player?.currentItem?.duration {
                        let ds = CMTimeGetSeconds(d)
                        if ds.isFinite && ds > 0 {
                            self.duration = ds
                        }
                    }
                    self.applyEffectiveVolume()
                    self.updateNowPlayingInfo()
                    self.maybeReportState()
                }
            }
        }

        applyEffectiveVolume()
        player?.play()
        isPlaying = true
        updateNowPlayingInfo()
        maybeReportState(force: true)
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    func pause() {
        player?.pause()
        isPlaying = false
        updateNowPlayingInfo()
        maybeReportState(force: true)
    }

    func resume() {
        guard currentTrack != nil else { return }
        if !voiceCallActive {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [])
            try? session.setActive(true, options: [])
        }
        applyEffectiveVolume()
        player?.play()
        isPlaying = true
        updateNowPlayingInfo()
        maybeReportState(force: true)
    }

    func next() {
        guard !queue.isEmpty, let base = activeConfig?.baseURL else { return }
        let nextIdx: Int
        if playMode == .shuffle && queue.count > 1 {
            nextIdx = pickRandomIndex(excluding: currentIndex)
        } else {
            nextIdx = (currentIndex + 1) % queue.count
        }
        playNow(track: queue[nextIdx], baseURL: base)
    }

    func prev() {
        guard !queue.isEmpty, let base = activeConfig?.baseURL else { return }
        if position > 4.0 {
            seek(to: 0)
            return
        }
        if playMode == .shuffle {
            while let lastID = playHistory.popLast() {
                if let idx = queue.firstIndex(where: { $0.id == lastID }) {
                    playNow(track: queue[idx], baseURL: base, recordHistory: false)
                    return
                }
            }
        }
        let prevIdx = (currentIndex - 1 + queue.count) % queue.count
        playNow(track: queue[prevIdx], baseURL: base, recordHistory: false)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(duration, seconds) : seconds)
        player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        position = clamped
        updateNowPlayingInfo()
    }

    func setVolume(_ value: Float) {
        volume = max(0.0, min(1.0, value))
        applyEffectiveVolume()
        maybeReportState(force: true)
    }

    func stopAndDismiss() {
        deferredTrack = nil
        deferredBaseURL = ""
        player?.pause()
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
            endObserver = nil
        }
        if let obs = timeObserver, let p = player {
            p.removeTimeObserver(obs)
            timeObserver = nil
        }
        player = nil
        currentTrack = nil
        isPlaying = false
        position = 0
        duration = 0
        showSheet = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        maybeReportState(force: true)
    }

    private func handleTrackEnded() {
        let base = activeConfig?.baseURL ?? SettingsStore.defaultServer
        switch playMode {
        case .singleLoop:
            position = 0
            player?.seek(to: .zero)
            player?.play()
            isPlaying = true
            updateNowPlayingInfo()
            maybeReportState(force: true)
        case .shuffle:
            if queue.count > 1 {
                let nextIdx = pickRandomIndex(excluding: currentIndex)
                playNow(track: queue[nextIdx], baseURL: base)
            } else if let cur = currentTrack {
                playNow(track: cur, baseURL: base, recordHistory: false)
            }
        case .listLoop:
            if !queue.isEmpty {
                let nextIdx = (currentIndex + 1) % queue.count
                playNow(track: queue[nextIdx], baseURL: base)
            }
        case .sequence:
            if queue.count > 1 && currentIndex + 1 < queue.count {
                playNow(track: queue[currentIndex + 1], baseURL: base)
            } else {
                isPlaying = false
                position = 0
                player?.seek(to: .zero)
                updateNowPlayingInfo()
                maybeReportState(force: true)
            }
        }
    }

    private func resolveStreamURL(_ streamPath: String, baseURL: String) -> URL? {
        if streamPath.hasPrefix("http://") || streamPath.hasPrefix("https://") {
            return URL(string: streamPath)
        }
        var root = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else { return nil }
        if !root.lowercased().hasPrefix("http://") && !root.lowercased().hasPrefix("https://") {
            root = "https://" + root
        }
        while root.hasSuffix("/") { root.removeLast() }
        if root.hasSuffix("/chat/completions") {
            root.removeLast("/chat/completions".count)
        }
        if root.hasSuffix("/v1") {
            root.removeLast(3)
        }
        while root.hasSuffix("/") { root.removeLast() }
        let path = streamPath.hasPrefix("/") ? streamPath : ("/" + streamPath)
        return URL(string: root + path)
    }

    private func setupRemoteCommandsIfNeeded() {
        guard !remoteConfigured else { return }
        remoteConfigured = true
        let cc = MPRemoteCommandCenter.shared()

        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }
            return .success
        }

        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }

        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }

        cc.nextTrackCommand.isEnabled = true
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }
            return .success
        }

        cc.previousTrackCommand.isEnabled = true
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.prev() }
            return .success
        }

        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] ev in
            guard let posEv = ev as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = posEv.positionTime
            Task { @MainActor in self?.seek(to: target) }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist.isEmpty ? "絮语音乐" : track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func maybeReportState(force: Bool = false) {
        guard let cfg = activeConfig, cfg.hasAccessCode else { return }
        if !force && Date().timeIntervalSince(lastReportAt) < 4.0 { return }
        lastReportAt = Date()
        let body = MediaStateBody(
            playing: isPlaying,
            title: currentTrack?.title ?? "",
            artist: currentTrack?.artist ?? "",
            track_id: currentTrack?.id ?? "",
            position: position,
            duration: duration,
            volume: Double(volume),
            device: UIDevice.current.name,
            play_mode: playMode.rawValue,
            queue_index: currentIndex,
            queue: queue.prefix(100).map { MediaQueueSummaryItem(id: $0.id, title: $0.title, artist: $0.artist) }
        )
        Task {
            await BackendAPI.reportMediaState(body, config: cfg)
        }
    }
}

/// 顶部紧凑迷你播放条（仅在当前有播放音轨时显示，轻点展开完整播放控制 Sheet；通话页可内联音量条）。
struct PhoneMediaMiniBar: View {
    var media = PhoneMediaPlayer.shared
    var showInlineVolume: Bool = false

    private var progress: Double {
        guard media.duration > 0 else { return 0 }
        return max(0, min(1, media.position / media.duration))
    }

    var body: some View {
        if let track = media.currentTrack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button {
                        Haptics.selection()
                        media.showSheet = true
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: media.isPlaying ? "waveform" : "music.note")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(Theme.onAccent)
                                .frame(width: 28, height: 28)
                                .background(Theme.accent, in: Circle())
                                .symbolEffect(.variableColor.iterative, isActive: media.isPlaying)

                            VStack(alignment: .leading, spacing: 1) {
                                Text(track.title)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                if !track.artist.isEmpty {
                                    Text(track.artist)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Theme.tertiaryInk)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        Haptics.selection()
                        media.togglePlayPause()
                    } label: {
                        Image(systemName: media.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(media.isPlaying ? "暂停" : "播放")

                    if media.queue.count > 1 {
                        Button {
                            Haptics.selection()
                            media.next()
                        } label: {
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Theme.ink)
                                .frame(width: 28, height: 30)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("下一首")
                    }

                    Button {
                        Haptics.tap()
                        media.stopAndDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.tertiaryInk)
                            .frame(width: 26, height: 30)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭播放器")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                if showInlineVolume {
                    HStack(spacing: 8) {
                        Button {
                            Haptics.selection()
                            media.setVolume(media.volume <= 0.01 ? 0.65 : 0)
                        } label: {
                            Image(systemName: media.volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.secondaryInk)
                                .frame(width: 18)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(media.volume <= 0.01 ? "取消静音" : "静音音乐")

                        Slider(
                            value: Binding(
                                get: { Double(media.volume) },
                                set: { media.setVolume(Float($0)) }
                            ),
                            in: 0...1
                        )
                        .tint(Theme.accent)
                        .controlSize(.mini)

                        Text("\(Int((media.volume * 100).rounded()))%")
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(Theme.tertiaryInk)
                            .frame(width: 34, alignment: .trailing)
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 7)
                }

                GeometryReader { geo in
                    Rectangle()
                        .fill(Theme.accent.opacity(0.65))
                        .frame(width: geo.size.width * progress, height: 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 1.5)
                .background(Theme.hairline.opacity(0.4))
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
            }
            .shadow(color: Color.black.opacity(0.06), radius: 8, y: 2)
        }
    }
}

/// 完整正在播放控制面板（紧凑布局：音量条位于舒适居中位置，远离底部 Home 条）。
struct NowPlayingSheet: View {
    var media = PhoneMediaPlayer.shared
    @Environment(\.dismiss) private var dismiss
    @State private var scrubbing: Bool = false
    @State private var scrubValue: Double = 0

    private func fmt(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let track = media.currentTrack {
                    VStack(spacing: 18) {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Theme.surfaceSubtle)
                                    .frame(width: 58, height: 58)
                                Image(systemName: media.isPlaying ? "waveform" : "music.note")
                                    .font(.system(size: 24, weight: .medium))
                                    .foregroundStyle(Theme.ink.opacity(0.85))
                                    .symbolEffect(.variableColor.iterative, isActive: media.isPlaying)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(track.title)
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(2)
                                Text(track.artist.isEmpty ? "絮语内置播放器" : track.artist)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(Theme.secondaryInk)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)

                        VStack(spacing: 4) {
                            Slider(
                                value: Binding(
                                    get: { scrubbing ? scrubValue : media.position },
                                    set: { v in
                                        scrubValue = v
                                        scrubbing = true
                                    }
                                ),
                                in: 0...max(1, media.duration),
                                onEditingChanged: { editing in
                                    if !editing {
                                        media.seek(to: scrubValue)
                                        scrubbing = false
                                    }
                                }
                            )
                            .tint(Theme.accent)

                            HStack {
                                Text(fmt(scrubbing ? scrubValue : media.position))
                                Spacer()
                                Text(fmt(media.duration))
                            }
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(Theme.tertiaryInk)
                        }
                        .padding(.horizontal, 20)

                        HStack(spacing: 28) {
                            Menu {
                                ForEach(MediaPlayMode.allCases, id: \.self) { m in
                                    Button {
                                        Haptics.selection()
                                        media.setPlayMode(m)
                                    } label: {
                                        if m == media.playMode {
                                            Label(m.label, systemImage: "checkmark")
                                        } else {
                                            Label(m.label, systemImage: m.icon)
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: media.playMode.icon)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                                    .frame(width: 36, height: 36)
                                    .background(Theme.surfaceSubtle, in: Circle())
                            }
                            .accessibilityLabel("播放模式：\(media.playMode.label)")

                            Button {
                                Haptics.selection()
                                media.prev()
                            } label: {
                                Image(systemName: "backward.fill")
                                    .font(.system(size: 21))
                                    .foregroundStyle(Theme.ink)
                            }
                            .buttonStyle(.plain)

                            Button {
                                Haptics.tap()
                                media.togglePlayPause()
                            } label: {
                                Image(systemName: media.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 24))
                                    .foregroundStyle(Theme.onAccent)
                                    .frame(width: 56, height: 56)
                                    .background(Theme.accent, in: Circle())
                            }
                            .buttonStyle(PressableStyle(scale: 0.94))

                            Button {
                                Haptics.selection()
                                media.next()
                            } label: {
                                Image(systemName: "forward.fill")
                                    .font(.system(size: 21))
                                    .foregroundStyle(Theme.ink)
                            }
                            .buttonStyle(.plain)

                            Color.clear
                                .frame(width: 36, height: 36)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("音乐音量", systemImage: media.volume <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.ink)
                                Spacer()
                                Text("\(Int((media.volume * 100).rounded()))%")
                                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(Theme.secondaryInk)
                            }

                            HStack(spacing: 12) {
                                Button {
                                    Haptics.selection()
                                    media.setVolume(media.volume <= 0.01 ? 0.65 : 0)
                                } label: {
                                    Image(systemName: media.volume <= 0.01 ? "speaker.slash.fill" : "speaker.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(Theme.tertiaryInk)
                                        .frame(width: 24, height: 28)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(media.volume <= 0.01 ? "取消静音" : "静音音乐")

                                Slider(
                                    value: Binding(
                                        get: { Double(media.volume) },
                                        set: { media.setVolume(Float($0)) }
                                    ),
                                    in: 0...1
                                )
                                .tint(Theme.accent)

                                Image(systemName: "speaker.wave.3.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.tertiaryInk)
                                    .frame(width: 22, alignment: .trailing)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.7)
                        }
                        .padding(.horizontal, 20)

                        if !media.queue.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack {
                                    Text("播放列表（\(media.queue.count)）· \(media.playMode.label)")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(Theme.secondaryInk)
                                    Spacer()
                                    Button("清空") {
                                        Haptics.tap()
                                        media.clearQueue()
                                    }
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.tertiaryInk)
                                }
                                .padding(.horizontal, 14)
                                .padding(.top, 12)
                                .padding(.bottom, 6)

                                ForEach(Array(media.queue.enumerated()), id: \.element.id) { idx, qTrack in
                                    HStack(spacing: 10) {
                                        Button {
                                            media.playAt(index: idx, baseURL: media.currentBaseURL)
                                        } label: {
                                            HStack(spacing: 10) {
                                                Text("\(idx + 1)")
                                                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                                    .foregroundStyle(idx == media.currentIndex ? Theme.accent : Theme.tertiaryInk)
                                                    .frame(width: 18, alignment: .center)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(qTrack.title)
                                                        .font(.system(size: 14, weight: idx == media.currentIndex ? .semibold : .regular))
                                                        .foregroundStyle(idx == media.currentIndex ? Theme.accent : Theme.ink)
                                                        .lineLimit(1)
                                                    if !qTrack.artist.isEmpty {
                                                        Text(qTrack.artist)
                                                            .font(.system(size: 12))
                                                            .foregroundStyle(Theme.tertiaryInk)
                                                            .lineLimit(1)
                                                    }
                                                }
                                                Spacer()
                                                if idx == media.currentIndex {
                                                    Image(systemName: "waveform")
                                                        .font(.system(size: 12))
                                                        .foregroundStyle(Theme.accent)
                                                }
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            Haptics.selection()
                                            media.removeTrack(at: idx)
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 10.5, weight: .semibold))
                                                .foregroundStyle(Theme.tertiaryInk)
                                                .frame(width: 24, height: 24)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("移除 \(qTrack.title)")
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)

                                    if idx < media.queue.count - 1 {
                                        Divider().padding(.leading, 42)
                                    }
                                }
                            }
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
                            }
                            .padding(.horizontal, 20)
                        }
                    }
                    .padding(.bottom, 32)
                } else {
                    Text("当前没有正在播放的音频")
                        .foregroundStyle(Theme.secondaryInk)
                        .padding(.top, 60)
                }
            }
            .background(Theme.background)
            .navigationTitle("正在播放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
