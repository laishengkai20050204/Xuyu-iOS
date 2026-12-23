import Charts
import SwiftUI
import UIKit

// MARK: - 极简曜石黑白灰声明式原生界面渲染器（SDUI）

struct SDUICardView: View {
    let card: ArtifactCard
    @Environment(ChatStore.self) private var store
    @Environment(SettingsStore.self) private var settings
    @Environment(\.openURL) private var openURL

    @State private var localState: [String: JSONValue]
    @State private var copiedToast: String? = nil

    init(card: ArtifactCard) {
        self.card = card
        _localState = State(initialValue: card.state ?? [:])
    }

    private var isSubmitting: Bool { store.submittingArtifacts.contains(card.id) }
    private var isSynced: Bool { store.syncedArtifacts.contains(card.id) || (card.stateRev ?? 1) > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar

            if let desc = card.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineSpacing(2.5)
            }

            if let root = card.ui {
                SDUINodeRenderer(
                    node: root,
                    state: $localState,
                    isSubmitting: isSubmitting,
                    onStateMutated: { next in
                        store.syncArtifactState(artifactID: card.id, state: next, config: settings.config)
                    },
                    onAction: { handleAction($0) }
                )
            } else {
                Text("暂无可渲染的界面内容")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.tertiaryInk)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.8)
        }
        .overlay(alignment: .topTrailing) {
            if let tip = copiedToast {
                Text(tip)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.onAccent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Theme.accent, in: Capsule())
                    .padding(10)
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .onChange(of: card.id) { _, _ in
            localState = card.state ?? [:]
        }
        .onChange(of: card.contentRev) { _, _ in
            if let remote = card.state {
                for (k, v) in remote where localState[k] == nil {
                    localState[k] = v
                }
            }
        }
        .onChange(of: card.stateRev) { _, _ in
            if let remote = card.state, !remote.isEmpty, localState.isEmpty {
                localState = remote
            }
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(card.title)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(2)

            Spacer(minLength: 6)

            if isSynced {
                Image(systemName: "checkmark.icloud")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.tertiaryInk)
                    .accessibilityLabel("状态已同步")
            }

            Button {
                Haptics.tap()
                Task {
                    if card.isAccountScoped {
                        _ = await store.unpromoteArtifact(id: card.id, config: settings.config)
                    } else {
                        _ = await store.promoteArtifact(
                            id: card.id,
                            title: card.title,
                            description: card.description,
                            config: settings.config
                        )
                    }
                }
            } label: {
                if store.promotingArtifacts.contains(card.id) {
                    ProgressView().controlSize(.mini).tint(Theme.accent)
                } else {
                    Image(systemName: card.isAccountScoped ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(card.isAccountScoped ? Theme.accent : Theme.tertiaryInk)
                        .padding(4)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(card.isAccountScoped ? "从我的工件移除" : "保存到我的工件")
        }
    }

    private func handleAction(_ action: SDUIAction) {
        switch action.type {
        case "set_state":
            guard let patch = action.patch, !patch.isEmpty else { return }
            Haptics.selection()
            withAnimation(.snappy(duration: 0.2)) {
                for (k, v) in patch {
                    localState[k] = v
                }
            }
            store.syncArtifactState(artifactID: card.id, state: localState, config: settings.config)

        case "toggle_state":
            guard let key = action.key, !key.isEmpty else { return }
            Haptics.selection()
            let cur = localState[key]?.boolValue ?? false
            withAnimation(.snappy(duration: 0.2)) {
                localState[key] = .bool(!cur)
            }
            store.syncArtifactState(artifactID: card.id, state: localState, config: settings.config)

        case "submit":
            guard !isSubmitting else { return }
            Haptics.send()
            let summary = (action.summary?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? "已提交「\(card.title)」的最新状态"
            store.submitArtifact(
                artifactID: card.id,
                title: card.title,
                state: localState,
                summary: summary,
                config: settings.config
            )

        case "copy":
            guard let txt = action.text, !txt.isEmpty else { return }
            UIPasteboard.general.string = txt
            Haptics.success()
            withAnimation(.easeOut(duration: 0.18)) { copiedToast = "已复制" }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_300_000_000)
                withAnimation(.easeOut(duration: 0.2)) { copiedToast = nil }
            }

        case "open_url":
            guard let raw = action.url, let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https") else { return }
            Haptics.tap()
            openURL(url)

        default:
            break
        }
    }
}

// MARK: - 递归原子组件渲染器（100% 锁定 Theme Design Tokens）

private struct SDUINodeRenderer: View {
    let node: SDUINode
    @Binding var state: [String: JSONValue]
    let isSubmitting: Bool
    let onStateMutated: ([String: JSONValue]) -> Void
    let onAction: (SDUIAction) -> Void

    private var visible: Bool {
        node.when?.matches(state) ?? true
    }

    var body: some View {
        if visible {
            renderContent
        }
    }

    @ViewBuilder
    private var renderContent: some View {
        switch node.type {
        case "vstack":
            VStack(alignment: .leading, spacing: spacingValue(node.spacing)) {
                ForEach(visibleChildren) { child in
                    childView(child)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case "hstack":
            if node.wrap == true {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 84), spacing: spacingValue(node.spacing))],
                    alignment: .leading,
                    spacing: spacingValue(node.spacing)
                ) {
                    ForEach(visibleChildren) { child in
                        childView(child)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: spacingValue(node.spacing)) {
                    ForEach(visibleChildren) { child in
                        childView(child)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        case "grid":
            let cols = max(2, min(node.columns ?? 2, 3))
            let sp = spacingValue(node.spacing ?? "sm")
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: sp, alignment: .top), count: cols),
                spacing: sp
            ) {
                ForEach(visibleChildren) { child in
                    childView(child)
                }
            }

        case "box":
            boxView

        case "divider":
            Rectangle()
                .fill(Theme.hairline)
                .frame(height: 0.6)
                .padding(.vertical, 2)

        case "text":
            textView

        case "metric":
            metricView

        case "kv":
            kvView

        case "badge":
            badgeView

        case "progress":
            progressView

        case "chart":
            chartView

        case "toggle":
            toggleView

        case "choice":
            choiceView

        case "slider":
            sliderView

        case "input":
            inputView

        case "button":
            buttonView

        default:
            if let fallback = node.text ?? node.label ?? node.title, !fallback.isEmpty {
                Text(fallback)
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.secondaryInk)
            }
        }
    }

    private var visibleChildren: [SDUINode] {
        (node.children ?? []).filter { $0.when?.matches(state) ?? true }
    }

    private func childView(_ child: SDUINode) -> AnyView {
        AnyView(
            SDUINodeRenderer(
                node: child,
                state: $state,
                isSubmitting: isSubmitting,
                onStateMutated: onStateMutated,
                onAction: onAction
            )
        )
    }

    // MARK: 布局容器

    @ViewBuilder
    private var boxView: some View {
        let surf = node.surface ?? "subtle"
        VStack(alignment: .leading, spacing: spacingValue(node.spacing ?? "sm")) {
            if let title = node.title, !title.isEmpty {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.secondaryInk)
            }
            ForEach(visibleChildren) { child in
                childView(child)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(surf == "none" ? 0 : 11)
        .background {
            if surf == "card" {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.surface)
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.7)
                    }
            } else if surf == "subtle" {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.surfaceSubtle.opacity(0.68))
            }
        }
    }

    // MARK: 展示组件

    private var textView: some View {
        let raw = node.text ?? ""
        let font = textFont(node.style)
        let color = toneColor(node.tone)
        return Group {
            if let attr = try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                Text(attr)
            } else {
                Text(raw)
            }
        }
        .font(font)
        .foregroundStyle(color)
        .lineSpacing(3)
        .lineLimit(node.lines)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metricView: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let lbl = node.label, !lbl.isEmpty {
                Text(lbl)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(node.value ?? "-")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .foregroundStyle(toneColor(node.tone))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                if let delta = node.delta, !delta.isEmpty {
                    Text(delta)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(deltaColor(delta))
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Theme.surfaceSubtle.opacity(0.68), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var kvView: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(node.label ?? "")
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.secondaryInk)
            Spacer(minLength: 8)
            Text(node.value ?? "")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(toneColor(node.tone))
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }

    private var badgeView: some View {
        let fg = badgeForeground(node.tone)
        let bg = badgeBackground(node.tone)
        return Text(node.text ?? "")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(bg, in: Capsule())
    }

    private var progressView: some View {
        let ratio = max(0, min(node.progressValue ?? 0, 1))
        let pctText = "\(Int((ratio * 100).rounded()))%"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                if let lbl = node.label, !lbl.isEmpty {
                    Text(lbl)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.ink)
                }
                Spacer(minLength: 6)
                Text(node.detail ?? pctText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
                    .monospacedDigit()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Theme.surfaceSubtle)
                    Capsule()
                        .fill(toneColor(node.tone == "primary" ? "accent" : node.tone))
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }
            .frame(height: 6)
        }
    }

    @ViewBuilder
    private var chartView: some View {
        let pts = node.series ?? []
        let h = CGFloat(max(90, min(node.height ?? 140, 240)))
        let kind = node.kind ?? "line"
        VStack(alignment: .leading, spacing: 6) {
            if let title = node.title, !title.isEmpty {
                HStack {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Theme.secondaryInk)
                    if let unit = node.unit, !unit.isEmpty {
                        Spacer()
                        Text(unit)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.tertiaryInk)
                    }
                }
            }
            Chart(Array(pts.enumerated()), id: \.offset) { _, pt in
                switch kind {
                case "bar":
                    BarMark(
                        x: .value("X", pt.x),
                        y: .value("Y", pt.y)
                    )
                    .foregroundStyle(Theme.accent)
                    .cornerRadius(4)
                case "area":
                    AreaMark(
                        x: .value("X", pt.x),
                        y: .value("Y", pt.y)
                    )
                    .foregroundStyle(Theme.accent.opacity(0.14))
                    .interpolationMethod(.catmullRom)
                    LineMark(
                        x: .value("X", pt.x),
                        y: .value("Y", pt.y)
                    )
                    .foregroundStyle(Theme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.catmullRom)
                default:
                    LineMark(
                        x: .value("X", pt.x),
                        y: .value("Y", pt.y)
                    )
                    .foregroundStyle(Theme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .interpolationMethod(.catmullRom)
                    PointMark(
                        x: .value("X", pt.x),
                        y: .value("Y", pt.y)
                    )
                    .foregroundStyle(Theme.accent)
                    .symbolSize(pts.count <= 14 ? 22 : 0)
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: max(1, min(pts.count, 5)))) {
                    AxisValueLabel()
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.tertiaryInk)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) {
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                        .foregroundStyle(Theme.hairline)
                    AxisValueLabel()
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.tertiaryInk)
                }
            }
            .frame(height: h)
        }
        .padding(10)
        .background(Theme.surfaceSubtle.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: 交互组件

    @ViewBuilder
    private var toggleView: some View {
        let key = node.bind ?? node.id
        let isOn = state[key]?.boolValue ?? false
        if node.style == "check" {
            Button {
                Haptics.selection()
                setStateValue(key, .bool(!isOn))
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 17))
                        .foregroundStyle(isOn ? Theme.accent : Theme.tertiaryInk)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.label ?? key)
                            .font(.system(size: 14))
                            .foregroundStyle(isOn ? Theme.tertiaryInk : Theme.ink)
                            .strikethrough(isOn)
                        if let d = node.detail, !d.isEmpty {
                            Text(d)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.secondaryInk)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Toggle(isOn: Binding(
                get: { state[key]?.boolValue ?? false },
                set: {
                    Haptics.selection()
                    setStateValue(key, .bool($0))
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.label ?? key)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.ink)
                    if let d = node.detail, !d.isEmpty {
                        Text(d)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
            }
            .tint(Theme.accent)
        }
    }

    @ViewBuilder
    private var choiceView: some View {
        let key = node.bind ?? node.id
        let opts = node.options ?? []
        let multi = node.multi ?? false

        VStack(alignment: .leading, spacing: 6) {
            if let lbl = node.label, !lbl.isEmpty {
                Text(lbl)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
            }
            if !multi && opts.count <= 4 && opts.allSatisfy({ $0.count <= 8 }) {
                // 紧凑分段 Tab 样式（适合顶部视角切换）
                HStack(spacing: 4) {
                    ForEach(opts, id: \.self) { opt in
                        let selected = (state[key]?.stringValue ?? opts.first) == opt
                        Button {
                            Haptics.selection()
                            withAnimation(.snappy(duration: 0.2)) {
                                setStateValue(key, .string(opt))
                            }
                        } label: {
                            Text(opt)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Theme.onAccent : Theme.secondaryInk)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(
                                    selected ? Theme.accent : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Theme.surfaceSubtle, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 6)], spacing: 6) {
                    ForEach(opts, id: \.self) { opt in
                        let isSel: Bool = {
                            if multi {
                                return (state[key]?.arrayValue ?? []).compactMap(\.stringValue).contains(opt)
                            }
                            return state[key]?.stringValue == opt
                        }()
                        Button {
                            Haptics.selection()
                            withAnimation(.snappy(duration: 0.2)) {
                                if multi {
                                    var arr = (state[key]?.arrayValue ?? []).compactMap(\.stringValue)
                                    if let idx = arr.firstIndex(of: opt) { arr.remove(at: idx) } else { arr.append(opt) }
                                    setStateValue(key, .array(arr.map { .string($0) }))
                                } else {
                                    setStateValue(key, .string(opt))
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: multi
                                      ? (isSel ? "checkmark.square.fill" : "square")
                                      : (isSel ? "checkmark.circle.fill" : "circle"))
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(isSel ? Theme.accent : Theme.tertiaryInk)
                                Text(opt)
                                    .font(.system(size: 13, weight: isSel ? .semibold : .regular))
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 8)
                            .background(
                                isSel ? Theme.accentSoft : Theme.surfaceSubtle.opacity(0.65),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(isSel ? Theme.accent.opacity(0.55) : Theme.hairline, lineWidth: 0.75)
                            }
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var sliderView: some View {
        let key = node.bind ?? node.id
        let lo = node.min ?? 0
        let hi = max(node.max ?? 100, lo + 1)
        let step = max(node.step ?? 1, 0.01)
        let cur = state[key]?.doubleValue ?? lo
        let formatted = (cur.rounded() == cur ? "\(Int(cur))" : String(format: "%.1f", cur)) + (node.unit ?? "")

        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(node.label ?? key)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.ink)
                Spacer()
                Text(formatted)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.accent)
                    .monospacedDigit()
            }
            Slider(
                value: Binding(
                    get: { state[key]?.doubleValue ?? lo },
                    set: { setStateValue(key, .number($0)) }
                ),
                in: lo...hi,
                step: step
            )
            .tint(Theme.accent)
        }
    }

    private var inputView: some View {
        let key = node.bind ?? node.id
        return VStack(alignment: .leading, spacing: 5) {
            if let lbl = node.label, !lbl.isEmpty {
                Text(lbl)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Theme.secondaryInk)
            }
            TextField(
                node.placeholder ?? "请输入…",
                text: Binding(
                    get: { state[key]?.stringValue ?? "" },
                    set: { setStateValue(key, .string($0)) }
                ),
                axis: (node.multiline ?? false) ? .vertical : .horizontal
            )
            .font(.system(size: 14))
            .foregroundStyle(Theme.ink)
            .tint(Theme.accent)
            .lineLimit((node.multiline ?? false) ? 2...5 : 1...1)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.surfaceSubtle.opacity(0.7), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.7)
            }
        }
    }

    @ViewBuilder
    private var buttonView: some View {
        if let action = node.action {
            let st = node.style ?? "secondary"
            let isSubmitBtn = (action.type == "submit")
            Button {
                onAction(action)
            } label: {
                HStack(spacing: 6) {
                    if isSubmitBtn && isSubmitting {
                        ProgressView().controlSize(.mini).tint(buttonForeground(st))
                    } else if let ic = node.icon, !ic.isEmpty {
                        Image(systemName: ic)
                            .font(.system(size: 13, weight: .medium))
                    }
                    Text(isSubmitBtn && isSubmitting ? "正在处理…" : (node.label ?? "确认"))
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundStyle(buttonForeground(st))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(buttonBackground(st), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay {
                    if st == "secondary" {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Theme.hairline, lineWidth: 0.8)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(PressableStyle(scale: 0.98))
            .disabled(isSubmitBtn && isSubmitting)
        }
    }

    // MARK: Design Token 映射

    private func setStateValue(_ key: String, _ value: JSONValue) {
        var next = state
        next[key] = value
        state = next
        onStateMutated(next)
    }

    private func spacingValue(_ s: String?) -> CGFloat {
        switch s {
        case "xs": return 4
        case "md": return 12
        case "lg": return 16
        default: return 8
        }
    }

    private func textFont(_ s: String?) -> Font {
        switch s {
        case "title": return .system(size: 17, weight: .semibold)
        case "headline": return .system(size: 15, weight: .semibold)
        case "caption": return .system(size: 12)
        case "mono": return .system(size: 12.5, design: .monospaced)
        default: return .system(size: 14)
        }
    }

    private func toneColor(_ tone: String?) -> Color {
        switch tone {
        case "secondary": return Theme.secondaryInk
        case "muted": return Theme.tertiaryInk
        case "accent": return Theme.accent
        case "success": return Theme.success
        case "warning": return Theme.warning
        case "danger": return Theme.destructive
        default: return Theme.ink
        }
    }

    private func deltaColor(_ delta: String) -> Color {
        if delta.hasPrefix("+") { return Theme.success }
        if delta.hasPrefix("-") { return Theme.destructive }
        return Theme.secondaryInk
    }

    private func badgeForeground(_ tone: String?) -> Color {
        switch tone {
        case "accent": return Theme.onAccent
        case "success": return Theme.success
        case "warning": return Theme.warning
        case "danger": return Theme.destructive
        default: return Theme.secondaryInk
        }
    }

    private func badgeBackground(_ tone: String?) -> Color {
        switch tone {
        case "accent": return Theme.accent
        case "success": return Theme.success.opacity(0.14)
        case "warning": return Theme.warning.opacity(0.14)
        case "danger": return Theme.destructive.opacity(0.12)
        default: return Theme.surfaceSubtle
        }
    }

    private func buttonForeground(_ style: String) -> Color {
        switch style {
        case "primary": return Theme.onAccent
        case "destructive": return Theme.destructive
        default: return Theme.ink
        }
    }

    private func buttonBackground(_ style: String) -> Color {
        switch style {
        case "primary": return Theme.accent
        case "destructive": return Theme.destructive.opacity(0.10)
        default: return Theme.surfaceSubtle.opacity(0.75)
        }
    }
}
