import XCTest
@testable import TypeTypeTV

final class SabrRendererHeadroomTests: XCTestCase {
    func testCriticalHeadroomDetectsEitherAudioOrVideoStarvation() {
        XCTAssertFalse(SabrRendererHeadroom.shouldReport(
            audioAheadMs: 2_000, videoAheadMs: 300,
            running: true, buffering: false
        ))
        XCTAssertTrue(SabrRendererHeadroom.shouldReport(
            audioAheadMs: 2_000, videoAheadMs: 90,
            running: true, buffering: false
        ))
        XCTAssertTrue(SabrRendererHeadroom.shouldReport(
            audioAheadMs: 50, videoAheadMs: 500,
            running: true, buffering: false
        ))
        XCTAssertFalse(SabrRendererHeadroom.shouldReport(
            audioAheadMs: -100, videoAheadMs: 0,
            running: false, buffering: false
        ))
        XCTAssertFalse(SabrRendererHeadroom.shouldReport(
            audioAheadMs: -100, videoAheadMs: 0,
            running: true, buffering: true
        ))
    }

    func testHUDShowsIndependentSignedMilliseconds() {
        let snapshot = SabrRendererHUDSnapshot(
            clockSeconds: 10, audioEndMs: 10_217, videoEndMs: 9_975,
            lateAudioBatches: 3, lateVideoFrames: 7
        )
        XCTAssertEqual(snapshot.audioAheadMs, 217)
        XCTAssertEqual(snapshot.videoAheadMs, -25)
        XCTAssertEqual(snapshot.lateAudioBatches, 3)
        XCTAssertEqual(snapshot.lateVideoFrames, 7)
    }

    func testHUDShowsUnknownBeforeClockOrTrackIsReady() {
        let starting = SabrRendererHUDSnapshot(
            clockSeconds: nil, audioEndMs: 10_000, videoEndMs: nil,
            lateAudioBatches: 0, lateVideoFrames: 0
        )
        XCTAssertNil(starting.audioAheadMs)
        XCTAssertNil(starting.videoAheadMs)
        let videoOnly = SabrRendererHUDSnapshot(
            clockSeconds: 10, audioEndMs: nil, videoEndMs: 10_000,
            lateAudioBatches: 0, lateVideoFrames: 0
        )
        XCTAssertNil(videoOnly.audioAheadMs)
        XCTAssertEqual(videoOnly.videoAheadMs, 0)
        let invalid = SabrRendererHUDSnapshot(
            clockSeconds: .infinity, audioEndMs: 10, videoEndMs: 10,
            lateAudioBatches: 0, lateVideoFrames: 0
        )
        XCTAssertNil(invalid.audioAheadMs)
        XCTAssertNil(invalid.videoAheadMs)
    }

    func testLateBatchRequiresValidPastPresentationTime() {
        XCTAssertTrue(SabrRendererHUDSnapshot.isLateSubmission(firstPTSMs: 9_980, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateSubmission(firstPTSMs: 10_000, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateSubmission(firstPTSMs: 10_200, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateSubmission(firstPTSMs: .nan, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateSubmission(firstPTSMs: 100, clockMs: .infinity))
    }

    func testLateVideoRequiresPastVisiblePresentationTime() {
        func isLate(_ pts: Double, hidden: Bool = false, clock: Double = 10_000) -> Bool {
            SabrRendererHUDSnapshot.isLateVideoFrame(
                presentationMs: pts, clockMs: clock, displayFromMs: 9_000, isHidden: hidden
            )
        }
        XCTAssertTrue(isLate(9_980))
        XCTAssertFalse(isLate(10_000))
        XCTAssertFalse(isLate(10_040))
        XCTAssertFalse(isLate(8_980)) // seek preroll
        XCTAssertFalse(isLate(9_980, hidden: true)) // invisible reference frame
        XCTAssertFalse(isLate(.nan))
        XCTAssertFalse(isLate(.infinity))
        XCTAssertFalse(isLate(9_980, clock: .infinity))
    }
}
