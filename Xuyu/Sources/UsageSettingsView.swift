import SwiftUI

// MARK: - API 消耗与费用统计页面（黑曜与象牙单色极简风）

struct UsageSettingsView: View {
    private enum Period: String, CaseIterable, Identifiable {
        case today, week, month, all
        var id: String { rawValue }
        var label: String {
            switch self {
            case .today: return "今日"
            case .week: return "近 7 天"
            case .month: return "近 30 天"
            case .all: return "累计"
            }
        }
    }

    @Environment(SettingsStore.self) private var settings

    let initialSummary: UsageSummaryResponse?

    @State private var summary: UsageSummaryResponse?
    @State private var period: Period = .all
    @State private var loading = false
    @State private var errorText: String?

    init(initialSummary: UsageSummaryResponse? = nil) {
        self.initialSummary = initialSummary
        self._summary = State(initialValue: initialSummary)
    }

    private var activeBucket: UsageBucket? {
        guard let summary else { return nil }
        switch period {
        case .today: return summary.today
        case .week: return summary.last7d
        case .month: return summary.last30d
        case .all: return summary.allTime
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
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

                    Text("说明：Claude 引擎优先记录 SDK 返回的精确金额；Codex、记忆提炼、标题生成与 Gemini 语音回退按官方参考单价估算（本地 SenseVoice 语音识别免费）。可通过服务端环境变量 XUYU_MODEL_PRICES_JSON 与 XUYU_USD_TO_CNY 覆盖单价与汇率。")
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
                    Text("暂无 API 消耗记录")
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
        .navigationTitle("API 消耗与费用")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await load()
        }
        .task {
            await load()
        }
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
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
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

    private func load() async {
        guard !Demo.isOn, settings.config.hasAccessCode else { return }
        loading = (summary == nil)
        defer { loading = false }
        do {
            summary = try await BackendAPI.getUsageSummary(days: 30, config: settings.config)
            errorText = nil
        } catch {
            if summary == nil {
                errorText = error.localizedDescription
            }
        }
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
