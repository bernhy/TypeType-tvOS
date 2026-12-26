import XCTest
@testable import TypeTypeTV

final class SabrCacheCoverageTests: XCTestCase {
    func testTimelineShowsOnlyCommonCachedRangesAndPreservesGaps() {
        let ranges = [
            SabrBufferedRange(itag: 140, startMs: 20_000, endMs: 40_000),
            SabrBufferedRange(itag: 137, startMs: 25_000, endMs: 50_000),
            SabrBufferedRange(itag: 140, startMs: 0, endMs: 12_000),
            SabrBufferedRange(itag: 137, startMs: 5_000, endMs: 15_000),
            SabrBufferedRange(itag: 999, startMs: 0, endMs: 50_000),
            SabrBufferedRange(itag: 140, startMs: 35_000, endMs: 45_000)
        ]
        XCTAssertEqual(SabrTimelineBufferCoverage.common(ranges, audioItag: 140, videoItag: 137),
            [SabrTimelineBufferRange(startMs: 5_000, endMs: 12_000),
             SabrTimelineBufferRange(startMs: 25_000, endMs: 45_000)])
        XCTAssertTrue(SabrTimelineBufferCoverage.common(ranges, audioItag: 141, videoItag: 137).isEmpty)
        let clipped = SabrTimelineBufferRange(startMs: 5_000, endMs: 15_000)
        XCTAssertEqual(clipped.fraction(durationMs: 10_000), 0.5...1.0)
        XCTAssertNil(clipped.fraction(durationMs: 0))
        XCTAssertNil(clipped.fraction(durationMs: 4_000))
    }

    func testLocalSeekReplayUsesOnlyCompleteSameGenerationWindows() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let audio = SabrFragment(url: "/audio/segment/1", startMs: 0, durationMs: 10_000)
        let video = SabrFragment(url: "/video/segment/1", startMs: 0, durationMs: 10_000)
        let window = SabrWindow(sessionId: "session", generation: 1, ready: true,
            retryAfterMs: nil, status: nil, durationMs: 20_000, endOfStream: false,
            startTimeMs: 0, audio: SabrTrack(mime: nil, initUrl: "/audio/init", segments: [audio]),
            video: SabrTrack(mime: nil, initUrl: "/video/init", segments: [video]),
            terminalError: nil, recoveryAction: nil, retryVideoItags: nil)
        for key in ["/audio/init", "/video/init", audio.url, video.url] {
            _ = try await cache.data(for: key) { Data([1, 2, 3]) }
        }
        await cache.recordCachedMedia(SabrMediaReference(url: audio.url, itag: 140,
                                                         startMs: 0, durationMs: 10_000))
        await cache.recordCachedMedia(SabrMediaReference(url: video.url, itag: 137,
                                                         startMs: 0, durationMs: 10_000))
        let loaded = await cache.prefetchSnapshot(audioItag: 140, videoItag: 137,
                                                  positionMs: 5_000)
        XCTAssertEqual(loaded.timelineRanges, [SabrTimelineBufferRange(startMs: 0, endMs: 10_000)])
        await cache.recordReplayWindow(window)
        let replay = await cache.replay(sessionId: "session", generation: 1,
                                        audioItag: 140, videoItag: 137, targetMs: 5_000)
        XCTAssertEqual(replay?.throughMs, 10_000)
        let wrongGeneration = await cache.replay(sessionId: "session", generation: 2,
                                        audioItag: 140, videoItag: 137, targetMs: 5_000)
        XCTAssertNil(wrongGeneration)
        let unrelated = await cache.replay(sessionId: "replacement", generation: 1,
            audioItag: 140, videoItag: 137, targetMs: 5_000)
        XCTAssertNil(unrelated)
        await cache.registerVerifiedSplice(from: "session", generation: 1,
                                          to: "replacement", generation: 1)
        let afterSplice = await cache.replay(sessionId: "replacement", generation: 1,
            audioItag: 140, videoItag: 137, targetMs: 5_000)
        XCTAssertEqual(afterSplice?.windows.first?.sessionId, "session")
        XCTAssertEqual(afterSplice?.throughMs, 10_000)
        await cache.discard(video.url)
        let discarded = await cache.prefetchSnapshot(audioItag: 140, videoItag: 137,
                                                     positionMs: 5_000)
        XCTAssertTrue(discarded.timelineRanges.isEmpty)
        let missing = await cache.replay(sessionId: "session", generation: 1,
                                        audioItag: 140, videoItag: 137, targetMs: 5_000)
        XCTAssertNil(missing)
        await cache.clear()
    }

    func testSameSessionGoSeekRetainsVerifiedDiskBytesAndDescriptors() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let base = "/api/sabr/playback/abc/"
        let a = SabrFragment(url: base + "140/segment/1?generation=1",
                             startMs: 0, durationMs: 10_000)
        let v = SabrFragment(url: base + "137/segment/1?generation=1",
                             startMs: 0, durationMs: 10_000)
        let ai = base + "140/init?generation=1", vi = base + "137/init?generation=1"
        for key in [ai, vi, a.url, v.url] {
            _ = try await cache.data(for: key) { Data([1, 2, 3]) }
        }
        await cache.recordCachedMedia(SabrMediaReference(url: a.url, itag: 140,
            startMs: 0, durationMs: 10_000))
        await cache.recordCachedMedia(SabrMediaReference(url: v.url, itag: 137,
            startMs: 0, durationMs: 10_000))
        let window = SabrWindow(sessionId: "abc", generation: 1, ready: true,
            retryAfterMs: nil, status: nil, durationMs: 20_000, endOfStream: false,
            startTimeMs: 0, audio: SabrTrack(mime: nil, initUrl: ai, segments: [a]),
            video: SabrTrack(mime: nil, initUrl: vi, segments: [v]),
            terminalError: nil, recoveryAction: nil, retryVideoItags: nil)
        await cache.recordReplayWindow(window)
        let before = await cache.bytesInUse
        await cache.rebindGeneration(sessionId: "abc", from: 1, to: 2)
        let after = await cache.bytesInUse
        XCTAssertEqual(before, after)
        let replay = await cache.replay(sessionId: "abc", generation: 2,
            audioItag: 140, videoItag: 137, targetMs: 5_000)
        XCTAssertEqual(replay?.throughMs, 10_000)
        XCTAssertEqual(replay?.windows.first?.video?.segments.first?.url,
                       base + "137/segment/1?generation=2")
        let bytes = try await cache.data(for: base + "137/segment/1?generation=2") {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(bytes, Data([1, 2, 3]))
        XCTAssertNil(SabrRetainedGeneration.reference(
            "https://other.invalid" + v.url, sessionId: "abc", from: 1, to: 2))
        XCTAssertNil(SabrRetainedGeneration.reference(
            v.url, sessionId: "other", from: 1, to: 2))
        XCTAssertNil(SabrRetainedGeneration.reference(
            v.url + "&extra=1", sessionId: "abc", from: 1, to: 2))
        await cache.clear()
    }

    func testAudioSwitchReuseRequiresIdenticalInitializationAndExactVideoRoute() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let source = SabrVideoReuseSource(sourceSession: "old", sourceGeneration: 3,
            targetSession: "new", targetGeneration: 1, itag: 137)
        _ = try await cache.data(for: source.sourceInit) { Data([1, 2, 3]) }
        _ = try await cache.data(for: source.targetInit) { Data([1, 2, 4]) }
        let mismatch = await cache.verifiedVideoReuse(source)
        XCTAssertNil(mismatch)
        await cache.discard(source.targetInit)
        _ = try await cache.data(for: source.targetInit) { Data([1, 2, 3]) }
        let compatible = await cache.verifiedVideoReuse(source)
        XCTAssertNotNil(compatible)
        let oldPart = "/api/sabr/playback/old/137/segment/2?generation=3"
        _ = try await cache.data(for: oldPart) { Data([5, 6, 7]) }
        await cache.recordCachedMedia(SabrMediaReference(url: oldPart, itag: 137,
            startMs: 10_000, durationMs: 5_000))
        let newPart = SabrMediaReference(
            url: "/api/sabr/playback/new/137/segment/2?generation=1",
            itag: 137, startMs: 10_000, durationMs: 5_000)
        let match = await cache.videoProbeMatches(newPart, source: source, fresh: Data([5, 6, 7]))
        let wrongBytes = await cache.videoProbeMatches(newPart, source: source, fresh: Data([5, 6, 8]))
        XCTAssertTrue(match)
        XCTAssertFalse(wrongBytes)
        await cache.beginStaging(sessionId: "new")
        await cache.activateStaging(sessionId: "new", reuse: source)
        let snapshot = await cache.prefetchSnapshot(audioItag: 140, videoItag: 137,
                                                    positionMs: 10_000)
        XCTAssertEqual(snapshot.throughMs, 10_000)
        XCTAssertEqual(snapshot.audioThroughMs, 10_000)
        XCTAssertEqual(snapshot.retainedVideoThroughMs, 15_000)
        XCTAssertTrue(snapshot.timelineRanges.isEmpty)
        XCTAssertEqual(source.sourceReference(
            "/api/sabr/playback/new/137/segment/2?generation=1"),
            "/api/sabr/playback/old/137/segment/2?generation=3")
        XCTAssertNil(source.sourceReference(
            "/api/sabr/playback/new/140/segment/2?generation=1"))
        XCTAssertNil(source.sourceReference(
            "/api/sabr/playback/other/137/segment/2?generation=1"))
        await cache.clear()
    }

    func testMappedDiskCacheHitReturnsIdenticalVerifiedMedia() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let key = "https://example.invalid/media/test"
        let payload = Data(repeating: 0xA5, count: 8_192)
        let first = try await cache.data(for: key) { payload }
        let second = try await cache.data(for: key) {
            XCTFail("Valid mapped disk cache hit should not refetch media")
            return Data()
        }
        XCTAssertEqual(first, second)
        XCTAssertEqual(second, payload)
        let retainedCount = await cache.itemCount
        XCTAssertEqual(retainedCount, 1)
        await cache.clear()
    }

    func testDiscardMalformedFragmentRemovesCachedBytesAndCoverage() async throws {
        let cache = SabrFragmentCache(maxMiB: 64)
        let key = "https://example.invalid/segment/1"
        let first = try await cache.data(for: key) { Data([0x00, 0x11]) }
        XCTAssertEqual(first, Data([0x00, 0x11]))
        await cache.recordCachedMedia(SabrMediaReference(
            url: key, itag: 137, startMs: 0, durationMs: 1_000
        ))
        let initialCoverage = await cache.cachedRanges(retainFromMs: 0)
        XCTAssertEqual(initialCoverage.count, 1)
        await cache.discard(key)
        let emptyCoverage = await cache.cachedRanges(retainFromMs: 0)
        XCTAssertTrue(emptyCoverage.isEmpty)
        let second = try await cache.data(for: key) { Data([0x22, 0x33]) }
        XCTAssertEqual(second, Data([0x22, 0x33]))
        let count = await cache.itemCount
        XCTAssertEqual(count, 1)
        await cache.clear()
    }


    private func fragment(_ itag: Int, _ start: Int64, _ duration: Int64, _ url: String) -> SabrMediaReference {
        SabrMediaReference(url: url, itag: itag, startMs: start, durationMs: duration)
    }

    func testIncomingVideoSegmentsSortBySequenceNotIncorrectMetadataStart() {
        // Observed seq 32 was advertised at 183.683s although its native
        // fMP4 decode start was 176.643s; seq 33 starts before that advertised
        // timestamp. Sorting by startMs skips it in the decoder's timeline.
        func segment(_ number: Int, _ start: Int64, _ duration: Int64) -> SabrFragment {
            SabrFragment(
                url: "https://example.org/sabr/playback/s/137/segment/\(number)",
                startMs: start, durationMs: duration
            )
        }
        let incoming = [
            segment(34, 185_952, 6_741),
            segment(32, 183_683, 3_003),
            segment(33, 181_482, 4_470)
        ]
        XCTAssertEqual(
            SabrSequenceOrder.ordered(incoming).compactMap {
                SabrSequenceOrder.sequence($0.url)
            },
            [32, 33, 34]
        )
        let fallback = [
            SabrFragment(url: "https://example.org/unknown", startMs: 20, durationMs: 10),
            SabrFragment(url: "https://example.org/other", startMs: 10, durationMs: 10)
        ]
        XCTAssertEqual(SabrSequenceOrder.ordered(fallback).map(\.startMs), [10, 20])
    }

    func testCachedLookaheadKeepsSequenceOrderDespiteMetadataReversal() {
        let references: [SabrMediaReference] = [
            fragment(137, 183_683, 3_003, "https://example.org/s/137/32"),
            fragment(137, 181_482, 200, "https://example.org/s/137/33"),
            fragment(137, 185_952, 6_741, "https://example.org/s/137/34")
        ]
        let ranges = SabrCachedRangePlanner.playableRanges(
            from: references, retainFromMs: 181_000
        )
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(ranges[0].startMs, 181_482)
        XCTAssertEqual(ranges[0].endMs, 192_693)
    }

    func testMissingVODWindowDescriptorIsRecoveredByExactSessionURL() {
        let reference = "https://example.org/api/sabr/playback/opaque/137/segment/34?generation=7"
        let response = [SabrFragment(
            url: reference, startMs: 185_952, durationMs: 6_741
        )]
        let repaired = SabrMissingSegmentRepair.augmented(response, after: 32)
        XCTAssertEqual(repaired.count, 2)
        XCTAssertEqual(repaired.compactMap { SabrSequenceOrder.sequence($0.url) }, [33, 34])
        XCTAssertEqual(repaired[0].url,
                       "https://example.org/api/sabr/playback/opaque/137/segment/33?generation=7")
        XCTAssertEqual(repaired[0].durationMs, 1)
        XCTAssertEqual(repaired[1], response[0])
        XCTAssertEqual(SabrMissingSegmentRepair.augmented(response, after: 33), response)
        XCTAssertEqual(SabrMissingSegmentRepair.augmented(response, after: nil), response)
    }

    func testMissingMediaRepairRejectsUnrelatedOrUntrustedAddresses() {
        let noGeneration = SabrFragment(
            url: "https://example.org/api/sabr/playback/opaque/137/segment/34",
            startMs: 185_952, durationMs: 6_741
        )
        XCTAssertEqual(SabrMissingSegmentRepair.augmented([noGeneration], after: 32),
                       [noGeneration])
        let jump = SabrFragment(
            url: "https://example.org/api/sabr/playback/opaque/137/segment/35?generation=7",
            startMs: 185_952, durationMs: 6_741
        )
        // Do not guess two or more missing media fragments.
        XCTAssertEqual(SabrMissingSegmentRepair.augmented([jump], after: 32), [jump])
        XCTAssertNil(SabrMissingSegmentRepair.missingURL(
            before: "https://example.org/api/sabr/playback/opaque/137/init?generation=7",
            sequence: 33
        ))
    }

    func testProgressivePrefetchPublishesContiguousPerTrackPrefixes() {
        func fragment(_ itag: Int, _ seq: Int, _ start: Int64) -> SabrFragment {
            SabrFragment(url: "https://example.org/media/\(itag)/\(seq)",
                         startMs: start, durationMs: 3_000)
        }
        func ref(_ part: SabrFragment, _ itag: Int) -> SabrMediaReference {
            SabrMediaReference(url: part.url, itag: itag,
                               startMs: part.startMs, durationMs: part.durationMs)
        }
        let v1 = fragment(137, 12, 59_826)
        let v2 = fragment(137, 13, 64_664)
        let a1 = fragment(140, 7, 59_907)
        let a2 = fragment(140, 8, 69_862)
        var delivery = SabrPrefetchDelivery(audio: [a1, a2], video: [v1, v2])
        let initial = delivery.completed([ref(v2, 137), ref(a1, 140)])
        XCTAssertTrue(initial.video.isEmpty)
        XCTAssertEqual(initial.audio, [a1])
        let next = delivery.completed([ref(v1, 137)])
        XCTAssertEqual(next.video, [v1, v2])
        XCTAssertTrue(next.audio.isEmpty)
        let last = delivery.completed([ref(a2, 140)])
        XCTAssertEqual(last.audio, [a2])
        XCTAssertTrue(last.video.isEmpty)
        let repeated = delivery.completed([ref(v1, 137), ref(a2, 140)])
        XCTAssertTrue(repeated.audio.isEmpty)
        XCTAssertTrue(repeated.video.isEmpty)
    }

    func testServerWindowDiscoveryDoesNotSkipAheadToCached121Seconds() {
        // The server uses bufferedEndFor to jump to the end of a reported
        // range. With [0,121_000] the old client skipped media descriptors
        // even though the renderer had only reached ~23 seconds.
        let downloaded: [SabrBufferedRange] = [
            SabrBufferedRange(itag: 137, startMs: 0, endMs: 121_000),
            SabrBufferedRange(itag: 140, startMs: 0, endMs: 121_000)
        ]
        XCTAssertEqual(downloaded.count, 2)
        XCTAssertTrue(SabrSequentialWindowPolicy.advertisedRanges.isEmpty)
        XCTAssertEqual(SabrSequentialWindowPolicy.requestPosition(
            first: true, startMs: 0, continuousEndMs: 0
        ), 0)
        XCTAssertEqual(SabrSequentialWindowPolicy.requestPosition(
            first: false, startMs: 0, continuousEndMs: 23_000
        ), 23_000)
        XCTAssertEqual(SabrSequentialWindowPolicy.requestPosition(
            first: false, startMs: 0, continuousEndMs: 48_000
        ), 48_000)
    }

    func testWindowDiscoveryUsesCommonMediaFrontierNotPlayhead() {
        let coverage = SabrPlaybackCoverage(
            audioItag: 140, videoItag: 137, positionMs: 0
        )
        // No track can be skipped before its first completed segment.
        XCTAssertEqual(SabrSequentialWindowPolicy.requestPosition(
            first: false, startMs: 0, continuousEndMs: coverage.safeEndMs
        ), 0)
    }

    func testNeverAdvertiseEvictedAudioAsFullyBufferedVideo() {
        // The audio fragment between 4 and 8 seconds was evicted; its
        // absence must not be hidden behind the video high-water mark.
        let pieces = [
            fragment(140, 0, 4_000, "a0"),
            fragment(140, 8_000, 4_000, "a8"),
            fragment(137, 0, 4_000, "v0"),
            fragment(137, 4_000, 4_000, "v4"),
            fragment(137, 8_000, 4_000, "v8")
        ]
        let ranges = SabrCachedRangePlanner.ranges(from: pieces, retainFromMs: 0)
        XCTAssertEqual(ranges.filter { $0.itag == 140 }.count, 2)
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            ranges, audioItag: 140, videoItag: 137, positionMs: 2_000
        ), 4_000)
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            ranges, audioItag: 140, videoItag: 137, positionMs: 6_000
        ), 6_000)
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            ranges, audioItag: 140, videoItag: 137, positionMs: 9_000
        ), 12_000)
    }

    func testClampsOldRangesAndMergesOnlyTrulyContiguousBytes() {
        let pieces = [
            fragment(140, 0, 4_000, "a0"),
            fragment(140, 4_000, 4_000, "a4"),
            fragment(140, 8_100, 3_900, "a8"),
            fragment(137, 0, 8_000, "v0")
        ]
        let ranges = SabrCachedRangePlanner.ranges(from: pieces, retainFromMs: 2_000)
        let audio = ranges.filter { $0.itag == 140 }
        XCTAssertEqual(audio.count, 2)
        XCTAssertEqual(audio[0].startMs, 2_000)
        XCTAssertEqual(audio[0].endMs, 8_000)
        XCTAssertEqual(audio[1].startMs, 8_100)
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            ranges, audioItag: 140, videoItag: 137, positionMs: 2_000
        ), 8_000)
        XCTAssertTrue(SabrCachedRangePlanner.ranges(from: pieces, retainFromMs: 13_000).isEmpty)
    }

    func testPlayableCacheLookaheadBridgesOnlyConsecutiveSabrSequenceGaps() {
        // Exact intervals must remain separate for server bufferedRanges,
        // but local lookahead needs to follow the same confirmed sequence
        // continuity that the SABR decoder accepts.
        func v(_ sequence: Int, _ start: Int64, _ duration: Int64) -> SabrMediaReference {
            fragment(137, start, duration,
                     "https://example.org/sabr/playback/test/137/segment/\(sequence)?generation=0")
        }
        func a(_ sequence: Int, _ start: Int64, _ duration: Int64) -> SabrMediaReference {
            fragment(140, start, duration,
                     "https://example.org/sabr/playback/test/140/segment/\(sequence)?generation=0")
        }
        let pieces = [
            v(4, 0, 24_391),
            v(5, 24_758, 3_404),
            v(6, 28_162, 3_404),
            v(7, 35_168, 4_638),
            v(8, 39_806, 7_476),
            v(10, 50_317, 6_774),
            a(1, 0, 20_000),
            a(2, 20_000, 20_000),
            a(3, 40_000, 20_000)
        ]
        let exact = SabrCachedRangePlanner.ranges(from: pieces, retainFromMs: 0)
        XCTAssertGreaterThan(exact.filter { $0.itag == 137 }.count, 1)
        let playable = SabrCachedRangePlanner.playableRanges(from: pieces, retainFromMs: 0)
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            playable, audioItag: 140, videoItag: 137, positionMs: 0), 47_282)
        // Confirmed *missing* sequence 9 must not be bridged, even though
        // there are cached video bytes after it.
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            playable, audioItag: 140, videoItag: 137, positionMs: 30_000), 47_282)
        // Separate example with strictly ordered sequence 9->10, including
        // the observed 3,035-ms metadata gap.
        let chain = [
            v(9, 0, 47_282),
            v(10, 50_317, 6_774),
            a(1, 0, 60_000)
        ]
        let joined = SabrCachedRangePlanner.playableRanges(from: chain, retainFromMs: 0)
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            joined, audioItag: 140, videoItag: 137, positionMs: 0), 57_091)
    }

    func testRealVodSequentialTimestampJumpsAreAcceptedByPlayerAndCache() throws {
        // 2026-11-14 device trace: itag=137, seq 118->119 at ~10:20.
        // Both media fragments are present, but the second one starts 4.370s
        // after the first fragment's *declared* end. Reopening the SABR
        // session returned identical metadata and could never fix this.
        func video(_ seq: Int, _ start: Int64, _ duration: Int64) -> SabrFragment {
            SabrFragment(
                url: "https://example.org/sabr/playback/session/137/segment/\(seq)",
                startMs: start, durationMs: duration
            )
        }
        let first = video(118, 620_486, 19_820)
        let second = video(119, 644_676, 4_438)
        var coverage = SabrPlaybackCoverage(audioItag: 140, videoItag: 137,
                                            positionMs: 620_486, stage: "test")
        try coverage.acceptVideo(first)
        try coverage.acceptVideo(second)
        XCTAssertEqual(coverage.videoEndMs, 649_114)

        let pieces = [
            fragment(137, first.startMs, first.durationMs, first.url),
            fragment(137, second.startMs, second.durationMs, second.url),
            fragment(140, 620_486, 30_000,
                     "https://example.org/sabr/playback/session/140/segment/63")
        ]
        let playable = SabrCachedRangePlanner.playableRanges(
            from: pieces, retainFromMs: 620_486
        )
        XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
            playable, audioItag: 140, videoItag: 137, positionMs: 620_486
        ), 649_114)

        // A previous incident at ~2:42 had 7.040s between seq 31->32.
        var earlier = SabrPlaybackCoverage(audioItag: 140, videoItag: 137,
                                            positionMs: 170_000, stage: "test")
        try earlier.acceptVideo(video(31, 170_000, 6_643))
        try earlier.acceptVideo(video(32, 183_683, 3_003))
        XCTAssertEqual(earlier.videoEndMs, 186_686)
    }

    func testLargeOrMissingSequenceVODGapStillFails() throws {
        func video(_ seq: Int, _ start: Int64, _ duration: Int64) -> SabrFragment {
            SabrFragment(
                url: "https://example.org/sabr/playback/session/137/segment/\(seq)",
                startMs: start, durationMs: duration
            )
        }
        var missing = SabrPlaybackCoverage(audioItag: 140, videoItag: 137,
                                            positionMs: 620_486)
        try missing.acceptVideo(video(118, 620_486, 19_820))
        XCTAssertThrowsError(
            try missing.acceptVideo(video(120, 644_676, 4_438))
        )

        var excessive = SabrPlaybackCoverage(audioItag: 140, videoItag: 137,
                                              positionMs: 620_486)
        try excessive.acceptVideo(video(118, 620_486, 19_820))
        XCTAssertThrowsError(
            try excessive.acceptVideo(video(119, 648_307, 4_438))
        )
    }

    func testUnidentifiedOrMissingSequenceCannotBridgeFourSecondGap() {
        let a = fragment(140, 0, 60_000, "https://example.org/140/segment/1")
        for next in [13, 16] {
            let parts = [
                fragment(137, 0, 24_391, "https://example.org/137/segment/11"),
                fragment(137, 24_758, 3_404, "https://example.org/137/segment/\(next)"),
                a
            ]
            let playable = SabrCachedRangePlanner.playableRanges(
                from: parts, retainFromMs: 0)
            XCTAssertEqual(SabrCachedRangePlanner.cachedThrough(
                playable, audioItag: 140, videoItag: 137, positionMs: 0), 24_391)
        }
    }

    func testInvalidTimestampCannotOverflowBufferedRanges() {
        let ranges = SabrCachedRangePlanner.ranges(from: [
            fragment(140, Int64.max - 2, 10, "overflow"),
            fragment(140, -1, 4_000, "negative"),
            fragment(140, 1_000, 0, "zero")
        ], retainFromMs: 0)
        XCTAssertTrue(ranges.isEmpty)
    }
    func testRendererUnderflowUsesActualEnqueuedSamplesNotNetworkCoverage() {
        // The server can already report 120 seconds on disk while the
        // audio/video renderers have only received 11 and 8 seconds.
        XCTAssertFalse(SabrRendererCoverage.shouldPause(
            clockMs: 2_000, audioEndMs: 0, videoEndMs: 0))
        XCTAssertFalse(SabrRendererCoverage.shouldPause(
            clockMs: 5_000, audioEndMs: 11_000, videoEndMs: 8_000))
        XCTAssertTrue(SabrRendererCoverage.shouldPause(
            clockMs: 7_600, audioEndMs: 11_000, videoEndMs: 8_000))
        XCTAssertFalse(SabrRendererCoverage.shouldPause(
            clockMs: 7_600, audioEndMs: 11_000, videoEndMs: 9_000))
        XCTAssertEqual(SabrRendererCoverage.commonEnd(
            audioEndMs: 11_000, videoEndMs: 8_000), 8_000)
    }

    func testPlaybackHUDDoesNotOverrunBeforeDurationIsKnown() {
        // Resume at 49.654 seconds before the first SABR response advertises
        // the total duration: ProgressView must not be given value > total.
        XCTAssertEqual(SabrProgressDisplay.total(durationMs: 0), 1)
        XCTAssertEqual(SabrProgressDisplay.value(49.654, durationMs: 0), 1)
        XCTAssertEqual(SabrProgressDisplay.value(49.654, durationMs: 100_000), 49.654)
        XCTAssertEqual(SabrProgressDisplay.value(200, durationMs: 100_000), 100)
        XCTAssertEqual(SabrProgressDisplay.value(-2, durationMs: 100_000), 0)
        XCTAssertEqual(SabrProgressDisplay.value(.infinity, durationMs: 100_000), 0)
    }

}

/// Regression for the 360p/libvpx trace: new AAC starts at 9.984 s while
/// the video feeder still owns the previous prefix. It must not wait for
/// that feeder, and a prepared prefix is not yet a recovery checkpoint.
final class SabrPreparedPrefixQueueTests: XCTestCase {
    @MainActor
    func testAudioCanAdvanceWhilePreviousVideoIsStillInFlight() async throws {
        let queue = SabrPreparedPrefixQueue<Int>()
        let first = try await queue.offer(audio: [1, 2], video: [10, 11], endMs: 9_985)
        let video1 = try await queue.next(.video)
        let audio1 = try await queue.next(.audio)
        XCTAssertEqual(audio1?.samples, [1, 2])
        XCTAssertEqual(video1?.samples, [10, 11])
        XCTAssertNil(queue.complete(.audio, id: first))

        let second = try await queue.offer(audio: [3, 4], video: [12], endMs: 16_016)
        let audio2 = try await queue.next(.audio)
        XCTAssertEqual(audio2?.id, second)
        XCTAssertEqual(audio2?.samples, [3, 4])
        XCTAssertNil(queue.complete(.audio, id: second))
        XCTAssertEqual(queue.outstandingCount, 2)
        // Audio has submitted both prefixes, but video is still on the first.
        XCTAssertEqual(queue.complete(.video, id: first), 9_985)
        XCTAssertEqual(queue.outstandingCount, 1)
        let video2 = try await queue.next(.video)
        XCTAssertEqual(video2?.id, second)
        XCTAssertEqual(video2?.samples, [12])
        XCTAssertEqual(queue.complete(.video, id: second), 16_016)
        XCTAssertTrue(queue.isEmpty)
    }

    @MainActor
    func testCapacityIncludesClaimedButUnfinishedWork() async throws {
        let queue = SabrPreparedPrefixQueue<Int>(capacity: 1)
        let first = try await queue.offer(audio: [1], video: [10], endMs: 5_000)
        _ = try await queue.next(.audio)
        _ = try await queue.next(.video)
        // Owning the buffers is not a completion signal for the producer.
        let waiting = Task { @MainActor in
            try await queue.offer(audio: [2], video: [20], endMs: 10_000)
        }
        await Task.yield()
        XCTAssertEqual(queue.outstandingCount, 1)
        XCTAssertNil(queue.complete(.audio, id: first))
        XCTAssertEqual(queue.outstandingCount, 1)
        XCTAssertEqual(queue.complete(.video, id: first), 5_000)
        let second = try await waiting.value
        XCTAssertEqual(second, first + 1)
        XCTAssertEqual(queue.outstandingCount, 1)
        queue.close(discard: true)
    }

    @MainActor
    func testEOFDrainsEveryTrackIncludingEmptyPrefixes() async throws {
        let queue = SabrPreparedPrefixQueue<Int>()
        let first = try await queue.offer(audio: [], video: [1], endMs: 5_000)
        let second = try await queue.offer(audio: [2], video: [], endMs: 5_372)
        queue.close()
        let audio1 = try await queue.next(.audio)
        XCTAssertEqual(audio1?.samples, [])
        XCTAssertNil(queue.complete(.audio, id: first))
        let audio2 = try await queue.next(.audio)
        XCTAssertEqual(audio2?.samples, [2])
        XCTAssertNil(queue.complete(.audio, id: second))
        let noAudio = try await queue.next(.audio)
        XCTAssertNil(noAudio)
        let video1 = try await queue.next(.video)
        XCTAssertEqual(video1?.samples, [1])
        XCTAssertEqual(queue.complete(.video, id: first), 5_000)
        let video2 = try await queue.next(.video)
        XCTAssertEqual(video2?.samples, [])
        XCTAssertEqual(queue.complete(.video, id: second), 5_372)
        let noVideo = try await queue.next(.video)
        XCTAssertNil(noVideo)
        XCTAssertTrue(queue.isEmpty)
    }

    @MainActor
    func testCancellationUnblocksEmptyConsumerAndFullProducer() async throws {
        let empty = SabrPreparedPrefixQueue<Int>()
        let consumer = Task { @MainActor in try await empty.next(.audio) }
        await Task.yield()
        consumer.cancel()
        do {
            _ = try await consumer.value
            XCTFail("Cancelled empty consumer must throw")
        } catch is CancellationError {}

        let full = SabrPreparedPrefixQueue<Int>(capacity: 1)
        _ = try await full.offer(audio: [1], video: [2], endMs: 2_000)
        let producer = Task { @MainActor in
            try await full.offer(audio: [3], video: [4], endMs: 4_000)
        }
        await Task.yield()
        producer.cancel()
        do {
            _ = try await producer.value
            XCTFail("Cancelled full producer must throw")
        } catch is CancellationError {}
        XCTAssertEqual(full.outstandingCount, 1)
        full.close(discard: true)
        let result = try await full.next(.video)
        XCTAssertNil(result)
    }
}
