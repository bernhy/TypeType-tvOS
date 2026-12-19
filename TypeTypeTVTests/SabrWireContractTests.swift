import XCTest
@testable import TypeTypeTV

final class SabrWireContractTests: XCTestCase {
    func testSpliceLookaheadUsesActualClockNotFutureSessionAnchor() {
        let playhead = SabrLookaheadPolicy.budgetPlayhead(
            playbackSeconds: 100, transportStartMs: 698_000, continuingPlayback: true)
        XCTAssertEqual(playhead, 100_000)
        XCTAssertFalse(SabrLookaheadPolicy.shouldRequestMore(
            cachedThroughMs: 700_000, playheadMs: playhead, targetMs: 600_000))
        XCTAssertTrue(SabrLookaheadPolicy.shouldRequestMore(
            cachedThroughMs: 699_000, playheadMs: playhead, targetMs: 600_000))
        XCTAssertEqual(SabrLookaheadPolicy.spliceWindowMilliseconds(
            nominalGoalMs: 20_000, playheadMs: playhead,
            requestPositionMs: 698_000, targetMs: 600_000), 2_000)
        XCTAssertEqual(SabrLookaheadPolicy.spliceWindowMilliseconds(
            nominalGoalMs: 20_000, playheadMs: playhead,
            requestPositionMs: 704_000, targetMs: 600_000), 1_000)
        XCTAssertEqual(SabrLookaheadPolicy.budgetPlayhead(
            playbackSeconds: 100, transportStartMs: 698_000, continuingPlayback: false), 698_000)
    }

    func testYouTubeURLParsingAndHostSafety() {
        XCTAssertEqual(VideoAddress.youtubeID("https://www.youtube.com/watch?v=dQw4w9WgXcQ"),
                       "dQw4w9WgXcQ")
        XCTAssertEqual(VideoAddress.youtubeID("https://youtu.be/dQw4w9WgXcQ"), "dQw4w9WgXcQ")
        XCTAssertEqual(VideoAddress.youtubeID("https://www.youtube.com/shorts/dQw4w9WgXcQ"),
                       "dQw4w9WgXcQ")
        XCTAssertNil(VideoAddress.youtubeID("https://youtube.com.evil.invalid/watch?v=dQw4w9WgXcQ"))
        XCTAssertNil(VideoAddress.youtubeID("http://other.invalid/watch?v=123"))
    }

    func testBootstrapAndFormatSelectionPayload() throws {
        let bootstrap = """
        {
          "id":"dQw4w9WgXcQ",
          "videoOnlyStreams":[
            {"itag":137,"codec":"avc1.640028","mimeType":"video/mp4",
             "width":1920,"height":1080,"fps":30,"bitrate":3000000,"deliveryMethod":"sabr"},
            {"itag":248,"codec":"vp09.00.51.08","height":1080,"fps":30,"deliveryMethod":"sabr"}
          ],
          "audioStreams":[{"itag":140,"codec":"mp4a.40.2","mimeType":"audio/mp4",
            "isOriginal":true,"deliveryMethod":"sabr"}]
        }
        """
        let model = try JSONDecoder().decode(SabrBootstrap.self, from: Data(bootstrap.utf8))
        XCTAssertEqual(model.videoOnlyStreams?.first?.itag, 137)
        XCTAssertEqual(model.audioStreams?.first?.itag, 140)
        XCTAssertNil(HardwareCodec.fourCC("not-a-codec"))
        XCTAssertNotNil(HardwareCodec.fourCC("avc1.640028"))
        XCTAssertNotNil(HardwareCodec.fourCC("av01.0.08M.08"))
        // Software override is explicitly opt-in; test independent of simulator decoders.
        XCTAssertEqual(HardwareCodec.choose(from: model, maxHeight: 1080, allowSoftware: true)?.audio.itag, 140)
        XCTAssertNil(HardwareCodec.choose(from: model, maxHeight: 720, allowSoftware: true))
    }

    func testGoAudioBitrateDiagnosticsUseKbitsPerSecond() {
        XCTAssertEqual(SabrAudioBitrateDiagnostics.bitrateLabel(nil), "missing")
        XCTAssertEqual(SabrAudioBitrateDiagnostics.bitrateLabel(130), "130")
        XCTAssertEqual(
            SabrAudioBitrateDiagnostics.bitrateLabel(167_848),
            "invalid(raw=167848)"
        )
        XCTAssertEqual(
            SabrAudioBitrateDiagnostics.bitrateLabel(0),
            "invalid(raw=0)"
        )
    }

    func testSabr119AudioBitrateUsesKbpsOnlyForDisplay() throws {
        let data = Data("""
        {"audioStreams":[{"itag":140,"codec":"mp4a.40.2","mimeType":"audio/mp4",
          "audioTrackName":"Deutsch","audioLocale":"de","isOriginal":true,
          "bitrate":130,"deliveryMethod":"sabr"}]}
        """.utf8)
        let stream = try JSONDecoder().decode(SabrBootstrap.self, from: data)
        let audio = try XCTUnwrap(stream.audioStreams?.first)
        XCTAssertEqual(audio.bitrate, 130)
        XCTAssertEqual(SabrAudioOptionLabel.text(for: audio), "Deutsch · 130 kbit/s")

        // The Go contract uses kbit/s. Reject implausible units instead
        // of silently converting old server values.
        let old = SabrBootstrap.Audio(
            itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
            audioTrackId: nil, audioTrackName: "Deutsch", audioLocale: "de",
            isOriginal: true, deliveryMethod: "sabr", bitrate: 130_252
        )
        XCTAssertEqual(SabrAudioOptionLabel.text(for: old), "Deutsch")
        XCTAssertEqual(SabrAudioOptionLabel.bitrateKbps(nil), nil)
        XCTAssertNil(SabrAudioOptionLabel.bitrateKbps(167_848))
        XCTAssertNil(SabrAudioOptionLabel.bitrateKbps(109_365))
        XCTAssertNil(SabrAudioOptionLabel.bitrateKbps(179_957))
        XCTAssertNil(SabrAudioOptionLabel.bitrateKbps(69_305))
        XCTAssertEqual(SabrAudioOptionLabel.bitrateKbps(130), 130)
        XCTAssertNil(SabrAudioOptionLabel.bitrateKbps(-20))
        XCTAssertNil(SabrAudioOptionLabel.bitrateKbps(0))
        XCTAssertNil(SabrAudioOptionLabel.bitrateKbps(3_000_000))
        let missing = SabrBootstrap.Audio(
            itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
            audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
            isOriginal: true, deliveryMethod: "sabr"
        )
        XCTAssertNil(missing.bitrate)
        XCTAssertEqual(SabrAudioOptionLabel.text(for: missing), "AAC · itag 140")
    }

    func testServerSignaledTokenRenewalExtendsOnlyOneBoundedWindow() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let firstNotice = start.addingTimeInterval(24)
        XCTAssertEqual(
            SabrTokenRenewalWindowPolicy.deadline(
                startedAt: start, renewalFirstSeenAt: nil
            ), start.addingTimeInterval(25)
        )
        XCTAssertEqual(
            SabrTokenRenewalWindowPolicy.deadline(
                startedAt: start, renewalFirstSeenAt: firstNotice
            ), firstNotice.addingTimeInterval(50)
        )
        XCTAssertEqual(SabrTokenRenewalWindowPolicy.normalPollLimit, 60)
        XCTAssertGreaterThan(SabrTokenRenewalWindowPolicy.renewalPollLimit, 60)
        XCTAssertFalse(SabrTokenRenewalWindowPolicy.shouldExtend("window pending"))
        XCTAssertFalse(SabrTokenRenewalWindowPolicy.shouldExtend(nil))
        XCTAssertTrue(SabrTokenRenewalWindowPolicy.shouldExtend("token_session_renewal"))

        let pending = try JSONDecoder().decode(SabrWindow.self, from: Data("""
        {"ready":false,"retryAfterMs":1000,"blockedBy":"token_session_renewal"}
        """.utf8))
        XCTAssertEqual(pending.blockedBy, "token_session_renewal")
        XCTAssertEqual(pending.retryAfterMs, 1000)
        let ordinary = try JSONDecoder().decode(SabrWindow.self, from: Data(
            #"{"ready":false,"retryAfterMs":300}"#.utf8
        ))
        XCTAssertNil(ordinary.blockedBy)
    }

    func testSessionAndWindowWireFormat() throws {
        let bootstrap = SabrBootstrap.Video(itag: 137, codec: "avc1", mimeType: "video/mp4",
                                            width: 1920, height: 1080, fps: 30, bitrate: 123,
                                            deliveryMethod: "sabr")
        let audio = SabrBootstrap.Audio(itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
                                         audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
                                         isOriginal: true, deliveryMethod: "sabr")
        let choice = SabrSelection(video: bootstrap, audio: audio)
        let request = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            SabrSessionRequest(choice, positionMs: 42000)
        )) as? [String: Any]
        XCTAssertEqual(request?["videoItag"] as? Int, 137)
        XCTAssertEqual(request?["playerTimeMs"] as? Int, 42000)
        XCTAssertEqual(request?["audioOnly"] as? Bool, false)

        let window = try JSONDecoder().decode(SabrWindow.self, from: Data("""
        {"sessionId":"test","generation":4,"ready":true,"durationMs":50000,
          "audio":{"mime":"audio/mp4","initUrl":"sabr/playback/test/140/init?generation=4",
            "segments":[{"url":"sabr/playback/test/140/1?generation=4",
              "startMs":0,"durationMs":4000}]},
          "video":{"mime":"video/mp4","initUrl":"sabr/playback/test/137/init?generation=4",
            "segments":[{"url":"sabr/playback/test/137/1?generation=4",
              "startMs":0,"durationMs":4000}]}}
        """.utf8))
        XCTAssertTrue(window.ready)
        XCTAssertEqual(window.generation, 4)
        XCTAssertEqual(window.audio?.segments.first?.durationMs, 4000)
    }

    func testInvalidServerAddresses() {
        XCTAssertThrowsError(try TypeTypeAPI(address: "http://insecure.example"))
        XCTAssertThrowsError(try TypeTypeAPI(address: "https://user:password@example.org"))
        XCTAssertNoThrow(try TypeTypeAPI(address: "https://example.org"))
    }

    func testSabrURLValidationRejectsExternalMedia() async throws {
        let api = try TypeTypeAPI(address: "https://instance.example")
        let service = SabrService(api: api)
        do {
            _ = try await service.fragmentData("https://attacker.invalid/video.m4s",
                                               sessionId: "session", itag: 137, generation: 1)
            XCTFail("External media URL should never be requested")
        } catch SabrFailure.invalidResponse {
            // expected, before any network operation
        }
    }
    func testLargeBufferSettingsAndSabrPayload() throws {
        let defaults = SabrBufferSettings()
        XCTAssertEqual(defaults.forwardSeconds, 600)
        XCTAssertEqual(defaults.backSeconds, 120)
        XCTAssertEqual(defaults.cacheMiB, 1024)
        XCTAssertEqual(defaults.forwardMilliseconds, 600_000)
        XCTAssertEqual(defaults.backMilliseconds, 120_000)

        let maxed = SabrBufferSettings(forwardSeconds: 999, backSeconds: 999,
                                       cacheMiB: 9999)
        XCTAssertEqual(maxed.forwardSeconds, 600)
        XCTAssertEqual(maxed.backSeconds, 600)
        XCTAssertEqual(maxed.cacheMiB, 1024)
        XCTAssertEqual(SabrBufferSettings.durationChoices, [30, 60, 120, 180, 300, 600])
        for seconds in SabrBufferSettings.durationChoices {
            let buffer = SabrBufferSettings(forwardSeconds: seconds, backSeconds: seconds)
            XCTAssertEqual(buffer.forwardSeconds, seconds)
            XCTAssertEqual(buffer.backSeconds, seconds)
        }
        let minimum = SabrBufferSettings(forwardSeconds: 1, backSeconds: 1)
        XCTAssertEqual(minimum.forwardSeconds, 30)
        XCTAssertEqual(minimum.backSeconds, 30)

        let live = SabrBufferSettings(forwardSeconds: 600, backSeconds: 600,
                                      cacheMiB: 512, live: true)
        XCTAssertEqual(live.forwardSeconds, 12)
        XCTAssertEqual(live.backSeconds, 15)

        let video = SabrBootstrap.Video(itag: 137, codec: "avc1", mimeType: "video/mp4",
                                        width: 1920, height: 1080, fps: 30, bitrate: 1000000,
                                        deliveryMethod: "sabr")
        let audio = SabrBootstrap.Audio(itag: 140, codec: "mp4a.40.2", mimeType: "audio/mp4",
                                        audioTrackId: nil, audioTrackName: nil, audioLocale: nil,
                                        isOriginal: true, deliveryMethod: "sabr")
        let request = SabrWindowRequest(
            SabrSelection(video: video, audio: audio), generation: 3,
            positionMs: 2_000, ranges: [], buffer: defaults
        )
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request))
            as? [String: Any]
        XCTAssertEqual(json?["bufferGoalMs"] as? Int, 600_000)
        XCTAssertEqual(json?["backBufferMs"] as? Int, 120_000)
        XCTAssertEqual(json?["generation"] as? Int, 3)
        let bounded = SabrWindowRequest(
            SabrSelection(video: video, audio: audio), generation: 3,
            positionMs: 2_000, ranges: [], buffer: defaults,
            requestedBufferGoalMs: 20_000
        )
        let boundedJSON = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(bounded)) as? [String: Any]
        XCTAssertEqual(boundedJSON?["bufferGoalMs"] as? Int, 20_000,
                       "Server must not request 180s when the local producer only buffers 20s")
        let excessive = SabrWindowRequest(
            SabrSelection(video: video, audio: audio), generation: 3,
            positionMs: 2_000, ranges: [], buffer: defaults,
            requestedBufferGoalMs: 300_000
        )
        XCTAssertEqual(excessive.bufferGoalMs, 300_000)
        let clamped = SabrWindowRequest(
            SabrSelection(video: video, audio: audio), generation: 3,
            positionMs: 2_000, ranges: [], buffer: defaults,
            requestedBufferGoalMs: 900_000
        )
        XCTAssertEqual(clamped.bufferGoalMs, 600_000)

        let longRewind = SabrWindowRequest(
            SabrSelection(video: video, audio: audio), generation: 3,
            positionMs: 2_000, ranges: [], buffer: maxed,
            requestedBufferGoalMs: 20_000
        )
        let rewindJSON = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(longRewind)) as? [String: Any]
        XCTAssertEqual(rewindJSON?["backBufferMs"] as? Int, 600_000)
        XCTAssertEqual(rewindJSON?["bufferGoalMs"] as? Int, 20_000)
    }

    func testBufferPreferencesUseNewDefaultsWithoutReplacingStoredValues() throws {
        let suite = "typetype.buffer.tests.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SabrBufferSettings.preferences(defaults: prefs), SabrBufferSettings())
        XCTAssertEqual(SabrBufferSettings.preferences(live: true, defaults: prefs),
                       SabrBufferSettings(live: true))
        prefs.set(180, forKey: "typetype.bufferForwardSeconds")
        prefs.set(60, forKey: "typetype.bufferBackSeconds")
        prefs.set(512, forKey: "typetype.bufferCacheMiB")
        XCTAssertEqual(SabrBufferSettings.preferences(defaults: prefs),
                       SabrBufferSettings(forwardSeconds: 180, backSeconds: 60, cacheMiB: 512))
        prefs.removeObject(forKey: "typetype.bufferForwardSeconds")
        XCTAssertEqual(SabrBufferSettings.preferences(defaults: prefs),
                       SabrBufferSettings(forwardSeconds: 600, backSeconds: 60, cacheMiB: 512))
        prefs.set(600, forKey: "typetype.bufferBackSeconds")
        XCTAssertEqual(SabrBufferSettings.preferences(defaults: prefs).backSeconds, 600)
        XCTAssertEqual(SabrBufferSettings.preferences(live: true, defaults: prefs).backSeconds, 15)
    }

    func testDiskCacheReusesSegmentAndClearsTemporaryFiles() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let original = Data([0, 1, 2, 3, 4, 5])
        let first = try await cache.data(for: "first-fragment") { original }
        let second = try await cache.data(for: "first-fragment") {
            Data([99, 98, 97])
        }
        XCTAssertEqual(first, original)
        XCTAssertEqual(second, original)
        let bytes = await cache.bytesInUse
        XCTAssertEqual(bytes, original.count)
        let items = await cache.itemCount
        XCTAssertEqual(items, 1)
        await cache.clear()
        let empty = await cache.bytesInUse
        XCTAssertEqual(empty, 0)
        do {
            _ = try await cache.data(for: "first-fragment") { original }
            XCTFail("closed SABR session cache must be invalid")
        } catch is CancellationError {
            // Expected; don't carry old session media into a new generation.
        }
    }

    func testSabrCoverageNeverSkipsLaggingAudioOrVideo() throws {
        var coverage = SabrPlaybackCoverage(audioItag: 140, videoItag: 137, positionMs: 0)
        XCTAssertEqual(coverage.safeEndMs, 0)
        try coverage.acceptVideo(SabrFragment(url: "v1", startMs: 0, durationMs: 8000))
        XCTAssertEqual(coverage.safeEndMs, 0, "Do not advance while audio is missing")
        try coverage.acceptAudio(SabrFragment(url: "a1", startMs: 0, durationMs: 4000))
        XCTAssertEqual(coverage.safeEndMs, 4000)
        try coverage.acceptAudio(SabrFragment(url: "a2", startMs: 4000, durationMs: 4000))
        XCTAssertEqual(coverage.safeEndMs, 8000)
        XCTAssertEqual(coverage.requestRanges.count, 2)
        XCTAssertEqual(coverage.requestRanges.first { $0.itag == 137 }?.endMs, 8000)
        XCTAssertThrowsError(try coverage.acceptVideo(
            SabrFragment(url: "gap", startMs: 15000, durationMs: 4000)
        ), "Do not announce non-contiguous media as buffered")
    }

    func testConsecutiveSabrVideoSequenceCanContainBoundedTimestampJumps() throws {
        // Real hardware traces on itag 137 had 367 ms at ~24 s and
        // 3035 ms at ~47 s. Adjacent sequence numbers are not missing
        // fragments; metadata duration can disagree with the next PTS.
        var coverage = SabrPlaybackCoverage(
            audioItag: 140, videoItag: 137, positionMs: 0, stage: "test"
        )
        func fragment(_ seq: Int, _ start: Int64, _ duration: Int64) -> SabrFragment {
            SabrFragment(
                url: "https://example.org/api/sabr/playback/session/137/segment/\(seq)?generation=0",
                startMs: start, durationMs: duration
            )
        }
        try coverage.acceptVideo(fragment(11, 0, 24_391))
        try coverage.acceptVideo(fragment(12, 24_758, 3_404))
        try coverage.acceptVideo(fragment(13, 28_162, 19_120))
        try coverage.acceptVideo(fragment(14, 50_317, 6_774))
        XCTAssertEqual(coverage.videoEndMs, 57_091)
    }

    func testMissingSabrSequenceStillTriggersRecoveryEvenForShortGap() throws {
        var coverage = SabrPlaybackCoverage(audioItag: 140, videoItag: 137, positionMs: 0)
        try coverage.acceptVideo(SabrFragment(
            url: "https://example.org/137/segment/11?generation=0",
            startMs: 0, durationMs: 24_391
        ))
        XCTAssertThrowsError(try coverage.acceptVideo(SabrFragment(
            url: "https://example.org/137/segment/13?generation=0",
            startMs: 24_758, durationMs: 3_404
        )))
    }

    func testLargeTimestampHoleStillFailsEvenWithConsecutiveSequences() throws {
        var coverage = SabrPlaybackCoverage(audioItag: 140, videoItag: 137, positionMs: 0)
        try coverage.acceptVideo(SabrFragment(
            url: "https://example.org/137/segment/11?generation=0",
            startMs: 0, durationMs: 24_391
        ))
        XCTAssertThrowsError(try coverage.acceptVideo(SabrFragment(
            url: "https://example.org/137/segment/12?generation=0",
            startMs: 33_000, durationMs: 4_000
        )))
    }

    func testSabrCoverageAllowsOverlapAndSeekStart() throws {
        var coverage = SabrPlaybackCoverage(audioItag: 140, videoItag: 137, positionMs: 30000)
        try coverage.acceptAudio(SabrFragment(url: "a", startMs: 29000, durationMs: 5000))
        try coverage.acceptVideo(SabrFragment(url: "v", startMs: 29000, durationMs: 5000))
        XCTAssertEqual(coverage.safeEndMs, 34000)
        XCTAssertEqual(coverage.requestRanges.first?.startMs, 30000)
        try coverage.acceptVideo(SabrFragment(url: "vdup", startMs: 31000, durationMs: 3000))
        XCTAssertEqual(coverage.safeEndMs, 34000)
    }

    func testSabrRangeRetentionClampsOldBufferedHistory() throws {
        var progress = SabrPlaybackCoverage(audioItag: 140, videoItag: 137, positionMs: 10_000)
        try progress.acceptAudio(SabrFragment(url: "a", startMs: 10_000, durationMs: 20_000))
        try progress.acceptVideo(SabrFragment(url: "v", startMs: 10_000, durationMs: 20_000))
        let ranges = progress.requestRanges(retainFromMs: 18_000)
        XCTAssertEqual(ranges.count, 2)
        XCTAssertEqual(ranges.map(\.startMs), [18_000, 18_000])
        XCTAssertEqual(ranges.map(\.endMs), [30_000, 30_000])
        XCTAssertTrue(progress.requestRanges(retainFromMs: 31_000).isEmpty)
    }

    func testLibraryWireContractsForAllThreeSections() throws {
        let history = try JSONDecoder().decode([TVHistoryDTO].self, from: Data("""
        [{"id":"h1","url":"https://youtu.be/dQw4w9WgXcQ",
          "title":"Verlauf","thumbnail":"/image.jpg","channelName":"Kanal",
          "duration":3661,"progress":11,"watchedAt":900}]
        """.utf8))
        XCTAssertEqual(history.first?.video.url, "https://youtu.be/dQw4w9WgXcQ")
        XCTAssertEqual(history.first?.video.duration, 3661)

        let favorites = try JSONDecoder().decode([TVFavoriteDTO].self, from: Data("""
        [{"videoUrl":"https://www.youtube.com/watch?v=dQw4w9WgXcQ",
          "title":"Favorit","thumbnail":"/favorite.jpg","channelName":"Kanal",
          "duration":27,"favoritedAt":900}]
        """.utf8))
        XCTAssertEqual(favorites.first?.video.title, "Favorit")
        XCTAssertEqual(favorites.first?.video.url,
                       "https://www.youtube.com/watch?v=dQw4w9WgXcQ")

        let later = try JSONDecoder().decode([TVWatchLaterDTO].self, from: Data("""
        [{"url":"https://youtu.be/12345678901","title":"Später",
          "thumbnail":"/later.jpg","channelName":"Kanal","duration":240,"addedAt":900}]
        """.utf8))
        XCTAssertEqual(later.first?.video.url, "https://youtu.be/12345678901")
        XCTAssertEqual(TVLibrarySection.watchLater.rawValue, "watch-later")
    }

    func testHumanReadableDurations() {
        XCTAssertEqual(TTTheme.time(0), "0:00")
        XCTAssertEqual(TTTheme.time(65), "1:05")
        XCTAssertEqual(TTTheme.time(3599), "59:59")
        XCTAssertEqual(TTTheme.time(3600), "1:00:00")
        XCTAssertEqual(TTTheme.time(3661), "1:01:01")
        XCTAssertEqual(TTTheme.time(36023), "10:00:23")
        XCTAssertEqual(TTTheme.time(-15), "0:00")
    }

    func testExplicitLocalHTTPOriginPolicy() throws {
        let tests = ["192.168.0.129:8080", "10.46.104.2:8000",
                     "172.17.0.1", "home.local:8888", "svacsa09:8080",
                     "[fd00::1]:8080", "localhost:80"]
        for address in tests {
            let origin = try TVServerAddress.make(hostInput: address, mode: .http)
            XCTAssertEqual(origin.scheme, "http")
            XCTAssertNotNil(try? TypeTypeAPI(address: origin.absoluteString))
        }
        XCTAssertThrowsError(try TVServerAddress.make(
            hostInput: "example.com", mode: .http))
        XCTAssertThrowsError(try TVServerAddress.make(
            hostInput: "8.8.8.8", mode: .http))
        XCTAssertThrowsError(try TVServerAddress.make(
            hostInput: "host.example.com", mode: .http))
        XCTAssertThrowsError(try TVServerAddress.make(
            hostInput: "https://home.local", mode: .http))
    }

    func testHTTPSOriginAndHostOnlyInput() throws {
        let actual = try TVServerAddress.make(
            hostInput: "typetype.example.org:443", mode: .https)
        XCTAssertEqual(actual.scheme, "https")
        XCTAssertEqual(actual.host, "typetype.example.org")
        XCTAssertEqual(TVServerAddress.hostInput(from: actual.absoluteString),
                       "typetype.example.org:443")
        XCTAssertThrowsError(try TVServerAddress.make(
            hostInput: "someone:password@server.local", mode: .https))
        XCTAssertThrowsError(try TVServerAddress.make(
            hostInput: "somewhere.local?session=secret", mode: .https))
    }

    func testCertificateFingerprintDisplayAndLocalScope() {
        let report = TVCertificateReport(origin: URL(string: "https://nas.local:8443")!,
             fingerprint: "0123456789ABCDEF", subject: "nas.local",
             chain: ["nas.local", "Private CA"], problem: "Untrusted")
        XCTAssertEqual(report.formattedFingerprint, "01:23:45:67:89:AB:CD:EF")
        XCTAssertEqual(report.chain.count, 2)
        XCTAssertTrue(TVServerAddress.isLocalHost("192.168.1.1"))
        XCTAssertFalse(TVServerAddress.isLocalHost("1.1.1.1"))
    }
    func testCatalogSupportsMoreThanTwoLanguages() {
        XCTAssertEqual(TVL10n.value("nav.home", language: "de"), "Start")
        XCTAssertEqual(TVL10n.value("nav.home", language: "en"), "Home")
        XCTAssertEqual(TVL10n.value("nav.home", language: "fr"), "Accueil")
        XCTAssertEqual(TVL10n.value("nav.home", language: "es"), "Inicio")
        for code in ["de", "en", "fr", "es"] {
            XCTAssertTrue(TVLanguages.available.contains(code),
                          "Missing compiled language resource \(code)")
        }
        XCTAssertEqual(TVL10n.value("nav.home", language: "unknown"), "Start")
    }

    func testAccountSettingsWireFlagsAndServerPatch() throws {
        let data = Data(#"{"hideHomeRecommendations":true,"hideShorts":false,"disableWatchHistory":true,"autoplay":true}"#.utf8)
        var settings = try JSONDecoder().decode(TVServerSettings.self, from: data)
        XCTAssertFalse(settings.enabled(.recommendations))
        XCTAssertTrue(settings.enabled(.shorts))
        XCTAssertFalse(settings.enabled(.watchHistory))
        settings.setEnabled(.recommendations, true)
        XCTAssertTrue(settings.enabled(.recommendations))
        XCTAssertEqual(settings.hideHomeRecommendations, false)
        settings.setEnabled(.watchHistory, true)
        XCTAssertEqual(settings.disableWatchHistory, false)
        let request = try JSONEncoder().encode(["hideShorts": TVSettingValue.boolean(true)])
        let json = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        XCTAssertEqual(json?["hideShorts"] as? Bool, true)
    }

    func testSettingsCategoryRailHasAndroidInspiredGroups() {
        let all = TVSettingsGroup.allCases
        XCTAssertEqual(all, [.content, .sponsor, .blocked, .device, .language, .account, .instance, .about])
        XCTAssertEqual(TVSettingsGroup.sponsor.titleKey, "sponsor.title")
        XCTAssertEqual(TVSettingsGroup.device.titleKey, "settings.groupDevice")
    }

    func testPackagedLanguagesAndRuntimeTranslations() {
        let expected: Set<String> = ["de", "en", "fr", "es"]
        XCTAssertTrue(expected.isSubset(of: Set(TVLanguages.available)))
        XCTAssertEqual(TVL10n.value("nav.search", language: "de"), "Suche")
        XCTAssertEqual(TVL10n.value("nav.search", language: "en"), "Search")
        XCTAssertEqual(TVL10n.value("nav.search", language: "fr"), "Recherche")
        XCTAssertEqual(TVL10n.value("nav.search", language: "es"), "Buscar")
        XCTAssertEqual(TVL10n.value("home.recommendations", language: "fr"), "Recommandations")
        XCTAssertEqual(TVL10n.value("home.recommendations", language: "es"), "Recomendaciones")
    }

    func testGoStartupWindowKeepsPrerollAndNormalBufferLimit() {
        XCTAssertEqual(SabrLookaheadPolicy.startupMilliseconds(
            normalGoalMs: 30_000, transportStartMs: 0, presentationStartMs: 0), 4_000)
        XCTAssertEqual(SabrLookaheadPolicy.startupMilliseconds(
            normalGoalMs: 30_000, transportStartMs: 95_000, presentationStartMs: 100_000), 9_000)
        XCTAssertEqual(SabrLookaheadPolicy.startupMilliseconds(
            normalGoalMs: 6_000, transportStartMs: 95_000, presentationStartMs: 100_000), 6_000)
        XCTAssertEqual(SabrLookaheadPolicy.startupMilliseconds(
            normalGoalMs: 30_000, transportStartMs: 0, presentationStartMs: Int64.max), 9_000)
    }

    func testLookaheadPolicyRespectsLocalBufferAndBitrate() {
        let defaults = SabrBufferSettings()
        XCTAssertEqual(SabrLookaheadPolicy.targetMilliseconds(
            defaults, videoBitrate: 6_000_000
        ), 600_000, "The Go server's lead window must not cap local disk buffering")
        XCTAssertEqual(SabrLookaheadPolicy.targetMilliseconds(
            defaults, videoBitrate: nil
        ), 600_000, "Actual byte pressure bounds an unknown bitrate")
        let highRate = SabrLookaheadPolicy.targetMilliseconds(
            defaults, videoBitrate: 100_000_000
        )
        XCTAssertGreaterThan(highRate, 20_000)
        XCTAssertLessThan(highRate, 180_000)
        let smallDisk = SabrLookaheadPolicy.targetMilliseconds(
            SabrBufferSettings(cacheMiB: 64), videoBitrate: 6_000_000
        )
        XCTAssertGreaterThan(smallDisk, 50_000)
        XCTAssertLessThan(smallDisk, 60_000)
        XCTAssertEqual(SabrLookaheadPolicy.targetMilliseconds(
            SabrBufferSettings(forwardSeconds: 600, backSeconds: 300, cacheMiB: 1024),
            videoBitrate: 6_000_000
        ), 600_000)
        XCTAssertEqual(SabrLookaheadPolicy.windowMilliseconds(normalGoalMs: 180_000), 20_000)
        XCTAssertEqual(SabrLookaheadPolicy.windowMilliseconds(normalGoalMs: 9_000), 9_000)
        XCTAssertGreaterThanOrEqual(SabrLookaheadPolicy.mailboxCapacity(defaults), 600)
        XCTAssertEqual(SabrLookaheadPolicy.mailboxCapacity(SabrBufferSettings(live: true)), 12)
        XCTAssertTrue(SabrLookaheadPolicy.shouldRequestMore(
            cachedThroughMs: 42_000, playheadMs: 8_000, targetMs: 180_000
        ))
        XCTAssertFalse(SabrLookaheadPolicy.shouldRequestMore(
            cachedThroughMs: 198_000, playheadMs: 8_000, targetMs: 180_000
        ))
        XCTAssertFalse(SabrLookaheadPolicy.shouldRequestMore(
            cachedThroughMs: 42_000, playheadMs: 8_000, targetMs: 180_000,
            forwardBytes: 66, capacityBytes: 100
        ), "Stop at actual disk pressure even below the configured duration")
        XCTAssertTrue(SabrLookaheadPolicy.shouldRequestMore(
            cachedThroughMs: 8_000, playheadMs: 8_000, targetMs: 180_000,
            forwardBytes: 66, capacityBytes: 100
        ), "A discontinuous cache must not prevent the next playable window")
    }

    func testDiskPressurePrefersPastMediaOverUnreadFutureFragments() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let bytes = Data(repeating: 0xAB, count: 23 * 1_048_576)
        _ = try await cache.data(for: "past") { bytes }
        await cache.recordCachedMedia(SabrMediaReference(
            url: "past", itag: 137, startMs: 0, durationMs: 4_000))
        _ = try await cache.data(for: "futureAudio") { bytes }
        await cache.recordCachedMedia(SabrMediaReference(
            url: "futureAudio", itag: 140, startMs: 5_000, durationMs: 4_000))
        // Touch the old fragment last: plain LRU would discard futureAudio.
        _ = try await cache.data(for: "past") { throw URLError(.notConnectedToInternet) }
        let before = await cache.prefetchSnapshot(audioItag: 140, videoItag: 137, positionMs: 5_000)
        XCTAssertEqual(before.forwardBytes, bytes.count)
        _ = try await cache.data(for: "futureVideo") { bytes }
        await cache.recordCachedMedia(SabrMediaReference(
            url: "futureVideo", itag: 137, startMs: 5_000, durationMs: 4_000))
        let after = await cache.prefetchSnapshot(audioItag: 140, videoItag: 137, positionMs: 5_000)
        XCTAssertEqual(after.throughMs, 9_000)
        XCTAssertEqual(after.bytesInUse, 2 * bytes.count)
        XCTAssertEqual(after.forwardBytes, 2 * bytes.count)
        let offline = try await cache.data(for: "futureAudio") {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(offline, bytes)
        await cache.clear()
    }

    func testConfiguredRewindHorizonPrioritizesPastFragmentsWithoutSacrificingFuture() async throws {
        for seconds in [300, 600] {
            let buffer = SabrBufferSettings(backSeconds: seconds, cacheMiB: 64)
            let cache = SabrFragmentCache(maxMiB: buffer.cacheMiB,
                                          backBufferMs: buffer.backMilliseconds)
            let bytes = Data(repeating: 0xAB, count: 23 * 1_048_576)
            // Recent media is deliberately least recently used. The farther
            // fragment is outside 300s, but inside the 600s rewind horizon.
            _ = try await cache.data(for: "recent") { bytes }
            await cache.recordCachedMedia(SabrMediaReference(
                url: "recent", itag: 137, startMs: 600_000, durationMs: 4_000))
            _ = try await cache.data(for: "farther") { bytes }
            await cache.recordCachedMedia(SabrMediaReference(
                url: "farther", itag: 137, startMs: 290_000, durationMs: 4_000))
            _ = await cache.prefetchSnapshot(audioItag: 140, videoItag: 137,
                                              positionMs: 700_000)
            let before = await cache.cachedRanges(retainFromMs: 0)
            XCTAssertTrue(before.contains { $0.startMs == 290_000 },
                          "Extra past media stays usable until space is needed")
            _ = try await cache.data(for: "future") { bytes }
            await cache.recordCachedMedia(SabrMediaReference(
                url: "future", itag: 137, startMs: 700_000, durationMs: 4_000))
            let after = await cache.cachedRanges(retainFromMs: 0)
            XCTAssertTrue(after.contains { $0.startMs == 700_000 })
            XCTAssertTrue(after.contains { $0.startMs == (seconds == 300 ? 600_000 : 290_000) })
            XCTAssertFalse(after.contains { $0.startMs == (seconds == 300 ? 290_000 : 600_000) })
            let used = await cache.bytesInUse
            XCTAssertEqual(used, 2 * bytes.count)
            await cache.clear()
        }
    }

    func testSabrMailboxIsOrderedAndDrainsBeforeFinishing() async throws {
        let mailbox = SabrWindowMailbox(capacity: 2)
        let first = try JSONDecoder().decode(SabrWindow.self, from: Data(
            #"{"ready":true,"generation":1,"durationMs":20000}"#.utf8
        ))
        let second = try JSONDecoder().decode(SabrWindow.self, from: Data(
            #"{"ready":true,"generation":2,"durationMs":30000}"#.utf8
        ))
        try await mailbox.offer(first)
        try await mailbox.offer(second)
        await mailbox.finish()
        let a = try await mailbox.next()
        let b = try await mailbox.next()
        let done = try await mailbox.next()
        XCTAssertEqual(a?.generation, 1)
        XCTAssertEqual(b?.generation, 2)
        XCTAssertNil(done)
    }

    func testSabrMailboxAppliesBackpressureWithoutDroppingWindows() async throws {
        let mailbox = SabrWindowMailbox(capacity: 1)
        let first = try JSONDecoder().decode(SabrWindow.self, from: Data(
            #"{"ready":true,"generation":3}"#.utf8
        ))
        let second = try JSONDecoder().decode(SabrWindow.self, from: Data(
            #"{"ready":true,"generation":4}"#.utf8
        ))
        try await mailbox.offer(first)
        let producer = Task { try await mailbox.offer(second) }
        try await Task.sleep(nanoseconds: 150_000_000)
        let pendingCount = await mailbox.queuedCount
        XCTAssertEqual(pendingCount, 1, "A full mailbox must not grow past capacity")
        let received = try await mailbox.next()
        XCTAssertEqual(received?.generation, 3)
        try await producer.value
        let remaining = try await mailbox.next()
        XCTAssertEqual(remaining?.generation, 4)
        await mailbox.finish()
    }

    func testSabrMailboxPropagatesFailureAfterBufferedWindows() async throws {
        let mailbox = SabrWindowMailbox()
        let item = try JSONDecoder().decode(SabrWindow.self, from: Data(
            #"{"ready":true,"generation":8}"#.utf8
        ))
        try await mailbox.offer(item)
        await mailbox.finish(error: SabrFailure.invalidResponse("network stopped"))
        let played = try await mailbox.next()
        XCTAssertEqual(played?.generation, 8)
        do {
            _ = try await mailbox.next()
            XCTFail("Expected failed producer to be reported")
        } catch SabrFailure.invalidResponse(let message) {
            XCTAssertEqual(message, "network stopped")
        }
    }

}
