import XCTest
@testable import TypeTypeTV

final class HardwareCodecFallbackTests: XCTestCase {
    private func video(_ id: Int, codec: String, height: Int, fps: Int) -> SabrBootstrap.Video {
        SabrBootstrap.Video(itag: id, codec: codec,
                            mimeType: codec.hasPrefix("vp") ? "video/webm" : "video/mp4",
                            width: height * 16 / 9, height: height, fps: fps,
                            bitrate: 3_000_000, deliveryMethod: "sabr")
    }

    func testFallbacksRemainWithinResolutionAndFrameRateLimits() {
        let bootstrap = SabrBootstrap(
            id: nil, hlsUrl: nil, isLive: nil,
            videoOnlyStreams: [
                video(1, codec: "av01.0.08M.08", height: 2160, fps: 30),
                video(2, codec: "hvc1.2.4.L153.B0", height: 1080, fps: 60),
                video(3, codec: "avc1.640028", height: 1080, fps: 30),
                video(4, codec: "avc1.640028", height: 720, fps: 30),
                video(5, codec: "avc1.640028", height: 1080, fps: 120)
            ],
            audioStreams: [SabrBootstrap.Audio(
                itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
                audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
                isOriginal: true, deliveryMethod: "sabr"
            )]
        )
        let ordered = HardwareCodec.candidates(
            from: bootstrap, maxHeight: 1080, allowSoftware: true
        )
        XCTAssertEqual(ordered.map { $0.video.itag }, [2, 3, 4])
        XCTAssertEqual(HardwareCodec.choose(
            from: bootstrap, maxHeight: 1080, allowSoftware: true
        )?.video.itag, 2)
        XCTAssertNil(HardwareCodec.choose(
            from: bootstrap, maxHeight: 480, allowSoftware: true
        ))
    }

    func testQualityMenuDoesNotHideAVCAndVP9AfterEightAV1Formats() {
        // The source may have many 4K AV1 representations. A hard cap on
        // the first eight hid valid lower-resolution alternatives from UI.
        let manyAV1 = (0..<12).map {
            video(100 + $0, codec: "av01.0.08M.08", height: 2160, fps: 30)
        }
        let bootstrap = SabrBootstrap(
            id: nil, hlsUrl: nil, isLive: nil,
            videoOnlyStreams: manyAV1 + [
                video(137, codec: "avc1.640028", height: 1080, fps: 30),
                video(248, codec: "vp09.00.51.08", height: 1080, fps: 30),
                video(900, codec: "hvc1.2.4.L153.B0", height: 1080, fps: 30)
            ],
            audioStreams: [SabrBootstrap.Audio(
                itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
                audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
                isOriginal: true, deliveryMethod: "sabr"
            )]
        )
        // Software allowance here makes the test independent of the Xcode
        // simulator's dynamically reported hardware decoder capabilities.
        let options = HardwareCodec.candidates(from: bootstrap, allowSoftware: true,
            hardwareSupported: { _ in false }, softwareVP9Available: true)
        XCTAssertEqual(options.count, 15)
        XCTAssertTrue(options.contains { $0.video.itag == 137 })
        XCTAssertTrue(options.contains { $0.video.itag == 248 })
        XCTAssertTrue(options.contains { $0.video.itag == 900 })
    }

    func testTwoLevelQualityMenuGroupsCodecBeforeResolutionAndFrameRate() {
        let tracks = [
            video(1, codec: "av01.0.08M.08", height: 2160, fps: 30),
            video(2, codec: "av01.0.08M.08", height: 2160, fps: 30),
            video(3, codec: "av01.0.08M.08", height: 1080, fps: 60),
            video(4, codec: "avc1.640028", height: 1080, fps: 30),
            video(5, codec: "vp09.00.51.08", height: 720, fps: 30),
            video(6, codec: "hvc1.2.4.L153.B0", height: 1080, fps: 30)
        ]
        XCTAssertEqual(SabrVideoQualityGroups.codecs(from: tracks),
                       [.av1, .hevc, .vp9, .h264])
        let choices = SabrVideoQualityGroups.variants(
            codec: .av1, from: tracks, selectedItag: nil
        )
        XCTAssertEqual(choices.map(\.itag), [1, 3],
                       "Duplicate AV1 representations should not clutter resolution list")
        let retained = SabrVideoQualityGroups.variants(
            codec: .av1, from: tracks, selectedItag: 2
        )
        XCTAssertEqual(retained.map(\.itag), [2, 3],
                       "An already selected representation should remain checked")
        XCTAssertEqual(
            SabrVideoQualityGroups.variants(codec: .h264, from: tracks,
                                            selectedItag: nil).map(\.itag),
            [4]
        )
    }

    func testAutoPlaybackPrefersHardwareOverHigherResolutionSoftwareCodec() {
        let audio = SabrBootstrap.Audio(
            itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
            audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
            isOriginal: true, deliveryMethod: "sabr"
        )
        let videos = [
            video(400, codec: "av01.0.08M.08", height: 2160, fps: 30),
            video(137, codec: "avc1.640028", height: 1080, fps: 30),
            video(248, codec: "vp09.00.51.08", height: 720, fps: 30),
            video(401, codec: "av01.0.08M.08", height: 1080, fps: 30)
        ]
        let candidates = videos.map { SabrSelection(video: $0, audio: audio) }
        let hardware: (String) -> Bool = { $0.hasPrefix("avc1") || $0.hasPrefix("vp09") }
        let auto = SabrPlaybackPreferences.orderedAutomaticVideos(
            candidates, defaultQuality: nil, deviceMax: 2160,
            hardwareSupported: hardware
        )
        XCTAssertEqual(auto.map(\.video.itag), [137, 248],
                       "Unverified software-only AV1 cannot be an automatic fallback")
        let capped = SabrPlaybackPreferences.orderedAutomaticVideos(
            candidates, defaultQuality: "1080p", deviceMax: 2160,
            hardwareSupported: hardware
        )
        XCTAssertEqual(capped.map(\.video.itag), [137, 248])
    }

    func testManual1440pFallbackKeepsOther1440pCodecsAheadOf1080p() {
        let audio = SabrBootstrap.Audio(
            itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
            audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
            isOriginal: true, deliveryMethod: "sabr"
        )
        let requested = SabrSelection(
            video: video(400, codec: "av01.0.12M.08", height: 1440, fps: 30),
            audio: audio
        )
        let auto = [
            video(299, codec: "avc1.64002A", height: 1080, fps: 60),
            video(308, codec: "vp09.00.51.08", height: 1440, fps: 30),
            requested.video,
            video(248, codec: "vp09.00.51.08", height: 1080, fps: 30)
        ].map { SabrSelection(video: $0, audio: audio) }
        let order = SabrPlaybackPreferences.orderedForManualVideo(
            requested, automaticOrder: auto
        )
        XCTAssertEqual(order.map(\.video.itag), [400, 308, 299, 248])
        XCTAssertEqual(Set(order.map(\.video.itag)).count, order.count)
    }

    func testManualFallbackDescendsHeightsAndNeverUpscales() {
        let audio = SabrBootstrap.Audio(
            itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
            audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
            isOriginal: true, deliveryMethod: "sabr"
        )
        let requested = SabrSelection(
            video: video(400, codec: "av01.0.12M.08", height: 1440, fps: 30),
            audio: audio
        )
        // Automatic ordering may prefer all hardware candidates even if that
        // would move down to 720p before trying another 1080p codec.
        let automatic = [
            video(137, codec: "avc1.640028", height: 1080, fps: 30),
            video(22, codec: "avc1.64001F", height: 720, fps: 30),
            video(271, codec: "vp9", height: 1440, fps: 30),
            video(248, codec: "vp9", height: 1080, fps: 30),
            video(401, codec: "av01.0.12M.08", height: 2160, fps: 30),
            requested.video,
            video(18, codec: "avc1.42001E", height: 360, fps: 30)
        ].map { SabrSelection(video: $0, audio: audio) }
        let ordered = SabrPlaybackPreferences.orderedForManualVideo(
            requested, automaticOrder: automatic
        )
        XCTAssertEqual(ordered.map(\.video.itag), [400, 271, 137, 248, 22, 18])
        XCTAssertFalse(ordered.contains { $0.video.itag == 401 },
                       "Never select a higher resolution than the user requested")
    }

    func testSoftwareOnlyAV1RequiresExplicitSelection() {
        let audio = SabrBootstrap.Audio(
            itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
            audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
            isOriginal: true, deliveryMethod: "sabr"
        )
        let av1 = SabrSelection(video: video(
            401, codec: "av01.0.08M.08", height: 1080, fps: 30
        ), audio: audio)
        let auto = SabrPlaybackPreferences.orderedAutomaticVideos(
            [av1], defaultQuality: nil, deviceMax: 2160,
            hardwareSupported: { _ in false }
        )
        XCTAssertTrue(auto.isEmpty, "Unverified software AV1 is not an automatic candidate")
        let manual = SabrPlaybackPreferences.orderedForManualVideo(av1, automaticOrder: auto)
        XCTAssertEqual(manual.map(\.video.itag), [401],
                       "An explicit AV1 attempt still reaches actual-format preflight")
        let supported = SabrPlaybackPreferences.orderedAutomaticVideos(
            [av1], defaultQuality: nil, deviceMax: 2160,
            hardwareSupported: { _ in true }
        )
        XCTAssertEqual(supported.map(\.video.itag), [401],
                       "Hardware AV1 remains eligible for automatic playback")
    }

    func testMissingFrameRateIsNotDisplayedAsZeroFps() {
        let audio = SabrBootstrap.Audio(
            itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
            audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
            isOriginal: true, deliveryMethod: "sabr"
        )
        let selection = SabrSelection(
            video: video(137, codec: "avc1.640028", height: 1080, fps: 0),
            audio: audio
        )
        XCTAssertTrue(selection.description.contains("avc1.640028 1080p"))
        XCTAssertFalse(selection.description.contains("0fps"))
        XCTAssertTrue(selection.description.contains("itag 137"))
    }

    func testMissingCompatibleAudioDisablesPlaybackSelection() {
        let bootstrap = SabrBootstrap(id: nil, hlsUrl: nil, isLive: nil,
            videoOnlyStreams: [video(137, codec: "avc1.640028", height: 1080, fps: 30)],
            audioStreams: []
        )
        XCTAssertTrue(HardwareCodec.candidates(
            from: bootstrap, allowSoftware: true
        ).isEmpty)
    }
}
