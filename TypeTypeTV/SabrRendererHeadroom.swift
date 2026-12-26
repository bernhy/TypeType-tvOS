/// Reports real renderer data headroom (not the larger downloaded SABR cache).
/// A healthy cache can coexist with audio/video starvation at the renderer.
enum SabrRendererHeadroom {
    static let criticalMilliseconds: Int64 = 120

    static func shouldReport(audioAheadMs: Int64, videoAheadMs: Int64,
                             running: Bool, buffering: Bool) -> Bool {
        running && !buffering &&
            (audioAheadMs <= criticalMilliseconds ||
             videoAheadMs <= criticalMilliseconds)
    }
}

/// Lightweight HUD snapshot of submitted timestamps, not actual decoded or
/// audible output. Signed milliseconds expose a queue ending behind the clock.
struct SabrRendererHUDSnapshot {
    let audioAheadMs: Int64?
    let videoAheadMs: Int64?
    let lateAudioBatches: Int

    init(clockSeconds: Double?, audioEndMs: Int64?, videoEndMs: Int64?,
         lateAudioBatches: Int) {
        self.lateAudioBatches = lateAudioBatches
        guard let clockSeconds, clockSeconds.isFinite, clockSeconds >= 0,
              clockSeconds < Double(Int64.max / 1_000) else {
            audioAheadMs = nil
            videoAheadMs = nil
            return
        }
        let clockMs = Int64(clockSeconds * 1_000)
        audioAheadMs = audioEndMs.flatMap { $0 >= 0 ? $0 - clockMs : nil }
        videoAheadMs = videoEndMs.flatMap { $0 >= 0 ? $0 - clockMs : nil }
    }

    /// A late submission is evidence of a missed enqueue deadline, not
    /// proof that the listener actually heard a glitch.
    static func isLateAudioBatch(firstPTSMs: Double, clockMs: Double) -> Bool {
        firstPTSMs.isFinite && clockMs.isFinite &&
            firstPTSMs >= 0 && clockMs >= 0 && firstPTSMs < clockMs
    }
}
