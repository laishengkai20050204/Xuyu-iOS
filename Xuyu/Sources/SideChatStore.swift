import Foundation
import Observation
import SwiftUI

// MARK: - 右侧抽屉模式（临时对话 | 本对话目录）

enum RightPanelTab: String, CaseIterable, Equatable {
    case chat
    case outline
    case files
    case subagents

    var title: String {
        switch self {
        case .chat: return "临时"
        case .outline: return "目录"
        case .files: return "文件"
        case .subagents: return "子代理"
        }
    }

    var icon: String {
        switch self {
        case .chat: return "bubble.left.and.text.bubble.right"
        case .outline: return "list.bullet"
        case .files: return "folder"
        case .subagents: return "person.2"
        }
    }
}

// MARK: - 临时智能体对话状态（与主对话共享智能体引擎 + 非流式 ETag 304 轮询，短生命周期不进历史列表）

struct SideChatSession: Equatable {
    var ephemeralConvID: String = SideChatSession.newEphemeralID()
    var messages: [ChatMessage] = []
    var draft: String = ""
    var quotedText: String? = nil
    var hasUnread: Bool = false
    var stopping: Set<String> = []

    var activeReply: ChatMessage? {
        messages.last { $0.role == .assistant && $0.isActive }
    }

    var isBusy: Bool {
        activeReply != nil
    }

    static func newEphemeralID() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return "side_" + String(hex.prefix(14))
    }
}

@MainActor
@Observable
final class SideChatStore {
    private var sessions: [String: SideChatSession] = [:]
    private(set) var updatePulse: Int = 0
    @ObservationIgnored private var activeViewedKey: String? = nil
    @ObservationIgnored private var pollers: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    func ephemeralConvID(for key: String) -> String {
        if let existing = sessions[key]?.ephemeralConvID {
            return existing
        }
        let s = SideChatSession()
        sessions[key] = s
        return s.ephemeralConvID
    }

    func messages(for key: String) -> [ChatMessage] {
        sessions[key]?.messages ?? []
    }

    func isBusy(for key: String) -> Bool {
        sessions[key]?.isBusy ?? false
    }

    func isStopping(_ messageID: String, for key: String) -> Bool {
        sessions[key]?.stopping.contains(messageID) ?? false
    }

    func hasActivity(for key: String) -> Bool {
        sessions[key]?.hasUnread ?? false
    }

    func setRightDrawerOpen(_ isOpen: Bool, activeKey: String) {
        activeViewedKey = isOpen ? activeKey : nil
        if isOpen, var s = sessions[activeKey], s.hasUnread {
            s.hasUnread = false
            sessions[activeKey] = s
        }
    }

    func draftBinding(for key: String) -> Binding<String> {
        Binding(
            get: { self.sessions[key]?.draft ?? "" },
            set: { newValue in
                var s = self.sessions[key] ?? SideChatSession()
                s.draft = newValue
                self.sessions[key] = s
            }
        )
    }

    func quoteBinding(for key: String) -> Binding<String?> {
        Binding(
            get: { self.sessions[key]?.quotedText },
            set: { newValue in
                var s = self.sessions[key] ?? SideChatSession()
                let cleaned = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                s.quotedText = (cleaned?.isEmpty == false) ? cleaned : nil
                self.sessions[key] = s
            }
        )
    }

    func setQuote(_ text: String, for key: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        var s = sessions[key] ?? SideChatSession()
        s.quotedText = cleaned
        sessions[key] = s
    }

    func setDraft(_ text: String, for key: String) {
        var s = sessions[key] ?? SideChatSession()
        s.draft = text
        sessions[key] = s
    }

    func send(
        for key: String,
        attachments: [FileAttachment] = [],
        parentConversationID: String?,
        config: APIConfig
    ) {
        var s = sessions[key] ?? SideChatSession()
        guard !s.isBusy else { return }

        let rawDraft = s.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawQuote = (s.quotedText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawDraft.isEmpty || !rawQuote.isEmpty || !attachments.isEmpty else { return }

        let userText: String
        if !rawQuote.isEmpty {
            let quotedBlock = rawQuote
                .components(separatedBy: .newlines)
                .map { "> \($0)" }
                .joined(separator: "\n")
            userText = rawDraft.isEmpty ? quotedBlock : "\(quotedBlock)\n\n\(rawDraft)"
        } else {
            userText = rawDraft
        }

        let userTempID = "side-u-" + UUID().uuidString
        let asstTempID = "side-a-" + UUID().uuidString
        let ephConvID = s.ephemeralConvID
        let attIDs = attachments.map(\.id)

        let localUser = ChatMessage(
            id: userTempID,
            clientID: userTempID,
            role: .user,
            content: userText,
            status: "done",
            model: config.model,
            attachments: attachments
        )
        let localAsst = ChatMessage(
            id: asstTempID,
            clientID: asstTempID,
            role: .assistant,
            content: "",
            status: "running",
            model: config.model,
            progress: RunProgress(label: "正在启动…", stepCount: 0, elapsedMs: 0)
        )

        s.draft = ""
        s.quotedText = nil
        s.hasUnread = false
        s.messages.append(localUser)
        s.messages.append(localAsst)
        sessions[key] = s
        updatePulse &+= 1

        Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await BackendAPI.send(
                    userText,
                    attachments: attIDs,
                    referencedArtifactIDs: [],
                    conversationID: ephConvID,
                    ephemeral: true,
                    parentConversationID: parentConversationID,
                    config: config
                )
                guard var cur = self.sessions[key], cur.ephemeralConvID == ephConvID else { return }
                var srvUser = res.user
                srvUser.clientID = userTempID
                var srvAsst = res.assistant
                srvAsst.clientID = asstTempID
                if let ui = cur.messages.firstIndex(where: { $0.clientID == userTempID }) {
                    cur.messages[ui] = srvUser
                }
                if let ai = cur.messages.firstIndex(where: { $0.clientID == asstTempID }) {
                    cur.messages[ai] = srvAsst
                }
                self.sessions[key] = cur
                if let runID = srvAsst.runID, srvAsst.isActive {
                    self.startPolling(
                        key: key,
                        ephemeralConvID: ephConvID,
                        runID: runID,
                        asstClientID: asstTempID,
                        config: config
                    )
                }
            } catch {
                guard var cur = self.sessions[key], cur.ephemeralConvID == ephConvID else { return }
                if let ai = cur.messages.firstIndex(where: { $0.clientID == asstTempID }) {
                    cur.messages[ai].status = "error"
                    cur.messages[ai].errorText = error.localizedDescription
                }
                if self.activeViewedKey != key {
                    cur.hasUnread = true
                }
                self.sessions[key] = cur
                self.updatePulse &+= 1
            }
        }
    }

    func stop(for key: String, config: APIConfig) {
        guard var s = sessions[key], let active = s.activeReply, let runID = active.runID else { return }
        s.stopping.insert(active.id)
        sessions[key] = s
        Task {
            try? await BackendAPI.stop(runID: runID, config: config)
        }
    }

    func clear(for key: String, config: APIConfig?) {
        pollers[key]?.task.cancel()
        pollers.removeValue(forKey: key)
        let old = sessions.removeValue(forKey: key)
        if let ephID = old?.ephemeralConvID, let config, config.hasAccessCode, !(old?.messages.isEmpty ?? true) {
            Task {
                try? await BackendAPI.delete(ephID, config: config)
            }
        }
    }

    func clearAll(config: APIConfig?) {
        for p in pollers.values { p.task.cancel() }
        pollers.removeAll()
        let olds = Array(sessions.values)
        sessions.removeAll()
        if let config, config.hasAccessCode {
            for s in olds where !s.messages.isEmpty {
                let ephID = s.ephemeralConvID
                Task {
                    try? await BackendAPI.delete(ephID, config: config)
                }
            }
        }
    }

    // MARK: - 与主对话一致的轻量 ETag 304 快照轮询

    private func startPolling(
        key: String,
        ephemeralConvID: String,
        runID: String,
        asstClientID: String,
        config: APIConfig
    ) {
        pollers[key]?.task.cancel()
        let token = UUID()
        let task = Task { [weak self] in
            var etag: String? = nil
            var failures = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let result = try await BackendAPI.pollRun(runID: runID, etag: etag, config: config)
                    failures = 0
                    guard var cur = self.sessions[key], cur.ephemeralConvID == ephemeralConvID else { return }
                    switch result {
                    case .notModified:
                        break
                    case .active(let status, let progress, let trace, let artifacts, let cards, let nextEtag):
                        etag = nextEtag ?? etag
                        if let idx = cur.messages.firstIndex(where: { $0.clientID == asstClientID }) {
                            var m = cur.messages[idx]
                            let traceChanged = m.trace.count != trace.count || m.artifacts.count != artifacts.count || m.cards.count != cards.count
                            m.status = status
                            m.progress = progress
                            m.trace = trace
                            m.artifacts = artifacts
                            m.cards = cards
                            cur.messages[idx] = m
                            self.sessions[key] = cur
                            if traceChanged {
                                self.updatePulse &+= 1
                            }
                        }
                    case .finished(let status, let finalMsg, let error, _):
                        if let idx = cur.messages.firstIndex(where: { $0.clientID == asstClientID }) {
                            let oldID = cur.messages[idx].id
                            if var m = finalMsg {
                                m.clientID = asstClientID
                                cur.messages[idx] = m
                            } else {
                                cur.messages[idx].status = status
                                cur.messages[idx].errorText = error
                            }
                            cur.stopping.remove(oldID)
                            if let newID = finalMsg?.id { cur.stopping.remove(newID) }
                        }
                        if self.activeViewedKey != key {
                            cur.hasUnread = true
                        }
                        self.sessions[key] = cur
                        self.updatePulse &+= 1
                        if self.pollers[key]?.token == token {
                            self.pollers.removeValue(forKey: key)
                        }
                        return
                    }
                } catch is CancellationError {
                    return
                } catch {
                    failures += 1
                    if failures >= 16 {
                        if var cur = self.sessions[key], cur.ephemeralConvID == ephemeralConvID,
                           let idx = cur.messages.firstIndex(where: { $0.clientID == asstClientID }) {
                            cur.messages[idx].status = "error"
                            cur.messages[idx].errorText = error.localizedDescription
                            if self.activeViewedKey != key {
                                cur.hasUnread = true
                            }
                            self.sessions[key] = cur
                            self.updatePulse &+= 1
                        }
                        if self.pollers[key]?.token == token {
                            self.pollers.removeValue(forKey: key)
                        }
                        return
                    }
                }
                let delayMs: UInt64 = failures == 0 ? 500 : min(UInt64(failures) * 1000, 4000)
                try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            }
        }
        pollers[key] = (token, task)
    }
}
