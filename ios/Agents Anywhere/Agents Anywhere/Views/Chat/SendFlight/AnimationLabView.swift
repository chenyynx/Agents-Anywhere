import SwiftUI
import UIKit

/// The hidden animation lab: the composer easter egg `/1013`. It edits
/// `SendFlightTuning` at runtime so the send flight can be tuned on a real
/// device without a rebuild. The page follows the settings design system
/// (`SettingsStyle` / `SettingsScreen`) so it reads as part of the app; every
/// value starts at the shipped constant and "重置" returns to it.
struct AnimationLabView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(SendFlightMotionStyle.storageKey)
    private var styleRaw = SendFlightMotionStyle.flyIn.rawValue
    @State private var tuning = SendFlightTuning.current
    @State private var replayTick = 0
    @State private var copied = false
    @State private var saveTask: Task<Void, Never>?

    private var style: SendFlightMotionStyle {
        SendFlightMotionStyle(rawValue: styleRaw) ?? .flyIn
    }

    var body: some View {
        NavigationStack {
            SettingsScreen(title: "动画实验室", close: { dismiss() }) {
                heroCard
                styleCard
                flyCard
                popCard
                actionsCard
                Text("在输入框发送 /1013 可以再打开这里。")
                    .font(SettingsStyle.text(13))
                    .foregroundStyle(SettingsStyle.header(colorScheme))
                    .padding(.leading, 20)
            }
        }
        .onDisappear {
            saveTask?.cancel()
            tuning.save()
        }
    }

    // MARK: - Hero

    private var heroCard: some View {
        SettingsSection {
            SettingsRowContainer(verticalPadding: 18) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("这都被你找到啦？")
                        .font(.custom(CodePageTheme.serifFontName, size: 24,
                                      relativeTo: .title2))
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                    Text("这里是发送气泡的调校台。参数只影响这台设备，改坏了点「重置为默认」就好。")
                        .font(SettingsStyle.text(14))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            SettingsRowDivider(leading: SettingsStyle.rowPadding)
            SettingsRowContainer(verticalPadding: 14) {
                AnimationLabPreview(tuning: tuning, style: style,
                                    replayTick: replayTick)
                    .frame(height: 190)
            }
            SettingsRowDivider(leading: SettingsStyle.rowPadding)
            SettingsRowContainer(verticalPadding: 10) {
                HStack {
                    Text("按当前参数播一遍")
                        .font(SettingsStyle.text(14))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    Spacer(minLength: 12)
                    Button {
                        replayTick &+= 1
                    } label: {
                        Label("重播", systemImage: "play.fill")
                            .font(SettingsStyle.text(14, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(SettingsStyle.controlTint(colorScheme))
                }
            }
        }
    }

    // MARK: - Style

    private var styleCard: some View {
        SettingsSection("动画") {
            SettingsRowContainer(verticalPadding: 12) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("发送动画")
                        .font(SettingsStyle.text(16))
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                    Picker("发送动画", selection: $styleRaw) {
                        Text("飞入列表").tag(SendFlightMotionStyle.flyIn.rawValue)
                        Text("列表内弹出").tag(SendFlightMotionStyle.popInList.rawValue)
                    }
                    .pickerStyle(.segmented)
                    Text(style == .flyIn
                         ? "气泡从输入框起飞，滑进列表。"
                         : "气泡直接在列表里弹入，不经过输入框。")
                        .font(SettingsStyle.text(13))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Parameters

    private var flyCard: some View {
        SettingsSection("飞入列表") {
            tuningRow("时长", $tuning.duration,
                      SendFlightTuning.Limits.duration, step: 0.01,
                      fine: 0.01, format: secondsFormat)
            divider
            tuningRow("回弹", $tuning.bounce,
                      SendFlightTuning.Limits.bounce, step: 0.01,
                      fine: 0.01, format: plainFormat)
            divider
            tuningRow("曲线横向", $tuning.controlX,
                      SendFlightTuning.Limits.control, step: 0.01,
                      fine: 0.01, format: plainFormat)
            divider
            tuningRow("曲线纵向", $tuning.controlY,
                      SendFlightTuning.Limits.control, step: 0.01,
                      fine: 0.01, format: plainFormat)
            divider
            tuningRow("气泡淡入", $tuning.fillDuration,
                      SendFlightTuning.Limits.fill, step: 0.01,
                      fine: 0.01, format: secondsFormat)
            divider
            tuningRow("起抬位置", $tuning.launchY,
                      SendFlightTuning.Limits.launchY, step: 1,
                      fine: 5) { value in
                value <= 0 ? "立即" : "y=\(Int(value))"
            }
            divider
            tuningRow("落地等待", $tuning.landingDelay,
                      SendFlightTuning.Limits.landing, step: 0.01,
                      fine: 0.01, format: secondsFormat)
        }
    }

    private var popCard: some View {
        SettingsSection("列表内弹出") {
            tuningRow("时长", $tuning.popResponse,
                      SendFlightTuning.Limits.popResponse, step: 0.01,
                      fine: 0.01, format: secondsFormat)
            divider
            tuningRow("阻尼", $tuning.popDamping,
                      SendFlightTuning.Limits.popDamping, step: 0.01,
                      fine: 0.01, format: plainFormat)
            divider
            tuningRow("起始缩放", $tuning.popScale,
                      SendFlightTuning.Limits.popScale, step: 0.01,
                      fine: 0.01, format: plainFormat)
            divider
            tuningRow("起始位移", $tuning.popOffset,
                      SendFlightTuning.Limits.popOffset, step: 1,
                      fine: 1, format: pointsFormat)
        }
    }

    private var actionsCard: some View {
        SettingsSection {
            SettingsDisclosureRow(icon: "arrow.counterclockwise",
                                  title: "重置为默认",
                                  showsChevron: false) {
                tuning = SendFlightTuning()
                tuning.save()
                copied = false
                replayTick &+= 1
            }
            SettingsRowDivider()
            SettingsDisclosureRow(icon: "doc.on.doc",
                                  title: "复制当前参数",
                                  value: copied ? "已复制" : nil,
                                  showsChevron: false) {
                UIPasteboard.general.string = tuning.summary
                copied = true
            }
        }
    }

    private var divider: some View {
        SettingsRowDivider(leading: SettingsStyle.rowPadding)
    }

    // MARK: - Slider row

    private func tuningRow(_ title: String, _ value: Binding<Double>,
                           _ range: ClosedRange<Double>, step: Double,
                           fine: Double,
                           format: @escaping (Double) -> String) -> some View {
        SettingsRowContainer(verticalPadding: 10) {
            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    Text(title)
                        .font(SettingsStyle.text(16))
                        .foregroundStyle(SettingsStyle.ink(colorScheme))
                    Spacer(minLength: 8)
                    stepButton("minus", enabled: value.wrappedValue > range.lowerBound) {
                        adjust(value, by: -fine, in: range)
                    }
                    Text(format(value.wrappedValue))
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(SettingsStyle.secondary(colorScheme))
                        // Fixed width: a changing value must not resize the
                        // row and bounce the page while a slider is dragged.
                        .frame(width: 78, alignment: .trailing)
                    stepButton("plus", enabled: value.wrappedValue < range.upperBound) {
                        adjust(value, by: fine, in: range)
                    }
                }
                Slider(value: value, in: range, step: step) { editing in
                    if !editing { persist() }
                }
                .tint(SettingsStyle.controlTint(colorScheme))
            }
        }
    }

    private func stepButton(_ symbol: String, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(enabled ? SettingsStyle.ink(colorScheme)
                                         : SettingsStyle.secondary(colorScheme).opacity(0.35))
                .frame(width: 26, height: 26)
                .background(Circle().fill(SettingsStyle.background(colorScheme)))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(Text(symbol == "minus" ? "减小" : "增大"))
    }

    private func adjust(_ value: Binding<Double>, by delta: Double,
                        in range: ClosedRange<Double>) {
        value.wrappedValue = min(max(value.wrappedValue + delta, range.lowerBound),
                                 range.upperBound)
        persist()
    }

    /// Debounced write: dragging a slider fires on every step, and a
    /// synchronous UserDefaults write per step is what made the page hitch.
    private func persist() {
        saveTask?.cancel()
        let value = tuning
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            value.save()
        }
    }

    private func secondsFormat(_ value: Double) -> String {
        String(format: "%.2f s", value)
    }

    private func plainFormat(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    private func pointsFormat(_ value: Double) -> String {
        String(format: "%.0f pt", value)
    }
}

/// The replay stage. It draws the same spring and path as the production
/// flight (`SendFlightCourse`) with the real bubble tokens (`CodePageTheme`),
/// and stops its timeline once the flight ends so dragging a slider never
/// shares the main thread with a 120 Hz animation.
private struct AnimationLabPreview: View {
    let tuning: SendFlightTuning
    let style: SendFlightMotionStyle
    let replayTick: Int
    @State private var start: Date?
    @State private var flying = false
    @State private var popShown = true
    @State private var flightTask: Task<Void, Never>?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let startPoint = CGPoint(x: width * 0.20, y: height * 0.76)
            let endPoint = CGPoint(x: width * 0.70, y: height * 0.24)
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(SettingsStyle.background(colorScheme))
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(SettingsStyle.hairline(colorScheme), lineWidth: 1)
                Capsule()
                    .fill(SettingsStyle.card(colorScheme))
                    .overlay {
                        Text("你好")
                            .font(SettingsStyle.text(14))
                            .foregroundStyle(SettingsStyle.secondary(colorScheme))
                    }
                    .frame(width: width * 0.30, height: 34)
                    .position(x: startPoint.x, y: startPoint.y)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(SettingsStyle.controlTint(colorScheme).opacity(0.35),
                                  style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: width * 0.34, height: 40)
                    .position(x: endPoint.x, y: endPoint.y)
                if style == .flyIn {
                    if flying, let start {
                        TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
                            bubble(width: width)
                                .position(point(start, startPoint, endPoint, context.date))
                        }
                    } else {
                        bubble(width: width).position(endPoint)
                    }
                } else {
                    bubble(width: width)
                        .scaleEffect(popShown ? 1 : CGFloat(tuning.popScale))
                        .opacity(popShown ? 1 : 0)
                        .offset(y: popShown ? 0 : CGFloat(tuning.popOffset))
                        .position(endPoint)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .onAppear { replay() }
        .onChange(of: replayTick) { _, _ in replay() }
    }

    private func point(_ start: Date, _ startPoint: CGPoint,
                       _ endPoint: CGPoint, _ now: Date) -> CGPoint {
        let progress = SendFlightCourse.spring(
            now.timeIntervalSince(start),
            duration: tuning.duration, bounce: tuning.bounce)
        let control = CGPoint(
            x: startPoint.x + (endPoint.x - startPoint.x) * CGFloat(tuning.controlX),
            y: startPoint.y + (endPoint.y - startPoint.y) * CGFloat(tuning.controlY))
        return SendFlightCourse.bezier(startPoint, control, endPoint, progress)
    }

    private func bubble(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: CodePageTheme.userBubbleCornerRadius,
                         style: .continuous)
            .fill(CodePageTheme.userBubbleFill.resolved(for: colorScheme))
            .overlay {
                Text("你好")
                    .font(SettingsStyle.text(14))
                    .foregroundStyle(CodePageTheme.userBubbleText.resolved(for: colorScheme))
            }
            .frame(width: width * 0.30, height: 36)
    }

    private func replay() {
        flightTask?.cancel()
        if style == .flyIn {
            start = Date()
            flying = true
            flightTask = Task {
                try? await Task.sleep(
                    for: .milliseconds(Int((tuning.duration + 0.25) * 1000)))
                guard !Task.isCancelled else { return }
                flying = false
            }
        } else {
            popShown = false
            DispatchQueue.main.async {
                withAnimation(.spring(response: tuning.popResponse,
                                      dampingFraction: tuning.popDamping)) {
                    popShown = true
                }
            }
        }
    }
}
