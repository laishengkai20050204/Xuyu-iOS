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

    private(set) var conversations: [Conversation] = []
    private(set) var projects: [ProjectItem] = []
    private(set) var accountArtifacts: [AccountArtifact] = []
    private(set) var referencedArtifacts: [AccountArtifact] = []
    private(set) var promotingArtifacts: Set<String> = []
    var currentID: String?
    var activeProjectID: String?
    private(set) var syncError: String?
    private(set) var stopping: Set<String> = []
    private(set) var submittingArtifacts: Set<String> = []
    private(set) var syncedArtifacts: Set<String> = []
    private(set) var sendPulse: Int = 0
    private(set) var tracePulse: Int = 0
    private(set) var finishPulse: Int = 0
    private(set) var lastSentUserClientID: String?

    @ObservationIgnored private var pollers: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var pending: Set<String> = []
    @ObservationIgnored private var sendingConvIDs: Set<String> = []
    @ObservationIgnored private var config: APIConfig?
    @ObservationIgnored private var active = true
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var demoTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundSyncTask: Task<Void, Never>?
    @ObservationIgnored private var artifactSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var refreshListTask: Task<Void, Never>?
    @ObservationIgnored private var lastListRefreshAt: Date = .distantPast
    @ObservationIgnored private var refreshArtifactsTask: Task<Void, Never>?
    @ObservationIgnored private var lastArtifactsRefreshAt: Date = .distantPast
    @ObservationIgnored private var deletingIDs: Set<String> = []
    @ObservationIgnored private var flushDeletesTask: Task<Void, Never>?
    @ObservationIgnored private let pendingDeletesKey = "chatstore.pendingDeletes.v1"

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
                let list = try await BackendAPI.listConversations(config: config)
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

    private func attachActive(in convID: String) {
        guard let c = conversations.first(where: { $0.id == convID }) else { return }
        for m in c.messages where m.role == .assistant && m.isActive {
            if let run = m.runID { attach(run: run, message: m.id, in: convID) }
        }
    }

    /// 轻量 ETag 轮询：每 1.2s 查一次快照，304 零刷新；有新思考/工具步骤实时更新，终态一次交付整包。
    private func attach(run: String, message: String, in convID: String) {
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

    private func applyLiveSnapshot(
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

    private func applyFinished(messageID: String, in convID: String, status: String, serverMsg: ChatMessage?, error: String?) {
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

    private func afterFinish(_ convID: String) async {
        Haptics.success()
        guard !Demo.isOn else { return }
        if let c = conversations.first(where: { $0.id == convID }), c.messages.contains(where: { $0.isActive }) {
            await reload(convID)
        }
        await refreshAccountArtifacts()
    }

    // MARK: 账号常驻工作台工件（脱离会话独立存在、支持引用进对话与原地升级）

    func refreshAccountArtifacts(force: Bool = false) async {
        guard !Demo.isOn, let config, config.hasAccessCode else { return }
        if let existing = refreshArtifactsTask {
            await existing.value
            return
        }
        if !force && Date().timeIntervalSince(lastArtifactsRefreshAt) < 2.0 {
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.lastArtifactsRefreshAt = Date()
                self.refreshArtifactsTask = nil
            }
            do {
                let list = try await BackendAPI.listAccountArtifacts(config: config)
                self.accountArtifacts = list
                // 同步更新输入框中已引用的账号工件元数据
                self.referencedArtifacts = self.referencedArtifacts.compactMap { ref in
                    list.first(where: { $0.id == ref.id }) ?? ref
                }
            } catch {
                // 静默容错，保留现有列表
            }
        }
        refreshArtifactsTask = task
        await task.value
    }

    func fetchLatestAccountArtifact(_ id: String, config: APIConfig) async -> AccountArtifact? {
        guard !Demo.isOn, config.hasAccessCode else {
            return accountArtifacts.first(where: { $0.id == id })
        }
        do {
            let fresh = try await BackendAPI.getAccountArtifact(id: id, config: config)
            upsertLocalAccountArtifact(fresh)
            return fresh
        } catch {
            return accountArtifacts.first(where: { $0.id == id })
        }
    }

    @discardableResult
    func promoteArtifact(id: String, title: String? = nil, description: String? = nil, config: APIConfig) async -> AccountArtifact? {
        guard !promotingArtifacts.contains(id) else { return nil }
        self.config = config
        promotingArtifacts.insert(id)
        defer { promotingArtifacts.remove(id) }
        do {
            let promoted = try await BackendAPI.promoteArtifact(id: id, title: title, description: description, config: config)
            upsertLocalAccountArtifact(promoted)
            markLocalArtifactAsAccount(promoted)
            Haptics.success()
            save()
            return promoted
        } catch {
            return nil
        }
    }

    @discardableResult
    func unpromoteArtifact(id: String, config: APIConfig) async -> Bool {
        guard !promotingArtifacts.contains(id) else { return false }
        self.config = config
        promotingArtifacts.insert(id)
        defer { promotingArtifacts.remove(id) }
        do {
            try await BackendAPI.unpromoteArtifact(id: id, config: config)
            accountArtifacts.removeAll { $0.id == id }
            referencedArtifacts.removeAll { $0.id == id }
            markLocalArtifactAsConversation(id)
            Haptics.selection()
            save()
            return true
        } catch {
            return false
        }
    }

    func renameAccountArtifact(id: String, title: String, description: String? = nil, config: APIConfig) {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        self.config = config
        if let idx = accountArtifacts.firstIndex(where: { $0.id == id }) {
            accountArtifacts[idx].title = t
            if let d = description { accountArtifacts[idx].description = d }
        }
        Task {
            if let updated = try? await BackendAPI.updateAccountArtifact(id: id, title: t, description: description, config: config) {
                upsertLocalAccountArtifact(updated)
                markLocalArtifactAsAccount(updated)
            }
        }
    }

    func deleteAccountArtifact(id: String, config: APIConfig) {
        self.config = config
        accountArtifacts.removeAll { $0.id == id }
        referencedArtifacts.removeAll { $0.id == id }
        markLocalArtifactAsConversation(id)
        Task {
            try? await BackendAPI.deleteAccountArtifact(id: id, config: config)
        }
    }

    func attachReferencedArtifact(_ artifact: AccountArtifact) {
        if !referencedArtifacts.contains(where: { $0.id == artifact.id }) {
            referencedArtifacts.append(artifact)
        }
    }

    func removeReferencedArtifact(_ id: String) {
        referencedArtifacts.removeAll { $0.id == id }
    }

    func clearReferencedArtifacts() {
        referencedArtifacts.removeAll()
    }

    private func upsertLocalAccountArtifact(_ item: AccountArtifact) {
        if let idx = accountArtifacts.firstIndex(where: { $0.id == item.id }) {
            accountArtifacts[idx] = item
        } else {
            accountArtifacts.insert(item, at: 0)
        }
        accountArtifacts.sort { $0.updatedAt > $1.updatedAt }
    }

    private func markLocalArtifactAsAccount(_ promoted: AccountArtifact) {
        for ci in conversations.indices {
            for mi in conversations[ci].messages.indices {
                if let ai = conversations[ci].messages[mi].artifacts.firstIndex(where: { $0.id == promoted.id }) {
                    conversations[ci].messages[mi].artifacts[ai].scope = "account"
                    conversations[ci].messages[mi].artifacts[ai].title = promoted.title
                    conversations[ci].messages[mi].artifacts[ai].contentRev = promoted.contentRev
                }
                if let ki = conversations[ci].messages[mi].cards.firstIndex(where: { $0.id == promoted.id }) {
                    conversations[ci].messages[mi].cards[ki].scope = "account"
                    conversations[ci].messages[mi].cards[ki].title = promoted.title
                    conversations[ci].messages[mi].cards[ki].contentRev = promoted.contentRev
                }
            }
        }
    }

    private func markLocalArtifactAsConversation(_ id: String) {
        for ci in conversations.indices {
            for mi in conversations[ci].messages.indices {
                if let ai = conversations[ci].messages[mi].artifacts.firstIndex(where: { $0.id == id }) {
                    conversations[ci].messages[mi].artifacts[ai].scope = "conversation"
                }
                if let ki = conversations[ci].messages[mi].cards.firstIndex(where: { $0.id == id }) {
                    conversations[ci].messages[mi].cards[ki].scope = "conversation"
                }
            }
        }
    }

    // MARK: 对话操作

    func startNewConversation(inProject projectID: String? = nil) {
        currentID = nil
        activeProjectID = (projectID?.isEmpty == false) ? projectID : nil
    }

    func select(_ id: String) {
        currentID = id
        activeProjectID = nil
        if let c = current, !c.loaded || c.running {
            Task { await reload(id) }
        }
    }

    func refreshProjects(force: Bool = false) async {
        guard !Demo.isOn, let config, config.hasAccessCode else { return }
        do {
            let list = try await BackendAPI.listProjects(config: config)
            self.projects = list
        } catch {
            // 静默忽略非关键刷新失败
        }
    }

    func upsertLocalProject(_ item: ProjectItem) {
        if let idx = projects.firstIndex(where: { $0.id == item.id }) {
            projects[idx] = item
        } else {
            projects.insert(item, at: 0)
        }
    }

    func removeLocalProject(_ projectID: String) {
        projects.removeAll { $0.id == projectID }
        if activeProjectID == projectID { activeProjectID = nil }
        for i in conversations.indices where conversations[i].projectID == projectID {
            conversations[i].projectID = nil
        }
        save()
    }

    func moveConversation(_ convID: String, toProject projectID: String?, config: APIConfig) {
        let clean = (projectID?.isEmpty == false) ? projectID : nil
        guard let i = index(of: convID) else { return }
        conversations[i].projectID = clean
        save()
        guard !Demo.isOn, config.hasAccessCode else { return }
        Task {
            do {
                try await BackendAPI.setProject(convID, projectID: clean, config: config)
                await refreshProjects(force: true)
            } catch {
                self.syncError = error.localizedDescription
            }
        }
    }

    func delete(_ id: String) {
        for m in conversations.first(where: { $0.id == id })?.messages ?? [] {
            if let r = m.runID { pollers[r]?.task.cancel(); pollers[r] = nil }
        }
        conversations.removeAll { $0.id == id }
        if currentID == id { currentID = nil }
        save()
        guard !Demo.isOn, !pending.contains(id) else { return }
        deletingIDs.insert(id)
        persistDeletingIDs()
        Task { await flushPendingDeletes() }
    }

    private func persistDeletingIDs() {
        if deletingIDs.isEmpty {
            UserDefaults.standard.removeObject(forKey: pendingDeletesKey)
        } else {
            UserDefaults.standard.set(Array(deletingIDs), forKey: pendingDeletesKey)
        }
    }

    /// 持久化墓碑 + 后台保活队列：确保用户删完立刻锁屏/重启手机也不会丢 DELETE 请求。
    func flushPendingDeletes() async {
        guard !Demo.isOn, let config, config.hasAccessCode, !deletingIDs.isEmpty else { return }
        if let existing = flushDeletesTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let bgID = UIApplication.shared.beginBackgroundTask(withName: "XuyuFlushDeletes") {}
            defer {
                self.flushDeletesTask = nil
                if bgID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgID)
                }
            }
            let targets = Array(self.deletingIDs)
            for id in targets {
                do {
                    try await BackendAPI.delete(id, config: config)
                    self.deletingIDs.remove(id)
                    self.persistDeletingIDs()
                } catch APIError.http(404, _) {
                    self.deletingIDs.remove(id)
                    self.persistDeletingIDs()
                } catch {
                    // 网络异常时保留墓碑，下次联网/回前台自动重试
                }
            }
        }
        flushDeletesTask = task
        await task.value
    }

    func rename(_ id: String, to title: String) {
        guard let i = index(of: id) else { return }
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[i].title = t.isEmpty ? Conversation.defaultTitle : t
        save()
        guard !Demo.isOn, let config else { return }
        let newTitle = conversations[i].title
        Task { try? await BackendAPI.rename(id, to: newTitle, config: config) }
    }

    func togglePin(_ id: String) {
        guard let i = index(of: id) else { return }
        let next = !conversations[i].pinned
        conversations[i].pinned = next
        Haptics.selection()
        save()
        guard !Demo.isOn, let config else { return }
        Task { try? await BackendAPI.setPinned(id, pinned: next, config: config) }
    }

    // MARK: 双向同步 Artifact 状态与提问提交

    private func patchLocalArtifact(id artifactID: String, state: [String: JSONValue]?, status: String?, rev: Int? = nil) {
        if let idx = accountArtifacts.firstIndex(where: { $0.id == artifactID }) {
            if let state {
                accountArtifacts[idx].state = state
                accountArtifacts[idx].file?.state = state
                accountArtifacts[idx].card?.state = state
            }
            if let status {
                accountArtifacts[idx].status = status
                accountArtifacts[idx].file?.status = status
                accountArtifacts[idx].card?.status = status
            }
            if let rev {
                accountArtifacts[idx].stateRev = rev
                accountArtifacts[idx].file?.stateRev = rev
                accountArtifacts[idx].card?.stateRev = rev
            }
            accountArtifacts[idx].updatedAt = Date()
        }
        for ci in conversations.indices {
            for mi in conversations[ci].messages.indices {
                if let ai = conversations[ci].messages[mi].artifacts.firstIndex(where: { $0.id == artifactID }) {
                    if let state { conversations[ci].messages[mi].artifacts[ai].state = state }
                    if let status { conversations[ci].messages[mi].artifacts[ai].status = status }
                    if let rev { conversations[ci].messages[mi].artifacts[ai].stateRev = rev }
                }
                if let ki = conversations[ci].messages[mi].cards.firstIndex(where: { $0.id == artifactID }) {
                    if let state { conversations[ci].messages[mi].cards[ki].state = state }
                    if let status { conversations[ci].messages[mi].cards[ki].status = status }
                    if let rev { conversations[ci].messages[mi].cards[ki].stateRev = rev }
                }
            }
        }
    }

    /// 乐观更新本地状态并防抖 350ms 同步给服务器（下次发消息时智能体自动感知）
    func syncArtifactState(artifactID: String, state: [String: JSONValue], config: APIConfig) {
        patchLocalArtifact(id: artifactID, state: state, status: nil)
        syncedArtifacts.remove(artifactID)
        save()
        guard !Demo.isOn, config.hasAccessCode else {
            syncedArtifacts.insert(artifactID)
            return
        }
        artifactSyncTasks[artifactID]?.cancel()
        artifactSyncTasks[artifactID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self else { return }
            do {
                let rev = try await BackendAPI.syncArtifactState(artifactID: artifactID, state: state, config: config)
                self.patchLocalArtifact(id: artifactID, state: state, status: nil, rev: rev)
                self.syncedArtifacts.insert(artifactID)
                self.save()
            } catch {
                // 静默容错，下次编辑继续同步
            }
        }
    }

    /// 提交提问表单或交互式 HTML，静默同步状态并无缝唤醒智能体续跑（不插伪造的用户气泡；兼容脱离会话的账号工件）
    func submitArtifact(artifactID: String, title: String, state: [String: JSONValue], summary: String, config: APIConfig) {
        guard !submittingArtifacts.contains(artifactID) else { return }
        self.config = config
        artifactSyncTasks[artifactID]?.cancel()
        submittingArtifacts.insert(artifactID)
        patchLocalArtifact(id: artifactID, state: state, status: "submitted")

        let existingConvID: String?
        if let cid = currentID, index(of: cid) != nil {
            existingConvID = cid
        } else {
            existingConvID = nil
        }

        let replyClientID = "local-" + UUID().uuidString
        let queued = isBusy
        let replyTemp = ChatMessage(
            id: replyClientID,
            clientID: replyClientID,
            role: .assistant,
            content: "",
            status: queued ? "queued" : "running",
            model: config.model,
            progress: RunProgress(label: queued ? "排队中…" : "正在继续处理…", stepCount: 0, elapsedMs: 0)
        )
        if let cid = existingConvID, let i = index(of: cid) {
            conversations[i].messages.append(replyTemp)
            conversations[i].updatedAt = Date()
            conversations[i].running = true
            sendPulse &+= 1
        }

        if Demo.isOn {
            submittingArtifacts.remove(artifactID)
            if let cid = existingConvID {
                runDemo(replyID: replyTemp.id, in: cid)
            }
            return
        }

        if let cid = existingConvID {
            sendingConvIDs.insert(cid)
        }

        Task {
            defer {
                submittingArtifacts.remove(artifactID)
                if let cid = existingConvID {
                    sendingConvIDs.remove(cid)
                }
            }
            do {
                let r = try await BackendAPI.submitArtifact(
                    artifactID: artifactID,
                    state: state,
                    summary: summary.isEmpty ? nil : summary,
                    conversationID: existingConvID,
                    config: config
                )
                let targetConvID = r.conversation.id
                if let ci = index(of: targetConvID) {
                    var msgs = conversations[ci].messages
                    var serverReply = r.assistant
                    serverReply.clientID = replyClientID
                    if let b = msgs.firstIndex(where: { $0.id == replyTemp.id }) {
                        msgs[b] = serverReply
                    } else {
                        msgs.append(serverReply)
                    }
                    conversations[ci].messages = msgs
                    conversations[ci].model = r.conversation.model
                    conversations[ci].updatedAt = Date()
                    conversations[ci].running = true
                } else {
                    var newConv = r.conversation
                    newConv.loaded = true
                    var serverReply = r.assistant
                    serverReply.clientID = replyClientID
                    newConv.messages = [serverReply]
                    newConv.running = true
                    conversations.insert(newConv, at: 0)
                }
                currentID = targetConvID
                if let run = r.assistant.runID {
                    attach(run: run, message: r.assistant.id, in: targetConvID)
                }
                sendPulse &+= 1
                save()
            } catch {
                patchLocalArtifact(id: artifactID, state: state, status: "open")
                if let cid = existingConvID {
                    fail(replyTemp.id, in: cid, error.localizedDescription)
                }
            }
        }
    }

    // MARK: 发送与停止

    func send(_ text: String, attachments: [FileAttachment] = [], config: APIConfig) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        self.config = config
        let refArtifactIDs = referencedArtifacts.map(\.id)
        if !refArtifactIDs.isEmpty {
            referencedArtifacts.removeAll()
        }

        let convID: String
        let sendProjectID: String?
        if let id = currentID, index(of: id) != nil {
            convID = id
            sendProjectID = current?.projectID
        } else {
            var conv = Conversation(id: UUID().uuidString.lowercased())
            conv.projectID = activeProjectID
            sendProjectID = activeProjectID
            if !trimmed.isEmpty {
                conv.title = String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(24))
            } else if let first = attachments.first {
                conv.title = String("文件：\(first.name)".prefix(24))
            }
            conv.loaded = true
            conversations.append(conv)
            pending.insert(conv.id)
            convID = conv.id
            currentID = conv.id
            activeProjectID = nil
        }
        guard let i = index(of: convID) else { return }

        let userClientID = "local-" + UUID().uuidString
        let replyClientID = "local-" + UUID().uuidString
        let queued = isBusy
        let userTemp = ChatMessage(
            id: userClientID,
            clientID: userClientID,
            role: .user,
            content: trimmed,
            attachments: attachments
        )
        let replyTemp = ChatMessage(
            id: replyClientID,
            clientID: replyClientID,
            role: .assistant,
            content: "",
            status: queued ? "queued" : "running",
            model: config.model,
            progress: RunProgress(label: queued ? "排队中…" : "正在发送…", stepCount: 0, elapsedMs: 0)
        )
        conversations[i].messages.append(userTemp)
        conversations[i].messages.append(replyTemp)
        conversations[i].updatedAt = Date()
        conversations[i].running = true
        conversations[i].preview = trimmed.isEmpty
            ? "[文件] \(attachments.first?.name ?? "")"
            : String(trimmed.prefix(120)).replacingOccurrences(of: "\n", with: " ")
        lastSentUserClientID = userClientID
        sendPulse &+= 1

        if Demo.isOn {
            runDemo(replyID: replyTemp.id, in: convID)
            return
        }
        guard config.isComplete else {
            fail(replyTemp.id, in: convID, APIError.notConfigured.localizedDescription)
            return
        }
        sendingConvIDs.insert(convID)
        Task {
            defer { sendingConvIDs.remove(convID) }
            do {
                let r = try await BackendAPI.send(
                    trimmed,
                    attachments: attachments.map(\.id),
                    referencedArtifactIDs: refArtifactIDs,
                    conversationID: convID,
                    projectID: sendProjectID,
                    config: config
                )
                pending.remove(convID)
                guard let i = index(of: convID) else {
                    try? await BackendAPI.delete(convID, config: config)
                    return
                }
                var msgs = conversations[i].messages
                var serverUser = r.user
                serverUser.clientID = userClientID
                var serverReply = r.assistant
                serverReply.clientID = replyClientID
                if let a = msgs.firstIndex(where: { $0.id == userTemp.id }) { msgs[a] = serverUser }
                if let b = msgs.firstIndex(where: { $0.id == replyTemp.id }) { msgs[b] = serverReply }
                conversations[i].messages = msgs
                let localTitle = conversations[i].title
                conversations[i].title = r.conversation.title.isEmpty ? localTitle : r.conversation.title
                conversations[i].model = r.conversation.model
                if let run = r.assistant.runID {
                    attach(run: run, message: r.assistant.id, in: convID)
                }
                save()
            } catch {
                fail(replyTemp.id, in: convID, error.localizedDescription)
            }
        }
    }

    /// 重新生成某条 AI 回复：沿用其上一条用户消息的文本与附件再发一轮
    func retry(assistantMessageID: String, config: APIConfig) {
        guard !isBusy, let conv = current,
              let idx = conv.messages.firstIndex(where: { $0.id == assistantMessageID }) else { return }
        guard let userMsg = conv.messages[..<idx].last(where: { $0.role == .user }) else { return }
        Haptics.send()
        send(userMsg.content, attachments: userMsg.attachments, config: config)
    }

    /// 从任意历史用户消息原地编辑并重跑：截断该条及后续回复，清理后端引擎上下文并重新生成
    func editAndResend(messageID: String, newText: String, config: APIConfig) {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let convID = currentID,
              let i = index(of: convID),
              let targetIdx = conversations[i].messages.firstIndex(where: { $0.id == messageID && $0.role == .user }) else { return }

        self.config = config
        let preservedAtts = conversations[i].messages[targetIdx].attachments
        // 取消当前对话已有轮询
        for (rid, p) in pollers where conversations[i].messages.contains(where: { $0.runID == rid }) {
            p.task.cancel()
            pollers.removeValue(forKey: rid)
        }

        let userClientID = "local-" + UUID().uuidString
        let replyClientID = "local-" + UUID().uuidString
        let userTemp = ChatMessage(
            id: userClientID,
            clientID: userClientID,
            role: .user,
            content: trimmed,
            attachments: preservedAtts
        )
        let replyTemp = ChatMessage(
            id: replyClientID,
            clientID: replyClientID,
            role: .assistant,
            content: "",
            status: "running",
            model: config.model,
            progress: RunProgress(label: "正在重新生成…", stepCount: 0, elapsedMs: 0)
        )

        var prefix = Array(conversations[i].messages[..<targetIdx])
        prefix.append(userTemp)
        prefix.append(replyTemp)
        conversations[i].messages = prefix
        conversations[i].updatedAt = Date()
        conversations[i].running = true
        conversations[i].preview = String(trimmed.prefix(120)).replacingOccurrences(of: "\n", with: " ")
        lastSentUserClientID = userClientID
        sendPulse &+= 1

        if Demo.isOn {
            runDemo(replyID: replyTemp.id, in: convID)
            return
        }
        guard config.isComplete else {
            fail(replyTemp.id, in: convID, APIError.notConfigured.localizedDescription)
            return
        }

        sendingConvIDs.insert(convID)
        Task {
            defer { sendingConvIDs.remove(convID) }
            do {
                let r = try await BackendAPI.editAndResend(
                    conversationID: convID,
                    messageID: messageID,
                    text: trimmed,
                    config: config
                )
                guard let idx = index(of: convID) else { return }
                var msgs = conversations[idx].messages
                var serverUser = r.user
                serverUser.clientID = userClientID
                var serverReply = r.assistant
                serverReply.clientID = replyClientID
                if let a = msgs.firstIndex(where: { $0.id == userTemp.id }) { msgs[a] = serverUser }
                if let b = msgs.firstIndex(where: { $0.id == replyTemp.id }) { msgs[b] = serverReply }
                conversations[idx].messages = msgs
                if !r.conversation.title.isEmpty {
                    conversations[idx].title = r.conversation.title
                }
                conversations[idx].model = r.conversation.model
                if let run = r.assistant.runID {
                    attach(run: run, message: r.assistant.id, in: convID)
                }
                save()
            } catch {
                fail(replyTemp.id, in: convID, error.localizedDescription)
            }
        }
    }

    func stop() {
        guard let c = current else { return }
        Haptics.tap()
        for m in c.messages where m.role == .assistant && m.isActive {
            if Demo.isOn {
                demoTask?.cancel()
                applyFinished(messageID: m.id, in: c.id, status: "stopped", serverMsg: nil, error: nil)
                continue
            }
            guard let run = m.runID, let config else { continue }
            stopping.insert(m.id)
            Task { try? await BackendAPI.stop(runID: run, config: config) }
        }
    }

    /// 撤回尚未开始的排队消息，并回调原文供输入框回填
    func recallQueued(
        assistantMessageID: String,
        config: APIConfig,
        onRestoreText: @escaping @MainActor (String) -> Void
    ) {
        guard let convID = currentID,
              let ci = index(of: convID),
              let msgIdx = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID && $0.status == "queued" }),
              let runID = conversations[ci].messages[msgIdx].runID else { return }

        if Demo.isOn {
            var restored = ""
            var removeIDs: Set<String> = [assistantMessageID]
            if msgIdx > 0 && conversations[ci].messages[msgIdx - 1].role == .user {
                restored = conversations[ci].messages[msgIdx - 1].content
                removeIDs.insert(conversations[ci].messages[msgIdx - 1].id)
            }
            conversations[ci].messages.removeAll { removeIDs.contains($0.id) }
            conversations[ci].running = conversations[ci].messages.contains { $0.role == .assistant && $0.isActive }
            if !restored.isEmpty { onRestoreText(restored) }
            return
        }

        Haptics.tap()
        Task {
            do {
                let res = try await BackendAPI.recallQueuedRun(runID: runID, config: config)
                pollers[runID]?.task.cancel()
                pollers.removeValue(forKey: runID)
                if let idx = index(of: convID) {
                    var removeIDs: Set<String> = [assistantMessageID]
                    if let aid = res.asstMsgID { removeIDs.insert(aid) }
                    if let uid = res.userMsgID { removeIDs.insert(uid) }
                    conversations[idx].messages.removeAll { removeIDs.contains($0.id) }
                    conversations[idx].running = conversations[idx].messages.contains { $0.role == .assistant && $0.isActive }
                    save()
                }
                let restored = (res.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !restored.isEmpty {
                    onRestoreText(restored)
                }
            } catch {
                self.syncError = error.localizedDescription
                await reload(convID)
            }
        }
    }

    /// 直接发送排队消息：优先原生中途注入当前运行任务，不支持时置顶队首不打断当前
    func sendQueuedNow(assistantMessageID: String, config: APIConfig) {
        guard let convID = currentID,
              let ci = index(of: convID),
              let msgIdx = conversations[ci].messages.firstIndex(where: { $0.id == assistantMessageID && $0.status == "queued" }),
              let runID = conversations[ci].messages[msgIdx].runID else { return }

        if Demo.isOn { return }
        Haptics.selection()
        conversations[ci].messages[msgIdx].progress = RunProgress(label: "正在加入当前步骤…", stepCount: 0, elapsedMs: 0)

        Task {
            do {
                let res = try await BackendAPI.sendQueuedRunNow(runID: runID, config: config)
                guard let idx = index(of: convID) else { return }
                if res.mode == "steered" {
                    pollers[runID]?.task.cancel()
                    pollers.removeValue(forKey: runID)
                    var msgs = conversations[idx].messages
                    let removedAsst = res.removedAsstMsgID ?? assistantMessageID
                    msgs.removeAll { $0.id == removedAsst }
                    if let movedUID = res.movedUserMsgID,
                       let uIdx = msgs.firstIndex(where: { $0.id == movedUID }),
                       let targetRunID = res.targetRunID,
                       let aIdx = msgs.firstIndex(where: { $0.runID == targetRunID }) {
                        let moved = msgs.remove(at: uIdx)
                        let insertAt = min(uIdx < aIdx ? aIdx - 1 : aIdx, msgs.count)
                        msgs.insert(moved, at: max(0, insertAt))
                    }
                    conversations[idx].messages = msgs
                    conversations[idx].running = msgs.contains { $0.role == .assistant && $0.isActive }
                    save()
                } else if res.mode == "prioritized" {
                    if let mIdx = conversations[idx].messages.firstIndex(where: { $0.id == assistantMessageID }) {
                        conversations[idx].messages[mIdx].progress = RunProgress(label: "已置顶，当前完成后立即执行…", stepCount: 0, elapsedMs: 0)
                    }
                    attach(run: runID, message: assistantMessageID, in: convID)
                } else {
                    await reload(convID)
                }
            } catch {
                self.syncError = error.localizedDescription
                await reload(convID)
            }
        }
    }

    private func fail(_ messageID: String, in convID: String, _ text: String) {
        applyFinished(messageID: messageID, in: convID, status: "error", serverMsg: nil, error: text)
    }

    // MARK: 演示模式（模拟实时交错 trace：思考 -> 工具调用 -> 思考 -> 整包交付）

    private func runDemo(replyID: String, in convID: String) {
        demoTask = Task { [weak self] in
            let snapshots = Demo.liveSnapshots()
            for (label, stepCount, ms, trace) in snapshots {
                guard !Task.isCancelled else { return }
                self?.applyLiveSnapshot(
                    messageID: replyID,
                    in: convID,
                    status: "running",
                    progress: RunProgress(label: label, stepCount: stepCount, elapsedMs: ms),
                    trace: trace,
                    artifacts: [],
                    cards: []
                )
                try? await Task.sleep(nanoseconds: 1_100_000_000)
            }
            guard !Task.isCancelled else { return }
            let finalMsg = Demo.finalReply(id: replyID)
            self?.applyFinished(messageID: replyID, in: convID, status: "done", serverMsg: finalMsg, error: nil)
            await self?.afterFinish(convID)
        }
    }

    // MARK: 存取

    private func index(of id: String) -> Int? {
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

    private func save() {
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
