import SwiftUI

struct ScheduleSettingsView: View {
    @Environment(SettingsStore.self) private var settings

    @State private var items: [ScheduledTaskItem] = []
    @State private var loading = false
    @State private var openRowID: String?
    @State private var editingItem: ScheduledTaskItem?
    @State private var selectedTemplate: ScheduleTemplate?
    @State private var runsTarget: ScheduledTaskItem?
    @State private var showCreate = false
    @State private var notice: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                templateStrip

                if loading && items.isEmpty {
                    ProgressView()
                        .tint(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 56)
                } else if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock.badge.checkmark")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(Theme.tertiaryInk)
                        Text("还没有定时任务")
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                        Button {
                            Haptics.tap()
                            showCreate = true
                        } label: {
                            Label("新建定时任务", systemImage: "plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.onAccent)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(Theme.accent, in: Capsule())
                        }
                        .buttonStyle(PressableStyle(scale: 0.96))
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 64)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(items) { item in
                            SwipeActionRow(
                                rowID: item.id,
                                openID: $openRowID,
                                cornerRadius: 16,
                                actionWidth: 56,
                                actions: [
                                    SwipeRowAction(
                                        id: "edit-\(item.id)",
                                        title: "编辑",
                                        icon: "pencil",
                                        tint: Theme.accent
                                    ) {
                                        editingItem = item
                                    },
                                    SwipeRowAction(
                                        id: "del-\(item.id)",
                                        title: "删除",
                                        icon: "trash",
                                        tint: Theme.destructive,
                                        role: .destructive
                                    ) {
                                        deleteItem(item)
                                    },
                                ]
                            ) {
                                scheduleCard(item)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle("定时任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.tap()
                    showCreate = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                }
                .accessibilityLabel("新建定时任务")
            }
        }
        .refreshable { await reload() }
        .task { await reload() }
        .sheet(isPresented: $showCreate) {
            ScheduleEditorSheet(existing: nil, template: nil) { saved in
                if let idx = items.firstIndex(where: { $0.id == saved.id }) {
                    items[idx] = saved
                } else {
                    items.insert(saved, at: 0)
                }
            }
            .environment(settings)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(item: $selectedTemplate) { tpl in
            ScheduleEditorSheet(existing: nil, template: tpl) { saved in
                items.insert(saved, at: 0)
            }
            .environment(settings)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(item: $editingItem) { target in
            ScheduleEditorSheet(existing: target, template: nil) { saved in
                if let idx = items.firstIndex(where: { $0.id == saved.id }) {
                    items[idx] = saved
                }
            }
            .environment(settings)
            .tint(Theme.accent)
            .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .sheet(item: $runsTarget) { target in
            ScheduleRunsSheet(schedule: target)
                .environment(settings)
                .tint(Theme.accent)
                .preferredColorScheme(settings.appearanceMode.colorScheme)
        }
        .alert("提示", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func scheduleCard(_ item: ScheduledTaskItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(item.scheduleSummary)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.accent)
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(
                    get: { item.enabled },
                    set: { newVal in toggleEnabled(item, enabled: newVal) }
                ))
                .labelsHidden()
                .tint(Theme.accent)
            }

            Text(item.prompt)
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(2)

            HStack(spacing: 8) {
                if let nxt = item.nextRunAt, item.enabled {
                    Label("下次 \(formatTS(nxt))", systemImage: "clock")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.tertiaryInk)
                } else {
                    Text("已暂停")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                if let st = item.lastStatus, !st.isEmpty {
                    Text(statusText(st))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(statusColor(st))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(statusColor(st).opacity(0.12), in: Capsule())
                }
                Spacer()
                Button {
                    Haptics.tap()
                    runsTarget = item
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 10.5))
                        Text("记录")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(Theme.secondaryInk)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    Haptics.tap()
                    runNow(item)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 10))
                        Text("立即执行")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.accentSoft, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        if let list = try? await BackendAPI.listSchedules(config: settings.config) {
            items = list
        }
    }

    private func toggleEnabled(_ item: ScheduledTaskItem, enabled: Bool) {
        Haptics.selection()
        Task {
            do {
                let updated = try await BackendAPI.updateSchedule(id: item.id, enabled: enabled, config: settings.config)
                if let idx = items.firstIndex(where: { $0.id == item.id }) {
                    items[idx] = updated
                }
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private func deleteItem(_ item: ScheduledTaskItem) {
        items.removeAll { $0.id == item.id }
        Task {
            try? await BackendAPI.deleteSchedule(id: item.id, config: settings.config)
        }
    }

    private func runNow(_ item: ScheduledTaskItem) {
        Task {
            do {
                _ = try await BackendAPI.runScheduleNow(id: item.id, config: settings.config)
                Haptics.success()
                notice = "已在后台触发「\(item.name)」，完成后会出现在历史对话并推送通知。"
                await reload()
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private var templateStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("常用模板")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.tertiaryInk)
                .padding(.horizontal, 2)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ScheduleTemplate.presets) { tpl in
                        Button {
                            Haptics.selection()
                            selectedTemplate = tpl
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: tpl.icon)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.accent)
                                Text(tpl.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(Theme.ink)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Theme.surface, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                        }
                        .buttonStyle(PressableStyle(scale: 0.96))
                    }
                }
            }
        }
    }

    private func statusText(_ s: String) -> String {
        switch s {
        case "done": return "已完成"
        case "running": return "运行中"
        case "queued": return "排队中"
        case "error", "failed": return "出错"
        case "stopped": return "已停止"
        default: return s
        }
    }

    private func statusColor(_ s: String) -> Color {
        switch s {
        case "done": return Theme.success
        case "error", "failed": return Theme.destructive
        case "running", "queued": return Theme.accent
        default: return Theme.secondaryInk
        }
    }

    private func formatTS(_ ts: Double) -> String {
        XuyuDateFormatters.todayOrMonthDayTime(for: ts)
    }
}

private struct ScheduleTemplate: Identifiable {
    let id: String
    let name: String
    let icon: String
    let kind: String
    let timeSpec: String
    let prompt: String

    static let presets: [ScheduleTemplate] = [
        ScheduleTemplate(
            id: "brief",
            name: "每日早报",
            icon: "sun.horizon",
            kind: "daily",
            timeSpec: "08:30",
            prompt: "帮我整理今天值得关注的科技、AI 与财经要闻，用简洁条列总结核心要点。"
        ),
        ScheduleTemplate(
            id: "watch",
            name: "网页 / 行情盯梢",
            icon: "globe",
            kind: "interval",
            timeSpec: "2h",
            prompt: "检查我关注的网页或行情动态；如果有重要变化就简洁汇报结论，没有变化则简短告知一切平稳。"
        ),
        ScheduleTemplate(
            id: "review",
            name: "晚间复盘",
            icon: "moon.stars",
            kind: "daily",
            timeSpec: "21:30",
            prompt: "结合我的长期记忆和今天聊过的事，用简短温暖的语气帮我做一次晚间复盘，并列出明天最值得优先做的 3 件事。"
        ),
        ScheduleTemplate(
            id: "remind",
            name: "定时提醒",
            icon: "bell",
            kind: "once",
            timeSpec: "+30m",
            prompt: "到时间了，提醒我继续刚才安排的事。"
        ),
    ]
}

private struct ScheduleRunsSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    let schedule: ScheduledTaskItem

    @State private var runs: [ScheduleRunItem] = []
    @State private var loading = false

    var body: some View {
        NavigationStack {
            Group {
                if loading && runs.isEmpty {
                    ProgressView().tint(Theme.accent).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if runs.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(Theme.tertiaryInk)
                        Text("还没有执行记录")
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(runs) { run in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(run.statusLabel)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(run.status == "done" ? Theme.success : (run.status == "error" || run.status == "failed" ? Theme.destructive : Theme.accent))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Theme.surfaceSubtle, in: Capsule())
                                Text(run.triggerLabel)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Theme.tertiaryInk)
                                Spacer()
                                if let ts = run.createdAt {
                                    Text(formatRunTime(ts))
                                        .font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(Theme.tertiaryInk)
                                }
                            }
                            if !run.convTitle.isEmpty {
                                Text(run.convTitle)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                            }
                            if !run.error.isEmpty {
                                Text(run.error)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.destructive)
                                    .lineLimit(2)
                            }
                            if !run.convID.isEmpty {
                                Button {
                                    Haptics.tap()
                                    dismiss()
                                    if let u = URL(string: "xuyu://chat/\(run.convID)") {
                                        openURL(u)
                                    }
                                } label: {
                                    Label("打开对话", systemImage: "arrow.up.right")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(Theme.accent)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(Theme.surface)
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("执行记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(.system(size: 15, weight: .semibold))
                }
            }
        }
        .task {
            loading = true
            defer { loading = false }
            runs = (try? await BackendAPI.listScheduleRuns(id: schedule.id, config: settings.config)) ?? []
        }
    }

    private func formatRunTime(_ ts: Double) -> String {
        XuyuDateFormatters.monthDayTimeString(for: ts)
    }
}

private struct ScheduleEditorSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let existing: ScheduledTaskItem?
    let template: ScheduleTemplate?
    let onSaved: (ScheduledTaskItem) -> Void

    @State private var name: String
    @State private var prompt: String
    @State private var kind: String
    @State private var timeSpec: String
    @State private var saving = false
    @State private var errorMsg: String?

    init(existing: ScheduledTaskItem?, template: ScheduleTemplate? = nil, onSaved: @escaping (ScheduledTaskItem) -> Void) {
        self.existing = existing
        self.template = template
        self.onSaved = onSaved
        _name = State(initialValue: existing?.name ?? template?.name ?? "")
        _prompt = State(initialValue: existing?.prompt ?? template?.prompt ?? "")
        _kind = State(initialValue: existing?.scheduleKind ?? template?.kind ?? "daily")
        _timeSpec = State(initialValue: existing?.timeSpec ?? template?.timeSpec ?? "08:30")
    }

    private var placeholderSpec: String {
        switch kind {
        case "daily": return "如 08:30"
        case "interval": return "如 30m 或 2h"
        default: return "如 +30m、15:00 或 2026-12-22 09:00"
        }
    }

    private var canSave: Bool {
        !saving
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !timeSpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("任务名称（如 每日早报）", text: $name)
                        .listRowBackground(Theme.surface)
                    Picker("触发频率", selection: $kind) {
                        Text("每天").tag("daily")
                        Text("周期").tag("interval")
                        Text("单次").tag("once")
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Theme.surface)
                    TextField(placeholderSpec, text: $timeSpec)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .listRowBackground(Theme.surface)
                }

                Section("执行指令") {
                    TextField("到期时发给智能体的指令…", text: $prompt, axis: .vertical)
                        .lineLimit(3...8)
                        .listRowBackground(Theme.surface)
                }

                if let errorMsg {
                    Section {
                        Text(errorMsg)
                            .font(.footnote)
                            .foregroundStyle(Theme.destructive)
                            .listRowBackground(Theme.surface)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(existing == nil ? "新建定时任务" : "编辑定时任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") {
                        save()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }

    private func save() {
        saving = true
        errorMsg = nil
        Task {
            defer { saving = false }
            do {
                let saved: ScheduledTaskItem
                if let existing {
                    saved = try await BackendAPI.updateSchedule(
                        id: existing.id,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                        kind: kind,
                        timeSpec: timeSpec.trimmingCharacters(in: .whitespacesAndNewlines),
                        config: settings.config
                    )
                } else {
                    saved = try await BackendAPI.createSchedule(
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                        prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                        kind: kind,
                        timeSpec: timeSpec.trimmingCharacters(in: .whitespacesAndNewlines),
                        model: settings.model,
                        config: settings.config
                    )
                }
                Haptics.success()
                onSaved(saved)
                dismiss()
            } catch {
                errorMsg = error.localizedDescription
            }
        }
    }
}
