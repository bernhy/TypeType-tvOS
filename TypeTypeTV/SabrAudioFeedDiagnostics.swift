#if DEBUG
import AVFoundation
import Foundation

/// Launch-time opt-in. The entire verbose diagnostic implementation is
/// excluded from Release, even if a launch argument or default is set.
enum SabrConsoleDiagnostics {
    static let verbose: Bool = {
        switch ProcessInfo.processInfo.environment["TYPETYPE_SABR_VERBOSE_DIAGNOSTICS"] {
        case "1": return true
        case "0": return false
        default: return UserDefaults.standard.bool(forKey: "typetype.sabrVerboseDiagnostics")
        }
    }()
}

/// Debug builds only. These observations measure submitted media, not
/// decoded/audible output. Nothing here changes the renderer's feed policy.
struct SabrAudioFeedDiagnostics {
    static let discontinuityMs = 4.0
    static let nearDeadlineMs = 120.0

    struct Interval {
        var batches = 0
        var packets = 0
        var maxWaitMs = 0.0
        var minLeadMs: Double?
        var clockValidBatches = 0
        var lateBatches = 0
        var lowLeadBatches = 0
        var timestampGaps = 0
        var maxGapMs = 0.0
        var timestampOverlaps = 0
        var maxOverlapMs = 0.0
        var notReady = 0
    }

    struct Submission {
        let deltaMs: Double?
        let leadMs: Double?
        let reportTiming: Bool
        let reportDeadline: Bool
    }

    private(set) var prefix = 0
    private(set) var videoPrefix = 0
    private(set) var audioFinished = true
    private(set) var videoFinished = true
    private var previousEndMs: Double?
    private var interval = Interval()
    private var lastTimingLog = -Double.infinity
    private var lastDeadlineLog = -Double.infinity

    mutating func beginPrefix() {
        beginAudioPrefix()
        beginVideoPrefix()
    }

    mutating func beginAudioPrefix() {
        prefix += 1
        audioFinished = false
    }

    mutating func beginVideoPrefix() {
        videoPrefix += 1
        videoFinished = false
    }

    mutating func finishAudio() { audioFinished = true }
    mutating func finishVideo() { videoFinished = true }

    /// The signed delta uses the actual submitted AAC timestamps (including
    /// the last packet duration), not rounded SABR metadata or queue maxima.
    mutating func record(startMs: Double?, endMs: Double?, clockMs: Double?,
                         waitMs: Double, packets: Int, ready: Bool,
                         uptime: Double) -> Submission {
        let start = startMs.flatMap { $0.isFinite ? $0 : nil }
        let end = endMs.flatMap { $0.isFinite ? $0 : nil }
        let delta = start.flatMap { s in previousEndMs.map { s - $0 } }
        previousEndMs = end
        let lead = start.flatMap { s in clockMs.flatMap { $0.isFinite ? s - $0 : nil } }
        interval.batches += 1
        interval.packets += packets
        interval.maxWaitMs = max(interval.maxWaitMs, waitMs)
        if !ready { interval.notReady += 1 }

        var timing = false
        if let delta {
            if delta >= Self.discontinuityMs {
                interval.timestampGaps += 1
                interval.maxGapMs = max(interval.maxGapMs, delta)
                timing = true
            } else if delta <= -Self.discontinuityMs {
                interval.timestampOverlaps += 1
                interval.maxOverlapMs = max(interval.maxOverlapMs, -delta)
                timing = true
            }
        }
        var deadline = false
        if let lead {
            interval.clockValidBatches += 1
            interval.minLeadMs = min(interval.minLeadMs ?? lead, lead)
            if lead < Self.nearDeadlineMs {
                interval.lowLeadBatches += 1
                if lead < 0 { interval.lateBatches += 1 }
                deadline = true
            }
        }
        // Count every event but bound console work during a long glitch.
        let reportTiming = timing && uptime - lastTimingLog >= 0.5
        let reportDeadline = deadline && uptime - lastDeadlineLog >= 0.5
        if reportTiming { lastTimingLog = uptime }
        if reportDeadline { lastDeadlineLog = uptime }
        return Submission(deltaMs: delta, leadMs: lead,
                          reportTiming: reportTiming, reportDeadline: reportDeadline)
    }

    mutating func takeInterval() -> Interval {
        let result = interval
        interval = Interval()
        return result
    }

    static func sampleTimes(_ sample: CMSampleBuffer) -> (start: Double?, end: Double?) {
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0 else { return (nil, nil) }
        var first = CMSampleTimingInfo()
        var last = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &first) == noErr,
              CMSampleBufferGetSampleTimingInfo(sample, at: count - 1, timingInfoOut: &last) == noErr
        else { return (nil, nil) }
        let start = CMTimeGetSeconds(first.presentationTimeStamp) * 1_000
        let lastPTS = CMTimeGetSeconds(last.presentationTimeStamp) * 1_000
        let duration = CMTimeGetSeconds(last.duration) * 1_000
        let end = lastPTS + duration
        return (start.isFinite ? start : nil,
                end.isFinite && duration > 0 ? end : nil)
    }
}

/// Keep the observer scoped to the playback controller, without retaining it.
/// The documented notification belongs to the existing enqueue/flush API;
/// do not migrate to the new Receiver API as part of this diagnostic branch.
final class SabrAudioFlushObserver {
    private let token: NSObjectProtocol

    init(renderer: AVSampleBufferAudioRenderer) {
        token = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer, queue: nil
        ) { _ in
            NSLog("TypeType SABR AUDIO-FLUSH reason=automatic uptime=%.3f",
                  ProcessInfo.processInfo.systemUptime)
        }
    }

    deinit { NotificationCenter.default.removeObserver(token) }
}
#endif
