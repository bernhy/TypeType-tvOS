import Foundation
import XCTest
@testable import TypeTypeTV

final class TVLibraryPagingAndMembershipTests: XCTestCase {
    private func video(_ id: String, url: String, isLive: Bool = false) -> VideoItem {
        VideoItem(id: id, title: "Video \(id)", url: url, thumbnailUrl: nil,
                  uploaderName: "Channel", duration: 95, isLive: isLive)
    }

    func testRemovalRetainsFocusIdentityOnNextAndThenPreviousTile() {
        var memory = TVLibraryRemovalFocus()
        XCTAssertEqual(memory.remove(previousURLs: ["a", "b", "c"],
            remainingURLs: ["a", "c"], originID: "b"), "b")
        XCTAssertEqual(memory.id(for: "c"), "b")
        XCTAssertNotEqual(memory.id(for: "b"), "b")
        XCTAssertEqual(memory.target(for: "c", visibleIDs: ["a", "b"]), "b")
        XCTAssertTrue(memory.knows("c", visibleIDs: ["a", "b"]))
        XCTAssertEqual(memory.remove(previousURLs: ["a", "c"],
            remainingURLs: ["a"], originID: "b"), "b")
        XCTAssertEqual(memory.id(for: "a"), "b")
        XCTAssertEqual(memory.remove(previousURLs: ["a"], remainingURLs: [],
            originID: "b"), nil)
        XCTAssertNil(memory.target(for: "b", visibleIDs: []))
    }

    func testUnfocusedRemovalRemembersNeighborWithoutChangingExistingIdentity() {
        var memory = TVLibraryRemovalFocus()
        XCTAssertNil(memory.remove(previousURLs: ["a", "b", "c", "d"],
            remainingURLs: ["a", "d"], originID: "a"))
        XCTAssertTrue(memory.focusIDsByURL.isEmpty)
        XCTAssertEqual(memory.target(for: "b", visibleIDs: ["a", "d"]), "d")
        XCTAssertEqual(memory.target(for: "c", visibleIDs: ["a", "d"]), "d")
        XCTAssertNil(memory.remove(previousURLs: ["a", "d"],
            remainingURLs: ["a"], originID: nil))
        XCTAssertEqual(memory.target(for: "b", visibleIDs: ["a"]), "a")
    }

    @MainActor
    func testHistoryRemovalIsNotBlockingOrRemovingOtherLibraryMembership() {
        let target = video("a", url: "https://youtu.be/dQw4w9WgXcQ")
        let alias = video("alias", url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        let event = TVVideoMutationCenter.Event(id: 1, accountScope: "test",
            videoURL: target.url, channelURL: nil, kind: .historyRemoved)
        XCTAssertTrue(event.removesFromHistory(target))
        XCTAssertFalse(event.removesFromHistory(alias), "Server DELETE matches the exact stored URL")
        XCTAssertFalse(event.removes(target))
        XCTAssertFalse(event.removesFromWatchLater(target))
        XCTAssertFalse(event.removesFromFavorites(target))
        XCTAssertFalse(event.removesFromDislikes(target))
        XCTAssertFalse(event.removesFromPlaylist(target, id: "playlist"))
    }

    func testHistoryPaginationRebasesRawOffsetAndInvalidatesStaleCount() {
        let first = video("a", url: "https://example.test/a")
        let second = video("b", url: "https://example.test/b")
        var cursor = TVHistoryPagination()
        cursor.receive(TVHistoryPage(items: [first, first], totalCount: 5), limit: 2)
        XCTAssertEqual(cursor.offset, 2, "Deduplicated tiles are not the raw row offset")
        XCTAssertEqual(cursor.totalCount, 5)
        XCTAssertTrue(cursor.hasMore)
        cursor.receive(TVHistoryPage(items: [second, first], totalCount: 6), limit: 2)
        XCTAssertEqual(cursor.offset, 4)
        XCTAssertEqual(cursor.totalCount, 6, "Later pages refresh the total")
        cursor.rebase(keepingMore: true)
        XCTAssertEqual(cursor.offset, 0)
        XCTAssertNil(cursor.totalCount)
        XCTAssertTrue(cursor.hasMore)
        cursor.receive(TVHistoryPage(items: [second], totalCount: 1), limit: 2)
        XCTAssertEqual(cursor.totalCount, 1)
        XCTAssertFalse(cursor.hasMore)
        cursor.rebase()
        XCTAssertNil(cursor.totalCount)
        XCTAssertFalse(cursor.hasMore)
        cursor.receive(TVHistoryPage(items: [first, second], totalCount: nil), limit: 2)
        XCTAssertTrue(cursor.hasMore, "Keep count-less server pagination")
        XCTAssertNil(cursor.totalCount)
    }

    func testRescanningShiftedHistoryPagesDoesNotSkipOrDuplicateSurvivors() {
        let removed = video("a", url: "https://example.test/a")
        let b = video("b", url: "https://example.test/b")
        let c = video("c", url: "https://example.test/c")
        let d = video("d", url: "https://example.test/d")
        let rawBeforeDelete = [removed, b, removed, c, d]
        let mounted = TVHistoryDeduplicator.unique(Array(rawBeforeDelete.prefix(3)))
            .filter { $0.url != removed.url }
        let rawAfterDelete = rawBeforeDelete.filter { $0.url != removed.url }
        XCTAssertEqual(mounted.map(\.id), ["b"])
        // A stale raw offset of 3 misses both remaining unseen videos.
        XCTAssertTrue(rawAfterDelete.dropFirst(3).isEmpty)
        let first = TVHistoryDeduplicator.appendUnique(Array(rawAfterDelete.prefix(2)), to: mounted)
        let next = TVHistoryDeduplicator.appendUnique(Array(rawAfterDelete.dropFirst(2)), to: mounted + first)
        XCTAssertEqual((mounted + first + next).map(\.id), ["b", "c", "d"])
    }

    func testSharedLibraryBadgesReflectMembershipChangesInStableOrder() {
        XCTAssertEqual(TVVideoBadge.library(watchLater: false, playlistCount: 0,
                                            liked: false, disliked: false), [])
        XCTAssertEqual(TVVideoBadge.library(watchLater: true, playlistCount: 3,
                                            liked: true, disliked: false),
                       [.watchLater, .playlist, .liked])
        XCTAssertEqual(TVVideoBadge.library(watchLater: true, playlistCount: 1,
                                            liked: false, disliked: true),
                       [.watchLater, .playlist, .disliked])
        XCTAssertEqual(TVVideoBadge.library(watchLater: false, playlistCount: 0,
                                            liked: false, disliked: true), [.disliked])
        XCTAssertEqual(TVVideoBadge.library(watchLater: false, playlistCount: 0,
                                            liked: true, disliked: true), [.liked])
    }

    func testPlayerBadgesUseCardWatchStateAndMediaClassification() {
        var item = video("test", url: "https://youtu.be/dQw4w9WgXcQ")
        item.requiresMembership = true
        item.isShortFormContent = true
        XCTAssertEqual(TVVideoBadge.playback(video: item, positionMs: 0,
                                              thresholdPercent: 90, deArrowTitle: false),
                       [.membersOnly, .shorts])
        XCTAssertEqual(TVVideoBadge.playback(video: item, positionMs: 25_000,
                                              thresholdPercent: 90, deArrowTitle: true),
                       [.membersOnly, .shorts, .inProgress, .deArrowTitle])
        XCTAssertEqual(TVVideoBadge.playback(video: item, positionMs: 90_000,
                                              thresholdPercent: 90, deArrowTitle: false),
                       [.membersOnly, .shorts, .watched])
        var live = video("live", url: item.url, isLive: true)
        live.requiresMembership = true
        live.isShortFormContent = true
        XCTAssertEqual(TVVideoBadge.playback(video: live, positionMs: 90_000,
                                              thresholdPercent: 90, deArrowTitle: false),
                       [.membersOnly, .live])
        item.isLiveContent = true
        item.duration = -1
        XCTAssertEqual(TVVideoBadge.playback(video: item, positionMs: nil,
                                              thresholdPercent: 90, deArrowTitle: false),
                       [.membersOnly, .upcoming])
        item.isPostLive = true
        item.duration = 95
        item.isShortFormContent = false
        XCTAssertEqual(TVVideoBadge.playback(video: item, positionMs: 90_000,
                                              thresholdPercent: 90, deArrowTitle: false),
                       [.membersOnly, .recording, .watched])
    }

    func testHistoryDeduplicationWorksAcrossMultipleServerPages() {
        let first = [video("a", url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"),
                     video("b", url: "https://youtu.be/9bZkp7q19f0")]
        let second = [video("a-again", url: "https://youtu.be/dQw4w9WgXcQ"),
                      video("c", url: "https://www.youtube.com/shorts/jfKfPfyJRdk")]
        let existing = TVHistoryDeduplicator.unique(first)
        let additional = TVHistoryDeduplicator.appendUnique(second, to: existing)
        XCTAssertEqual(existing.count, 2)
        XCTAssertEqual(additional.count, 1)
        XCTAssertEqual(additional[0].id, "c")
        // HTTP offset uses the *raw page size*, including duplicates.
        XCTAssertEqual(first.count + second.count, 4)
        XCTAssertEqual(existing.count + additional.count, 3)
    }

    func testHistoryCanGrowBeyondThePreviousFirstPage() {
        let first = (0..<60).map {
            video("\($0)", url: "https://other.example/video/\($0)")
        }
        let second = (60..<170).map {
            video("\($0)", url: "https://other.example/video/\($0)")
        }
        let all = TVHistoryDeduplicator.unique(first) +
            TVHistoryDeduplicator.appendUnique(second, to: first)
        XCTAssertEqual(all.count, 170)
    }

    @MainActor
    func testPlaylistMembershipRecognizesYouTubeURLVariants() {
        XCTAssertEqual(
            TVPlaylistMembership.videoKey(
                "https://www.youtube.com/watch?v=dQw4w9WgXcQ"),
            TVPlaylistMembership.videoKey("https://youtu.be/dQw4w9WgXcQ")
        )
        XCTAssertNotEqual(
            TVPlaylistMembership.videoKey("https://site.example/videos/1"),
            TVPlaylistMembership.videoKey("https://site.example/videos/2")
        )
    }
    
    @MainActor
    func testFavoriteMarkersMatchEquivalentYouTubeURLs() {
        XCTAssertEqual(
            TVFavoriteMembership.videoKey(
                "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
            ),
            TVFavoriteMembership.videoKey("https://youtu.be/dQw4w9WgXcQ")
        )
        XCTAssertEqual(
            TVFavoriteMembership.videoKey("https://www.youtube.com/shorts/dQw4w9WgXcQ"),
            TVPlaylistMembership.videoKey("https://youtu.be/dQw4w9WgXcQ")
        )
        XCTAssertNotEqual(
            TVFavoriteMembership.videoKey("https://site.example/a"),
            TVFavoriteMembership.videoKey("https://site.example/b")
        )
    }

    @MainActor
    func testPlaylistPopupSavesAndRestoresFocusOrCancels() throws {
        let api = try TypeTypeAPI(address: "https://preview.invalid")
        let target = video("test", url: "https://youtu.be/dQw4w9WgXcQ")
        let popup = TVPlaylistPopupPresenter.shared
        popup.finish()
        var events: [String] = []

        popup.present(api: api, video: target,
                      onSaved: { events.append("saved:" + $0) },
                      onDismiss: { events.append("dismissed") })
        XCTAssertEqual(popup.request?.video.url, target.url)
        popup.finish(result: "added")
        XCTAssertNil(popup.request)
        XCTAssertEqual(events, ["saved:added", "dismissed"])

        events.removeAll()
        popup.present(api: api, video: target,
                      onSaved: { events.append("saved:" + $0) },
                      onDismiss: { events.append("dismissed") })
        popup.finish()
        XCTAssertEqual(events, ["dismissed"])
        XCTAssertNil(popup.request)
    }
}
