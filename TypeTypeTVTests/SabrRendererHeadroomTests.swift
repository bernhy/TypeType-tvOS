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
            lateAudioBatches: 3
        )
        XCTAssertEqual(snapshot.audioAheadMs, 217)
        XCTAssertEqual(snapshot.videoAheadMs, -25)
        XCTAssertEqual(snapshot.lateAudioBatches, 3)
    }

    func testHUDShowsUnknownBeforeClockOrTrackIsReady() {
        let starting = SabrRendererHUDSnapshot(
            clockSeconds: nil, audioEndMs: 10_000, videoEndMs: nil,
            lateAudioBatches: 0
        )
        XCTAssertNil(starting.audioAheadMs)
        XCTAssertNil(starting.videoAheadMs)
        let videoOnly = SabrRendererHUDSnapshot(
            clockSeconds: 10, audioEndMs: nil, videoEndMs: 10_000,
            lateAudioBatches: 0
        )
        XCTAssertNil(videoOnly.audioAheadMs)
        XCTAssertEqual(videoOnly.videoAheadMs, 0)
        let invalid = SabrRendererHUDSnapshot(
            clockSeconds: .infinity, audioEndMs: 10, videoEndMs: 10,
            lateAudioBatches: 0
        )
        XCTAssertNil(invalid.audioAheadMs)
        XCTAssertNil(invalid.videoAheadMs)
    }

    func testLateBatchRequiresValidPastPresentationTime() {
        XCTAssertTrue(SabrRendererHUDSnapshot.isLateAudioBatch(firstPTSMs: 9_980, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateAudioBatch(firstPTSMs: 10_000, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateAudioBatch(firstPTSMs: 10_200, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateAudioBatch(firstPTSMs: .nan, clockMs: 10_000))
        XCTAssertFalse(SabrRendererHUDSnapshot.isLateAudioBatch(firstPTSMs: 100, clockMs: .infinity))
    }
}
