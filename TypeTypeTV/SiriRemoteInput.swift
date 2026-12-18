import SwiftUI
import UIKit

private final class TVRemoteCaptureView: UIView {
    var onTouch: (() -> Void)?
    var onDirection: ((Int) -> Void)?
    var onTogglePlayback: (() -> Void)?
    var onSelect: (() -> Void)?
    var onOptions: (() -> Void)?
    var onTimeline: (() -> Void)?
    var onExit: (() -> Void)?

    override var canBecomeFocused: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for item in presses {
            switch item.type {
            case .leftArrow: onDirection?(-1)
            case .rightArrow: onDirection?(1)
            case .playPause: onTogglePlayback?()
            case .select: onSelect?()
            case .menu: onExit?()
            case .upArrow: onOptions?()
            case .downArrow:
                if let onTimeline { onTimeline() } else { onOptions?() }
            default: unhandled.insert(item)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onTouch?()
        super.touchesBegan(touches, with: event)
    }
}

/// Touchpad gestures are separate from physical direction presses.
enum TVRemoteSwipeDirection {
    case up, down, left, right
}

/// Touch and click support for the custom SABR media surface.
/// Apple TV hardware testing is needed to confirm touch *contact* events.
struct SiriRemotePlayerInput: UIViewRepresentable {
    let onTouch: () -> Void
    let onDirection: (Int) -> Void
    let onTogglePlayback: () -> Void
    let onSelect: () -> Void
    let onOptions: () -> Void
    var onTimeline: (() -> Void)? = nil
    var onTimelinePan: ((Double) -> Void)? = nil
    var onSwipe: ((TVRemoteSwipeDirection) -> Void)? = nil
    let onExit: () -> Void

    final class Coordinator: NSObject {
        var onTouch: () -> Void
        var onTimelinePan: ((Double) -> Void)?
        var onSwipe: ((TVRemoteSwipeDirection) -> Void)?
        private var displacement = CGPoint.zero
        init(_ onTouch: @escaping () -> Void) { self.onTouch = onTouch }

        @objc func moved(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began, .changed:
                if gesture.state == .began { displacement = .zero }
                onTouch()
                let delta = gesture.translation(in: view)
                gesture.setTranslation(.zero, in: view)
                displacement.x += delta.x
                displacement.y += delta.y
                if abs(delta.x) > abs(delta.y), view.bounds.width > 0 {
                    onTimelinePan?(Double(delta.x / view.bounds.width))
                }
            case .ended:
                let delta = gesture.translation(in: view)
                displacement.x += delta.x
                displacement.y += delta.y
                let x = displacement.x, y = displacement.y
                displacement = .zero
                guard max(abs(x), abs(y)) >= 15 else { return }
                // One selection step per completed swipe, never per pan
                // callback. The player ignores swipes while scrubbing.
                if abs(x) > abs(y) {
                    onSwipe?(x < 0 ? .left : .right)
                } else {
                    onSwipe?(y < 0 ? .up : .down)
                }
            case .cancelled, .failed:
                displacement = .zero
            default: break
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onTouch) }

    func makeUIView(context: Context) -> UIView {
        let view = TVRemoteCaptureView()
        view.onTouch = onTouch
        view.onDirection = onDirection
        view.onTogglePlayback = onTogglePlayback
        view.onSelect = onSelect
        view.onOptions = onOptions
        view.onTimeline = onTimeline
        context.coordinator.onTimelinePan = onTimelinePan
        context.coordinator.onSwipe = onSwipe
        view.onExit = onExit
        let pan = UIPanGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.moved(_:))
        )
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let view = uiView as? TVRemoteCaptureView else { return }
        view.onTouch = onTouch
        view.onDirection = onDirection
        view.onTogglePlayback = onTogglePlayback
        view.onSelect = onSelect
        view.onOptions = onOptions
        view.onTimeline = onTimeline
        context.coordinator.onTimelinePan = onTimelinePan
        context.coordinator.onSwipe = onSwipe
        view.onExit = onExit
        context.coordinator.onTouch = onTouch
    }
}
