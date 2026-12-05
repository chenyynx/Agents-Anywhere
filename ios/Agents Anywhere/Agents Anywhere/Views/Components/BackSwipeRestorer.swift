import SwiftUI
import UIKit

extension View {
    /// Keeps the leading-edge swipe-back on a page that hides the system back
    /// button for its own circular key (`navigationBarBackButtonHidden(true)`
    /// switches the navigation controller's pop gesture off; pp 2026-12-06:
    /// 连接器不能右滑返回).
    ///
    /// Scoped: while the page is on screen the pop gesture's delegate allows
    /// a pop only when there is a page to go back to; the previous delegate is
    /// put back when the page goes away.
    func keepsBackSwipe() -> some View {
        background(BackSwipeRestorer().frame(width: 0, height: 0).accessibilityHidden(true))
    }
}

private struct BackSwipeRestorer: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ uiView: ProbeView, context: Context) { uiView.install() }
    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) { uiView.restore() }

    /// The pop gesture's delegate. A separate object: `UIView` already has
    /// its own `gestureRecognizerShouldBegin(_:)`, which the delegate method
    /// would collide with (CI 47555538719).
    final class PopGate: NSObject, UIGestureRecognizerDelegate {
        weak var navigation: UINavigationController?
        weak var previousDelegate: UIGestureRecognizerDelegate?
        var previousEnabled = true

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigation else { return false }
            return navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
        }
    }

    final class ProbeView: UIView {
        private let gate = PopGate()
        private weak var navigation: UINavigationController?
        private var isInstalled = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { restore() } else { install() }
        }

        func install() {
            guard !isInstalled, window != nil,
                  let navigation = enclosingNavigation(),
                  let gesture = navigation.interactivePopGestureRecognizer else { return }
            self.navigation = navigation
            gate.navigation = navigation
            // A pushed page that also hides its back key finds the previous
            // page's probe in place: inherit what that probe saved, so the
            // system delegate is what finally comes back.
            if let other = gesture.delegate as? PopGate {
                gate.previousDelegate = other.previousDelegate
                gate.previousEnabled = other.previousEnabled
            } else {
                gate.previousDelegate = gesture.delegate
                gate.previousEnabled = gesture.isEnabled
            }
            gesture.delegate = gate
            gesture.isEnabled = true
            isInstalled = true
        }

        func restore() {
            guard isInstalled else { return }
            isInstalled = false
            if let gesture = navigation?.interactivePopGestureRecognizer, gesture.delegate === gate {
                gesture.delegate = gate.previousDelegate
                gesture.isEnabled = gate.previousEnabled
            }
            navigation = nil
            gate.navigation = nil
        }

        private func enclosingNavigation() -> UINavigationController? {
            var responder: UIResponder? = self
            while let current = responder {
                if let nav = current as? UINavigationController { return nav }
                if let vc = current as? UIViewController, let nav = vc.navigationController { return nav }
                responder = current.next
            }
            return nil
        }
    }
}
