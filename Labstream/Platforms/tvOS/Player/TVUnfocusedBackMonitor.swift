import SwiftUI
import UIKit

/// Catches Menu/Back while `isActive` and nothing on screen has focus.
///
/// SwiftUI's `onExitCommand` runs only when focus is inside its view. With no focused item,
/// tvOS delivers the press to the window, and the full-screen presentation closes the player
/// even though a menu is open (#668). This view attaches a tap recognizer to its window,
/// restricted to the Menu press type. The recognizer takes a press only in that state, so
/// every other Back press, including one in a system dialog, keeps its normal handling.
struct TVUnfocusedBackMonitor: UIViewRepresentable {
    var isActive: Bool
    var onBack: () -> Void

    func makeUIView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.isUserInteractionEnabled = false
        view.isActive = isActive
        view.onBack = onBack
        return view
    }

    func updateUIView(_ view: MonitorView, context: Context) {
        view.isActive = isActive
        view.onBack = onBack
    }

    static func dismantleUIView(_ view: MonitorView, coordinator: ()) {
        view.detach()
    }

    final class MonitorView: UIView, UIGestureRecognizerDelegate {
        var isActive = false
        var onBack: (() -> Void)?
        private var recognizer: UITapGestureRecognizer?
        private weak var attachedWindow: UIWindow?
        /// Decided at press-down, so focus returning mid-press cannot hand the press over.
        private var ownsPress = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let window else { return }
            attachedWindow = window
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(pressed(_:)))
            recognizer.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
            recognizer.allowedTouchTypes = []
            recognizer.delegate = self
            window.addGestureRecognizer(recognizer)
            self.recognizer = recognizer
        }

        func detach() {
            if let recognizer { attachedWindow?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            attachedWindow = nil
            ownsPress = false
        }

        @objc private func pressed(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            ownsPress = false
            onBack?()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldReceive press: UIPress) -> Bool {
            ownsPress = isActive && attachedWindow.map {
                UIFocusSystem.focusSystem(for: $0)?.focusedItem == nil
            } == true
            return ownsPress
        }

        /// The presentation's own Back handling must wait, or both would act on one press.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            ownsPress
        }
    }
}
