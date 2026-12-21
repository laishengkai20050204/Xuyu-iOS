import SwiftUI

struct ScheduleSettingsView: View {
    @Environment(SettingsStore.self) private var settings

    @State private var items: [ScheduledTaskItem] = []
    @State private var loading = false
    @State private var openRowID: String?
    @State private var editingItem: ScheduledTaskItem?
    @State private var showCreate = false
    @State private var notice: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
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
            ScheduleEditorSheet(existing: nil) { saved in
                if let idx = items.firstIndex(where: { $0.id == saved.id }) {
                    items[idx] = saved
                } else {
                    items.insert(saved, at: 0)
                }
            }
            .environment(settings)
            .tint(Theme.accent)
        }
        .sheet(item: $editingItem) { target in
            ScheduleEditorSheet(existing: target) { saved in
                if let idx = items.firstIndex(where: { $0.id == saved.id }) {
                    items[idx] = saved
                }
            }
            .environment(settings)
            .tint(Theme.accent)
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

            HStack(spacing: 10) {
                if let nxt = item.nextRunAt, item.enabled {
                    Label("下次 \(formatTS(nxt))", systemImage: "clock")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.tertiaryInk)
                } else {
                    Text("已暂停")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                Spacer()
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

    private func formatTS(_ ts: Double) -> String {
        let d = Date(timeIntervalSince1970: ts)
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(d) ? "今天 HH:mm" : "MM/dd HH:mm"
        return f.string(from: d)
    }
}

private struct ScheduleEditorSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let existing: ScheduledTaskItem?
    let onSaved: (ScheduledTaskItem) -> Void

    @State private var name: String
    @State private var prompt: String
    @State private var kind: String
    @State private var timeSpec: String
    @State private var saving = false
    @State private var errorMsg: String?

    init(existing: ScheduledTaskItem?, onSaved: @escaping (ScheduledTaskItem) -> Void) {
        self.existing = existing
        self.onSaved = onSaved
        _name = State(initialValue: existing?.name ?? "")
        _prompt = State(initialValue: existing?.prompt ?? "")
        _kind = State(initialValue: existing?.scheduleKind ?? "daily")
        _timeSpec = State(initialValue: existing?.timeSpec ?? "08:30")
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
