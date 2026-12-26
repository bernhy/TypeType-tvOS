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
            video(9, width: 1280, height: 720, fps: nil, codec: "vp09.02.51.10"),
            video(10, width: 3840, height: 2160, fps: 50, codec: "vp09.02.51.10.01.09.16.09.00"),
            video(11, width: 3840, height: 2160, fps: 60, codec: "vp09.02.51.10"),
            video(12, width: 1920, height: 1080, fps: 30, codec: "vp09.02.51.12"),
            video(13, width: 1920, height: 1080, fps: 30, codec: "vp09.00.51.10")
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
        XCTAssertEqual(itags(hardware: false, software: true), [1, 3, 4, 6, 7, 9, 10, 247, 271, 313])
        XCTAssertEqual(itags(hardware: false, software: false), [])
        XCTAssertEqual(itags(hardware: false, software: true, library: false), [])
        XCTAssertEqual(itags(hardware: true, software: false), Set(videos.map(\.itag)))
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[0], activeCPUs: 3), 3)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[0], activeCPUs: 6), 3)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[0], activeCPUs: 2), 2)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[0], activeCPUs: 1), 1)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[2], activeCPUs: 3), 2)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[6]), 1)
        XCTAssertEqual(SabrVP9SoftwarePolicy.surfaceLimit(width: 3840, height: 2160), 12)
        XCTAssertEqual(SabrVP9SoftwarePolicy.threads(for: videos[8], activeCPUs: 3), 2)
    }

    func testAutomaticModeAndLegacyPreference() throws {
        let suite = "TypeType.decode.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SabrDecoderMode.read(from: defaults), .automatic)
        defaults.set(false, forKey: "typetype.allowSoftwareDecode")
        XCTAssertEqual(SabrDecoderMode.read(from: defaults), .hardware)
        defaults.set(true, forKey: "typetype.allowSoftwareDecode")
        XCTAssertEqual(SabrDecoderMode.read(from: defaults), .automatic)
        defaults.set("experimental", forKey: SabrDecoderMode.key)
        XCTAssertTrue(SabrDecoderMode.read(from: defaults).allowSystemSoftware)
        XCTAssertFalse(SabrDecoderMode.automatic.allowSystemSoftware)
        XCTAssertFalse(SabrDecoderMode.hardware.allowIntegratedVP9)
    }

    func testIntegratedVP9DoesNotEnableSoftwareAV1() {
        let tracks = [
            video(313, width: 3840, height: 2160, fps: 0, codec: "vp9"),
            video(271, width: 2560, height: 1440, fps: 30),
            video(248, width: 1920, height: 1080, fps: 30),
            video(137, width: 1920, height: 1080, fps: 30, codec: "avc1", mime: "video/mp4"),
            video(401, width: 3840, height: 2160, fps: 30, codec: "av01", mime: "video/mp4")
        ]
        let stream = SabrBootstrap(id: nil, hlsUrl: nil, isLive: nil,
            videoOnlyStreams: tracks, audioStreams: [
                SabrBootstrap.Audio(itag: 140, codec: "mp4a", mimeType: "audio/mp4",
                    audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
                    isOriginal: true, deliveryMethod: "sabr")
            ])
        let hardware: (String) -> Bool = { $0 == "avc1" }
        let options = HardwareCodec.candidates(from: stream, allowIntegratedVP9: true,
            hardwareSupported: hardware, softwareVP9Available: true)
        func order(_ max: Int, _ quality: String? = nil) -> [Int] {
            SabrPlaybackPreferences.orderedAutomaticVideos(options, defaultQuality: quality,
                deviceMax: max, hardwareSupported: hardware).map { $0.video.itag }
        }
        XCTAssertEqual(order(2160), [313, 271, 137, 248])
        let device = SabrPlaybackPreferences.startQuality(account: "1440p", useAccount: false)
        let account = SabrPlaybackPreferences.startQuality(account: "1440p", useAccount: true)
        XCTAssertEqual(order(2160, device).first, 313)
        XCTAssertEqual(order(2160, account).first, 271)
        XCTAssertEqual(order(1440, device).first, 271)
        XCTAssertEqual(order(1080, account).first, 137)
        XCTAssertEqual(order(1439, device).first, 137)
        XCTAssertEqual(SabrPlaybackPreferences.defaultHeight(device, deviceMax: 2160), 2160)
        XCTAssertEqual(SabrPlaybackPreferences.defaultHeight(account, deviceMax: 2160), 1440)
        XCTAssertEqual(order(2160, "1080p").first, 137)
        XCTAssertEqual(order(2159), [271, 137, 248])
        XCTAssertEqual(order(1439), [137, 248])
        XCTAssertEqual(SabrPlaybackPreferences.automaticLimit(
            deviceMax: 2160, model: "AppleTV5,3", loadLimit: nil), 1080)
        XCTAssertEqual(SabrPlaybackPreferences.automaticLimit(
            deviceMax: 2160, model: "AppleTV6,2", loadLimit: 1439), 1439)
    }

    func testResolutionPickerUsesOneSourceAtATime() {
        typealias Pref = SabrPlaybackPreferences
        XCTAssertEqual(Pref.resolutionChoice(height: 0, useAccount: false), 2160)
        XCTAssertEqual(Pref.resolutionChoice(height: 720, useAccount: true), Pref.account)
        XCTAssertEqual(Pref.resolutionChoice(height: Pref.display, useAccount: false), Pref.display)
        XCTAssertEqual(Pref.resolutionLimit(Pref.display, displayHeight: 1080), 1080)
        XCTAssertEqual(Pref.resolutionLimit(Pref.display, displayHeight: 2160), 2160)
        XCTAssertEqual(Pref.resolutionLimit(Pref.display, displayHeight: nil), 1080)
        XCTAssertEqual(Pref.resolutionLimit(Pref.display, displayHeight: 4320), 2160)
        XCTAssertEqual(Pref.resolutionLimit(Pref.account, displayHeight: 1080), 1080)
        XCTAssertEqual(Pref.resolutionLimit(Pref.account, displayHeight: 2160), 2160)
        XCTAssertEqual(Pref.resolutionLimit(Pref.account, displayHeight: 1440), 1440)
        XCTAssertEqual(Pref.resolutionLimit(Pref.account, displayHeight: 4320), 2160)
        XCTAssertEqual(Pref.resolutionLimit(Pref.account, displayHeight: nil), 1080)
        XCTAssertEqual(Pref.defaultHeight("4k", deviceMax: Pref.resolutionLimit(Pref.account, displayHeight: 1080)), 1080)
        XCTAssertEqual(Pref.defaultHeight("720p", deviceMax: Pref.resolutionLimit(Pref.account, displayHeight: 1080)), 720)
        XCTAssertEqual(Pref.resolutionLimit(1440, displayHeight: 1080), 1440)
    }

    func testResolutionDefaultAndExistingSelections() throws {
        typealias Pref = SabrPlaybackPreferences
        let suite = "resolution-policy-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(Pref.storedResolution(in: defaults), Pref.account)
        for choice in [2160, 1440, 1080, 720, 480, Pref.display, Pref.account] {
            defaults.set(choice, forKey: Pref.heightKey)
            XCTAssertEqual(Pref.storedResolution(in: defaults), choice)
        }
        defaults.set(2160, forKey: Pref.heightKey)
        defaults.set(true, forKey: Pref.useAccountQualityKey)
        XCTAssertEqual(Pref.storedResolution(in: defaults), Pref.account)
    }

    func testVP9ColorVariantsRemainSelectable() {
        let sdr = video(313, width: 3840, height: 2160, fps: 50)
        let pq = video(337, width: 3840, height: 2160, fps: 50, codec: "vp09.02.51.10.01.09.16.09.00")
        let hlg = video(338, width: 3840, height: 2160, fps: 50, codec: "vp09.02.51.10.01.09.18.09.00")
        let choices = SabrVideoQualityGroups.variants(codec: .vp9, from: [sdr, pq, hlg], selectedItag: nil)
        XCTAssertEqual(Set(choices.map(\.itag)), Set([313, 337, 338]))
    }

    func testRateHintsAndUnknownValues() {
        var track = video(315, width: 3840, height: 2160, fps: 0)
        XCTAssertNil(track.advertisedFPS)
        track.resolution = "2160p"
        XCTAssertNil(track.advertisedFPS)
        track.resolution = "2160p60 HDR"
        XCTAssertEqual(track.advertisedFPS, 60)
        XCTAssertFalse(SabrVP9SoftwarePolicy.supports(track))
        XCTAssertNil(SabrFrameRate.label(0))
        XCTAssertNil(SabrFrameRate.label(nil))
        XCTAssertEqual(SabrFrameRate.label(25), "25 fps")
        XCTAssertEqual(SabrFrameRate.label(29.97), "29.97 fps")
    }

    func testOverloadNeedsSustainedDecodePressureAndBufferedData() {
        var monitor = SabrVP9LoadMonitor()
        func window(_ work: Double, video: Int64 = 20, audio: Int64 = 500,
                    disk: Int64 = 8_000) -> Bool {
            var result = false
            for _ in 0..<50 {
                if let sample = monitor.record(decodeMs: work, frameMs: 40,
                                               headroom: { (video, audio, disk) }) {
                    result = sample.overloaded
                }
            }
            return result
        }
        XCTAssertFalse(window(50))
        XCTAssertFalse(window(50))
        XCTAssertFalse(window(50, disk: 100))
        XCTAssertFalse(window(50, audio: 0))
        XCTAssertFalse(window(50, video: 300))
        XCTAssertFalse(window(17))
        XCTAssertFalse(window(50))
        XCTAssertFalse(window(50))
        XCTAssertTrue(window(50))
        XCTAssertFalse(window(17))
    }

    func testOrdinaryVP9IncludesUHDAndHighRate1440p() {
        for rate in [23.976, 24, 25, 29.97, 30, 48, 50] {
            XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(rate, width: 3840, height: 2160))
        }
        for rate in [59.94, 60] {
            XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(rate, width: 2560, height: 1440))
            XCTAssertFalse(SabrVP9SoftwarePolicy.supportsFrameRate(rate, width: 3840, height: 2160))
            XCTAssertFalse(SabrVP9SoftwarePolicy.supportsFrameRate(rate, width: 3840, height: 1920))
        }
        XCTAssertFalse(SabrDecoderMode.hardware.allowIntegratedVP9)
        XCTAssertTrue(SabrDecoderMode.automatic.allowIntegratedVP9)
        XCTAssertTrue(SabrDecoderMode.experimental.allowIntegratedVP9)
        XCTAssertFalse(SabrDecoderMode.automatic.allowSystemSoftware)
    }

    func testPrerollRejectsVisiblePacketBeforeCallingCodec() async throws {
        let (initialization, fragment) = try fixture()
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: nil, softwareVP9: true)
        let decoder = SabrVP9SoftwareDecoder(threads: 1)
        do {
            try await decoder.decodePreroll(batch.buffers.prefix(1), discardBeforeMs: 0)
            XCTFail("Visible packet accepted as hidden reference")
        } catch SabrFailure.unsupported(let reason) {
            XCTAssertTrue(reason.contains("visible packet"))
        }
    }

    func testRealWebMTimingLimits() throws {
        let (initialization, fragment) = try fixture()
        let track = try SabrWebMDemuxer.track(in: initialization)
        let media = try SabrWebMDemuxer.fragment(fragment, track: track)
        XCTAssertEqual(try XCTUnwrap(SabrVP9SoftwarePolicy.measuredFPS(track: track, media: media)), 25, accuracy: 0.001)
        XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(25, width: 3840, height: 1920))
        XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(30.03, width: 3840, height: 2160))
        XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(60, width: 2560, height: 1440))
        XCTAssertTrue(SabrVP9SoftwarePolicy.supportsFrameRate(50, width: 3840, height: 2160))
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
        XCTAssertEqual(try XCTUnwrap(batch.sourceFPS), 25, accuracy: 0.001)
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
            in: Array(repeating: packets[0], count: SabrVP9SoftwareDecoder.prerollBatchLimit + 1),
            from: 0, discardBeforeMs: 40),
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

    // 66x64 exercises a non-vector-aligned width. Three VP9 Profile 2 frames
    // generated on Debian at 50 fps with BT.2020 primaries and PQ transfer.
    func testProfile2ColorAndSurfaceBudget() async throws {
        let initialization = try XCTUnwrap(Data(base64Encoded: "GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAAIvEU2bdLpNu4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHWTbuMU6uEElTDZ1OsggEvTbuMU6uEHFO7a1OsggIZ7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmsCrXsYMPQkBNgIxMYXZmNjEuNy4xMDNXQYxMYXZmNjEuNy4xMDNEiYhATgAAAAAAABZUrmvUrgEAAAAAAABL14EBc8WIPiNFndrHaTicgQAitZyDdW5kiIEAhoVWX1ZQOYOBASPjg4QBMS0A4JywgUK6gUCagQJVsJBVuoEQVbGBCVW7gQlVuYEBElTDZ0B/c3OfY8CAZ8iZRaOHRU5DT0RFUkSHjExhdmY2MS43LjEwM3Nz2mPAi2PFiD4jRZ3ax2k4Z8ilRaOHRU5DT0RFUkSHmExhdmM2MS4xOS4xMDEgbGlidnB4LXZwOWfIoUWjiERVUkFUSU9ORIeTMDA6MDA6MDAuMDYwMDAwMDAwAA=="))
        let fragment = try XCTUnwrap(Data(base64Encoded: "H0O2deDngQCjr4EAAICSSYNCUAIIAfsAHBIODCwAABhgAAATv//5gGAAEf///+cGH/////JTECWAo5SBABQAlgBAkpwAUAAAAyAAAFUKAKOUgQAoAJYAQJKcAE7gAAMgAABVCgA="))
        let batch = try SabrWebMReader.decode(initialization: initialization,
            fragment: fragment, presentationStartMs: nil, softwareVP9: true)
        XCTAssertEqual(batch.buffers.count, 3)
        XCTAssertEqual(try XCTUnwrap(batch.sourceFPS), 50, accuracy: 0.001)
        XCTAssertEqual(SabrVP9SurfacePool.limit(width: 3840, height: 2160,
            pixelType: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), 6)
        let track = try SabrWebMDemuxer.track(in: initialization)
        XCTAssertEqual(track.transfer, 16)
        XCTAssertEqual(track.primaries, 9)
        guard SabrVP9SoftwarePolicy.available else { return }
        let decoder = SabrVP9SoftwareDecoder(threads: 1)
        for packet in batch.buffers {
            guard case .frame(let sample) = try await decoder.decode(packet, discardBeforeMs: 0) else {
                return XCTFail("Missing 10-bit output")
            }
            let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            let transfer = CVBufferCopyAttachment(image, kCVImageBufferTransferFunctionKey, nil)
            XCTAssertEqual(transfer as? String, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        }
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
