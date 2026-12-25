import CoreMedia
import CoreVideo
import Foundation
import XCTest
@testable import TypeTypeTV

final class SabrVP9SoftwareTests: XCTestCase {
    private func video(_ itag: Int, width: Int?, height: Int, fps: Int?,
                       codec: String = "vp09.00.51.08", mime: String = "video/webm") -> SabrBootstrap.Video {
        SabrBootstrap.Video(itag: itag, codec: codec, mimeType: mime, width: width,
            height: height, fps: fps, bitrate: 4_000_000, deliveryMethod: "sabr")
    }

    func testSoftwareLimitsOnlyAffectNonNativeVP9() {
        let videos = [
            video(1, width: 3840, height: 2160, fps: 30),
            video(2, width: 3840, height: 2160, fps: 60),
            video(3, width: 2560, height: 1440, fps: 60),
            video(4, width: 1920, height: 1080, fps: 30, codec: "vp09.02.51.10"),
            video(5, width: 1920, height: 1080, fps: 30, mime: "video/mp4"),
            video(6, width: 3840, height: 1920, fps: 25),
            video(7, width: 1920, height: 1080, fps: 60),
            video(247, width: 1280, height: 720, fps: nil, codec: "vp9"),
            video(271, width: 2560, height: 1440, fps: 0, codec: "vp9"),
            video(313, width: nil, height: 2160, fps: nil, codec: "vp9"),
            video(8, width: 3840, height: 2160, fps: 60, codec: "vp9"),
            video(9, width: 1280, height: 720, fps: nil, codec: "vp09.02.51.10")
        ]
        let stream = SabrBootstrap(id: nil, hlsUrl: nil, isLive: nil,
            videoOnlyStreams: videos, audioStreams: [
                SabrBootstrap.Audio(itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
                    audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
                    isOriginal: true, deliveryMethod: "sabr")
            ])
        func itags(hardware: Bool, software: Bool, library: Bool = true) -> Set<Int> {
            Set(HardwareCodec.candidates(from: stream, allowSoftware: software,
                hardwareSupported: { _ in hardware }, softwareVP9Available: library).map(\.video.itag))
        }
        XCTAssertEqual(itags(hardware: false, software: true), [1, 3, 6, 7, 247, 271, 313])
        XCTAssertEqual(itags(hardware: false, software: false), [])
        XCTAssertEqual(itags(hardware: false, software: true, library: false), [])
        XCTAssertEqual(itags(hardware: true, software: false), Set(videos.map(\.itag)))
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[0]), 2)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[2]), 2)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[6]), 1)
        XCTAssertEqual(SabrVP9SoftwarePolicy.surfaceLimit(width: 3840, height: 2160), 12)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[8]), 2)
    }

    func testRealWebMTimingLimits() throws {
        let (initialization, fragment) = try fixture()
        let track = try SabrWebMDemuxer.track(in: initialization)
        let media = try SabrWebMDemuxer.fragment(fragment, track: track)
        XCTAssertEqual(try XCTUnwrap(SabrVP9SoftwarePolicy.measuredFPS(track: track, media: media)), 25, accuracy: 0.001)
        XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(25, width: 3840, height: 1920))
        XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(30.03, width: 3840, height: 2160))
        XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(60, width: 2560, height: 1440))
        XCTAssertFalse(SabrVP9SoftwarePolicy.supportsFrameRate(50, width: 3840, height: 2160))
        XCTAssertFalse(SabrVP9SoftwarePolicy.supportsFrameRate(60, width: 3840, height: 2160))
    }

    // Three 64x64 synthetic red frames generated with FFmpeg/libvpx on
    // Debian. Real profile 0 WebM payload, not a header-only parser stub.
    private func fixture() throws -> (Data, Data) {
        let initialization = "GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAAImEU2bdLpNu4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHWTbuMU6uEElTDZ1OsggEnTbuMU6uEHFO7a1OsggIQ7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmsCrXsYMPQkBNgIxMYXZmNjEuNy4xMDNXQYxMYXZmNjEuNy4xMDNEiYhAXgAAAAAAABZUrmvMrgEAAAAAAABD14EBc8WIVBpO8CsSiHucgQAitZyDdW5kiIEAhoVWX1ZQOYOBASPjg4QCYloA4JSwgUC6gUCagQJVsIhVsYEBVbmBARJUw2dAf3Nzn2PAgGfImUWjh0VOQ09ERVJEh4xMYXZmNjEuNy4xMDNzc9pjwItjxYhUGk7wKxKIe2fIpUWjh0VOQ09ERVJEh5hMYXZjNjEuMTkuMTAxIGxpYnZweC12cDlnyKFFo4hEVVJBVElPTkSHkzAwOjAwOjAwLjEyMDAwMDAwMAA="
        let fragment = "H0O2dd/ngQCjsIEAAICCSYNCQAPwA/YAOCQcGB4AADBgAABnP///XdfX/////DX7/////6rZI6iYAKOTgQAoAIYAQJKcAEoAAAMgAABUcKOTgQBQAIYAQJKcAEhgAAMgAABUcA=="
        return (try XCTUnwrap(Data(base64Encoded: initialization)),
                try XCTUnwrap(Data(base64Encoded: fragment)))
    }

    func testSoftwareWebMBuildsCompressedPacketsWithoutNativeDecoder() throws {
        let (initialization, fragment) = try fixture()
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: 40, softwareVP9: true)
        XCTAssertEqual(batch.buffers.count, 3)
        XCTAssertEqual(batch.selectedRAPMs, 0)
        XCTAssertEqual(batch.buffers.map { Int((CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp($0)) * 1000).rounded()) },
                       [0, 40, 80])
        XCTAssertTrue((CMSampleBufferGetSampleAttachmentsArray(batch.buffers[0],
            createIfNecessary: false) as? [NSDictionary])?.first?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool == true)
    }

    func testPrerollBatchAndKeyframeChoice() throws {
        let (initialization, fragment) = try fixture()
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: 40, softwareVP9: true)
        let packets = batch.buffers
        XCTAssertEqual(SabrVP9SoftwareDecoder.hiddenPrefixEnd(in: packets, from: 0, discardBeforeMs: 40), 1)
        XCTAssertEqual(SabrVP9SoftwareDecoder.hiddenPrefixEnd(in: packets, from: 1, discardBeforeMs: 40), 1)
        XCTAssertEqual(SabrVP9SoftwareDecoder.hiddenPrefixEnd(in: packets, from: 0, discardBeforeMs: 80), 2)
        XCTAssertEqual(SabrVP9SoftwareDecoder.hiddenPrefixEnd(
            in: Array(repeating: packets[0], count: 10), from: 0, discardBeforeMs: 40),
            SabrVP9SoftwareDecoder.prerollBatchLimit)

        // A second real independent packet later in the pending queue.
        // Retiming retains the original packet's verified sync attachments.
        var timing = CMSampleTimingInfo(duration: CMTime(value: 40, timescale: 1_000),
            presentationTimeStamp: CMTime(value: 80, timescale: 1_000), decodeTimeStamp: .invalid)
        var newer: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault, sampleBuffer: packets[0],
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &newer), noErr)
        let queue = [packets[0], packets[1], try XCTUnwrap(newer)]
        XCTAssertEqual(SabrVP9SoftwareDecoder.seekPrefixStart(in: queue[...], targetMs: 100), 2)
        XCTAssertEqual(SabrVP9SoftwareDecoder.seekPrefixStart(in: queue[...], targetMs: 40), 0)
        XCTAssertEqual(SabrVP9SoftwareDecoder.seekPrefixStart(in: queue[...], targetMs: 80), 2)
        XCTAssertEqual(SabrVP9SoftwareDecoder.seekPrefixStart(in: packets[...], targetMs: 80), 0)
    }

    func testDeviceBatchedPreroll() async throws {
        try XCTSkipUnless(SabrVP9SoftwarePolicy.available, "Requires a physical tvOS device")
        let (initialization, fragment) = try fixture()
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: 80, softwareVP9: true)
        XCTAssertEqual(batch.buffers.count, 3)
        let decoder = SabrVP9SoftwareDecoder(threads: 1)
        try await decoder.decodePreroll(batch.buffers.prefix(2), discardBeforeMs: 80)
        let packet = batch.buffers[2]
        guard case .frame(let output) = try await decoder.decode(packet, discardBeforeMs: 80) else {
            return XCTFail("Batched preroll must decode all references")
        }
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(output),
                       CMSampleBufferGetPresentationTimeStamp(packet))
        XCTAssertEqual(CMSampleBufferGetDuration(output), CMSampleBufferGetDuration(packet))
    }

    func testDeviceDecodePreservesTimingAndPreroll() async throws {
        try XCTSkipUnless(SabrVP9SoftwarePolicy.available, "Requires a physical tvOS device")
        let (initialization, fragment) = try fixture()
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: 40, softwareVP9: true)
        let decoder = SabrVP9SoftwareDecoder(threads: 1)
        guard case .skipped = try await decoder.decode(batch.buffers[0], discardBeforeMs: 40) else {
            return XCTFail("Seek preroll must not enter the renderer")
        }
        for packet in batch.buffers.dropFirst() {
            guard case .frame(let rendered) = try await decoder.decode(packet, discardBeforeMs: 40) else {
                return XCTFail("Expected visible libvpx output")
            }
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(rendered),
                           CMSampleBufferGetPresentationTimeStamp(packet))
            XCTAssertEqual(CMSampleBufferGetDuration(rendered), CMSampleBufferGetDuration(packet))
            let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(rendered))
            XCTAssertEqual(CVPixelBufferGetWidth(image), 64)
            XCTAssertEqual(CVPixelBufferGetHeight(image), 64)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(image, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let y = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0)).assumingMemoryBound(to: UInt8.self)
            let uv = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 1)).assumingMemoryBound(to: UInt8.self)
            XCTAssertLessThanOrEqual(abs(Int(y[0]) - 62), 3)
            XCTAssertLessThanOrEqual(abs(Int(uv[0]) - 102), 3)
            XCTAssertLessThanOrEqual(abs(Int(uv[1]) - 239), 3)
        }
    }

    func testDevicePoolIsSharedAcrossDecoderGenerations() async throws {
        try XCTSkipUnless(SabrVP9SoftwarePolicy.available, "Requires a physical tvOS device")
        let (initialization, fragment) = try fixture()
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: nil, softwareVP9: true)
        let packet = try XCTUnwrap(batch.buffers.first)
        let surfaces = SabrVP9SurfacePool()
        let oldDecoder = SabrVP9SoftwareDecoder(threads: 1, surfaces: surfaces)
        var held: [CMSampleBuffer] = []
        for _ in 0..<SabrVP9SoftwarePolicy.surfaceLimit(width: 64, height: 64) {
            guard case .frame(let output) = try await oldDecoder.decode(packet, discardBeforeMs: 0) else {
                return XCTFail("Expected an available output surface")
            }
            held.append(output)
        }
        let newDecoder = SabrVP9SoftwareDecoder(threads: 1, surfaces: surfaces)
        guard case .backpressure = try await newDecoder.decode(packet, discardBeforeMs: 0) else {
            return XCTFail("New generations must share the same allocation threshold")
        }
        held.removeLast()
        guard case .frame = try await newDecoder.decode(packet, discardBeforeMs: 0) else {
            return XCTFail("New generation must retry the unconsumed keyframe")
        }
        // Keep all other renderer-owned surfaces alive until after the retry.
        withExtendedLifetime(held) {}
    }

    func testDevicePoolBoundsAndRetriesSamePacket() async throws {
        try XCTSkipUnless(SabrVP9SoftwarePolicy.available, "Requires a physical tvOS device")
        let (initialization, fragment) = try fixture()
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: nil, softwareVP9: true)
        let packet = try XCTUnwrap(batch.buffers.first)
        let decoder = SabrVP9SoftwareDecoder(threads: 1)
        var held: [CMSampleBuffer] = []
        for _ in 0..<SabrVP9SoftwarePolicy.surfaceLimit(width: 64, height: 64) {
            guard case .frame(let output) = try await decoder.decode(packet, discardBeforeMs: 0) else {
                return XCTFail("Expected an available output surface")
            }
            held.append(output)
        }
        guard case .backpressure = try await decoder.decode(packet, discardBeforeMs: 0) else {
            return XCTFail("Allocation threshold must apply before decoder consumption")
        }
        held.removeLast()
        guard case .frame = try await decoder.decode(packet, discardBeforeMs: 0) else {
            return XCTFail("Freed surface must allow retrying the same packet")
        }
    }
}
