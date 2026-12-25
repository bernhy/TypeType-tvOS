import Foundation
import UIKit
import Combine
import CoreMedia
import Darwin

/// Public tvOS APIs only. A codec-type capability check is not a test of
/// a specific bitstream profile, level, colour depth, or smooth 4K playback.
/// Bitstream verification happens when a real SABR video is decoded.
struct TVCodecProbe: Identifiable, Equatable {
    let name: String
    let codec: String
    let hardwareAvailable: Bool
    var id: String { codec }
}

struct TVDecoderAttempt: Equatable {
    let codec: String
    let resolution: String
    let timestamp: Date
}

/// Native renderer diagnostics; hardware probe is not proof of actual decode mode.
/// This deliberately does not guess a marketed SoC name from the model ID.
@MainActor
final class TVHardwareDiagnostics: ObservableObject {
    static let shared = TVHardwareDiagnostics()

    @Published private(set) var probes: [TVCodecProbe] = []
    @Published private(set) var lastAttempt: TVDecoderAttempt?
    @Published private(set) var deviceIdentifier = ""
    @Published private(set) var deviceName = ""
    @Published private(set) var systemVersion = ""
    @Published private(set) var totalMemoryMiB: UInt64 = 0
    @Published private(set) var outputSize = ""

    // Avoid formatting codec and dimensions for every submitted video frame.
    private var lastMediaSubtype: FourCharCode?
    private var lastSize: CMVideoDimensions?
    private var lastSoftwareDecoder: String?

    private init() { refresh() }

    private static var connectedScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen
    }

    // tvOS exposes the current mode and native pixel bounds, but cannot
    // enumerate HDMI modes. Ignore the UI's logical size in points.
    static var maximumDisplayHeight: Int? {
        guard let screen = connectedScreen else { return nil }
        let native = screen.nativeBounds.size
        let current = screen.currentMode?.size ?? .zero
        let height = max(min(native.width, native.height), min(current.width, current.height))
        return height > 0 ? Int(height) : nil
    }

    func refresh() {
        deviceIdentifier = Self.machineIdentifier()
        deviceName = UIDevice.current.model
        systemVersion = UIDevice.current.systemName + " " + UIDevice.current.systemVersion
        totalMemoryMiB = ProcessInfo.processInfo.physicalMemory / (1024 * 1024)
        if let screen = Self.connectedScreen {
            let bounds = screen.nativeBounds
            outputSize = "\(Int(bounds.width)) × \(Int(bounds.height))"
        } else {
            outputSize = "–"
        }
        probes = [
            TVCodecProbe(name: "H.264 / AVC", codec: "avc1",
                         hardwareAvailable: HardwareCodec.supported("avc1")),
            TVCodecProbe(name: "H.265 / HEVC", codec: "hvc1",
                         hardwareAvailable: HardwareCodec.supported("hvc1")),
            TVCodecProbe(name: "VP9", codec: "vp09",
                         hardwareAvailable: HardwareCodec.supported("vp09")),
            TVCodecProbe(name: "AV1", codec: "av01",
                         hardwareAvailable: HardwareCodec.supported("av01"))
        ]
    }

    /// Record the compressed source format for native and integrated playback.
    /// Public AVSampleBufferVideoRenderer does not disclose whether a specific
    /// frame was decoded in hardware; do not guess from VTIsHardwareDecodeSupported.
    func recordNativeRendererSample(_ sample: CMSampleBuffer, softwareDecoder: String? = nil) {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video
        else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let subtype = CMFormatDescriptionGetMediaSubType(format)
        guard subtype != lastMediaSubtype || lastSize?.width != dimensions.width ||
              lastSize?.height != dimensions.height || lastSoftwareDecoder != softwareDecoder
        else { return }
        lastMediaSubtype = subtype
        lastSize = dimensions
        lastSoftwareDecoder = softwareDecoder
        let codec = Self.fourCCName(subtype) + (softwareDecoder.map { " (\($0))" } ?? "")
        let resolution = "\(dimensions.width) × \(dimensions.height)"
        lastAttempt = TVDecoderAttempt(
            codec: codec, resolution: resolution, timestamp: Date()
        )
    }

    private static func machineIdentifier() -> String {
        var info = utsname()
        guard uname(&info) == 0 else { return "unknown" }
        let byteCount = MemoryLayout.size(ofValue: info.machine)
        return withUnsafePointer(to: &info.machine) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: byteCount) {
                String(cString: $0)
            }
        }
    }

    private static func fourCCName(_ code: CMVideoCodecType) -> String {
        let parts: [UInt8] = [
            UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff), UInt8(code & 0xff)
        ]
        return String(bytes: parts, encoding: .ascii) ?? String(code)
    }
}
