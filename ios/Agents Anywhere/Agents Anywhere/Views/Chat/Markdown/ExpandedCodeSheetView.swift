import SwiftUI
import UIKit

/// The official Claude iOS expanded-code page — what the code card's ↗ opens.
///
/// Everything here is measured from the 2026-12-05 device captures (light,
/// dark, wrap on/off, overflow menu); the type-level source is
/// `ClaudeTranscriptUI.ExpandedCodeView` in 1.261123.51:
/// `NavigationStack` + `DocumentView` + `CopyButton` + `CodeDocumentMenu`.
///
/// The page is composition only: the Liquid Glass controls, fixed official
/// artwork, checkable glass menu and line-numbered document live in shared
/// components, so this page never re-derives icon/font/glass details.
struct ExpandedCodeSheetView: View {
    let code: String
    let language: String?
    var onClose: () -> Void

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

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView(.vertical) {
                CodeDocumentView(
                    code: code,
                    wrapsLines: wrapsLines,
                    showsLineNumbers: showsLineNumbers)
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
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(ChatPalette.codeSheetInk.color)
                .lineLimit(1)
                .padding(.horizontal, 128)

            HStack(spacing: 0) {
                GlassCircleIconButton(systemName: "xmark", diameter: 44, iconSize: 17) {
                    onClose()
                }
                .foregroundStyle(ChatPalette.codeSheetInk.color)
                .accessibilityLabel(String(localized: "关闭"))
                Spacer(minLength: 0)
                actionCapsule
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 44)
        .padding(.top, 16)
    }

    private var actionCapsule: some View {
        GlassActionCapsule {
            Button(action: copyCode) {
                AnthropiconArtwork(
                    copied ? "anthropicon.check" : "anthropicon.copy",
                    side: copied ? 15 : 18)
                    .foregroundStyle(ChatPalette.codeSheetInk.color)
                    .frame(width: 49.5, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copied
                ? String(localized: "已复制")
                : String(localized: "复制代码"))
        } trailing: {
            Button(action: toggleMenu) {
                AnthropiconArtwork("anthropicon.dotsHorizontal", side: 18)
                    .foregroundStyle(ChatPalette.codeSheetInk.color)
                    .frame(width: 49.5, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "更多"))
        }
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
        CheckableGlassMenu(items: [
            CheckableGlassMenuItem(title: String(localized: "自动换行"), isOn: wrapsLines) {
                wrapsLines.toggle()
                dismissMenu()
            },
            CheckableGlassMenuItem(title: String(localized: "行号"), isOn: showsLineNumbers) {
                showsLineNumbers.toggle()
                dismissMenu()
            },
        ])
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
