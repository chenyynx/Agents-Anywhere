import SwiftUI

struct SheetCloseButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let action: () -> Void

    var body: some View {
        Button(role: .close, action: action) {
            // The official toolbar X ink measures 41x42 px at 3x (13.7x14 pt).
            // The asset's viewBox carries padding, so framing the viewBox at
            // 14 renders 38 px of ink; 15.5 lands on the official 41 px
            // (pp 2026-12-05).
            Image("anthropicon.x")
                .resizable()
                .scaledToFit()
                .frame(width: 15.5, height: 15.5)
                .foregroundStyle(AppTheme.text300(colorScheme))
        }
        .accessibilityLabel(Text(String(localized: "Close")))
        .keyboardShortcut(.cancelAction)
    }
}

/// The official sheet back chevron measures 7.3 x 12.7 pt — a 14 pt
/// `chevron.left`, not the system back item's larger glyph. Pages that hide
/// the system back (to match it) use this button instead.
struct SheetBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.primary)
        }
        .accessibilityLabel(Text(String(localized: "Back")))
    }
}

/// Sheet dismissal always uses the same leading X. Native navigation continues
/// to own the separate Back action on pushed pages.
struct SheetCloseToolbar: ToolbarContent {
    var disabled = false
    let action: () -> Void
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            SheetCloseButton(action: action).disabled(disabled)
        }
    }
}

struct SheetEditorToolbar: ToolbarContent {
    var saveTitle = String(localized: "Save")
    var isWorking = false
    var saveDisabled = false
    let onCancel: () -> Void
    let onSave: () -> Void
    var body: some ToolbarContent {
        SheetCloseToolbar(disabled: isWorking, action: onCancel)
        SheetSaveToolbar(saveTitle: saveTitle, isWorking: isWorking, saveDisabled: saveDisabled, onSave: onSave)
    }
}

/// Pushed editors keep the system Back button and interactive pop gesture.
struct SheetSaveToolbar: ToolbarContent {
    var saveTitle = String(localized: "Save")
    var isWorking = false
    var saveDisabled = false
    let onSave: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button(role: .confirm, action: onSave) {
                Text(saveTitle).opacity(isWorking ? 0 : 1)
                    .overlay { if isWorking { ProgressView().controlSize(.small) } }
            }
            .disabled(isWorking || saveDisabled).keyboardShortcut("s", modifiers: .command)
        }
    }
}

extension View {
    func confirmDiscardChanges(_ isPresented: Binding<Bool>, onDiscard: @escaping () -> Void) -> some View {
        confirmationDialog(String(localized: "Discard unsaved changes?"), isPresented: isPresented, titleVisibility: .visible) {
            Button(String(localized: "Discard changes"), role: .destructive, action: onDiscard)
            Button(String(localized: "Keep editing"), role: .cancel) {}
        }
        .popupHaptic(isPresented.wrappedValue)
    }
}
