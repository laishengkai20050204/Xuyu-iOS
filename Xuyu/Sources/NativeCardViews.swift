import SwiftUI

// MARK: - 原生结构化卡片（指标 / 键值 / 双向同步清单 / 提问与确认表单）

struct NativeCardView: View {
    let card: ArtifactCard
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        if card.type == "sdui" {
            SDUICardView(card: card)
        } else if card.type == "doc" {
            LiveDocCardView(card: card)
        } else if card.type == "form" {
            InteractiveFormCardView(card: card)
        } else {
            standardCardBody
        }
    }

    private var standardCardBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(card.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
                Spacer()
                if card.type == "checklist" && (store.syncedArtifacts.contains(card.id) || (card.stateRev ?? 1) > 1) {
                    Label("已同步", systemImage: "checkmark.icloud")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiaryInk)
                }
                Button {
                    Haptics.tap()
                    Task {
                        if card.isAccountScoped {
                            _ = await store.unpromoteArtifact(id: card.id, config: settings.config)
                        } else {
                            _ = await store.promoteArtifact(id: card.id, title: card.title, config: settings.config)
                        }
                    }
                } label: {
                    if store.promotingArtifacts.contains(card.id) {
                        ProgressView().controlSize(.mini).tint(Theme.accent)
                    } else {
                        Image(systemName: card.isAccountScoped ? "bookmark.fill" : "bookmark")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(card.isAccountScoped ? Theme.accent : Theme.tertiaryInk)
                            .padding(4)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(card.isAccountScoped ? "从我的工件移除" : "保存到我的工件")
            }

            switch card.type {
            case "metrics":
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                    ForEach(card.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.label)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.secondaryInk)
                                .lineLimit(1)
                            Text(item.value ?? "-")
                                .font(.system(size: 18, weight: .semibold, design: .rounded))
                                .foregroundStyle(toneColor(item.tone))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Theme.surfaceSubtle.opacity(0.65), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                }

            case "checklist":
                let checkedMap = card.state?["checked"]?.objectValue ?? [:]
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(card.items) { item in
                        let isOn = checkedMap[item.id]?.boolValue ?? (item.checked ?? false)
                        Button {
                            Haptics.selection()
                            var nextMap = checkedMap
                            for it in card.items where nextMap[it.id] == nil {
                                nextMap[it.id] = .bool(it.checked ?? false)
                            }
                            nextMap[item.id] = .bool(!isOn)
                            store.syncArtifactState(
                                artifactID: card.id,
                                state: ["checked": .object(nextMap)],
                                config: settings.config
                            )
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 17))
                                    .foregroundStyle(isOn ? Theme.accent : Theme.tertiaryInk)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.label)
                                        .font(.system(size: 14.5))
                                        .foregroundStyle(isOn ? Theme.tertiaryInk : Theme.ink)
                                        .strikethrough(isOn)
                                    if let d = item.detail, !d.isEmpty {
                                        Text(d)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(Theme.secondaryInk)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }

            default:
                VStack(spacing: 7) {
                    ForEach(card.items) { item in
                        HStack(alignment: .firstTextBaseline) {
                            Text(item.label)
                                .font(.system(size: 13.5))
                                .foregroundStyle(Theme.secondaryInk)
                            Spacer(minLength: 12)
                            Text(item.value ?? item.detail ?? "")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(toneColor(item.tone))
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    private func toneColor(_ tone: String?) -> Color {
        switch tone {
        case "accent": return Theme.accent
        case "positive": return Theme.success
        case "warning": return Theme.warning
        default: return Theme.ink
        }
    }
}

// MARK: - 原生交互式提问 / 确认表单卡片（ask_user Artifact）

struct InteractiveFormCardView: View {
    let card: ArtifactCard
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings

    @State private var values: [String: JSONValue] = [:]
    @State private var customText: [String: String] = [:]
    @State private var customSelected: Set<String> = []
    @State private var initialized = false
    @State private var isSeeding = false

    private var fields: [FormField] { card.fields ?? [] }
    private var isSubmitted: Bool { card.isSubmitted }
    private var isSubmitting: Bool { store.submittingArtifacts.contains(card.id) }
    private var isDraftSynced: Bool { store.syncedArtifacts.contains(card.id) }

    private var canSubmit: Bool {
        guard !isSubmitted && !isSubmitting else { return false }
        for f in fields where (f.required ?? false) {
            let v = resolvedValue(for: f)
            switch v {
            case .null: return false
            case .string(let s): if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
            case .array(let a): if a.isEmpty { return false }
            default: break
            }
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 卡片头部：标题 + 状态徽标
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: isSubmitted ? "checkmark.circle.fill" : "questionmark.bubble.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(isSubmitted ? Theme.secondaryInk : Theme.accent)
                Text(card.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                if !isSubmitted && isDraftSynced {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark.icloud")
                            .font(.system(size: 11))
                        Text("已同步")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Theme.tertiaryInk)
                    .transition(.opacity)
                }
                Text(isSubmitted ? "已提交" : "待确认")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSubmitted ? Theme.secondaryInk : Theme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(isSubmitted ? Theme.surfaceSubtle : Theme.accentSoft, in: Capsule())
            }

            if let desc = card.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineSpacing(3)
            }

            // 表单字段区
            VStack(alignment: .leading, spacing: 14) {
                ForEach(fields) { field in
                    fieldView(field)
                }
            }
            .disabled(isSubmitted || isSubmitting)
            .opacity(isSubmitted ? 0.85 : 1)

            // 底部提交按钮
            if !isSubmitted {
                Button {
                    submitForm()
                } label: {
                    HStack(spacing: 8) {
                        if isSubmitting {
                            ProgressView().controlSize(.small).tint(Theme.onAccent)
                        }
                        Text(isSubmitting ? "正在提交…" : (card.submitLabel ?? "提交并继续"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.onAccent)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(
                        canSubmit ? Theme.accent : Theme.tertiaryInk.opacity(0.45),
                        in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                    )
                }
                .buttonStyle(PressableStyle(scale: 0.98))
                .disabled(!canSubmit)
            }
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(isSubmitted ? Theme.hairline : Theme.accent.opacity(0.35), lineWidth: 0.9)
        }
        .onAppear { seedInitialValues() }
        .onChange(of: card.state) { _, _ in
            if isSubmitted {
                initialized = false
                seedInitialValues()
            }
        }
        .onChange(of: values) { _, _ in syncDraftIfNeeded() }
        .onChange(of: customText) { _, _ in syncDraftIfNeeded() }
        .onChange(of: customSelected) { _, _ in syncDraftIfNeeded() }
    }

    private func seedInitialValues() {
        guard !initialized else { return }
        isSeeding = true
        defer {
            initialized = true
            isSeeding = false
        }
        var initMap: [String: JSONValue] = [:]
        for f in fields {
            if let existing = card.state?[f.id] {
                if f.type == "single_choice", let s = existing.stringValue,
                   let opts = f.options, !opts.contains(s), !s.isEmpty {
                    initMap[f.id] = existing
                    customSelected.insert(f.id)
                    customText[f.id] = s
                } else if f.type == "multi_choice", let arr = existing.arrayValue {
                    let strs = arr.compactMap(\.stringValue)
                    let opts = Set(f.options ?? [])
                    let known = strs.filter { opts.contains($0) }
                    let extras = strs.filter { !opts.contains($0) && !$0.isEmpty }
                    initMap[f.id] = .array(known.map { .string($0) })
                    if !extras.isEmpty {
                        customSelected.insert(f.id)
                        customText[f.id] = extras.joined(separator: "、")
                    }
                } else {
                    initMap[f.id] = existing
                }
            } else if let def = f.defaultValue {
                initMap[f.id] = def
            } else if f.type == "toggle" {
                initMap[f.id] = .bool(false)
            } else if f.type == "slider" {
                initMap[f.id] = .number(f.min ?? 0)
            } else if f.type == "multi_choice" {
                initMap[f.id] = .array([])
            }
        }
        values = initMap
    }

    private func currentDraftState() -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for f in fields {
            let val = resolvedValue(for: f)
            if val != .null {
                out[f.id] = val
            }
        }
        return out
    }

    private func syncDraftIfNeeded() {
        guard initialized && !isSeeding && !isSubmitted && !isSubmitting else { return }
        store.syncArtifactState(artifactID: card.id, state: currentDraftState(), config: settings.config)
    }

    private func resolvedValue(for f: FormField) -> JSONValue {
        if f.type == "single_choice", customSelected.contains(f.id) {
            return .string((customText[f.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if f.type == "multi_choice" {
            var arr = (values[f.id]?.arrayValue ?? []).compactMap(\.stringValue)
            if customSelected.contains(f.id) {
                let extra = (customText[f.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !extra.isEmpty && !arr.contains(extra) { arr.append(extra) }
            }
            return .array(arr.map { .string($0) })
        }
        return values[f.id] ?? .null
    }

    private func submitForm() {
        Haptics.send()
        var finalState: [String: JSONValue] = [:]
        var lines = ["【\(card.title)】"]
        for f in fields {
            let val = resolvedValue(for: f)
            if val == .null { continue }
            finalState[f.id] = val
            let unit = f.unit ?? ""
            let display: String
            switch val {
            case .array(let arr):
                let strs = arr.compactMap(\.stringValue)
                display = strs.isEmpty ? "未选择" : strs.joined(separator: "、")
            case .bool(let b):
                display = b ? "是" : "否"
            case .number(let d):
                display = (d.rounded() == d ? "\(Int(d))" : String(format: "%.1f", d)) + unit
            case .string(let s):
                display = s + unit
            default:
                display = "-"
            }
            lines.append("- \(f.label)：\(display)")
        }
        store.submitArtifact(
            artifactID: card.id,
            title: card.title,
            state: finalState,
            summary: lines.joined(separator: "\n"),
            config: settings.config
        )
    }

    @ViewBuilder
    private func fieldView(_ f: FormField) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if f.type != "toggle" {
                HStack(spacing: 4) {
                    Text(f.label)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    if (f.required ?? false) && !isSubmitted {
                        Text("*")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                    }
                    if f.type == "slider" {
                        Spacer()
                        let cur = values[f.id]?.doubleValue ?? f.min ?? 0
                        let txt = cur.rounded() == cur ? "\(Int(cur))" : String(format: "%.1f", cur)
                        Text(txt + (f.unit ?? ""))
                            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Theme.accent)
                            .monospacedDigit()
                    }
                }
            }

            switch f.type {
            case "single_choice":
                singleChoiceView(f)
            case "multi_choice":
                multiChoiceView(f)
            case "toggle":
                Toggle(isOn: Binding(
                    get: { values[f.id]?.boolValue ?? false },
                    set: {
                        Haptics.selection()
                        values[f.id] = .bool($0)
                    }
                )) {
                    Text(f.label)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.ink)
                }
                .tint(Theme.accent)
            case "slider":
                let lo = f.min ?? 0
                let hi = max(f.max ?? 100, lo + 1)
                let step = f.step ?? 1
                Slider(
                    value: Binding(
                        get: { values[f.id]?.doubleValue ?? lo },
                        set: { values[f.id] = .number($0) }
                    ),
                    in: lo...hi,
                    step: step
                )
                .tint(Theme.accent)
            default:
                TextField(f.placeholder ?? "请输入…", text: Binding(
                    get: { values[f.id]?.stringValue ?? "" },
                    set: { values[f.id] = .string($0) }
                ), axis: .vertical)
                .font(.system(size: 14.5))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .lineLimit(1...4)
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.7)
                }
            }
        }
    }

    private func singleChoiceView(_ f: FormField) -> some View {
        let opts = f.options ?? []
        let selected = customSelected.contains(f.id) ? nil : values[f.id]?.stringValue
        return VStack(alignment: .leading, spacing: 7) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 7)], spacing: 7) {
                ForEach(opts, id: \.self) { opt in
                    let isSel = (selected == opt)
                    Button {
                        Haptics.selection()
                        customSelected.remove(f.id)
                        values[f.id] = .string(opt)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isSel ? Theme.accent : Theme.tertiaryInk)
                            Text(opt)
                                .font(.system(size: 13.5, weight: isSel ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isSel ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isSel ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }

                if f.allowCustom ?? false {
                    let isOther = customSelected.contains(f.id)
                    Button {
                        Haptics.selection()
                        customSelected.insert(f.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isOther ? "checkmark.circle.fill" : "pencil.circle")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isOther ? Theme.accent : Theme.tertiaryInk)
                            Text("其他")
                                .font(.system(size: 13.5, weight: isOther ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isOther ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isOther ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if (f.allowCustom ?? false) && customSelected.contains(f.id) {
                TextField(f.placeholder ?? "输入自定义选项…", text: Binding(
                    get: { customText[f.id] ?? "" },
                    set: { customText[f.id] = $0 }
                ))
                .font(.system(size: 14))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func multiChoiceView(_ f: FormField) -> some View {
        let opts = f.options ?? []
        let chosen = Set((values[f.id]?.arrayValue ?? []).compactMap(\.stringValue))
        return VStack(alignment: .leading, spacing: 7) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 7)], spacing: 7) {
                ForEach(opts, id: \.self) { opt in
                    let isSel = chosen.contains(opt)
                    Button {
                        Haptics.selection()
                        var arr = (values[f.id]?.arrayValue ?? []).compactMap(\.stringValue)
                        if let idx = arr.firstIndex(of: opt) {
                            arr.remove(at: idx)
                        } else {
                            arr.append(opt)
                        }
                        values[f.id] = .array(arr.map { .string($0) })
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isSel ? "checkmark.square.fill" : "square")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isSel ? Theme.accent : Theme.tertiaryInk)
                            Text(opt)
                                .font(.system(size: 13.5, weight: isSel ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isSel ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isSel ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }

                if f.allowCustom ?? false {
                    let isOther = customSelected.contains(f.id)
                    Button {
                        Haptics.selection()
                        if isOther { customSelected.remove(f.id) } else { customSelected.insert(f.id) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isOther ? "checkmark.square.fill" : "square")
                                .font(.system(size: 13.5))
                                .foregroundStyle(isOther ? Theme.accent : Theme.tertiaryInk)
                            Text("补充其他")
                                .font(.system(size: 13.5, weight: isOther ? .semibold : .regular))
                                .foregroundStyle(Theme.ink)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 9)
                        .background(
                            isOther ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(isOther ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 0.8)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if (f.allowCustom ?? false) && customSelected.contains(f.id) {
                TextField(f.placeholder ?? "输入补充项…", text: Binding(
                    get: { customText[f.id] ?? "" },
                    set: { customText[f.id] = $0 }
                ))
                .font(.system(size: 14))
                .foregroundStyle(Theme.ink)
                .tint(Theme.accent)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}
