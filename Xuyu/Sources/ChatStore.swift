import Foundation
import Observation
import SwiftUI
import UIKit

/// v2.2 异步快照状态管理：
/// 轻量 ETag 304 轮询实时同步思考过程与工具调用轨迹（trace），完成后无缝交付最终正文与多模态产物。
@MainActor
@Observable
final class ChatStore {
    enum Phase: Equatable {
        case idle, working
    }

    var conversations: [Conversation] = []
    var projects: [ProjectItem] = []
    var accountArtifacts: [AccountArtifact] = []
    var referencedArtifacts: [AccountArtifact] = []
    var promotingArtifacts: Set<String> = []
    var currentID: String?
    var activeProjectID: String?
    var syncError: String?
    var stopping: Set<String> = []
    var submittingArtifacts: Set<String> = []
    var syncedArtifacts: Set<String> = []
    var sendPulse: Int = 0
    var tracePulse: Int = 0
    var finishPulse: Int = 0
    var lastSentUserClientID: String?

    @ObservationIgnored var pollers: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var pending: Set<String> = []
    @ObservationIgnored var sendingConvIDs: Set<String> = []
    @ObservationIgnored var config: APIConfig?
    @ObservationIgnored private var active = true
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored var demoTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundSyncTask: Task<Void, Never>?
    @ObservationIgnored var artifactSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var refreshListTask: Task<Void, Never>?
    @ObservationIgnored private var lastListRefreshAt: Date = .distantPast
    @ObservationIgnored private var conversationsETag: String? = nil
    @ObservationIgnored var refreshArtifactsTask: Task<Void, Never>?
    @ObservationIgnored var lastArtifactsRefreshAt: Date = .distantPast
    @ObservationIgnored var deletingIDs: Set<String> = []
    @ObservationIgnored var flushDeletesTask: Task<Void, Never>?
    @ObservationIgnored let pendingDeletesKey = "chatstore.pendingDeletes.v1"

    @ObservationIgnored private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("conversations-v22.json")
    }()

    init() {
        if Demo.isOn {
            conversations = Demo.sampleConversations()
        } else {
            if let saved = UserDefaults.standard.array(forKey: pendingDeletesKey) as? [String] {
                deletingIDs = Set(saved)
            }
            loadCache()
        }
    }

    var current: Conversation? {
        guard let currentID else { return nil }
        return conversations.first { $0.id == currentID }
    }

    var activeProject: ProjectItem? {
        let pid = current?.projectID ?? activeProjectID
        guard let pid, !pid.isEmpty else { return nil }
        return projects.first { $0.id == pid }
    }

    func project(for id: String?) -> ProjectItem? {
        guard let id, !id.isEmpty else { return nil }
        return projects.first { $0.id == id }
    }

    var sorted: [Conversation] {
        conversations.sorted {
            if $0.pinned != $1.pinned { return $0.pinned && !$1.pinned }
            return $0.updatedAt > $1.updatedAt
        }
    }

    private var activeReply: ChatMessage? {
        current?.messages.last { $0.role == .assistant && $0.isActive }
    }

    var isBusy: Bool { activeReply != nil }

    var phase: Phase {
        activeReply != nil ? .working : .idle
    }

    var activity: String? {
        guard let m = activeReply else { return nil }
        if stopping.contains(m.id) { return "正在停止…" }
        if let label = m.progress?.label, !label.isEmpty { return label }
        return m.status == "queued" ? "排队中…" : "正在处理…"
    }

    // MARK: 和服务器同步

    /// 退出或切换账号时彻底清理本机对话缓存、文件缓存与轮询，杜绝跨账号串台
    func clearLocalSessionData() {
        for p in pollers.values { p.task.cancel() }
        pollers.removeAll()
        for t in artifactSyncTasks.values { t.cancel() }
        artifactSyncTasks.removeAll()
        refreshListTask?.cancel()
        refreshListTask = nil
        lastListRefreshAt = .distantPast
        refreshArtifactsTask?.cancel()
        refreshArtifactsTask = nil
        lastArtifactsRefreshAt = .distantPast
        flushDeletesTask?.cancel()
        flushDeletesTask = nil
        deletingIDs.removeAll()
        UserDefaults.standard.removeObject(forKey: pendingDeletesKey)
        saveTask?.cancel()
        saveTask = nil
        demoTask?.cancel()
        demoTask = nil
        stopForegroundSync()

        conversations = []
        projects = []
        accountArtifacts = []
        referencedArtifacts = []
        promotingArtifacts.removeAll()
        currentID = nil
        activeProjectID = nil
        syncError = nil
        stopping.removeAll()
        submittingArtifacts.removeAll()
        syncedArtifacts.removeAll()
        pending.removeAll()
        sendingConvIDs.removeAll()

        ImageMemoryCache.shared.clear()
        InlineWebHeightCache.shared.clear()
        try? FileManager.default.removeItem(at: fileURL)
        let filesTmp = FileManager.default.temporaryDirectory.appendingPathComponent("xuyu-files", isDirectory: true)
        try? FileManager.default.removeItem(at: filesTmp)
    }

    func connect(_ config: APIConfig) {
        self.config = config
        guard !Demo.isOn, config.hasAccessCode else { return }
        Task {
            await flushPendingDeletes()
            await refreshList()
            await refreshProjects()
            await refreshAccountArtifacts()
            if let id = currentID { await reload(id) }
        }
        startForegroundSync()
    }

    func setActive(_ isActive: Bool) {
        active = isActive
        if isActive {
            if let config { connect(config) }
        } else {
            stopForegroundSync()
            for p in pollers.values { p.task.cancel() }
            pollers.removeAll()
            save()
        }
    }

    private func startForegroundSync() {
        guard foregroundSyncTask == nil, active, !Demo.isOn else { return }
        foregroundSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard !Task.isCancelled, let self, self.active else { return }
                guard let cfg = self.config, cfg.hasAccessCode, self.pollers.isEmpty, self.sendingConvIDs.isEmpty else { continue }
                await self.refreshList()
                if let id = self.currentID,
                   !self.pending.contains(id),
                   !self.sendingConvIDs.contains(id),
                   let c = self.conversations.first(where: { $0.id == id }),
                   !c.loaded {
                    await self.reload(id)
                }
            }
        }
    }

    private func stopForegroundSync() {
        foregroundSyncTask?.cancel()
        foregroundSyncTask = nil
    }

    func refreshList(force: Bool = false) async {
        guard !Demo.isOn, let config, config.hasAccessCode else { return }
        if let existing = refreshListTask {
            await existing.value
            return
        }
        if !force && !conversations.isEmpty && Date().timeIntervalSince(lastListRefreshAt) < 2.0 {
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.lastListRefreshAt = Date()
                self.refreshListTask = nil
            }
            do {
                if !self.deletingIDs.isEmpty {
                    await self.flushPendingDeletes()
                }
                let res = try await BackendAPI.listConversationsIfModified(
                    etag: force ? nil : self.conversationsETag,
                    config: config
                )
                if let newEtag = res.etag {
                    self.conversationsETag = newEtag
                }
                guard let list = res.conversations else {
                    self.syncError = nil
                    return
                }
                var merged: [Conversation] = []
                for var s in list {
                    if self.deletingIDs.contains(s.id) { continue }
                    if let old = self.conversations.first(where: { $0.id == s.id }) {
                        let hasOptimistic = self.sendingConvIDs.contains(s.id) || old.messages.contains { $0.id.hasPrefix("local-") }
                        s.messages = old.messages
                        s.loaded = old.loaded
                        if hasOptimistic {
                            s.running = old.running
                            s.updatedAt = max(s.updatedAt, old.updatedAt)
                        } else if s.running != old.running || s.updatedAt > old.updatedAt {
                            s.loaded = false
                        }
                    }
                    merged.append(s)
                }
                for c in self.conversations where self.pending.contains(c.id) && !merged.contains(where: { $0.id == c.id }) {
                    merged.append(c)
                }
                self.conversations = merged
                if let id = self.currentID, !self.conversations.contains(where: { $0.id == id }) { self.currentID = nil }
                self.syncError = nil
                self.save()
            } catch {
                self.syncError = error.localizedDescription
            }
        }
        refreshListTask = task
        await task.value
    }

    func reload(_ id: String) async {
        guard !Demo.isOn, let config, config.hasAccessCode, !pending.contains(id), !sendingConvIDs.contains(id) else { return }
        do {
            let fresh = try await BackendAPI.conversation(id, config: config)
            // 防止在网络返回期间用户刚好发起新发送，覆盖乐观本地消息
            guard !sendingConvIDs.contains(id), let i = index(of: id) else { return }
            if conversations[i].messages.contains(where: { $0.id.hasPrefix("local-") }) {
                return
            }
            var c = fresh
            let existingByID = Dictionary(uniqueKeysWithValues: conversations[i].messages.map { ($0.id, $0) })
            for j in c.messages.indices {
                if let old = existingByID[c.messages[j].id] {
                    c.messages[j].clientID = old.clientID
                }
            }
            conversations[i] = c
            syncError = nil
            attachActive(in: id)
            save()
        } catch APIError.http(404, _) {
            conversations.removeAll { $0.id == id }
            if currentID == id { currentID = nil }
        } catch {
            syncError = error.localizedDescription
        }
    }

    func attachActive(in convID: String) {
        guard let c = conversations.first(where: { $0.id == convID }) else { return }
        for m in c.messages where m.role == .assistant && m.isActive {
            if let run = m.runID { attach(run: run, message: m.id, in: convID) }
        }
    }

    /// 轻量 ETag 轮询：每 1.2s 查一次快照，304 零刷新；有新思考/工具步骤实时更新，终态一次交付整包。
    func attach(run: String, message: String, in convID: String) {
        guard pollers[run] == nil, active, let config else { return }
        let token = UUID()
        let task = Task { [weak self] in
            var etag: String?
            var backoffMs: UInt64 = 1200
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let res = try await BackendAPI.pollRun(runID: run, etag: etag, config: config)
                    backoffMs = 1200
                    switch res {
                    case .notModified:
                        break
                    case .active(let status, let progress, let trace, let artifacts, let cards, let nextEtag):
                        etag = nextEtag ?? etag
                        self.applyLiveSnapshot(
                            messageID: message,
                            in: convID,
                            status: status,
                            progress: progress,
                            trace: trace,
                            artifacts: artifacts,
                            cards: cards
                        )
                    case .finished(let status, let serverMsg, let err, _):
                        self.applyFinished(messageID: message, in: convID, status: status, serverMsg: serverMsg, error: err)
                        if self.pollers[run]?.token == token { self.pollers[run] = nil }
                        self.stopping.remove(message)
                        await self.afterFinish(convID)
                        return
                    }
                } catch is CancellationError {
                    break
                } catch let e as URLError where e.code == .cancelled {
                    break
                } catch APIError.http(404, _) {
                    break
                } catch {
                    backoffMs = min(backoffMs * 2, 6000)
                }
                try? await Task.sleep(nanoseconds: backoffMs * 1_000_000)
            }
            if self?.pollers[run]?.token == token { self?.pollers[run] = nil }
        }
        pollers[run] = (token, task)
    }

    func applyLiveSnapshot(
        messageID: String,
        in convID: String,
        status: String,
        progress: RunProgress?,
        trace: [TraceItem],
        artifacts: [FileAttachment],
        cards: [ArtifactCard]
    ) {
        guard let i = index(of: convID),
              let j = conversations[i].messages.firstIndex(where: { $0.id == messageID }) else { return }
        let grew = trace.count > conversations[i].messages[j].trace.count
            || artifacts.count > conversations[i].messages[j].artifacts.count
            || cards.count > conversations[i].messages[j].cards.count
        conversations[i].messages[j].status = status
        conversations[i].messages[j].progress = progress
        conversations[i].messages[j].trace = trace
        conversations[i].messages[j].artifacts = artifacts
        conversations[i].messages[j].cards = cards
        if grew {
            tracePulse &+= 1
        }
    }

    func applyFinished(messageID: String, in convID: String, status: String, serverMsg: ChatMessage?, error: String?) {
        guard let i = index(of: convID),
              let j = conversations[i].messages.firstIndex(where: { $0.id == messageID }) else { return }
        let stableClientID = conversations[i].messages[j].clientID
        if var m = serverMsg {
            m.clientID = stableClientID
            conversations[i].messages[j] = m
        } else {
            conversations[i].messages[j].status = status
            conversations[i].messages[j].errorText = error
            conversations[i].messages[j].progress = nil
            for idx in conversations[i].messages[j].trace.indices {
                conversations[i].messages[j].trace[idx].running = false
            }
        }
        let finishedMsg = conversations[i].messages[j]
        conversations[i].running = conversations[i].messages.contains { $0.isActive }
        conversations[i].updatedAt = Date()
        if !finishedMsg.content.isEmpty {
            conversations[i].preview = String(finishedMsg.content.hiddenStripped.prefix(120))
        } else if let firstArt = finishedMsg.artifacts.first {
            conversations[i].preview = "[产物] \(firstArt.displayTitle)"
        }
        finishPulse &+= 1
        save()
    }

    func afterFinish(_ convID: String) async {
        Haptics.success()
        guard !Demo.isOn else { return }
        if let c = conversations.first(where: { $0.id == convID }), c.messages.contains(where: { $0.isActive }) {
            await reload(convID)
        }
        await refreshAccountArtifacts()
    }


    // MARK: 存取

    func index(of id: String) -> Int? {
        conversations.firstIndex { $0.id == id }
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([Conversation].self, from: data) else { return }
        conversations = list
            .filter { !deletingIDs.contains($0.id) }
            .map { c in
                var c = c
                c.loaded = false
                c.messages.removeAll { $0.id.hasPrefix("local-") }
                return c
            }
    }

    func save() {
        guard !Demo.isOn else { return }
        saveTask?.cancel()
        let snapshot = conversations.filter { !pending.contains($0.id) }
        let url = fileURL
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
