import Foundation
import XCTest
@testable import TypeTypeTV

final class TVServerErrorMappingTests: XCTestCase {
    private func response(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "https://example.invalid/api/streams/youtube/sabr")!,
                        statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: headers)!
    }

    func testLiveWindowUsesServerSourceCoordinates() throws {
        let data = Data(#"{"sessionId":"s","generation":1,"ready":true,"startTimeMs":120000,"live":{"active":true,"postLiveDvr":false,"headSequence":30,"headTimeMs":128000,"seekableStartMs":60000,"seekableEndMs":124000,"atLiveEdge":true,"targetLatencyMs":2000}}"#.utf8)
        let reply = try JSONDecoder().decode(SabrSessionReply.self, from: data)
        XCTAssertEqual(reply.startTimeMs, 120_000)
        let window = try XCTUnwrap(reply.live)
        XCTAssertTrue(window.valid)
        XCTAssertEqual(window.clamped(1_000), 60_000)
        XCTAssertEqual(window.clamped(999_000), 124_000)
    }

    func test123YouTubeProviderRepairIsNotACodecFailure() throws {
        for recovering in [true, false] {
            let data = Data("""
                {"code":"provider_access_blocked","recovering":\(recovering),"retryAfterMs":2000}
                """.utf8)
            let error = TVServerErrorMapping.sabrError(
                data: data, response: response(503), route: "sabr/playback/v"
            )
            guard case .providerAccessBlocked(let actual, let wait) = error else {
                return XCTFail("Missing typed provider state")
            }
            XCTAssertEqual(actual, recovering)
            XCTAssertEqual(wait, 2)
            XCTAssertEqual(SabrRecoveryPolicy().canRetry(error, completedAttempts: 1, elapsedSeconds: 0), recovering)
            XCTAssertFalse(SabrEarlySessionPrewarmPolicy.shouldPrepare(for: error))
            XCTAssertFalse(SabrManualQualityFallbackPolicy.shouldTryNext(
                error: error, initialized: false, currentIndex: 0, candidateCount: 2))
        }
    }

    func test123SignedHLSManifestUsesAPIRoute() throws {
        let api = try TypeTypeAPI(address: "https://example.invalid")
        XCTAssertEqual(api.hlsPlaybackURL("/streams/hls-manifest?token=test")?.absoluteString,
                       "https://example.invalid/api/streams/hls-manifest?token=test")
        XCTAssertEqual(api.hlsPlaybackURL("/api/streams/hls-manifest?token=test")?.absoluteString,
                       "https://example.invalid/api/streams/hls-manifest?token=test")
        XCTAssertNil(api.hlsPlaybackURL("//other.invalid/streams/hls-manifest?token=test"))
    }

    func test123DismissedContinueWatchingIsNotEligible() throws {
        var video = VideoItem(id: "v", title: "Video", url: "https://youtu.be/abc123def45",
                              thumbnailUrl: nil, uploaderName: nil, duration: 300, isLive: false)
        XCTAssertTrue(TVContinueWatchingPolicy.isEligible(video, positionMs: 30_000))
        video.hiddenFromContinue = true
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(video, positionMs: 30_000))
        video.hiddenFromContinue = false
        XCTAssertTrue(TVContinueWatchingPolicy.isEligible(video, positionMs: 30_000))
    }

    func test122RestrictionLinksAreCanonicalAndBoundToTheCurrentVideo() throws {
        let body = Data(#"{"code":"youtube_session_required","restriction":"age_restricted","youtubeUrl":"https://www.youtube.com/watch?v=abc123def45","youtubeLoginAvailable":true}"#.utf8)
        let mapped = TVServerErrorMapping.sabrError(
            data: body, response: response(400), route: "streams/youtube/sabr/bootstrap"
        )
        guard case .blocked(400, _, let problem) = mapped else {
            return XCTFail("Restriction must survive mapping")
        }
        XCTAssertEqual(problem.youtubeWatchURL(for: "https://youtu.be/abc123def45")?.absoluteString,
                       "https://www.youtube.com/watch?v=abc123def45")
        XCTAssertNil(problem.youtubeWatchURL(for: "https://youtu.be/abcdefghijk"))
        XCTAssertTrue(problem.permitsYoutubeConnection)
        XCTAssertFalse(SabrRecoveryPolicy().canRetry(mapped, completedAttempts: 1, elapsedSeconds: 0))
        let legacy = try XCTUnwrap(TVServerErrorMapping.decoded(Data(#"{"code":"members_only"}"#.utf8)))
        XCTAssertNil(legacy.youtubeWatchURL(for: "https://youtu.be/abc123def45"))
        XCTAssertFalse(legacy.permitsYoutubeConnection)
    }

    func test122ResumeRefusalRetainsRetryAfterWithoutCodecFallback() {
        let body = Data(#"{"code":"resume_refused","retryable":true,"retryAfterMs":4000,"startOver":true}"#.utf8)
        let error = TVServerErrorMapping.sabrError(data: body, response: response(503), route: "sabr/playback/v")
        guard case .resumeRefused(4, _) = error else {
            return XCTFail("Resume refusal must retain the restart action")
        }
        let policy = SabrRecoveryPolicy()
        XCTAssertTrue(policy.canRetry(error, completedAttempts: 1, elapsedSeconds: 0))
        XCTAssertEqual(policy.delayNanoseconds(for: error, attempt: 1), 4_000_000_000)
        XCTAssertFalse(SabrManualQualityFallbackPolicy.shouldTryNext(
            error: error, initialized: false, currentIndex: 0, candidateCount: 2))
    }

    func test122UpcomingAndPostLiveFiltersRemainIndependent() throws {
        var upcoming = VideoItem(id: "upcoming", title: "Scheduled", url: "https://youtu.be/abc123def45",
                                 thumbnailUrl: nil, uploaderName: nil, duration: -1, isLive: false)
        upcoming.isLiveContent = true
        var live = VideoItem(id: "live", title: "Live", url: "https://youtu.be/abcdefghijk",
                             thumbnailUrl: nil, uploaderName: nil, duration: -1, isLive: true)
        live.isLiveContent = true
        var archive = upcoming
        archive.isPostLive = true
        XCTAssertTrue(TVLiveStreamDisplayPolicy.isUpcoming(upcoming))
        XCTAssertFalse(TVLiveStreamDisplayPolicy.isUpcoming(live))
        XCTAssertFalse(TVLiveStreamDisplayPolicy.isUpcoming(archive))
        XCTAssertEqual(TVLiveStreamDisplayPolicy.visible([upcoming, live, archive],
            hideLiveStreams: false, hideUpcomingStreams: true), [live, archive])
        XCTAssertEqual(TVLiveStreamDisplayPolicy.visible([upcoming, live, archive],
            hideLiveStreams: true, hideUpcomingStreams: false), [upcoming, archive])
        XCTAssertEqual(TVLiveStreamDisplayPolicy.visible([upcoming, live, archive],
            hideLiveStreams: true), [upcoming, archive])
    }

    func test122OptionalRepresentationSizeDoesNotAffectSelection() throws {
        let video = try JSONDecoder().decode(SabrBootstrap.Video.self, from: Data(
            #"{"itag":137,"codec":"avc1","height":1080,"contentLength":123456789}"#.utf8
        ))
        XCTAssertEqual(video.contentLength, 123456789)
        XCTAssertFalse(SabrStreamSizeLabel.suffix(video.contentLength).isEmpty)
        XCTAssertEqual(SabrStreamSizeLabel.suffix(0), "")
        XCTAssertEqual(SabrStreamSizeLabel.suffix(nil), "")
    }

    func testMissingOptionalErrorFieldsDecode() {
        let problem = TVServerErrorMapping.decoded(Data(#"{"error":"Not found"}"#.utf8))
        XCTAssertEqual(problem?.error, "Not found")
        XCTAssertNil(problem?.code)
        XCTAssertFalse(problem?.isPermanentlyUnavailable ?? true)
    }

    func testPermanentUnavailableAndTransientSabrErrorsStayDistinct() {
        let missing = Data(#"{"code":"video_unavailable"}"#.utf8)
        if case .unavailable = TVServerErrorMapping.sabrError(
            data: missing, response: response(404), route: "streams/youtube/sabr") {
        } else { XCTFail("Unavailable video must not be retried forever") }

        for code in ["provider_paced", "upstream_timeout", "live_not_started",
                     "no_playable_streams", "members_only"] {
            let body = Data(("{\"code\":\"" + code + "\"}").utf8)
            if case .unavailable = TVServerErrorMapping.sabrError(
                data: body, response: response(422), route: "streams/youtube/sabr"
            ) { XCTFail("Must not suppress structured failure: " + code) }
        }
    }

    func testRetryAfterAndCorrelationID() {
        let body = Data(#"{"code":"provider_rate_limited","retryAfterMs":1350}"#.utf8)
        let failure = TVServerErrorMapping.apiError(
            data: body, response: response(429), route: "search")
        if case .retryAfter(429, "search", 2) = failure {
        } else { XCTFail("Retry-After milliseconds must round up") }

        let detailed = TVServerErrorMapping.apiError(
            data: Data(#"{"code":"members_only","requestId":"api-A1"}"#.utf8),
            response: response(403), route: "stream"
        )
        XCTAssertTrue(detailed.localizedDescription.contains("api-A1"))
    }
    func testVeryLargeServerRetryDelayIsClampedWithoutOverflow() {
        // A server's JSON integer is untrusted. Int.max previously overflowed
        // when the client calculated (milliseconds + 999) / 1000.
        let body = Data("{\"retryAfterMs\":\(Int.max)}".utf8)
        let problem = TVServerErrorMapping.decoded(body)
        XCTAssertEqual(problem?.retryAfterMs, Int.max)
        XCTAssertEqual(
            TVServerErrorMapping.retrySeconds(response(503), problem: problem),
            3_600
        )
        let small = TVServerErrorMapping.decoded(Data(#"{"retryAfterMs":1}"#.utf8))
        XCTAssertEqual(
            TVServerErrorMapping.retrySeconds(response(429), problem: small), 1
        )
    }

    func testStructuredAndPlainAuthorizationStatus() {
        let plain = TypeTypeError.http(401, "auth/me")
        let detailed = TypeTypeError.serverDetails(401, "auth/me", "Expired (ID: auth-1)")
        XCTAssertEqual(TVServerErrorMapping.httpStatus(plain), 401)
        XCTAssertEqual(TVServerErrorMapping.httpStatus(detailed), 401)
        XCTAssertNil(TVServerErrorMapping.httpStatus(CancellationError()))
    }
}
