import SwiftUI
import UIKit

/// The official Claude iOS expanded-code page — what the code card's ↗ opens.
///
/// The type-level source is `ClaudeTranscriptUI.ExpandedCodeView` in
/// 1.261123.51: `NavigationStack` + `DocumentView` + `navigationTitle` +
/// `ToolbarItem { CopyButton }` + `CodeDocumentMenu`. The header is therefore
/// the *system* toolbar — the system supplies the Liquid Glass controls and
/// the menu's pop animation. Colours, fonts and the document metrics come
/// from the 2026-12-05 device captures.
struct ExpandedCodeSheetView: View {
    let code: String
    let language: String?
    var onClose: () -> Void

    /// The two menu toggles persist across presentations (the official
    /// `CodeDocumentStyle` keeps `_savedWrapsLines` / `_savedShowsLineNumbers`
    /// as `EnvironmentDefault<Bool>`).
    @AppStorage("aa.codeSheet.wrapsLines") private var wrapsLines = false
    @AppStorage("aa.codeSheet.showsLineNumbers") private var showsLineNumbers = true

    @State private var copied = false
    @State private var copyTick = 0

    private var title: String {
        if let language, !language.isEmpty { return language }
        return String(localized: "代码")
    }

    var body: some View {
        // The official page is a NavigationStack whose header is the system
        // toolbar (`navigationTitle` + `ToolbarItem { CopyButton }` +
        // `CodeDocumentMenu`). The system supplies the Liquid Glass controls
        // and the menu's pop animation; a hand-drawn header never gets them.
        NavigationStack {
            ScrollView(.vertical) {
                CodeDocumentView(
                    code: code,
                    wrapsLines: wrapsLines,
                    showsLineNumbers: showsLineNumbers)
                    .padding(.top, 26)
                    .padding(.bottom, 24)
            }
            .scrollIndicators(.hidden)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(ChatPalette.codeSheetBackground.color)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(ChatPalette.codeSheetBackground.color, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .regular))
                    }
                    .accessibilityLabel(String(localized: "关闭"))
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(action: copyCode) {
                        AnthropiconArtwork(
                            copied ? "anthropicon.check" : "anthropicon.copy",
                            side: copied ? 15 : 18)
                    }
                    .accessibilityLabel(copied
                        ? String(localized: "已复制")
                        : String(localized: "复制代码"))
                    Menu {
                        Toggle(isOn: $wrapsLines) { Text("自动换行") }
                        Toggle(isOn: $showsLineNumbers) { Text("行号") }
                    } label: {
                        AnthropiconArtwork("anthropicon.dotsHorizontal", side: 18)
                    }
                    .menuOrder(.fixed)
                    .accessibilityLabel(String(localized: "更多"))
                }
            }
        }
        .tint(ChatPalette.codeSheetInk.color)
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
