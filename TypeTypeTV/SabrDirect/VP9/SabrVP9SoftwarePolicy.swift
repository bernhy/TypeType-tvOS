import Foundation

/// Integrated VP9 is available on physical devices. Actual keyframes are
/// checked again by the WebM reader; the native path is not limited by this.
enum SabrVP9SoftwarePolicy {
    static var available: Bool {
        #if os(tvOS) && !targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    static func supports(_ video: SabrBootstrap.Video) -> Bool {
        guard SabrVideoCodecFamily(codec: video.codec) == .vp9,
              let height = video.height, height > 0, height <= 2160,
              height % 2 == 0
        else { return false }
        // Go SABR bootstrap may omit width and frame rate (or send zero).
        // Admit such tracks provisionally; the actual WebM timing and
        // keyframe dimensions must pass validation before software decoding.
        let width = video.width ?? 0
        if width < 0 || (width > 0 && !supportsDimensions(width: width, height: height)) {
            return false
        }
        let fps = video.advertisedFPS ?? 0
        if (video.fps ?? 0) < 0 || fps > maximumFPS(width: width, height: height) { return false }
        let mime = (video.mimeType ?? "").lowercased()
        guard mime.isEmpty || mime.contains("video/webm") else { return false }
        let parts = video.codec.lowercased().split(separator: ".")
        // Bare VP9 is provisional. The WebM keyframe validates actual samples.
        guard parts.count > 1 else { return true }
        guard let profile = UInt8(parts[1]), profile == 0 || profile == 2 else { return false }
        if parts.count > 3 {
            guard let depth = UInt8(parts[3]), supportsProfile(profile, depth: depth) else { return false }
        }
        if parts.count > 4, !["00", "01", "0", "1"].contains(String(parts[4])) { return false }
        return true
    }

    static func supportsProfile(_ profile: UInt8, depth: UInt8) -> Bool {
        (profile == 0 && depth == 8) || (profile == 2 && depth == 10)
    }

    static func supportsDimensions(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= 3840 && height <= 2160 &&
            width % 2 == 0 && height % 2 == 0
    }

    static func maximumFPS(width: Int, height: Int) -> Int {
        // Block the UHD 60 fps tier (including 59.94) on the software path.
        // Cropped 4K videos may advertise 3840x1920 instead of 3840x2160.
        width >= 3840 || height >= 2160 ? 59 : 60
    }

    /// The WebM DefaultDuration is authoritative when available. Otherwise
    /// check the mean of visible access-unit durations inferred by the demuxer.
    /// Reference-only fragments without visible frames need not be rejected.
    static func measuredFPS(track: SabrWebMDemuxer.Track,
                            media: SabrWebMDemuxer.Fragment) -> Double? {
        if let duration = track.defaultDuration, duration > 0 {
            return 1_000_000_000 / Double(duration)
        }
        var total = 0.0
        var count = 0
        for sample in media.samples where !sample.invisible {
            total += Double(sample.durationNS)
            count += 1
        }
        guard count > 0, total > 0 else { return nil }
        return Double(count) * 1_000_000_000 / total
    }

    static func supportsFrameRate(_ fps: Double, width: Int, height: Int) -> Bool {
        // Allow sub-frame quantization but leave 59.94 above the UHD cutoff.
        fps.isFinite && fps > 0 && fps <= Double(maximumFPS(width: width, height: height)) + 0.5
    }

    static func threads(for video: SabrBootstrap.Video,
                        activeCPUs: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        let width = video.width ?? 0, height = video.height ?? 0
        let fps = video.advertisedFPS ?? 0
        let limit: Int
        if width > 2560 || height > 1440 { limit = 3 }
        else if (width > 1920 || height > 1080) && (fps <= 0 || fps > 30) { limit = 2 }
        else { limit = 1 }
        return min(limit, max(1, activeCPUs))
    }

    /// The pool bounds all renderer-owned uncompressed surfaces as well as
    /// the in-flight output. At 4K, 12 NV12 surfaces are ~142 MiB (plus stride).
    static func surfaceLimit(width: Int, height: Int, tenBit: Bool = false) -> Int {
        let count = width > 2560 || height > 1440 ? 12 : 16
        // Each P010 surface uses twice as many bytes as NV12.
        return tenBit ? count / 2 : count
    }
}

/// Count CPU decoding/copy time only, excluding renderer waits, pool waits
/// and seek preroll. Three successive strained windows avoid reacting to a
/// single expensive keyframe or temporary network starvation.
struct SabrVP9LoadMonitor {
    private var durationMs = 0.0
    private var workMs = 0.0
    private var strained = 0

    struct Window {
        let load: Double
        let consecutive: Int
        var overloaded: Bool { consecutive >= 3 }
    }

    mutating func record(decodeMs: Double, frameMs: Double,
                         headroom: () -> (video: Int64, audio: Int64, cache: Int64)) -> Window? {
        guard frameMs.isFinite, frameMs > 0, frameMs <= 1_000,
              decodeMs.isFinite, decodeMs >= 0 else { return nil }
        durationMs += frameMs
        workMs += min(decodeMs, 4 * frameMs)
        guard durationMs >= 2_000 else { return nil }
        let load = workMs / durationMs
        durationMs = 0
        workMs = 0
        let ahead = headroom()
        let slow = load > 1.02 && ahead.video <= 120 && ahead.audio >= 250 && ahead.cache >= 3_000
        strained = slow ? strained + 1 : 0
        return Window(load: load, consecutive: strained)
    }
}
