import XCTest
@testable import TypeTypeTV

final class TVContinueWatchingPolicyTests: XCTestCase {
    private func video(duration: Int? = 300, isLive: Bool = false) -> VideoItem {
        VideoItem(
            id: "resume-test", title: "Resume test",
            url: "https://youtu.be/abcdefghijk",
            thumbnailUrl: nil, uploaderName: "Channel",
            duration: duration, isLive: isLive
        )
    }

    func testOnlyStartedUnfinishedVideosAreEligible() {
        let item = video()
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(item, positionMs: nil))
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(item, positionMs: 0))
        XCTAssertTrue(TVContinueWatchingPolicy.isEligible(item, positionMs: 1_000))
        XCTAssertTrue(TVContinueWatchingPolicy.isEligible(item, positionMs: 239_999))
        // Same Go default (last minute) as the watched badge.
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(item, positionMs: 240_000))
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(item, positionMs: 300_000))
    }

    func testLiveAndUnknownDurationAreNotResumable() {
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(
            video(isLive: true), positionMs: 30_000
        ))
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(
            video(duration: nil), positionMs: 30_000
        ))
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(
            video(duration: 0), positionMs: 30_000
        ))
    }

    func testLiveContentWithoutLegacyLiveFlagIsNotResumable() {
        // No known duration: an ongoing stream even without the legacy flag.
        var stream = video(duration: nil)
        stream.isLiveContent = true
        XCTAssertTrue(TVLiveStreamDisplayPolicy.isOngoing(stream))
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(
            stream, positionMs: 30_000
        ))
        XCTAssertFalse(TVWatchedState.isWatched(stream, positionMs: 300_000))
    }

    func testLiveContentWithPositiveDurationAndNoLiveFlagIsRecording() {
        // Go 1.23 can return a recording without an explicit isPostLive flag.
        var archive = video()
        archive.isLiveContent = true
        XCTAssertTrue(TVLiveStreamDisplayPolicy.isRecording(archive))
        XCTAssertFalse(TVLiveStreamDisplayPolicy.isOngoing(archive))
        XCTAssertTrue(TVContinueWatchingPolicy.isEligible(archive, positionMs: 30_000))
        XCTAssertTrue(TVWatchedState.isWatched(archive, positionMs: 270_000))
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(archive, positionMs: 270_000))
    }

    func testPostLiveArchiveRestoresNormalResumeAndWatchedBehavior() {
        var archive = video(isLive: true)
        archive.isLiveContent = true
        archive.isPostLive = true
        XCTAssertTrue(TVContinueWatchingPolicy.isEligible(
            archive, positionMs: 30_000
        ))
        XCTAssertTrue(TVWatchedState.isWatched(
            archive, positionMs: 270_000
        ))
        XCTAssertFalse(TVContinueWatchingPolicy.isEligible(
            archive, positionMs: 270_000
        ))
    }

    func testSavedPositionOverridesStaleWatchedFlag() {
        var item = video()
        item.watched = true
        // An explicit saved position can mark this as unfinished again.
        XCTAssertTrue(TVContinueWatchingPolicy.isEligible(item, positionMs: 10_000))
    }
}
