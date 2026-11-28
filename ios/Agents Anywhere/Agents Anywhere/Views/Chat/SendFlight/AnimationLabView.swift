import SwiftUI
import UIKit

/// The hidden animation lab: the composer easter egg `/1013`. It edits
/// `SendFlightTuning` at runtime so the send flight can be tuned on a real
/// device without a rebuild. Every value starts at the shipped constant;
/// "重置" returns to exactly the production animation.
struct AnimationLabView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SendFlightMotionStyle.storageKey)
    private var styleRaw = SendFlightMotionStyle.flyIn.rawValue
    @State private var tuning = SendFlightTuning.current
    @State private var replayTick = 0

    private var style: SendFlightMotionStyle {
        SendFlightMotionStyle(rawValue: styleRaw) ?? .flyIn
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("发送动画", selection: $styleRaw) {
                        Text("飞入列表").tag(SendFlightMotionStyle.flyIn.rawValue)
                        Text("列表内弹出").tag(SendFlightMotionStyle.popInList.rawValue)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("动画")
                } footer: {
                    Text("参数只影响本机；不改代码就是当前线上效果。")
                }

                Section("飞入列表") {
                    slider("时长", $tuning.duration,
                           SendFlightTuning.Limits.duration, step: 0.01,
                           format: { String(format: "%.2f s", $0) })
                    slider("回弹", $tuning.bounce,
                           SendFlightTuning.Limits.bounce, step: 0.01,
                           format: { String(format: "%.2f", $0) })
                    slider("曲线横向", $tuning.controlX,
                           SendFlightTuning.Limits.control, step: 0.01,
                           format: { String(format: "%.2f", $0) })
                    slider("曲线纵向", $tuning.controlY,
                           SendFlightTuning.Limits.control, step: 0.01,
                           format: { String(format: "%.2f", $0) })
                    slider("气泡淡入", $tuning.fillDuration,
                           SendFlightTuning.Limits.fill, step: 0.01,
                           format: { String(format: "%.2f s", $0) })
                    slider("起抬位置", $tuning.launchY,
                           SendFlightTuning.Limits.launchY, step: 1,
                           format: { $0 <= 0 ? "立即" : "y=\(Int($0))" })
                    slider("落地等待", $tuning.landingDelay,
                           SendFlightTuning.Limits.landing, step: 0.01,
                           format: { String(format: "%.2f s", $0) })
                }

                Section("列表内弹出") {
                    slider("时长", $tuning.popResponse,
                           SendFlightTuning.Limits.popResponse, step: 0.01,
                           format: { String(format: "%.2f s", $0) })
                    slider("阻尼", $tuning.popDamping,
                           SendFlightTuning.Limits.popDamping, step: 0.01,
                           format: { String(format: "%.2f", $0) })
                    slider("起始缩放", $tuning.popScale,
                           SendFlightTuning.Limits.popScale, step: 0.01,
                           format: { String(format: "%.2f", $0) })
                    slider("起始位移", $tuning.popOffset,
                           SendFlightTuning.Limits.popOffset, step: 1,
                           format: { String(format: "%.0f pt", $0) })
                }

                Section("预览") {
                    AnimationLabPreview(tuning: tuning, style: style,
                                        replayTick: replayTick)
                        .frame(height: 180)
                    Button {
                        replayTick &+= 1
                    } label: {
                        Label("重播", systemImage: "play.fill")
                    }
                }

                Section {
                    Button("重置为默认") {
                        tuning = SendFlightTuning()
                        tuning.save()
                        replayTick &+= 1
                    }
                    Button("复制当前参数") {
                        UIPasteboard.general.string = tuning.summary
                    }
                }
            }
            .navigationTitle("动画实验室")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onChange(of: tuning) { _, value in
                value.save()
            }
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>,
                        _ range: ClosedRange<Double>, step: Double,
                        format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value.wrappedValue))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
        .padding(.vertical, 2)
    }
}

/// A small replay stage for the tuned course. It uses the production spring
/// and path (`SendFlightCourse`) so the preview and the real send share one
/// curve.
private struct AnimationLabPreview: View {
    let tuning: SendFlightTuning
    let style: SendFlightMotionStyle
    let replayTick: Int
    @State private var start: Date?
    @State private var popShown = true

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let startPoint = CGPoint(x: width * 0.20, y: height * 0.74)
            let endPoint = CGPoint(x: width * 0.70, y: height * 0.26)
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
                Capsule()
                    .fill(Color(.systemBackground))
                    .overlay {
                        Text("你好").font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(width: width * 0.30, height: 34)
                    .position(x: startPoint.x, y: startPoint.y)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.35),
                                  style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: width * 0.34, height: 40)
                    .position(x: endPoint.x, y: endPoint.y)
                if style == .flyIn, let start {
                    TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
                        let progress = SendFlightCourse.spring(
                            context.date.timeIntervalSince(start),
                            duration: tuning.duration, bounce: tuning.bounce)
                        let control = CGPoint(
                            x: startPoint.x + (endPoint.x - startPoint.x) * CGFloat(tuning.controlX),
                            y: startPoint.y + (endPoint.y - startPoint.y) * CGFloat(tuning.controlY))
                        let point = SendFlightCourse.bezier(
                            startPoint, control, endPoint, progress)
                        bubble(width: width)
                            .position(point)
                    }
                } else if style == .popInList {
                    bubble(width: width)
                        .scaleEffect(popShown ? 1 : CGFloat(tuning.popScale))
                        .opacity(popShown ? 1 : 0)
                        .offset(y: popShown ? 0 : CGFloat(tuning.popOffset))
                        .position(endPoint)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .onAppear { replay() }
        .onChange(of: replayTick) { _, _ in replay() }
    }

    private func bubble(width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.accentColor.opacity(0.9))
            .overlay {
                Text("你好").font(.subheadline).foregroundStyle(.white)
            }
            .frame(width: width * 0.30, height: 36)
    }

    private func replay() {
        start = Date()
        popShown = false
        DispatchQueue.main.async {
            withAnimation(.spring(response: tuning.popResponse,
                                  dampingFraction: tuning.popDamping)) {
                popShown = true
            }
        }
    }
}
