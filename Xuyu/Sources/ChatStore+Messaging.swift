import Foundation
import SwiftUI

// MARK: - 消息发送、重试、编辑重发、排队控制与演示模式

extension ChatStore {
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

    /// 实时语音通话专用发送：启用 voice_mode，创建/追加对话并返回后端 runID 供 voice-stream 订阅。
    func sendForVoice(_ text: String, config: APIConfig) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw APIError.empty }
        guard config.isComplete else { throw APIError.notConfigured }
        self.config = config

        let convID: String
        let sendProjectID: String?
        if let id = currentID, index(of: id) != nil {
            convID = id
            sendProjectID = current?.projectID
        } else {
            var conv = Conversation(id: UUID().uuidString.lowercased())
            conv.projectID = activeProjectID
            sendProjectID = activeProjectID
            conv.title = String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(24))
            conv.loaded = true
            conversations.append(conv)
            pending.insert(conv.id)
            convID = conv.id
            currentID = conv.id
            activeProjectID = nil
        }
        guard let i = index(of: convID) else { throw APIError.server("无法创建对话。") }

        let userClientID = "local-" + UUID().uuidString
        let replyClientID = "local-" + UUID().uuidString
        let userTemp = ChatMessage(
            id: userClientID,
            clientID: userClientID,
            role: .user,
            content: trimmed
        )
        let replyTemp = ChatMessage(
            id: replyClientID,
            clientID: replyClientID,
            role: .assistant,
            content: "",
            status: "running",
            model: config.model,
            progress: RunProgress(label: "正在思考…", stepCount: 0, elapsedMs: 0)
        )
        conversations[i].messages.append(userTemp)
        conversations[i].messages.append(replyTemp)
        conversations[i].updatedAt = Date()
        conversations[i].running = true
        conversations[i].preview = String(trimmed.prefix(120)).replacingOccurrences(of: "\n", with: " ")
        lastSentUserClientID = userClientID
        sendPulse &+= 1
        sendingConvIDs.insert(convID)
        defer { sendingConvIDs.remove(convID) }

        do {
            let r = try await BackendAPI.send(
                trimmed,
                attachments: [],
                referencedArtifactIDs: [],
                conversationID: convID,
                projectID: sendProjectID,
                voiceMode: true,
                config: config
            )
            pending.remove(convID)
            guard let idx = index(of: convID) else { throw APIError.server("对话已关闭。") }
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
            guard let runID = r.assistant.runID, !runID.isEmpty else {
                throw APIError.server("后端未返回任务 ID。")
            }
            attach(run: runID, message: r.assistant.id, in: convID)
            save()
            return runID
        } catch {
            fail(replyTemp.id, in: convID, error.localizedDescription)
            throw error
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

    func fail(_ messageID: String, in convID: String, _ text: String) {
        applyFinished(messageID: messageID, in: convID, status: "error", serverMsg: nil, error: text)
    }

    // MARK: 演示模式（模拟实时交错 trace：思考 -> 工具调用 -> 思考 -> 整包交付）

    func runDemo(replyID: String, in convID: String) {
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

}
