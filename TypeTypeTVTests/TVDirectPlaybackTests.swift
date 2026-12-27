import XCTest
import SwiftUI
@testable import TypeTypeTV

final class TVDirectPlaybackTests: XCTestCase {
    private func video(_ id: String) -> VideoItem {
        VideoItem(
            id: id, title: "Video " + id,
            url: "https://www.youtube.com/watch?v=" + id,
            thumbnailUrl: nil, uploaderName: nil, duration: 300, isLive: false
        )
    }

    func testSelectedPlaylistTileStartsAtItsOwnIndex() {
        let a = video("abc123def45")
        let b = video("uvw123abc45")
        let c = video("xyz123abc45")
        let queue = [a, b, c]
        XCTAssertEqual(TVDirectPlaybackPolicy.queueIndex(for: b, in: queue), 1)
        XCTAssertEqual(TVDirectPlaybackPolicy.queueIndex(for: a, in: queue), 0)
        XCTAssertEqual(TVDirectPlaybackPolicy.queueIndex(for: c, in: queue), 2)
        XCTAssertNil(TVDirectPlaybackPolicy.queueIndex(for: a, in: nil))
        XCTAssertNil(TVDirectPlaybackPolicy.queueIndex(
            for: video("notinqueue1"), in: queue
        ))
    }

    func testDirectPlaybackRequestsHaveIndependentNavigationIdentity() {
        let item = video("abc123def45")
        let first = TVDirectPlaybackRequest(
            video: item, playbackQueue: nil, onReturnedVideo: nil
        )
        let second = TVDirectPlaybackRequest(
            video: item, playbackQueue: nil, onReturnedVideo: nil
        )
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(Set([first, second]).count, 2)
    }

    @MainActor
    func testAcceptedNavigationPreparesFocusBeforeSettingRouteAndRejectsDuplicate() {
        var selection: TVDirectPlaybackRequest?
        let action = TVDirectPlaybackAction.navigation(Binding(
            get: { selection }, set: { selection = $0 }
        ))
        let first = video("abc123def45")
        let another = video("uvw123abc45")
        var prepared: [String] = []
        var returned: [String] = []
        action(first, onWillPresent: {
            XCTAssertNil(selection, "Register native return focus before the push")
            prepared.append(first.url)
        }, onReturnedVideo: { returned.append($0.url) })
        XCTAssertEqual(selection?.video.url, first.url)
        XCTAssertEqual(prepared, [first.url])
        XCTAssertTrue(returned.isEmpty)
        let firstRequest = selection
        action(another, onWillPresent: { prepared.append(another.url) })
        XCTAssertEqual(selection, firstRequest, "A pending push must not replace its route")
        XCTAssertEqual(prepared, [first.url], "A rejected push must not change focus memory")
        selection?.onReturnedVideo?(first)
        XCTAssertEqual(returned, [first.url])
        selection = nil
        action(another, onWillPresent: { prepared.append(another.url) })
        XCTAssertEqual(selection?.video.url, another.url)
        XCTAssertEqual(prepared, [first.url, another.url])
    }

    @MainActor
    func testPlaybackActionForwardsSelectionQueueAndReturnCallback() {
        let a = video("abc123def45")
        let b = video("uvw123abc45")
        var capturedVideo: VideoItem?
        var capturedQueue: [VideoItem]?
        var callbackVideo: VideoItem?
        let action = TVDirectPlaybackAction { video, queue, onWillPresent, onReturn in
            onWillPresent?()
            capturedVideo = video
            capturedQueue = queue
            onReturn?(video)
        }
        action(b, playbackQueue: [a, b]) { callbackVideo = $0 }
        XCTAssertEqual(capturedVideo?.url, b.url)
        XCTAssertEqual(capturedQueue?.map(\.url), [a.url, b.url])
        XCTAssertEqual(callbackVideo?.url, b.url)
    }
}
