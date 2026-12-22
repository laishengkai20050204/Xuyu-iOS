import SwiftUI

// MARK: - 订阅式每周额度与 API 用量统计页面（黑曜与象牙单色极简风）

struct UsageSettingsView: View {
    private enum Period: String, CaseIterable, Identifiable {
        case week, today, month, all
        var id: String { rawValue }
        var label: String {
            switch self {
            case .week: return "本周"
            case .today: return "今日"
            case .month: return "近 30 天"
            case .all: return "累计"
            }
        }
    }

    private struct GroupOption: Identifiable {
        let id: String
        let label: String
    }

    private static let limitPresets: [(label: String, value: Double)] = [
        ("$2", 2),
        ("$5", 5),
        ("$10", 10),
        ("$20", 20),
        ("不限", 0),
    ]

    private static let groupOptions: [GroupOption] = [
        GroupOption(id: "openai-first-topup", label: "首充 0.015"),
        GroupOption(id: "openai-award", label: "特惠 0.03"),
        GroupOption(id: "openai-stable", label: "稳定 0.08"),
        GroupOption(id: "openai-premium", label: "高级 0.13"),
    ]

    @Environment(SettingsStore.self) private var settings

    let initialSummary: UsageSummaryResponse?
    let onUpdate: ((UsageSummaryResponse) -> Void)?

    @State private var summary: UsageSummaryResponse?
    @State private var period: Period = .week
    @State private var loading = false
    @State private var savingBudget = false
    @State private var showBudgetEditor = false
    @State private var customLimitText = ""
    @State private var errorText: String?

    init(
        initialSummary: UsageSummaryResponse? = nil,
        onUpdate: ((UsageSummaryResponse) -> Void)? = nil
    ) {
        self.initialSummary = initialSummary
        self.onUpdate = onUpdate
        self._summary = State(initialValue: initialSummary)
    }

    private var activeBucket: UsageBucket? {
        guard let summary else { return nil }
        switch period {
        case .week:
            if let q = summary.weeklyQuota {
                return UsageBucket(
                    costUsd: q.usedUsd,
                    calls: q.calls,
                    inputTokens: q.inputTokens,
                    cachedInputTokens: q.cachedInputTokens,
                    outputTokens: q.outputTokens
                )
            }
            return summary.last7d
        case .today:
            return summary.today
        case .month:
            return summary.last30d
        case .all:
            return summary.allTime
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let summary, let quota = summary.weeklyQuota {
                    weeklyQuotaCard(quota: quota, pricingGroup: summary.pricingGroup, rate: summary.usdToCny)
                }

                periodPicker

                if let bucket = activeBucket, let summary {
                    heroCard(bucket: bucket, rate: summary.usdToCny)

                    if !summary.daily.isEmpty {
                        dailyChartCard(summary.daily)
                    }

                    if !summary.byModel.isEmpty {
                        modelBreakdownCard(summary.byModel, rate: summary.usdToCny)
                    }

                    if !summary.bySource.isEmpty {
                        sourceBreakdownCard(summary.bySource)
                    }

                    if !summary.recent.isEmpty {
                        recentCallsCard(summary.recent)
                    }

                    Text("说明：按 Modelflare 实时定价（含分组倍率与 >272k 长上下文阶梯）估算；本地 SenseVoice 语音识别免费。每周额度于周一 00:00 自动重置，可在上方随时调整上限或关闭拦截。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.tertiaryInk)
                        .lineSpacing(3)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 12)
                } else if loading {
                    ProgressView()
                        .tint(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else if let err = errorText {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 24))
                            .foregroundStyle(Theme.secondaryInk)
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 60)
                } else {
                    Text("暂无用量记录")
                        .font(.subheadline)
                        .foregroundStyle(Theme.tertiaryInk)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
        .background(Theme.background)
        .navigationTitle("额度与用量")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await load()
        }
        .task {
            await load()
        }
    }

    // MARK: - 订阅式每周额度进度卡片

    private func weeklyQuotaCard(quota: WeeklyQuota, pricingGroup: String?, rate: Double) -> some View {
        let hasLimit = quota.limitUsd > 0
        let pct = hasLimit ? Int((quota.usedRatio * 100.0).rounded()) : 0
        let clampedRatio = hasLimit ? min(1.0, max(0.0, quota.usedRatio)) : 0.0
        let isOver = hasLimit && quota.usedUsd >= quota.limitUsd

        let badgeText: String = {
            if !hasLimit { return "不限额度" }
            if isOver { return "已达上限" }
            return "已用 \(pct)%"
        }()

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                Text("本周订阅额度")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                Text(badgeText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isOver ? Color.white : Theme.secondaryInk)
                    .padding(.horizontal, 8.5)
                    .padding(.vertical, 3.5)
                    .background(
                        isOver ? Theme.destructive : Theme.surfaceSubtle,
                        in: Capsule()
                    )
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(formatUSD(quota.usedUsd))
                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                    .foregroundStyle(isOver ? Theme.destructive : Theme.ink)
                    .monospacedDigit()
                if hasLimit {
                    Text("/ \(formatLimit(quota.limitUsd))")
                        .font(.system(size: 16, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.tertiaryInk)
                        .monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if hasLimit {
                        Text(isOver ? "已用完" : "剩余 \(formatUSD(quota.remainingUsd))")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(isOver ? Theme.destructive : Theme.ink)
                            .monospacedDigit()
                    }
                    Text(String(format: "≈ ¥%.2f", quota.usedUsd * rate))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.tertiaryInk)
                        .monospacedDigit()
                }
            }

            if hasLimit {
                GeometryReader { geo in
                    Capsule()
                        .fill(Theme.surfaceSubtle)
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(isOver ? Theme.destructive : Theme.ink)
                                .frame(width: max(quota.usedUsd > 0 ? 6 : 0, geo.size.width * clampedRatio))
                        }
                }
                .frame(height: 8)
                .animation(.snappy(duration: 0.28), value: clampedRatio)
            }

            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.tertiaryInk)
                Text(resetCountdownText(resetAt: quota.resetAt))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    Haptics.selection()
                    withAnimation(.snappy(duration: 0.22)) {
                        showBudgetEditor.toggle()
                        if showBudgetEditor {
                            customLimitText = quota.limitUsd > 0
                                ? (quota.limitUsd.rounded() == quota.limitUsd ? "\(Int(quota.limitUsd))" : String(format: "%.2f", quota.limitUsd))
                                : ""
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(showBudgetEditor ? "收起" : "调整额度")
                            .font(.system(size: 12, weight: .medium))
                        Image(systemName: showBudgetEditor ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.surfaceSubtle, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if showBudgetEditor {
                budgetEditorPanel(quota: quota, pricingGroup: pricingGroup)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(18)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(isOver ? Theme.destructive.opacity(0.4) : Theme.hairline, lineWidth: 0.85)
        }
    }

    private func budgetEditorPanel(quota: WeeklyQuota, pricingGroup: String?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

            // 快捷预设
            VStack(alignment: .leading, spacing: 8) {
                Text("每周上限")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                HStack(spacing: 6) {
                    ForEach(Self.limitPresets, id: \.value) { preset in
                        let selected = abs(quota.limitUsd - preset.value) < 0.001
                        Button {
                            guard !savingBudget else { return }
                            Haptics.selection()
                            Task { await saveBudget(limit: preset.value) }
                        } label: {
                            Text(preset.label)
                                .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Theme.onAccent : Theme.ink)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(
                                    selected ? Theme.accent : Theme.surfaceSubtle,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(savingBudget)
                    }
                }

                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Text("$")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.tertiaryInk)
                        TextField("自定义金额（0 为不限）", text: $customLimitText)
                            .keyboardType(.decimalPad)
                            .font(.system(size: 14).monospacedDigit())
                            .foregroundStyle(Theme.ink)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    Button {
                        guard !savingBudget else { return }
                        let trimmed = customLimitText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let val = trimmed.isEmpty ? 0.0 : (Double(trimmed) ?? -1.0)
                        guard val >= 0.0 && val <= 10_000.0 else { return }
                        Haptics.tap()
                        Task { await saveBudget(limit: val) }
                    } label: {
                        if savingBudget {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Theme.onAccent)
                                .frame(width: 52, height: 34)
                        } else {
                            Text("保存")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.onAccent)
                                .frame(width: 52, height: 34)
                        }
                    }
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .buttonStyle(.plain)
                    .disabled(savingBudget)
                }
            }

            // 达到上限是否暂停发送
            Toggle(isOn: Binding(
                get: { quota.enforced },
                set: { newVal in
                    guard !savingBudget else { return }
                    Haptics.selection()
                    Task { await saveBudget(enforced: newVal) }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("达到上限时暂停发送")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    Text("关闭后仅显示进度提示，不拦截新消息")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.tertiaryInk)
                }
            }
            .tint(Theme.accent)

            // Modelflare 计价分组快捷切换
            VStack(alignment: .leading, spacing: 8) {
                Text("计价分组（Modelflare）")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    ForEach(Self.groupOptions) { opt in
                        let activeGroup = (pricingGroup ?? "").lowercased()
                        let selected = activeGroup == opt.id
                        Button {
                            guard !savingBudget, !selected else { return }
                            Haptics.selection()
                            Task { await saveBudget(group: opt.id) }
                        } label: {
                            Text(opt.label)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Theme.onAccent : Theme.ink)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(
                                    selected ? Theme.accent : Theme.surfaceSubtle,
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(savingBudget)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private var periodPicker: some View {
        HStack(spacing: 6) {
            ForEach(Period.allCases) { p in
                let selected = period == p
                Button {
                    Haptics.selection()
                    withAnimation(.snappy(duration: 0.2)) {
                        period = p
                    }
                } label: {
                    Text(p.label)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Theme.ink : Theme.secondaryInk)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            selected ? Theme.accentSoft : Color.clear,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .overlay {
                            if selected {
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(Theme.accent.opacity(0.32), lineWidth: 0.8)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    private func heroCard(bucket: UsageBucket, rate: Double) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(formatUSD(bucket.costUsd))
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.ink)
                    .monospacedDigit()
                Spacer()
                Text(String(format: "≈ ¥%.2f", bucket.costUsd * rate))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .monospacedDigit()
            }

            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)

            HStack(spacing: 0) {
                statCell(label: "调用次数", value: "\(bucket.calls)")
                statCell(label: "总 Token", value: formatTokens(bucket.totalTokens))
                statCell(label: "缓存命中", value: bucket.inputTokens > 0 ? String(format: "%.0f%%", bucket.cacheHitRatio * 100) : "—")
            }
        }
        .padding(18)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.85)
        }
    }

    private func statCell(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.tertiaryInk)
            Text(value)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dailyChartCard(_ daily: [UsageDailyItem]) -> some View {
        let maxCost = max(daily.map(\.costUsd).max() ?? 0.0, 0.0001)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("近 14 日费用趋势")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                Text("峰值 \(formatUSD(maxCost == 0.0001 ? 0 : maxCost))")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .monospacedDigit()
            }

            HStack(alignment: .bottom, spacing: 5) {
                ForEach(daily) { item in
                    let hRatio = item.costUsd > 0 ? max(0.06, item.costUsd / maxCost) : 0.03
                    VStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(item.costUsd > 0 ? Theme.ink.opacity(0.85) : Theme.hairline.opacity(0.8))
                            .frame(height: 68 * hRatio)
                        Text(String(item.date.suffix(2)))
                            .font(.system(size: 9.5))
                            .foregroundStyle(Theme.tertiaryInk)
                            .monospacedDigit()
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 88, alignment: .bottom)
        }
        .padding(16)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
    }

    private func modelBreakdownCard(_ items: [UsageModelItem], rate: Double) -> some View {
        let maxCost = max(items.map(\.costUsd).max() ?? 0.0, 0.0001)
        return VStack(alignment: .leading, spacing: 10) {
            Text("按模型")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.secondaryInk)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(height: 0.6)
                            .padding(.leading, 14)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(ModelNameFormatter.compactPillName(for: item.model, fallbackLabel: item.model))
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Theme.ink)
                                .lineLimit(1)
                            Spacer()
                            Text(formatUSD(item.costUsd))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.ink)
                                .monospacedDigit()
                        }
                        GeometryReader { geo in
                            let ratio = max(0.02, item.costUsd / maxCost)
                            Capsule()
                                .fill(Theme.surfaceSubtle)
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(Theme.ink.opacity(0.65))
                                        .frame(width: geo.size.width * ratio)
                                }
                        }
                        .frame(height: 4)
                        HStack {
                            Text("\(item.calls) 次 · \(formatTokens(item.inputTokens + item.outputTokens)) tokens")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.tertiaryInk)
                                .monospacedDigit()
                            Spacer()
                            Text(String(format: "≈ ¥%.2f", item.costUsd * rate))
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.tertiaryInk)
                                .monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
            }
        }
    }

    private func sourceBreakdownCard(_ items: [UsageSourceItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("按用途")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.secondaryInk)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(height: 0.6)
                            .padding(.leading, 14)
                    }
                    HStack {
                        Text(item.label)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.ink)
                        Text("\(item.calls) 次")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.tertiaryInk)
                            .monospacedDigit()
                        Spacer()
                        Text(formatUSD(item.costUsd))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                }
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
            }
        }
    }

    private func recentCallsCard(_ items: [UsageRecentItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("最近调用")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Theme.secondaryInk)
                .padding(.horizontal, 6)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        Rectangle()
                            .fill(Theme.hairline)
                            .frame(height: 0.6)
                            .padding(.leading, 14)
                    }
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.sourceLabel)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Theme.secondaryInk)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(Theme.surfaceSubtle, in: Capsule())
                                Text(ModelNameFormatter.compactPillName(for: item.model, fallbackLabel: item.model))
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                            }
                            Text("\(formatTokens(item.inputTokens + item.outputTokens)) tokens · \(XuyuDateFormatters.todayOrMonthDayTime(for: item.createdAt))")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.tertiaryInk)
                                .monospacedDigit()
                        }
                        Spacer(minLength: 6)
                        Text((item.estimated ? "≈" : "") + formatUSD(item.costUsd))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.8)
            }
        }
    }

    // MARK: - 网络与格式化

    private func load() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        loading = (summary == nil)
        defer { loading = false }
        do {
            let res = try await BackendAPI.getUsageSummary(days: 30, config: settings.config)
            summary = res
            onUpdate?(res)
            errorText = nil
        } catch {
            if summary == nil {
                errorText = error.localizedDescription
            }
        }
    }

    private func saveBudget(limit: Double? = nil, enforced: Bool? = nil, group: String? = nil) async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        savingBudget = true
        defer { savingBudget = false }
        do {
            let res = try await BackendAPI.updateUsageBudget(
                weeklyLimitUsd: limit,
                enforced: enforced,
                modelflareGroup: group,
                config: settings.config
            )
            summary = res
            onUpdate?(res)
            errorText = nil
            Haptics.success()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func resetCountdownText(resetAt: Double) -> String {
        let secs = max(0, Int(resetAt - Date().timeIntervalSince1970))
        let days = secs / 86_400
        let hours = (secs % 86_400) / 3_600
        if days > 0 {
            return "周一 00:00 重置 · 剩 \(days) 天 \(hours) 小时"
        }
        let mins = (secs % 3_600) / 60
        if hours > 0 {
            return "周一 00:00 重置 · 剩 \(hours) 小时 \(mins) 分钟"
        }
        return "周一 00:00 重置 · 剩 \(max(1, mins)) 分钟"
    }

    private func formatLimit(_ value: Double) -> String {
        if value.rounded() == value { return String(format: "$%.0f", value) }
        return String(format: "$%.2f", value)
    }

    private func formatUSD(_ value: Double) -> String {
        if value <= 0 { return "$0.00" }
        if value < 0.01 { return String(format: "$%.4f", value) }
        if value < 1.0 { return String(format: "$%.3f", value) }
        return String(format: "$%.2f", value)
    }

    private func formatTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000.0) }
        return "\(n)"
    }
}
