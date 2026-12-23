import Foundation
import SwiftUI

// MARK: - 账号常驻工件、项目、对话管理与双向状态同步

extension ChatStore {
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

}
