import SwiftUI

// MARK: - 模型短名美化器（输入框胶囊用简洁优雅名称，列表页保留完整 ID）

enum ModelNameFormatter {
    static func displayName(for id: String, fallbackLabel: String? = nil) -> String {
        let raw = (fallbackLabel?.isEmpty == false ? fallbackLabel! : id)
            .components(separatedBy: "/").last ?? id
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "选择模型" }
        // 去掉末尾 8 位日期后缀（如 -20250514）
        let noDate = trimmed.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
        let lower = noDate.lowercased()
        if lower.hasPrefix("claude-") {
            let body = String(noDate.dropFirst("claude-".count))
            return formatTokens(body, prefix: "Claude")
        }
        if lower.hasPrefix("gpt-") {
            let body = String(noDate.dropFirst("gpt-".count))
            return formatTokens(body, prefix: "GPT")
        }
        if lower.hasPrefix("gemini-") {
            let body = String(noDate.dropFirst("gemini-".count))
            return formatTokens(body, prefix: "Gemini")
        }
        if lower.hasPrefix("deepseek-") {
            let body = String(noDate.dropFirst("deepseek-".count))
            return formatTokens(body, prefix: "DeepSeek")
        }
        return noDate
    }

    static func compactPillName(for id: String, fallbackLabel: String? = nil) -> String {
        let full = displayName(for: id, fallbackLabel: fallbackLabel)
        if full.hasPrefix("Claude ") {
            return String(full.dropFirst("Claude ".count))
        }
        return full
    }

    private static func formatTokens(_ body: String, prefix: String) -> String {
        let parts = body.split(separator: "-").map(String.init)
        guard !parts.isEmpty else { return prefix }
        var merged: [String] = []
        var i = 0
        while i < parts.count {
            let p = parts[i]
            // 合并连续单数字版本号（如 4-5 -> 4.5）
            if i + 1 < parts.count,
               p.count == 1, p.allSatisfy(\.isNumber),
               parts[i + 1].count == 1, parts[i + 1].allSatisfy(\.isNumber) {
                merged.append("\(p).\(parts[i + 1])")
                i += 2
                continue
            }
            if p.first?.isLetter == true {
                merged.append(p.prefix(1).uppercased() + p.dropFirst())
            } else {
                merged.append(p)
            }
            i += 1
        }
        if prefix == "GPT", let first = merged.first, first.first?.isNumber == true {
            let rest = merged.dropFirst().joined(separator: " ")
            return rest.isEmpty ? "GPT-\(first)" : "GPT-\(first) \(rest)"
        }
        return "\(prefix) \(merged.joined(separator: " "))"
    }
}

// MARK: - 原生半屏模型与思考强度选择面板

struct ModelAndEffortSheet: View {
    @Environment(SettingsStore.self) private var settings
    @Environment(\.dismiss) private var dismiss

    let openSettings: (() -> Void)?

    @State private var query = ""
    @State private var refreshing = false
    @State private var refreshError: String?

    init(openSettings: (() -> Void)? = nil) {
        self.openSettings = openSettings
    }

    private var filteredGroups: [(String, [ModelInfo])] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return settings.modelGroups }
        return settings.modelGroups.compactMap { group, items in
            let hits = items.filter {
                $0.label.localizedCaseInsensitiveContains(q) ||
                $0.id.localizedCaseInsensitiveContains(q) ||
                ModelNameFormatter.displayName(for: $0.id, fallbackLabel: $0.label).localizedCaseInsensitiveContains(q)
            }
            return hits.isEmpty ? nil : (group, hits)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. 思考强度三段式卡片
                    VStack(alignment: .leading, spacing: 9) {
                        Text("思考强度")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.secondaryInk)
                            .padding(.horizontal, 4)

                        HStack(spacing: 8) {
                            ForEach(ThinkingEffort.allCases) { level in
                                effortCard(level)
                            }
                        }
                    }

                    // 2. 搜索栏
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.tertiaryInk)
                        TextField("搜索全部模型…", text: $query)
                            .font(.system(size: 14.5))
                            .foregroundStyle(Theme.ink)
                            .tint(Theme.accent)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !query.isEmpty {
                            Button {
                                query = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.tertiaryInk)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                    }

                    if let refreshError {
                        Label(refreshError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(Theme.destructive)
                            .padding(.horizontal, 4)
                    }

                    // 3. 完整分组模型列表
                    if settings.knownModels.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "cpu")
                                .font(.system(size: 26))
                                .foregroundStyle(Theme.tertiaryInk)
                            Text("暂未读取到模型列表")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Theme.secondaryInk)
                            Button {
                                Task { await refresh() }
                            } label: {
                                Text(refreshing ? "正在刷新…" : "立即刷新")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Theme.accent)
                            }
                            .disabled(refreshing)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else if filteredGroups.isEmpty {
                        Text("没有找到匹配的模型")
                            .font(.subheadline)
                            .foregroundStyle(Theme.tertiaryInk)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                    } else {
                        ForEach(filteredGroups, id: \.0) { group, items in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(group)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(Theme.secondaryInk)
                                    Spacer()
                                    Text("\(items.count)")
                                        .font(.system(size: 11, weight: .medium, design: .rounded))
                                        .foregroundStyle(Theme.tertiaryInk)
                                }
                                .padding(.horizontal, 4)

                                VStack(spacing: 0) {
                                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, model in
                                        modelRow(model)
                                        if idx < items.count - 1 {
                                            Rectangle()
                                                .fill(Theme.hairline)
                                                .frame(height: 0.6)
                                                .padding(.leading, 14)
                                        }
                                    }
                                }
                                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(Theme.hairline, lineWidth: 0.8)
                                }
                            }
                        }
                    }

                    if let openSettings {
                        Button {
                            dismiss()
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 160_000_000)
                                openSettings()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                                Text("更多对话偏好与 MCP 设置")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Theme.ink)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(Theme.tertiaryInk)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
                            }
                        }
                        .buttonStyle(PressableStyle(scale: 0.985))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Theme.background)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("模型与思考")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        if refreshing {
                            ProgressView().controlSize(.small).tint(Theme.accent)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(refreshing || !settings.config.hasAccessCode)
                    .accessibilityLabel("刷新模型列表")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Haptics.soft()
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(settings.appearanceMode.colorScheme)
    }

    private func effortCard(_ level: ThinkingEffort) -> some View {
        let selected = settings.thinkingEffort == level
        return Button {
            Haptics.selection()
            withAnimation(.snappy(duration: 0.2)) {
                settings.thinkingEffort = level
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: level.icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(selected ? Theme.accent : Theme.secondaryInk)
                    Text(level.label)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(selected ? Theme.accent : Theme.ink)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.accent)
                    }
                }
                Text(shortEffortHint(level))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selected ? Theme.accentSoft.opacity(0.9) : Theme.surface,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? Theme.accent.opacity(0.65) : Theme.hairline, lineWidth: selected ? 1.1 : 0.8)
            }
        }
        .buttonStyle(PressableStyle(scale: 0.97))
    }

    private func shortEffortHint(_ level: ThinkingEffort) -> String {
        switch level {
        case .low: return "响应最快"
        case .medium: return "速度与深度平衡"
        case .high: return "复杂任务首选"
        }
    }

    private func modelRow(_ m: ModelInfo) -> some View {
        let selected = (m.id == settings.model)
        let pretty = ModelNameFormatter.displayName(for: m.id, fallbackLabel: m.label)
        let rawTail = m.id.components(separatedBy: "/").last ?? m.id
        return Button {
            Haptics.selection()
            settings.model = m.id
            dismiss()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(pretty)
                            .font(.system(size: 15, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Theme.accent : Theme.ink)
                            .lineLimit(1)
                        if m.isDefault {
                            Text("推荐")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Theme.accentSoft, in: Capsule())
                        }
                    }
                    if rawTail.lowercased() != pretty.lowercased() {
                        Text(rawTail)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Theme.tertiaryInk)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(selected ? Theme.accentSoft.opacity(0.35) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refresh() async {
        refreshing = true
        refreshError = nil
        defer { refreshing = false }
        do {
            _ = try await settings.refreshModels()
            Haptics.success()
        } catch {
            refreshError = error.localizedDescription
        }
    }
}
