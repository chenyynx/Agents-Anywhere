import SwiftUI

/// The cue a popup plays as it appears.
enum PopupHapticStyle {
    /// Confirming a destructive or irreversible step, or reporting a failure.
    case warning
    /// A success notice.
    case success
    /// A popup the user asked for: a rename field, an explanation.
    case prompt

    fileprivate var feedback: SensoryFeedback {
        switch self {
        case .warning: .warning
        case .success: .impact(weight: .light)
        case .prompt: .selection
        }
    }
}

extension View {
    /// Every popup vibrates (user rule, 2026-12-05). Attach beside the
    /// `.alert` / `.confirmationDialog` and pass the same condition its
    /// `isPresented` binding reads. The cue plays once on the rising edge,
    /// through `HapticGate.claimPopupHaptic()`, so a popup that re-presents buzzes
    /// once and passive status cues stay out of its way.
    func popupHaptic(_ isPresented: Bool, _ style: PopupHapticStyle = .warning) -> some View {
        sensoryFeedback(style.feedback, trigger: isPresented) { old, new in
            !old && new && HapticGate.claimPopupHaptic()
        }
    }
}
