import Foundation

/// Deliberately conservative device-only experiment. Actual keyframes are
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
        let fps = video.fps ?? 0
        if fps < 0 || fps > maximumFPS(width: width, height: height) { return false }
        let mime = (video.mimeType ?? "").lowercased()
        guard mime.isEmpty || mime.contains("video/webm") else { return false }
        let parts = video.codec.lowercased().split(separator: ".")
        // A bare VP9 identifier is permitted; the real keyframe must prove
        // profile 0, 8-bit 4:2:0 before any software decode.
        if parts.count > 1, Int(parts[1]) != 0 { return false }
        if parts.count > 3, Int(parts[3]) != 8 { return false }
        return true
    }

    static func supportsDimensions(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= 3840 && height <= 2160 &&
            width % 2 == 0 && height % 2 == 0
    }

    static func maximumFPS(width: Int, height: Int) -> Int {
        width > 2560 || height > 1440 ? 30 : 60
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
        // Allow sub-frame quantization at 30/60 fps, not the next rate tier.
        fps.isFinite && fps > 0 && fps <= Double(maximumFPS(width: width, height: height)) + 0.5
    }

    static func threads(for video: SabrBootstrap.Video) -> Int {
        let width = video.width ?? 0, height = video.height ?? 0
        let fps = video.fps ?? 0
        return width > 2560 || height > 1440 ||
            ((width > 1920 || height > 1080) && (fps <= 0 || fps > 30)) ? 2 : 1
    }

    /// The pool bounds all renderer-owned uncompressed surfaces as well as
    /// the in-flight output. At 4K, 12 NV12 surfaces are ~142 MiB (plus stride).
    static func surfaceLimit(width: Int, height: Int) -> Int {
        width > 2560 || height > 1440 ? 12 : 16
    }
}
