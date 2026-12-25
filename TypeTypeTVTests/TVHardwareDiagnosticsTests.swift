import XCTest
import CoreMedia
import VideoToolbox
@testable import TypeTypeTV

@MainActor
final class TVHardwareDiagnosticsTests: XCTestCase {
    func testCodecProbesMatchStrictVideoToolboxQuery() {
        let info = TVHardwareDiagnostics.shared
        info.refresh()
        XCTAssertFalse(info.deviceIdentifier.isEmpty)
        XCTAssertFalse(info.systemVersion.isEmpty)
        XCTAssertEqual(info.probes.map(\.codec), ["avc1", "hvc1", "vp09", "av01"])
        for probe in info.probes {
            XCTAssertEqual(probe.hardwareAvailable,
                           HardwareCodec.supported(probe.codec))
        }
    }

    func testVP9ProbePreservesHardwareAndSoftwareAllowancePolicy() {
        // Do not assume the simulator or device has a VP9 hardware decoder.
        // Query through the production path first to register the decoder.
        let hardware = HardwareCodec.supported("vp09")
        XCTAssertEqual(hardware, VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9))
        XCTAssertEqual(HardwareCodec.supported("vp9"), hardware)
        XCTAssertTrue(HardwareCodec.supported("vp09", allowSoftware: true))
        XCTAssertFalse(HardwareCodec.supported("unknown", allowSoftware: true))
    }

    #if DEBUG
    func testExperimentalCodecDiagnosticsPreserveOriginalErrors() {
        XCTAssertTrue(SabrCodecDiagnostics.targets("vp9"))
        XCTAssertTrue(SabrCodecDiagnostics.targets("vp09.00.51.08"))
        XCTAssertTrue(SabrCodecDiagnostics.targets("av01.0.08M.08"))
        XCTAssertFalse(SabrCodecDiagnostics.targets("avc1.640028"))
        XCTAssertFalse(SabrCodecDiagnostics.targets("hvc1"))
        XCTAssertFalse(SabrCodecDiagnostics.targets("unknown"))

        let underlying = SabrCodecDiagnostics.originalError(
            MP4MediaError.formatDescription(-12906)
        )
        XCTAssertTrue(underlying.contains("formatDescription"))
        XCTAssertTrue(underlying.contains("-12906"))
    }
    #endif

    func testDirectRendererReportsFormatButNotUndocumentedHardwareUse() throws {
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_H264,
            width: 1920, height: 1080, extensions: nil,
            formatDescriptionOut: &description
        )
        XCTAssertEqual(status, noErr)
        let format = try XCTUnwrap(description)
        let sample = try MP4SampleBuffers.make(
            samples: [MP4Sample(
                offset: 0, size: 4, decodeTime: 0,
                duration: 3_000, compositionOffset: 0, isSync: true
            )],
            data: Data([0, 0, 0, 1]), timescale: 90_000, format: format
        )
        TVHardwareDiagnostics.shared.recordNativeRendererSample(sample)
        XCTAssertEqual(TVHardwareDiagnostics.shared.lastAttempt?.codec, "avc1")
        XCTAssertEqual(TVHardwareDiagnostics.shared.lastAttempt?.resolution, "1920 × 1080")
    }
}
