import Foundation
import XCTest
@testable import TypeTypeTV

final class TV124PolicyTests: XCTestCase {
    let origin = URL(string: "https://type.example")!

    func testReactionCountsUnknownZeroAndEstimates() {
        let missing = TVVideoReactionCounts(likes: nil, dislikes: -1)
        XCTAssertNil(missing.label(dislike: false, language: "en"))
        XCTAssertNil(missing.label(dislike: true, estimated: true, language: "en"))
        let known = TVVideoReactionCounts(likes: 0, dislikes: 1234)
        XCTAssertEqual(known.label(dislike: false, language: "en"), "0")
        XCTAssertEqual(known.label(dislike: true, estimated: true, language: "en"), "≈ 1,234")
        XCTAssertEqual(known.label(dislike: true, language: "en"), "1,234")
        XCTAssertNotNil(known.label(dislike: true, compact: true, language: "en"))
    }

    func testLibraryPreservesOrderAndForeignSections() {
        let saved = TVLibraryLayout(items: [
            .init(id: "favorites", visible: true),
            .init(id: "downloads", visible: false),
            .init(id: "watch-later", visible: false),
        ])
        XCTAssertEqual(saved.rows.map(\.id), ["favorites", "watch-later", "history", "dislikes", "playlists"])
        let updated = saved.replacingRows(Array(saved.rows.reversed()))
        XCTAssertEqual(updated.items.first?.id, "playlists")
        XCTAssertEqual(updated.items[1], .init(id: "downloads", visible: false))
        XCTAssertEqual(updated.rows.map(\.id), ["playlists", "dislikes", "history", "watch-later", "favorites"])
    }

    func testAllHiddenLayoutKeepsOneUsableSection() {
        let layout = TVLibraryLayout(items: TVLibraryLayout.defaults.map {
            .init(id: $0.id, visible: false)
        })
        XCTAssertEqual(layout.rows.filter(\.visible).map(\.id), ["watch-later"])
    }

    func testSupportedLinksUseNativeDestinationsAndRejectUnknownHosts() {
        XCTAssertEqual(TVSearchLink.resolve("Video https://youtu.be/abc123def45", origin: origin),
                       .video("https://www.youtube.com/watch?v=abc123def45"))
        XCTAssertEqual(TVSearchLink.resolve("youtube.com/@Example", origin: origin),
                       .channel("https://www.youtube.com/@Example"))
        XCTAssertEqual(TVSearchLink.resolve("https://type.example/watch?v=abc123def45", origin: origin),
                       .video("https://www.youtube.com/watch?v=abc123def45"))
        XCTAssertEqual(TVSearchLink.resolve("https://www.youtube.com/playlist?list=PLabc123", origin: origin),
                       .playlist("https://www.youtube.com/playlist?list=PLabc123"))
        XCTAssertEqual(TVSearchLink.resolve("https://www.nicovideo.jp/mylist/123", origin: origin),
                       .playlist("https://www.nicovideo.jp/mylist/123"))
        XCTAssertNil(TVSearchLink.resolve("ordinary search query", origin: origin))
        XCTAssertNil(TVSearchLink.resolve("https://youtube.com.evil.example/watch?v=abc123def45", origin: origin))
        XCTAssertNil(TVSearchLink.resolve("https://unrelated.example/watch?v=abc123def45", origin: origin))
        XCTAssertNil(TVSearchLink.resolve("https://user:pass@www.youtube.com/watch?v=abc123def45", origin: origin))
    }

    @MainActor
    func testRemoteQueueNextAndAppendDoNotResetCurrentVideo() throws {
        let command = try JSONDecoder().decode(TVRemoteCommand.self, from: Data(
            #"{"kind":"queue_next","video":{"url":"https://youtu.be/abc123def45","title":"Test","channel":"A","thumbnail":"","durationSeconds":120}}"#.utf8))
        let first = try XCTUnwrap(command.playableVideo(origin: origin))
        let second = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=0123456789A")
        let third = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=0123456789B")
        let queue = TVRemoteQueueSession(video: first)
        let revision = queue.revision
        queue.accept(second, kind: "queue")
        queue.accept(third, kind: "queue_next")
        XCTAssertEqual(queue.videos.map(\.url), [first.url, third.url, second.url])
        XCTAssertEqual(queue.revision, revision)
        queue.update(index: 2, finished: true)
        queue.accept(first, kind: "queue")
        XCTAssertEqual(queue.startIndex, 3)
        XCTAssertNotEqual(queue.revision, revision)
        queue.accept(second, kind: "open")
        XCTAssertEqual(queue.videos.map(\.url), [second.url])
        XCTAssertEqual(queue.startIndex, 0)
    }
}
