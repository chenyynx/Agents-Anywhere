import SwiftUI

private struct SidebarDrawerCardDriverKey: EnvironmentKey {
    static let defaultValue: SidebarDrawerCardDriver? = nil
}

extension EnvironmentValues {
    /// Set by the drawer on its content card. A UIKit host inside the card
    /// attaches its surface so the card moves in Core Animation.
    var sidebarDrawerCardDriver: SidebarDrawerCardDriver? {
        get { self[SidebarDrawerCardDriverKey.self] }
        set { self[SidebarDrawerCardDriverKey.self] = newValue }
    }
}

#if canImport(UIKit)
import UIKit

/// Moves the drawer's content card in Core Animation instead of SwiftUI.
///
/// b1891 (probe build, 2026-12-02): every drawer open/close sampled the main
/// thread inside `ViewGraphRootValueUpdater.render` (224 of 522 busy samples)
/// plus `invalidateTransform` / `_UIHostingView.updateTransform`, and the
/// hidden Wiki page's title reported a new global frame on *every* spring
/// frame (`wiki.vault.title.frame`, ~20 lines per motion). The card was a
/// SwiftUI `GeometryEffect`: each interpolated frame re-rendered the root
/// graph and pushed a new transform into the hosted pages, all four of them,
/// visible or not. That is 40–80 ms worst frames on every motion.
///
/// When the card's content is a UIKit host (the tab shell), the host hands
/// its surface view to this driver. The settle spring then runs in the render
/// server (`UIViewPropertyAnimator`, model value written once), and a pan
/// sample is a single layer transform. SwiftUI keeps only the sidebar shade.
@MainActor @Observable
final class SidebarDrawerCardDriver {
    /// True once the card belongs to a UIKit host. The drawer reads it to
    /// stop drawing the card's translation, fill, seam and shadow itself.
    ///
    /// It decides which branch `SidebarDrawerMainCard` / `SidebarDrawerCardMotion`
    /// build around the page, so it must never flip under a mounted page: a
    /// flip moves the content into the other `if` branch, and SwiftUI tears
    /// the whole tab host down and builds it again (b1968/b1939: every cold
    /// launch mounted the session page twice, the second mount at the top of
    /// the window, paged older history there and restored the first mount's
    /// anchor). A drawer whose card always hosts UIKit (the tab shell) says
    /// so up front with `hostAttaches`; the surface still arrives one
    /// main-queue turn later through `attach`.
    private(set) var isAttached: Bool

    @ObservationIgnored private weak var surface: SidebarDrawerCardSurfaceView?
    @ObservationIgnored private var animator: UIViewPropertyAnimator?
    /// The drawer's reveal width, refreshed by the drawer's body.
    @ObservationIgnored private(set) var revealWidth: CGFloat = 0
    /// The progress the card should show when nothing animates it.
    @ObservationIgnored private var restingProgress: CGFloat = 0

    init(hostAttaches: Bool = false) {
        isAttached = hostAttaches
    }

    func attach(_ view: SidebarDrawerCardSurfaceView) {
        surface = view
        apply(progress: restingProgress)
        if !isAttached { isAttached = true }
    }

    func noteRevealWidth(_ width: CGFloat) {
        guard width != revealWidth else { return }
        revealWidth = width
        if animator == nil { apply(progress: restingProgress) }
    }

    /// A pan sample or an instant jump: no animation, one transform write.
    func move(toProgress progress: CGFloat) {
        stopAnimator()
        restingProgress = progress
        apply(progress: progress)
    }

    /// Stops an in-flight settle where it is on screen and returns that
    /// position as progress, so a pan that catches the card mid-flight does
    /// not jump it to the settle's target.
    func interrupt() -> CGFloat? {
        guard let animator, let surface else { return nil }
        let x = surface.layer.presentation()?.affineTransform().tx ?? surface.transform.tx
        animator.stopAnimation(true)
        self.animator = nil
        let progress = revealWidth > 0 ? min(max(x / revealWidth, 0), 1) : restingProgress
        restingProgress = progress
        apply(progress: progress)
        return progress
    }

    /// The settle spring: SwiftUI's `Spring(response: 0.2, dampingRatio: 1)`
    /// expressed as mass/stiffness/damping, with the same relative velocity.
    func animate(toProgress target: CGFloat, initialVelocity: Double,
                 completion: @escaping () -> Void) {
        stopAnimator()
        restingProgress = target
        guard let surface, revealWidth > 0 else {
            apply(progress: target)
            completion()
            return
        }
        let stiffness = pow(2 * Double.pi / 0.2, 2)
        let damping = 2 * sqrt(stiffness) * 1.0
        let parameters = UISpringTimingParameters(
            mass: 1, stiffness: stiffness, damping: damping,
            initialVelocity: CGVector(dx: initialVelocity, dy: 0))
        let animator = UIViewPropertyAnimator(duration: 0.4, timingParameters: parameters)
        animator.isUserInteractionEnabled = true
        if target > 0.001 { surface.setSeamVisible(true) }
        animator.addAnimations { [revealWidth] in
            surface.transform = CGAffineTransform(translationX: revealWidth * target, y: 0)
        }
        animator.addCompletion { [weak self] position in
            guard let self else { return }
            guard position == .end else { return }
            if self.animator === animator { self.animator = nil }
            surface.setSeamVisible(target > 0.001)
            completion()
        }
        self.animator = animator
        animator.startAnimation()
    }

    private func stopAnimator() {
        guard let animator else { return }
        animator.stopAnimation(true)
        self.animator = nil
    }

    private func apply(progress: CGFloat) {
        guard let surface else { return }
        let x = revealWidth * progress
        UIView.performWithoutAnimation {
            surface.transform = x == 0 ? .identity : CGAffineTransform(translationX: x, y: 0)
        }
        surface.setSeamVisible(progress > 0.001)
    }
}

/// The card in UIKit: the same opaque fill, display-radius corners, left
/// seam hairline and soft shadow the SwiftUI card drew
/// (`SidebarDrawerMainCard` / `SidebarDrawerCardMotion`).
final class SidebarDrawerCardSurfaceView: UIView {
    /// Hosted content goes here; it is clipped to the card's corners.
    let contentView = UIView()
    private let seam = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.05
        layer.shadowRadius = 10
        layer.shadowOffset = .zero

        contentView.backgroundColor = SidebarDrawerPalette.cardUIColor
        contentView.layer.cornerRadius = SidebarDrawerScreenCorner.radius
        contentView.layer.cornerCurve = .circular
        contentView.layer.masksToBounds = true
        contentView.frame = bounds
        contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(contentView)

        seam.fillColor = nil
        seam.opacity = 0
        seam.actions = ["opacity": NSNull(), "path": NSNull(), "strokeColor": NSNull()]
        layer.addSublayer(seam)
        updateSeamColor()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) {
            (view: SidebarDrawerCardSurfaceView, _: UITraitCollection) in
            view.updateSeamColor()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = SidebarDrawerScreenCorner.radius
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: radius).cgPath
        seam.frame = bounds
        seam.path = Self.seamPath(in: bounds, radius: radius)
    }

    func setSeamVisible(_ visible: Bool) {
        let value: Float = visible ? 1 : 0
        if seam.opacity != value { seam.opacity = value }
    }

    private func updateSeamColor() {
        let dark = traitCollection.userInterfaceStyle == .dark
        seam.strokeColor = dark
            ? UIColor.label.withAlphaComponent(0.2).resolvedColor(with: traitCollection).cgColor
            : UIColor(red: 205.0 / 255.0, green: 205.0 / 255.0, blue: 202.0 / 255.0, alpha: 1).cgColor
        seam.lineWidth = 1 / max(traitCollection.displayScale, 1)
    }

    /// Top-left arc, straight left edge, bottom-left arc (`CardSeamLine`).
    private static func seamPath(in rect: CGRect, radius: CGFloat) -> CGPath {
        let r = max(0, min(radius, min(rect.width, rect.height) / 2))
        let path = CGMutablePath()
        path.move(to: CGPoint(x: r, y: rect.minY))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                    tangent2End: CGPoint(x: rect.minX, y: rect.minY + r), radius: r)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.minX + r, y: rect.maxY), radius: r)
        return path
    }
}
#else
/// No UIKit host can attach off UIKit; the drawer keeps its SwiftUI card.
@MainActor @Observable
final class SidebarDrawerCardDriver {
    private(set) var isAttached = false
    @ObservationIgnored private(set) var revealWidth: CGFloat = 0
    init(hostAttaches: Bool = false) { _ = hostAttaches }
    func noteRevealWidth(_ width: CGFloat) { revealWidth = width }
    func move(toProgress progress: CGFloat) {}
    func interrupt() -> CGFloat? { nil }
    func animate(toProgress target: CGFloat, initialVelocity: Double,
                 completion: @escaping () -> Void) { completion() }
}
#endif
