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
