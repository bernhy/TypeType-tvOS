import SwiftUI

/// The native tvOS highlight responds to touchpad gimbal motion with a
/// moving specular reflection. Scope it to the complete rounded video card
/// (artwork, badges, progress and metadata) rather than the clipped artwork.
/// No extra focus state, custom drawing or motion tracking.
struct TVFocusedCardGlint: ViewModifier {
    var enabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: 12))
            .hoverEffect(.highlight, isEnabled: enabled && !reduceMotion)
    }
}

/// Stable tvOS transition choices, separate from the remaining experiments.
enum TVStableMotion {
    /// Bottom-leading anchor of the actual menu surface (outside its
    /// placement padding). Slide diagonally out of the hamburger icon.
    static func hudMenuTransition(reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .offset(x: -20, y: 58)
            .combined(with: .scale(scale: 0.94, anchor: .bottomLeading))
            .combined(with: .opacity)
    }

    static func noticeTransition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity)
    }

    static func noticeAnimation(reduceMotion: Bool) -> Animation {
        .easeOut(duration: reduceMotion ? 0.14 : 0.28)
    }
}
