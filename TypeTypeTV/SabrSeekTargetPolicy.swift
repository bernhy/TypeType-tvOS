import Foundation

/// Small, testable arithmetic for the exact user-visible seek position.
/// Transport preroll is a decoder implementation detail, not a new target.
enum SabrSeekTargetPolicy {
    static func target(anchorMs: Int64, offsetMs: Int64,
                       durationMs: Int64) -> Int64 {
        let safe = max(0, anchorMs)
        let (sum, overflow) = safe.addingReportingOverflow(offsetMs)
        let raw = overflow ? (offsetMs < 0 ? Int64.min : Int64.max) : sum
        let upper = durationMs > 0 ? max(0, durationMs - 1_000) : Int64.max
        return min(upper, max(0, raw))
    }

    /// Directional steps on the full timeline are larger than the normal
    /// skip. No server request until the user confirms the selection.
    static func scrubStep(anchorMs: Int64, direction: Int,
                          durationMs: Int64) -> Int64 {
        guard durationMs > 0 else { return 0 }
        let step = max(30_000, durationMs / 100)
        return target(anchorMs: anchorMs,
                      offsetMs: direction < 0 ? -step : step,
                      durationMs: durationMs)
    }

    static func scrubFraction(_ fraction: Double, durationMs: Int64) -> Int64 {
        guard durationMs > 0, fraction.isFinite else { return 0 }
        let upper = max(0, durationMs - 1_000)
        let clamped = min(1, max(0, fraction))
        if clamped >= 1 { return upper }
        let result = Double(upper) * clamped
        return result >= Double(Int64.max) ? upper : min(upper, Int64(result))
    }

    static func recoveryPresentation(desiredMs: Int64, transportMs: Int64,
                                     initialized: Bool) -> Int64 {
        if !initialized {
            return max(desiredMs, transportMs)
        }
        return max(0, transportMs)
    }
}
