import XCTest
@testable import TypeTypeTV

final class SabrSeekTargetPolicyTests: XCTestCase {
    func testStoryboardSelectsSpriteCellAndUsesOnlyServerProxy() throws {
        let board = TVSeekStoryboard(urls: [
            "https://i.ytimg.com/sb/example/storyboard/0.jpg?sigh=one",
            "https://i.ytimg.com/sb/example/storyboard/1.jpg?sigh=two"
        ], frameWidth: 160, frameHeight: 90, totalCount: 7,
           durationPerFrame: 5_000, framesPerPageX: 2, framesPerPageY: 2)
        let origin = try XCTUnwrap(URL(string: "https://example.invalid"))
        let frame = try XCTUnwrap(TVSeekStoryboard.frame(in: [board], at: 30_000, origin: origin))
        XCTAssertEqual(frame.x, 0)
        XCTAssertEqual(frame.y, 90)
        XCTAssertEqual(frame.url.host, origin.host)
        XCTAssertEqual(frame.url.path, "/api/proxy/image")
        XCTAssertEqual(URLComponents(url: frame.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first?.value, board.urls[1])
        XCTAssertEqual(TVSeekStoryboard.frame(in: [board], at: 999_000, origin: origin), frame)
    }

    func testConfiguredTenSecondStepsAccumulate() {
        let first = SabrSeekTargetPolicy.target(
            anchorMs: 4_395, offsetMs: 10_000, durationMs: 200_000
        )
        XCTAssertEqual(first, 14_395)
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: first, offsetMs: 10_000, durationMs: 200_000
        ), 24_395)
    }

    func testSeekClampsAtBoundsAndDoesNotOverflow() {
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: 2_000, offsetMs: -10_000, durationMs: 20_000), 0)
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: 19_000, offsetMs: 10_000, durationMs: 20_000), 19_000)
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: Int64.max - 10, offsetMs: 10_000,
            durationMs: 0), Int64.max)
    }

    func testTimelineSelectionClampsAndUsesLargeSteps() {
        XCTAssertEqual(SabrSeekTargetPolicy.scrubStep(anchorMs: 100_000,
            direction: 1, durationMs: 3_600_000), 136_000)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubStep(anchorMs: 5_000,
            direction: -1, durationMs: 120_000), 0)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubFraction(1.2, durationMs: 120_000), 119_000)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubFraction(0.5, durationMs: 121_000), 60_000)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubFraction(.nan, durationMs: 120_000), 0)
    }

    func testRecoveryNeverFallsBackToTransportBeforeFirstPicture() {
        XCTAssertEqual(SabrSeekTargetPolicy.recoveryPresentation(
            desiredMs: 56_243, transportMs: 51_243,
            initialized: false), 56_243)
        XCTAssertEqual(SabrSeekTargetPolicy.recoveryPresentation(
            desiredMs: 56_243, transportMs: 52_000,
            initialized: true), 52_000)
    }
}
