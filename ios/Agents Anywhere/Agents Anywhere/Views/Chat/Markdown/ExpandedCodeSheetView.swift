import SwiftUI
import UIKit

/// The official Claude iOS expanded-code page — what the code card's ↗ opens.
///
/// Everything here is measured from the 2026-12-05 device captures (light,
/// dark, wrap on/off, overflow menu); the type-level source is
/// `ClaudeTranscriptUI.ExpandedCodeView` in 1.261123.51:
/// `NavigationStack` + `DocumentView` + `CopyButton` + `CodeDocumentMenu`.
///
/// Geometry (pt): page sheet top 59, corner radius ~36, header inset 16 with a
/// 44 pt circle and a 99×44 capsule, code left 39.3, line numbers right 21,
/// first code ink 90 below the sheet top. See
/// `EVIDENCE/round31-expanded-code-sheet-20261205.md` in the RE corpus.
struct ExpandedCodeSheetView: View {
    let code: String
    let language: String?
    var onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    /// The two menu toggles persist across presentations (the official
    /// `CodeDocumentStyle` keeps `_savedWrapsLines` / `_savedShowsLineNumbers`
    /// as `EnvironmentDefault<Bool>`).
    @AppStorage("aa.codeSheet.wrapsLines") private var wrapsLines = false
    @AppStorage("aa.codeSheet.showsLineNumbers") private var showsLineNumbers = true

    @State private var menuOpen = false
    @State private var copied = false
    @State private var copyTick = 0

    private var title: String {
        if let language, !language.isEmpty { return language }
        return String(localized: "代码")
    }

    private var lines: [String] { CodeSheetLayout.lines(of: code) }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView(.vertical) {
                codeDocument
                    .padding(.top, 26)
                    .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(ChatPalette.codeSheetBackground.color)
        .overlay(alignment: .topTrailing) {
            if menuOpen { menuLayer }
        }
        .sensoryFeedback(.selection, trigger: copyTick)
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .milliseconds(1800))
            copied = false
        }
        // A page-style sheet, exactly like `presentationSizing(.page)` in the
        // official `ExpandedCodeView`. Inert when a UIKit host presents us.
        .presentationSizing(.page)
        .presentationCornerRadius(36)
        .presentationDragIndicator(.hidden)
        .presentationBackground(ChatPalette.codeSheetBackground.color)
    }

    // MARK: Header

    private var header: some View {
        ZStack {
            Text(title)
                .font(.headline)
                .foregroundStyle(ChatPalette.codeSheetInk.color)
                .lineLimit(1)
                .padding(.horizontal, 128)

            HStack(spacing: 0) {
                closeButton
                Spacer(minLength: 0)
                actionCapsule
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 44)
        .padding(.top, 16)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            AppSymbol("xmark", size: 15)
                .foregroundStyle(ChatPalette.codeSheetInk.color)
                .frame(width: 44, height: 44)
                .background {
                    Circle()
                        .fill(ChatPalette.codeSheetControlFill.color)
                        .overlay {
                            if colorScheme == .dark {
                                Circle().strokeBorder(
                                    LinearGradient(
                                        colors: [.white.opacity(0.22), .white.opacity(0.03)],
                                        startPoint: .top,
                                        endPoint: .bottom),
                                    lineWidth: 1)
                            } else {
                                Circle().strokeBorder(
                                    ChatPalette.codeSheetControlBorder.color,
                                    lineWidth: 1 / displayScale)
                            }
                        }
                        .shadow(
                            color: .black.opacity(colorScheme == .dark ? 0.38 : 0.07),
                            radius: colorScheme == .dark ? 14 : 10,
                            y: colorScheme == .dark ? 6 : 3)
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "关闭"))
    }

    private var actionCapsule: some View {
        HStack(spacing: 0) {
            Button(action: copyCode) {
                AppSymbol(copied ? "anthropicon.check" : "anthropicon.copy", size: 18)
                    .foregroundStyle(ChatPalette.codeSheetInk.color)
                    .frame(width: 49.5, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied ? String(localized: "已复制") : String(localized: "复制代码"))

            Button(action: toggleMenu) {
                AppSymbol("anthropicon.dotsHorizontal", size: 18)
                    .foregroundStyle(ChatPalette.codeSheetInk.color)
                    .frame(width: 49.5, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "更多"))
        }
        .frame(width: 99, height: 44)
        .background {
            Capsule()
                .fill(ChatPalette.codeSheetControlFill.color)
                .overlay {
                    if colorScheme == .dark {
                        Capsule().strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.22), .white.opacity(0.03)],
                                startPoint: .top,
                                endPoint: .bottom),
                            lineWidth: 1)
                    } else {
                        Capsule().strokeBorder(
                            ChatPalette.codeSheetControlBorder.color,
                            lineWidth: 1 / displayScale)
                    }
                }
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.38 : 0.07),
                    radius: colorScheme == .dark ? 14 : 10,
                    y: colorScheme == .dark ? 6 : 3)
        }
    }

    // MARK: Code document

    private var codeDocument: some View {
        let lines = self.lines
        let numbers = showsLineNumbers
        let gutter = CodeSheetLayout.gutter(lineCount: lines.count)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if numbers {
                        Text(String(index + 1))
                            .font(.custom("JetBrainsMono-Regular", size: 11))
                            .foregroundStyle(ChatPalette.codeSheetLineNumber.color)
                            .frame(width: gutter.width, alignment: .trailing)
                            .padding(.leading, gutter.leading)
                            .padding(.trailing, gutter.gap)
                            .accessibilityHidden(true)
                    }

                    // The official type makes the gutter optional; with the
                    // menu's 「行号」 off we collapse it and let the code use the
                    // content leading. (No off-state capture exists, so this
                    // placement is inferred.)
                    codeLine(line)
                        .padding(.leading, numbers ? 0 : CodeSheetLayout.contentLeading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.trailing, 20)
        .environment(\.layoutDirection, .leftToRight)
        .textSelection(.enabled)
    }

    private func codeLine(_ line: String) -> some View {
        Text(line.isEmpty ? " " : line)
            .font(.custom("JetBrainsMono-Regular", size: 13))
            .foregroundStyle(ChatPalette.codeSheetInk.color)
            .fixedSize(horizontal: !wrapsLines, vertical: true)
            .frame(maxWidth: wrapsLines ? CGFloat.infinity : nil, alignment: .leading)
            .frame(minHeight: 17.5, alignment: .topLeading)
            .multilineTextAlignment(.leading)
    }

    // MARK: Overflow menu

    private var menuLayer: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture(perform: dismissMenu)

            menuPanel
                .padding(.top, 16)
                .padding(.trailing, 16)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
        }
    }

    private var menuPanel: some View {
        VStack(spacing: 0) {
            menuRow(String(localized: "自动换行"), isOn: wrapsLines) {
                wrapsLines.toggle()
            }
            menuRow(String(localized: "行号"), isOn: showsLineNumbers) {
                showsLineNumbers.toggle()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(width: 248, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 40, style: .continuous)
                .fill(ChatPalette.codeSheetMenuFill.color)
                .shadow(
                    color: .black.opacity(colorScheme == .dark ? 0.5 : 0.16),
                    radius: 24,
                    y: 10)
        }
        // Keep taps inside the panel from reaching the header capsule that
        // the panel covers (the official menu overlays the control).
        .contentShape(RoundedRectangle(cornerRadius: 40, style: .continuous))
    }

    private func menuRow(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismissMenu()
        } label: {
            HStack(spacing: 13) {
                AppSymbol("anthropicon.check", size: 9)
                    .foregroundStyle(ChatPalette.codeSheetInk.color)
                    .opacity(isOn ? 1 : 0)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(ChatPalette.codeSheetInk.color)
                Spacer(minLength: 0)
            }
            .frame(height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? String(localized: "已开启") : String(localized: "已关闭"))
    }

    private func toggleMenu() {
        withAnimation(.snappy(duration: 0.16)) {
            menuOpen.toggle()
        }
    }

    private func dismissMenu() {
        withAnimation(.snappy(duration: 0.16)) {
            menuOpen = false
        }
    }

    // MARK: Actions

    private func copyCode() {
        UIPasteboard.general.string = code
        copied = true
        copyTick += 1
    }
}

// MARK: - UIKit presentation

/// Presents the sheet from the TextKit code card, which has no SwiftUI
/// presentation context of its own. The nearest view controller owns the
/// page sheet; the corner radius and background match the capture.
@MainActor
enum ExpandedCodeSheetPresenter {
    static func present(code: String, language: String?, from view: UIView) {
        guard let presenter = view.nearestViewController else { return }
        guard presenter.presentedViewController == nil else { return }

        let model = ExpandedCodeSheetModel()
        let host = UIHostingController(
            rootView: ExpandedCodeSheetHost(code: code, language: language, model: model))
        model.host = host

        host.modalPresentationStyle = .pageSheet
        host.view.backgroundColor = ChatPalette.codeSheetBackground.uiColor
        if let sheet = host.sheetPresentationController {
            sheet.preferredCornerRadius = 36
            sheet.prefersGrabberVisible = false
            sheet.largestUndimmedDetentIdentifier = nil
        }
        presenter.present(host, animated: true)
    }
}

@MainActor
final class ExpandedCodeSheetModel {
    weak var host: UIViewController?

    func close() {
        host?.dismiss(animated: true)
    }
}

private struct ExpandedCodeSheetHost: View {
    let code: String
    let language: String?
    let model: ExpandedCodeSheetModel

    var body: some View {
        ExpandedCodeSheetView(code: code, language: language) {
            model.close()
        }
    }
}

private extension UIView {
    /// The responder chain from a cell's subview reaches the owning view
    /// controller; that controller is the one that can present the sheet.
    var nearestViewController: UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let controller = current as? UIViewController { return controller }
            responder = current.next
        }
        return nil
    }
}
