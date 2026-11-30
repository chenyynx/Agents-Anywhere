import SwiftUI
import UIKit

/// The UIKit editing surface behind the Wiki note editor.
///
/// A plain-text TextKit 2 `UITextView`. SwiftUI owns the document and the
/// caret (`text` / `selection`); this wrapper mirrors them in both directions.
///
/// While an IME composition is active (`markedTextRange != nil`) the candidate
/// bar owns both the text and the selection, so nothing is written back or
/// reset — replacing provisional text cancels the composition mid-word.
struct WikiMarkdownEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    var isEditable: Bool
    var isFocused: Bool
    var onFocusChange: (Bool) -> Void
    var onNewline: ((String, NSRange) -> WikiMarkdownEditing.Replacement?)?

    @Environment(\.colorScheme) private var scheme

    /// The note body is set in the official UI face; the system face is the
    /// fallback when the variable font is not bundled.
    private static let editorFont: UIFont = {
        UIFont(name: SettingsStyle.fontName, size: 15) ?? .systemFont(ofSize: 15)
    }()

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.isOpaque = false
        // The page itself is the paper; the editor only insets its text, with
        // the same 18/10/12 frame the reader used.
        view.textContainerInset = UIEdgeInsets(top: 10, left: 18, bottom: 12, right: 18)
        view.textContainer.lineFragmentPadding = 0
        view.contentInset = .zero
        view.keyboardDismissMode = .interactive
        view.isScrollEnabled = true
        view.isEditable = isEditable
        view.font = Self.editorFont
        view.textColor = UIColor(WikiStyle.ink(scheme))
        view.tintColor = UIColor(WikiStyle.accent)
        // The note is Markdown source: smart punctuation would rewrite the
        // syntax as it is typed (curly quotes, an em dash out of YAML `---`).
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.text = text
        view.selectedRange = clamp(selection, to: text)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        view.isEditable = isEditable

        // Never touch provisional text, its selection or its font while UIKit
        // is still composing it: the candidate bar mirrors that running state,
        // and a font swap re-lays the inline candidates.
        if view.markedTextRange == nil {
            view.font = Self.editorFont
            view.textColor = UIColor(WikiStyle.ink(scheme))
            view.tintColor = UIColor(WikiStyle.accent)
            let caret = clamp(selection, to: text)
            if view.text != text {
                // An external edit (toolbar, link completion, attachment)
                // replaces the document; keep the bounded caret.
                view.text = text
                view.selectedRange = caret
            } else if !view.isFirstResponder, view.selectedRange != caret {
                // A focused editor's selection belongs to the user and moves
                // through the delegate; a resting one takes the bound caret.
                view.selectedRange = caret
            }
        }

        // `resignFirstResponder` returns before the keyboard is actually gone.
        // Driving the responder again during that window re-enters UIKit's
        // teardown (see the composer's b1678 freeze); let the finish land.
        guard !context.coordinator.isEndingEditing else { return }
        if isFocused {
            if !view.isFirstResponder { view.becomeFirstResponder() }
        } else if view.isFirstResponder {
            view.resignFirstResponder()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private func clamp(_ range: NSRange, to text: String) -> NSRange {
        let length = (text as NSString).length
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: WikiMarkdownEditor
        /// True from `textViewShouldEndEditing` until the finish lands.
        var isEndingEditing = false

        init(_ parent: WikiMarkdownEditor) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            guard textView.markedTextRange == nil else { return }
            let text = textView.text ?? ""
            if parent.text != text { parent.text = text }
            if parent.selection != textView.selectedRange {
                parent.selection = textView.selectedRange
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            // Mid-composition the selection is the candidate bar's, not the
            // document's.
            guard textView.markedTextRange == nil else { return }
            let caret = textView.selectedRange
            if parent.selection != caret { parent.selection = caret }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            // A cancelled interactive dismissal resumes editing without ever
            // reaching `didEndEditing`; the guard must not survive it.
            isEndingEditing = false
            // A focus SwiftUI itself just drove already has the right state;
            // only a user-driven begin needs the callback.
            if !parent.isFocused { parent.onFocusChange(true) }
        }

        func textViewShouldEndEditing(_ textView: UITextView) -> Bool {
            isEndingEditing = true
            return true
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            isEndingEditing = false
            if parent.isFocused { parent.onFocusChange(false) }
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            // Return belongs to the IME while a composition is provisional.
            guard textView.markedTextRange == nil, text == "\n" else { return true }
            guard let replacement = parent.onNewline?(textView.text ?? "", textView.selectedRange) else {
                return true
            }
            textView.text = replacement.text
            textView.selectedRange = replacement.selection
            // A programmatic text assignment does not call the delegate, so a
            // replacement that swallows the Return still reaches SwiftUI.
            parent.text = replacement.text
            parent.selection = replacement.selection
            return false
        }
    }
}
