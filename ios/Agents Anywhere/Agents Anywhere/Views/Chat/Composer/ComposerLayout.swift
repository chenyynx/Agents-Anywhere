import SwiftUI

/// Repositions the composer's subviews, preserving the editor and its IME state.
struct ComposerLayout: Layout {
    let expanded: Bool
    let maximumEditorHeight: CGFloat
    let controls: ChatControlMetrics
    /// Diagnostic-only (`composer.layout`): records pass geometry, never
    /// feeds placement.
    var diagnostics: ComposerDiagnosticsProbe? = nil

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = max(1, proposal.width ?? 350)
        let textHeight = editorHeight(width: width, subviews: subviews)
        let expandedHeight = controls.textInset + textHeight + controls.textToActions
            + controls.touchTarget + controls.expandedBottomInset
        return CGSize(width: width, height: expanded ? expandedHeight : controls.collapsedHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        diagnostics?.layoutPass(proposal: proposal, bounds: bounds,
                                subviewCount: subviews.count, expanded: expanded)
        let button = controls.touchTarget
        let leadingInset = expanded ? controls.expandedContentInset : controls.collapsedLeadingInset
        let trailingInset = expanded ? controls.expandedContentInset : controls.collapsedTrailingInset
        let buttonY = expanded
            ? bounds.maxY - controls.expandedBottomInset - button
            : bounds.midY - button / 2
        // The leading slot is a cluster (plus key + optional model pill), so
        // its width comes from its own ideal size rather than the touch slot.
        let leadingWidth = max(button, subviews[0].sizeThatFits(.init(width: nil, height: button)).width)
        subviews[0].place(at: CGPoint(x: bounds.minX + leadingInset, y: buttonY),
                          proposal: .init(width: leadingWidth, height: button))
        // Trailing controls stack leftward from the right edge in declaration
        // order: send first, then the optional context ring and command menu.
        // Uniform touch slots keep the three centres evenly spaced.
        for index in 2..<subviews.count {
            subviews[index].place(
                at: CGPoint(x: bounds.maxX - trailingInset - button * CGFloat(index - 1), y: buttonY),
                proposal: .init(width: button, height: button))
        }
        let textHeight = editorHeight(width: bounds.width, subviews: subviews)
        let textX = expanded ? controls.textInset : leadingInset + leadingWidth + controls.collapsedTextGap
        subviews[1].place(
            at: CGPoint(x: bounds.minX + textX, y: expanded ? bounds.minY + controls.textInset : bounds.midY - textHeight / 2),
            proposal: .init(width: editorWidth(in: bounds.width, subviews: subviews), height: textHeight)
        )
    }

    private func editorWidth(in width: CGFloat, subviews: Subviews) -> CGFloat {
        // Each trailing control (send, plus any ring/command slots) narrows the
        // collapsed editor by one touch target; the expanded editor keeps its
        // own text inset row.
        let leading = expanded ? controls.expandedContentInset : controls.collapsedLeadingInset
        let trailing = expanded ? controls.expandedContentInset : controls.collapsedTrailingInset
        let trailingControls = CGFloat(max(0, subviews.count - 2)) * controls.touchTarget
        let button = controls.touchTarget
        let leadingWidth = max(button, subviews[0].sizeThatFits(.init(width: nil, height: button)).width)
        return max(1, expanded ? width - controls.textInset * 2
            : width - (leading + leadingWidth + controls.collapsedTextGap)
                - trailing - trailingControls)
    }

    private func editorHeight(width: CGFloat, subviews: Subviews) -> CGFloat {
        min(maximumEditorHeight, subviews[1].sizeThatFits(.init(width: editorWidth(in: width, subviews: subviews), height: nil)).height)
    }
}

/// Diagnostic-only trail for the cold-launch send-key slide (pp 2026-12-04:
/// the key is drawn at the far left first, then slides to its trailing slot).
/// One instance per composer dock; it records and never decides — nothing
/// here feeds layout, state or animation. Not observable, so writing its
/// counters never re-evaluates a body. Each kind (and source) is capped per
/// instance so a long session cannot spam the log.
nonisolated final class ComposerDiagnosticsProbe {
    static let eventCap = 12
    let id = String(UUID().uuidString.prefix(6))
    private var counts: [String: Int] = [:]
    private var layoutPasses = 0
    private var lastLayoutNarrow = false

    static func pt(_ value: CGFloat) -> String { String(format: "%.1f", Double(value)) }
    static func flag(_ value: Bool) -> String { value ? "1" : "0" }

    /// Writes one line unless `kind`/`source` already used its cap.
    func record(_ kind: String, source: String? = nil, _ detail: [String: String]) {
        let key = source.map { "\(kind)/\($0)" } ?? kind
        let used = counts[key, default: 0]
        guard used < Self.eventCap else { return }
        counts[key] = used + 1
        var merged = detail
        merged["composer"] = id
        merged["n"] = String(used + 1)
        if let source { merged["source"] = source }
        ClientDiagnosticsLog.shared.record(kind: kind, detail: merged, dedupe: false)
    }

    /// `composer.layout`: the first pass, every pass narrower than 100 pt,
    /// and the first full-width pass after a narrow one.
    func layoutPass(proposal: ProposedViewSize, bounds: CGRect,
                    subviewCount: Int, expanded: Bool) {
        layoutPasses += 1
        let narrow = bounds.width < 100
        let reason: String?
        if layoutPasses == 1 {
            reason = "first"
        } else if narrow {
            reason = "narrow"
        } else if lastLayoutNarrow {
            reason = "wideAfterNarrow"
        } else {
            reason = nil
        }
        lastLayoutNarrow = narrow
        guard let reason else { return }
        record("composer.layout", [
            "reason": reason,
            "pass": String(layoutPasses),
            "proposalW": proposal.width.map(Self.pt) ?? "nil",
            "proposalH": proposal.height.map(Self.pt) ?? "nil",
            "minX": Self.pt(bounds.minX),
            "width": Self.pt(bounds.width),
            "height": Self.pt(bounds.height),
            "subviews": String(subviewCount),
            "expanded": Self.flag(expanded),
        ])
    }
}
