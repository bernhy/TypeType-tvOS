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
              let width = video.width, let height = video.height,
              let fps = video.fps, fps > 0, fps <= 60,
              supportsDimensions(width: width, height: height),
              (width <= 2560 && height <= 1440 || fps <= 30)
        else { return false }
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

    static func threads(for video: SabrBootstrap.Video) -> Int {
        let width = video.width ?? 0, height = video.height ?? 0
        return width > 2560 || height > 1440 ||
            ((width > 1920 || height > 1080) && (video.fps ?? 30) > 30) ? 2 : 1
    }

    /// The pool bounds all renderer-owned uncompressed surfaces as well as
    /// the in-flight output. At 4K, 12 NV12 surfaces are ~142 MiB (plus stride).
    static func surfaceLimit(width: Int, height: Int) -> Int {
        width > 2560 || height > 1440 ? 12 : 16
    }
}
