import SwiftUI

/// The session toolbar's context-window ring — the official Code page carries
/// this beside the overflow menu.
///
/// Reconstructed from the 1.261023 binary (task `R-AA-CONTEXT-RING`):
/// `ContextRing.body` passes `CircularMeterStyle.Size(outerDiameter: 21.5,
/// lineWidth: 1.5)`; `CircularMeterStyle.makeBody` lays the stroked circles
/// out in a frame of `outerDiameter - lineWidth` (20) and pads by
/// `lineWidth / 2` (0.75). The track is the app's foreground ink at 20 %
/// (`#0B0B0B` light, `#FFFFFF` dark, both `.opacity(0.2)`); the progress arc
/// is a **solid** colour per severity — there is no gradient anywhere in the
/// style — with a round cap over a butt-capped track, trimmed `0 → fraction`
/// and rotated −90° so it starts at twelve o'clock. The style animates only
/// `fractionCompleted`, on `timingCurve(0.165, 0.84, 0.44, 1.0, duration:
/// 0.2)`.
///
/// The official ring carries no percentage thresholds: its colour follows the
/// model's `LimitSeverity`. AA derives that severity from the percentage
/// (75 % warning, 90 % critical) until the model-side thresholds are located
/// (the decompile's open item U2).
struct ContextUsageRing: View {
    let usage: V2ContextUsage
    var outerDiameter: CGFloat = 21.5
    var lineWidth: CGFloat = 1.5
    @Environment(\.colorScheme) private var colorScheme

    private var fraction: Double { usage.fraction ?? 0 }
    private var progressColor: Color { Self.tint(forPercent: usage.percentUsed ?? 0) }

    /// The official track: the app's foreground ink at 20 % (dynamic light /
    /// dark pair, resolved here because SwiftUI has no per-scheme Color
    /// literal).
    private var trackColor: Color {
        (colorScheme == .dark ? Color(white: 1) : Color(white: 0.043)).opacity(0.2)
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(trackColor,
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
            // An unknown window has no fraction; the track alone is then the
            // whole signal. A known window trims to its measured share.
            if usage.fraction != nil {
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(progressColor,
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90), anchor: .center)
            }
        }
        // Frame inside, padding outside: the circle's path is 20 pt across and
        // the 1.5 pt stroke reaches the official 21.5 pt outer diameter.
        .frame(width: outerDiameter - lineWidth, height: outerDiameter - lineWidth)
        .padding(lineWidth / 2)
        .animation(.timingCurve(0.165, 0.84, 0.44, 1.0, duration: 0.2), value: fraction)
        .accessibilityHidden(true)
    }

    /// The official `MeterStyle.Variant` colours (sRGB, opacity 1) mapped onto
    /// AA's percentage-derived severity. Accent `#2A78D6` is the ring's normal
    /// ink — the 1.261023 build's own constant, not a screenshot sample.
    static func tint(forPercent percent: Int) -> Color {
        if percent < 75 {
            return Color(.sRGB, red: 0.165, green: 0.471, blue: 0.839, opacity: 1)
        }
        if percent < 90 {
            return Color(.sRGB, red: 0.980, green: 0.698, blue: 0.098, opacity: 1)
        }
        return Color(.sRGB, red: 0.816, green: 0.231, blue: 0.231, opacity: 1)
    }

    static func accessibilityValue(_ usage: V2ContextUsage) -> String {
        guard let percent = usage.percentUsed else {
            return String(localized: "用量未知")
        }
        return String(format: String(localized: "已使用 %lld%%"), percent)
    }
}

/// The sheet the ring opens: the runtime's own context-window answer with its
/// per-category breakdown, laid out as the official Usage page's context card.
/// Runtimes that answer summary-only (codex) show the header, meter and token
/// line without a breakdown section. The sheet chrome (background, cards,
/// typography) follows the add-to-chat sheet so the two read as one family.
struct ContextUsageSheet: View {
    let chat: SessionChatModel
    let sessionID: V2SessionID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsInfo = false

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if chat.isRefreshingContextUsage, chat.displayedContextUsage == nil {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    } else if let usage = chat.displayedContextUsage {
                        contextCard(usage)
                    } else {
                        emptyCard
                    }
                    // A cold session with no live transport and no durable
                    // summary answers runtime_unavailable; the timeline
                    // estimate above is the intended fallback, so the failure
                    // is not an error the reader needs to see. Only surface it
                    // when there is no card at all.
                    if chat.displayedContextUsage == nil,
                       let error = chat.contextUsageError {
                        Text(error)
                            .font(.system(size: 12))
                            .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
                    }
                }
                .padding(.horizontal, ChatSheetMetrics.horizontalInset)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .background(AppTheme.composerSheetBackground(colorScheme).ignoresSafeArea())
            .toolbarBackground(AppTheme.composerSheetBackground(colorScheme), for: .navigationBar)
            .toolbarBackgroundVisibility(.visible, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar { dismiss() }
                ToolbarItem(placement: .principal) {
                    Text(String(localized: "用量"))
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await chat.refreshContextUsage(
                                sessionID: sessionID, detail: .full)
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 17))
                    }
                    .disabled(chat.isRefreshingContextUsage)
                    .accessibilityLabel(String(localized: "刷新"))
                    Button {
                        showsInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .font(.system(size: 17))
                    }
                    .accessibilityLabel(String(localized: "说明"))
                }
            }
        }
        .presentationDetents([.medium, .large])
        .alert(String(localized: "上下文窗口"), isPresented: $showsInfo) {
            Button(String(localized: "好"), role: .cancel) {}
        } message: {
            Text(String(localized: "用量来自 Runtime 的上下文统计；连接不可用时显示上次测量或 timeline 估算。"))
        }
        .popupHaptic(showsInfo, .prompt)
        .task {
            // The sheet's own read is the runtime's full per-category pass;
            // the ring only ever asks for `summary`.
            await chat.refreshContextUsage(sessionID: sessionID, detail: .full)
        }
    }

    private var emptyCard: some View {
        Text(String(localized: "暂无用量数据"))
            .font(.system(size: 13))
            .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .background(AppTheme.composerTileBackground(colorScheme), in: cardShape)
    }

    private func contextCard(_ usage: V2ContextUsage) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(String(localized: "上下文窗口"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                Spacer(minLength: 8)
                if let percent = usage.percentUsed {
                    Text(String(format: String(localized: "已使用 %lld%%"), percent))
                        .font(.system(size: 13))
                        .monospacedDigit()
                        .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
                }
            }
            ContextUsageMeter(usage: usage)
            caption(usage)
            if usage.hasBreakdown {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(usage.visibleCategories.indices, id: \.self) { index in
                        let category = usage.visibleCategories[index]
                        ContextUsageRow(
                            label: category.name,
                            tokens: category.tokens,
                            total: usage.maxTokens ?? usage.totalTokens,
                            tone: ContextUsageMeter.tone(for: category, index: index)
                        )
                    }
                }
                .padding(.top, 2)
                ContextUsageGroups(usage: usage)
            } else if chat.isRefreshingContextUsage {
                statusLine(String(localized: "正在读取分类明细…"), spinner: true)
            } else if usage.isEstimate {
                statusLine(String(localized: "当前为 timeline 估算值，连接会话后可获取精确分类明细"))
            } else if !usage.isCached {
                statusLine(String(localized: "该 Runtime 只提供总体用量，暂无分类明细"))
            }
        }
        .padding(20)
        .background(AppTheme.composerTileBackground(colorScheme), in: cardShape)
    }

    private func statusLine(_ text: String, spinner: Bool = false) -> some View {
        HStack(spacing: 8) {
            if spinner { ProgressView().controlSize(.mini) }
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
        }
    }

    private func caption(_ usage: V2ContextUsage) -> some View {
        let used = ContextTokenFormat.wan(usage.totalTokens)
        let text: String
        if let total = usage.maxTokens.map(ContextTokenFormat.wan) {
            if let measured = Self.measuredTime(usage.measuredAt) {
                text = String(format: String(localized: "%@/%@ 个 token · 更新时间：%@"),
                              used, total, measured)
            } else {
                text = String(format: String(localized: "%@ / %@ 个 token"), used, total)
            }
        } else {
            // Old rows predate the window calibration; the used count is
            // still a real measurement, so show it alone rather than a
            // dangling denominator.
            text = String(format: String(localized: "已用 %@ token"), used)
        }
        return Text(text)
            .font(.system(size: 12))
            .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
            .monospacedDigit()
    }

    private static func measuredTime(_ iso: String?) -> String? {
        guard let iso, !iso.isEmpty else { return nil }
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        guard let date = precise.date(from: iso) ?? plain.date(from: iso) else { return nil }
        let time = DateFormatter()
        time.locale = .current
        time.dateStyle = .none
        time.timeStyle = .short
        return time.string(from: date)
    }
}

/// The proportional segmented bar. Categories fill the window in order; free
/// space and the compaction buffer keep the muted tone; whatever is left over
/// is the track itself.
struct ContextUsageMeter: View {
    let usage: V2ContextUsage
    @Environment(\.colorScheme) private var colorScheme

    /// Sampled from the official Usage page (dark mode): #3E78CE fill over a
    /// #0B1D40 track. The light track keeps the same hue at low opacity.
    private var fill: Color { Color(red: 62 / 255, green: 120 / 255, blue: 206 / 255) }
    private var track: Color {
        colorScheme == .dark
            ? Color(red: 11 / 255, green: 29 / 255, blue: 64 / 255)
            : fill.opacity(0.16)
    }

    private static let palette: [Color] = [
        Color(red: 33 / 255, green: 86 / 255, blue: 162 / 255),
        Color(red: 29 / 255, green: 158 / 255, blue: 117 / 255),
        Color(red: 239 / 255, green: 159 / 255, blue: 39 / 255),
        Color(red: 138 / 255, green: 108 / 255, blue: 208 / 255),
        Color(red: 74 / 255, green: 144 / 255, blue: 226 / 255),
        Color(red: 216 / 255, green: 90 / 255, blue: 48 / 255),
        Color(red: 99 / 255, green: 153 / 255, blue: 34 / 255),
        Color(red: 150 / 255, green: 150 / 255, blue: 150 / 255),
    ]

    static func tone(for category: V2ContextUsageCategory, index: Int) -> Color {
        if category.isFreeOrBuffer {
            return Color.secondary.opacity(0.35)
        }
        return palette[index % palette.count]
    }

    var body: some View {
        GeometryReader { proxy in
            let categories = usage.visibleCategories
            if categories.isEmpty {
                // Summary-only / estimate: there is no per-category split, so
                // the bar still has to show the measured share of the window.
                ZStack(alignment: .leading) {
                    Capsule().fill(track)
                    Capsule()
                        .fill(fill)
                        .frame(width: proxy.size.width * CGFloat(min(max(usage.fraction ?? 0, 0), 1)))
                }
            } else {
                // The runtime's rows can sum past the nominal window (different
                // accounting between summary and breakdown); scale by whichever
                // is larger so the bar never overflows or clips.
                let categoryTotal = categories.reduce(0) { $0 + $1.tokens }
                let total = max(usage.maxTokens ?? usage.totalTokens, categoryTotal, 1)
                HStack(spacing: 1) {
                    ForEach(categories.indices, id: \.self) { index in
                        let category = categories[index]
                        Rectangle()
                            .fill(Self.tone(for: category, index: index))
                            .frame(
                                width: max(
                                    0,
                                    CGFloat(category.tokens) / CGFloat(total) * proxy.size.width
                                )
                            )
                    }
                    Spacer(minLength: 0)
                }
                .background(Capsule().fill(track))
                .clipShape(Capsule())
            }
        }
        .frame(height: 7)
        .accessibilityHidden(true)
    }
}

private struct ContextUsageRow: View {
    let label: String
    let tokens: Int
    let total: Int
    let tone: Color

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(tone)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.system(size: 13))
                .lineLimit(1)
            Spacer()
            Text(ContextTokenFormat.wan(tokens))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text(share)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 46, alignment: .trailing)
        }
    }

    private var share: String {
        guard total > 0 else { return "—" }
        let percent = Double(tokens) / Double(total) * 100
        if percent < 0.1 { return "<0.1%" }
        return String(format: "%.1f%%", percent)
    }
}

/// The grouped detail lists the CLI reports alongside the categories.
private struct ContextUsageGroups: View {
    let usage: V2ContextUsage
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !usage.mcpTools.isEmpty {
            group(String(localized: "MCP 工具"), tokens: sum(usage.mcpTools.map(\.tokens))) {
                ForEach(usage.mcpTools.indices, id: \.self) { index in
                    let tool = usage.mcpTools[index]
                    item(label: "\(tool.serverName) · \(tool.name)", tokens: tool.tokens)
                }
            }
        }
        if !usage.memoryFiles.isEmpty {
            group(String(localized: "记忆文件"), tokens: sum(usage.memoryFiles.map(\.tokens))) {
                ForEach(usage.memoryFiles.indices, id: \.self) { index in
                    let file = usage.memoryFiles[index]
                    item(label: file.path, tokens: file.tokens, isPath: true)
                }
            }
        }
        if !usage.agents.isEmpty {
            group(String(localized: "自定义智能体"), tokens: sum(usage.agents.map(\.tokens))) {
                ForEach(usage.agents.indices, id: \.self) { index in
                    let agent = usage.agents[index]
                    item(label: agent.agentType, tokens: agent.tokens)
                }
            }
        }
        if !usage.skills.isEmpty {
            group(String(localized: "Skills"), tokens: sum(usage.skills.map(\.tokens))) {
                ForEach(usage.skills.indices, id: \.self) { index in
                    let skill = usage.skills[index]
                    item(label: skill.name, tokens: skill.tokens)
                }
            }
        }
    }

    private func sum(_ values: [Int]) -> Int { values.reduce(0, +) }

    private func group<Content: View>(
        _ title: String,
        tokens: Int,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) { content() }
                .padding(.top, 6)
                .padding(.leading, 2)
        } label: {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                Spacer()
                Text("\(ContextTokenFormat.wan(tokens))")
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
            }
        }
        .tint(AppTheme.composerSecondaryGlyph(colorScheme))
    }

    private func item(label: String, tokens: Int, isPath: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 13, design: isPath ? .monospaced : .default))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Text(ContextTokenFormat.wan(tokens))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(AppTheme.composerSecondaryGlyph(colorScheme))
        }
    }
}
