import XCTest
@testable import TypeTypeTV

final class TVSabrMediaTransportTests: XCTestCase {
    func testSystemSkipUsesAdvertisedIntervalAndDirection() {
        XCTAssertEqual(TVSystemMediaSeek.preferredInterval, 10)
        XCTAssertEqual(TVSystemMediaSeek.offset(interval: 10, forward: true), 10_000)
        XCTAssertEqual(TVSystemMediaSeek.offset(interval: 10, forward: false), -10_000)
        XCTAssertEqual(TVSystemMediaSeek.offset(interval: 15, forward: true), 15_000)
        XCTAssertNil(TVSystemMediaSeek.offset(interval: 0, forward: true))
        XCTAssertNil(TVSystemMediaSeek.offset(interval: -10, forward: false))
    }

    func testSystemSeekRejectsInvalidOrOverflowingPositions() {
        XCTAssertEqual(TVSystemMediaSeek.milliseconds(0), 0)
        XCTAssertEqual(TVSystemMediaSeek.milliseconds(12.5), 12_500)
        for seconds in [-1, Double.nan, Double.infinity,
                        Double(Int64.max) / 1_000, Double.greatestFiniteMagnitude] {
            XCTAssertNil(TVSystemMediaSeek.milliseconds(seconds))
        }
    }

    func testExplicitPlayPauseAreIdempotentEvenWhileBuffering() {
        XCTAssertFalse(TVMediaTransportCommand.play.wantsPause(currentlyPaused: false))
        XCTAssertFalse(TVMediaTransportCommand.play.wantsPause(currentlyPaused: true))
        XCTAssertTrue(TVMediaTransportCommand.pause.wantsPause(currentlyPaused: false))
        XCTAssertTrue(TVMediaTransportCommand.pause.wantsPause(currentlyPaused: true))
    }

    func testToggleUsesUserIntentNotActualRendererRate() {
        XCTAssertTrue(TVMediaTransportCommand.toggle.wantsPause(currentlyPaused: false))
        XCTAssertFalse(TVMediaTransportCommand.toggle.wantsPause(currentlyPaused: true))
    }

    func testOnlyCrossSourceDuplicateWithinOnePressIsSuppressed() {
        var dedupe = TVMediaCommandDeduplicator()
        XCTAssertTrue(dedupe.shouldHandle(source: .siriRemote, at: 100))
        XCTAssertFalse(dedupe.shouldHandle(source: .system, at: 100.08))
        XCTAssertTrue(dedupe.shouldHandle(source: .system, at: 100.35))
        XCTAssertTrue(dedupe.shouldHandle(source: .system, at: 100.41),
                      "Two independent AirPods events must both be handled")
        XCTAssertTrue(dedupe.shouldHandle(source: .siriRemote, at: 101))
    }
}
