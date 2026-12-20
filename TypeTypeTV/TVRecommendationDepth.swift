import SwiftUI
import UIKit

/// A noninteractive marker inside the native link. The focused label's
/// environment drives depth independently of the Equatable grid snapshot.
struct TVRecommendationDepth: ViewModifier {
    let enabled: Bool
    @Environment(\.isFocused) private var focused

    func body(content: Content) -> some View {
        content.background {
            if enabled && focused {
                TVDepthProbe()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct TVDepthProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.backgroundColor = .clear
        return marker
    }

    func updateUIView(_ view: Marker, context: Context) {
        view.setNeedsLayout()
    }

    static func dismantleUIView(_ view: Marker, coordinator: ()) {
        view.restore()
    }

    final class Marker: UIView {
        private struct Change {
            weak var layer: CALayer?
            let original: CGFloat
            let raised: CGFloat
        }
        private var changes: [Change] = []

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { restore() } else { setNeedsLayout() }
        }

        override func willMove(toSuperview newSuperview: UIView?) {
            restore()
            super.willMove(toSuperview: newSuperview)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
            // Only touch ancestors local to this card. Stop at a row, grid,
            // scroll view or screen. SwiftUI may flatten these into a shared
            // host, in which case leave that host alone.
            var node = superview
            var layers: [CALayer] = []
            while let view = node, !(view is UIScrollView), !(view is UIWindow) {
                let size = view.bounds.size
                if size.width > bounds.width * 1.3 || size.height > bounds.height * 1.3 { break }
                if size.width >= bounds.width * 0.8 && size.height >= bounds.height * 0.8 {
                    layers.append(view.layer)
                }
                node = view.superview
            }
            if layers.count == changes.count &&
                zip(layers, changes).allSatisfy({ pair in
                    pair.0 === pair.1.layer && pair.0.zPosition == pair.1.raised
                }) { return }
            restore()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for layer in layers {
                let old = layer.zPosition
                let raised = max(100, old + 1)
                changes.append(Change(layer: layer, original: old, raised: raised))
                layer.zPosition = raised
            }
            CATransaction.commit()
        }

        func restore() {
            guard !changes.isEmpty else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for change in changes {
                if let layer = change.layer, layer.zPosition == change.raised {
                    layer.zPosition = change.original
                }
            }
            changes.removeAll()
            CATransaction.commit()
        }
    }
}
