import XCTest
import AVFoundation
@testable import TypeTypeTV

final class TVHLSResumePolicyTests: XCTestCase {
    func testResumeInMilliseconds() {
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(
            savedPositionMs: 97_250, durationSeconds: 300, isLive: false
        ), 97.25)
    }

    func testExplicitWebHandoffTakesPriorityOverSavedResumeForVODOnly() {
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(savedPositionMs: 30_000,
            durationSeconds: 300, isLive: false, explicitPositionMs: 250_000), 250)
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(savedPositionMs: 30_000,
            durationSeconds: 300, isLive: false, explicitPositionMs: 0), 0)
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(savedPositionMs: 30_000,
            durationSeconds: 300, isLive: true, explicitPositionMs: 250_000), 0)
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(savedPositionMs: 30_000,
            durationSeconds: 300, isLive: false, explicitPositionMs: 310_000), 0)
    }

    func testStallRecoveryDoesNotRestartIntentionallyPausedPlayback() {
        XCTAssertFalse(TVHLSStallPolicy.shouldRecover(
            progressed: false, status: .paused, hasFailure: false
        ))
        XCTAssertFalse(TVHLSStallPolicy.shouldRecover(
            progressed: true, status: .playing, hasFailure: true
        ))
        XCTAssertTrue(TVHLSStallPolicy.shouldRecover(
            progressed: false, status: .playing, hasFailure: false
        ))
        XCTAssertTrue(TVHLSStallPolicy.shouldRecover(
            progressed: false, status: .waitingToPlayAtSpecifiedRate,
            hasFailure: false
        ))
        XCTAssertTrue(TVHLSStallPolicy.shouldRecover(
            progressed: false, status: .paused, hasFailure: true
        ))
    }

    func testGoDefaultNearlyCompletedVideoStartsFromZeroAtLastMinute() {
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(
            savedPositionMs: 239_999, durationSeconds: 300, isLive: false
        ), 239.999)
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(
            savedPositionMs: 240_000, durationSeconds: 300, isLive: false
        ), 0)
    }

    func testNeverResumeAfterEndOrForLiveStreams() {
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(
            savedPositionMs: 297_500, durationSeconds: 300, isLive: false
        ), 0)
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(
            savedPositionMs: 200_000, durationSeconds: 300, isLive: true
        ), 0)
        XCTAssertEqual(TVHLSResumePolicy.startSeconds(
            savedPositionMs: nil, durationSeconds: nil, isLive: false
        ), 0)
    }
}
