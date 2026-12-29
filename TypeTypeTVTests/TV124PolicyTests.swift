import Foundation
import XCTest
@testable import TypeTypeTV

final class TV124PolicyTests: XCTestCase {
    let origin = URL(string: "https://type.example")!

    func testGoQueryPreservesSearchTokensAndNestedURLs() throws {
        var parts = try XCTUnwrap(URLComponents(string: "https://type.example/api/search"))
        let items = [
            URLQueryItem(name: "q", value: "C++ ; café"),
            URLQueryItem(name: "nextpage", value: "a+b/="),
            URLQueryItem(name: "url", value: "https://example.org/a%2Bb?v=a+b&x=1;2"),
            URLQueryItem(name: "filter", value: "a"),
            URLQueryItem(name: "filter", value: "b")
        ]
        parts.setTypeTypeQueryItems(items)
        let encoded = try XCTUnwrap(parts.percentEncodedQuery)
        XCTAssertFalse(encoded.contains("+"))
        XCTAssertFalse(encoded.contains(";"))
        XCTAssertTrue(encoded.contains("C%2B%2B"))
        XCTAssertTrue(encoded.contains("%3B"))
        XCTAssertTrue(encoded.contains("a%252Bb"))
        let url = try XCTUnwrap(parts.url)
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, items)
        parts.setTypeTypeQueryItems(nil)
        XCTAssertNil(parts.percentEncodedQuery)
    }

    func testChannelSearchEscapesTermBeforeEmbeddingInServerQuery() throws {
        let address = try TVChannelSearchAddress.url(
            channelURL: "https://www.youtube.com/@sample/videos", term: " C++;Swift "
        )
        XCTAssertEqual(address, "https://www.youtube.com/@sample/search?query=C%2B%2B%3BSwift")
    }

    func testSearchResultCountKeepsServerTotalSeparateFromLoadedCards() {
        XCTAssertEqual(TVSearchResultCount(serverTotal: 42, loaded: 10), .total(42))
        XCTAssertEqual(TVSearchResultCount(serverTotal: 0, loaded: 0), .total(0))
        XCTAssertEqual(TVSearchResultCount(serverTotal: nil, loaded: 10), .loaded(10))
        XCTAssertEqual(TVSearchResultCount(serverTotal: -1, loaded: 10), .loaded(10))
        XCTAssertEqual(TVSearchResultCount.serverTotal(header: "42", body: 99), 42)
        XCTAssertEqual(TVSearchResultCount.serverTotal(header: "invalid", body: 99), 99)
        XCTAssertNil(TVSearchResultCount.serverTotal(header: "-1"))
        XCTAssertNil(TVSearchResultCount.serverTotal(header: nil, body: -1))
    }

    func testSearchPageDecodesOptionalTotalWithoutChangingOldContract() throws {
        let channel = try JSONDecoder().decode(TVChannelPage.self,
            from: Data(#"{"name":"Channel","videos":[],"totalCount":42}"#.utf8))
        XCTAssertEqual(channel.totalCount, 42)
        let search = try JSONDecoder().decode(SearchResults.self, from: Data(#"{"items":[]}"#.utf8))
        XCTAssertNil(search.totalCount)
    }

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

    func testRemoteTransportOnlyAcceptsExplicitPlaybackCommands() throws {
        func decode(_ json: String) throws -> TVRemoteCommand {
            try JSONDecoder().decode(TVRemoteCommand.self, from: Data(json.utf8))
        }
        XCTAssertEqual(try decode(#"{"kind":"play"}"#).transport, .play)
        XCTAssertEqual(try decode(#"{"kind":"pause"}"#).transport, .pause)
        XCTAssertEqual(try decode(#"{"kind":"seek","positionMs":35000}"#).transport, .seek(35_000))
        XCTAssertEqual(try decode(#"{"kind":"seek","positionMs":0}"#).transport, .seek(0))
        XCTAssertNil(try decode(#"{"kind":"seek","positionMs":-1}"#).transport)
        XCTAssertNil(try decode(#"{"kind":"seek"}"#).transport)
        XCTAssertEqual(try decode(#"{"kind":"skip","skipMs":10000}"#).transport, .skip(10_000))
        XCTAssertEqual(try decode(#"{"kind":"skip","skipMs":-10000}"#).transport, .skip(-10_000))
        XCTAssertEqual(try decode(#"{"kind":"skip","skipMs":-600000}"#).transport, .skip(-600_000))
        XCTAssertEqual(try decode(#"{"kind":"skip","skipMs":600000}"#).transport, .skip(600_000))
        XCTAssertNil(try decode(#"{"kind":"skip","skipMs":600001}"#).transport)
        XCTAssertNil(try decode(#"{"kind":"skip","skipMs":-600001}"#).transport)
        XCTAssertNil(try decode(#"{"kind":"skip","positionMs":10000}"#).transport)
        XCTAssertNil(try decode(#"{"kind":"key","key":"ok"}"#).transport)
        XCTAssertNil(try decode(#"{"kind":"wake"}"#).transport)
    }

    func testRemoteSkipUsesPendingPositionAndClampsWithoutReversing() {
        let forward = TVRemoteTransportAction.skip(10_000)
        let backward = TVRemoteTransportAction.skip(-10_000)
        XCTAssertEqual(forward.seekTarget(positionMs: 20_000, pendingMs: nil, durationMs: 60_000), 30_000)
        XCTAssertEqual(forward.seekTarget(positionMs: 20_000, pendingMs: 30_000, durationMs: 60_000), 40_000)
        XCTAssertEqual(backward.seekTarget(positionMs: 20_000, pendingMs: 40_000, durationMs: 60_000), 30_000)
        XCTAssertEqual(backward.seekTarget(positionMs: 5_000, pendingMs: nil, durationMs: 60_000), 0)
        XCTAssertEqual(forward.seekTarget(positionMs: 55_000, pendingMs: nil, durationMs: 60_000), 59_000)
        XCTAssertNil(forward.seekTarget(positionMs: 59_500, pendingMs: nil, durationMs: 60_000))
        XCTAssertNil(backward.seekTarget(positionMs: 0, pendingMs: nil, durationMs: 60_000))
        XCTAssertNil(forward.seekTarget(positionMs: 20_000, pendingMs: nil, durationMs: 0))
        XCTAssertNil(TVRemoteTransportAction.skip(0).seekTarget(positionMs: 20_000, pendingMs: nil, durationMs: 60_000))
        XCTAssertEqual(TVRemoteTransportAction.seek(10_000).seekTarget(positionMs: 20_000,
            pendingMs: 30_000, durationMs: 60_000), 10_000)
    }

    func testWebPlayOnTVOpenCarriesOptionalPosition() throws {
        func decode(_ json: String) throws -> TVRemoteCommand {
            try JSONDecoder().decode(TVRemoteCommand.self, from: Data(json.utf8))
        }
        let command = try decode(#"{"kind":"open","url":"https://www.youtube.com/watch?v=abc123def45","positionMs":150000}"#)
        XCTAssertEqual(command.playableVideo(origin: origin)?.id, "abc123def45")
        XCTAssertNil(command.transport)
        XCTAssertEqual(command.openPositionMs, 150_000)
        XCTAssertNil(try decode(#"{"kind":"open"}"#).openPositionMs)
        XCTAssertEqual(try decode(#"{"kind":"open","positionMs":0}"#).openPositionMs, 0)
        XCTAssertNil(try decode(#"{"kind":"open","positionMs":-1}"#).openPositionMs)
        XCTAssertNil(try decode(#"{"kind":"open","positionMs":9223372036854775807}"#).openPositionMs)
        XCTAssertNil(try decode(#"{"kind":"seek","positionMs":150000}"#).openPositionMs)
    }

    @MainActor
    func testRemoteHandoffPositionDoesNotLeakIntoNextQueueOpen() throws {
        let first = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=abc123def45")
        let second = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=0123456789A")
        let queue = TVRemoteQueueSession(video: first, positionMs: 150_000)
        XCTAssertEqual(queue.initialPositionMs, 150_000)
        queue.accept(second, kind: "queue_next")
        XCTAssertEqual(queue.initialPositionMs, 150_000)
        queue.replace(with: try TVRemotePlaylistSelection(videos: [first, second], selectedURL: second.url))
        XCTAssertNil(queue.initialPositionMs)
        queue.accept(first, kind: "open", positionMs: 0)
        XCTAssertEqual(queue.initialPositionMs, 0)
        queue.update(index: 0, finished: true)
        queue.accept(second, kind: "queue")
        XCTAssertEqual(queue.startIndex, 1)
        XCTAssertNil(queue.initialPositionMs)
    }

    func testRemotePlaylistURLsKeepSelectedVideoAndRestrictOrigins() {
        let id = "7de22dbb-c918-4e49-b23f-664d9f7b244d"
        let selected = "https://www.youtube.com/watch?v=69KAz0puy7Y"
        XCTAssertEqual(TVRemotePlaylistRequest.resolve(
            "https://type.example/playlists/" + id, origin: origin
        ), TVRemotePlaylistRequest(source: .managed(id), selectedURL: nil))
        XCTAssertEqual(TVRemotePlaylistRequest.resolve(
            "https://type.example/watch?v=69KAz0puy7Y&list=" + id, origin: origin
        ), TVRemotePlaylistRequest(source: .managed(id), selectedURL: selected))
        XCTAssertEqual(TVRemotePlaylistRequest.resolve(
            "https://www.youtube.com/playlist?list=PLabc123", origin: origin
        ), TVRemotePlaylistRequest(source: .publicURL("https://www.youtube.com/playlist?list=PLabc123"), selectedURL: nil))
        XCTAssertEqual(TVRemotePlaylistRequest.resolve(
            "https://youtu.be/69KAz0puy7Y?list=PLabc123", origin: origin
        ), TVRemotePlaylistRequest(source: .publicURL("https://www.youtube.com/playlist?list=PLabc123"), selectedURL: selected))
        XCTAssertEqual(TVRemotePlaylistRequest.resolve(
            "https://type.example/playlist?list=PLabc123", origin: origin
        ), TVRemotePlaylistRequest(source: .publicURL("https://www.youtube.com/playlist?list=PLabc123"), selectedURL: nil))
        XCTAssertNil(TVRemotePlaylistRequest.resolve("https://type.example/watch?v=69KAz0puy7Y", origin: origin))
        XCTAssertNil(TVRemotePlaylistRequest.resolve("https://other.example/playlists/" + id, origin: origin))
        XCTAssertNil(TVRemotePlaylistRequest.resolve("https://type.example:444/playlists/" + id, origin: origin))
        XCTAssertNil(TVRemotePlaylistRequest.resolve("https://type.example/playlist?url=https://other.example/playlist", origin: origin))
        XCTAssertNil(TVRemotePlaylistRequest.resolve("https://user:pass@type.example/playlists/" + id, origin: origin))
    }

    @MainActor
    func testRemotePlaylistLoadsAllPagesInOrderAndStartsAtSelectedVideo() async throws {
        let a = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=abc123def45")
        let b = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=69KAz0puy7Y")
        let c = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=0123456789A")
        var requests: [String?] = []
        let videos = try await TVRemotePlaylistRequest.collectPublic { cursor in
            requests.append(cursor)
            switch cursor {
            case nil: return TVPublicPlaylistPage(playlist: nil, videos: Array(repeating: a, count: 210), nextpage: "page2")
            case "page2": return TVPublicPlaylistPage(playlist: nil, videos: [b, a], nextpage: "page3")
            default: return TVPublicPlaylistPage(playlist: nil, videos: [c], nextpage: nil)
            }
        }
        XCTAssertEqual(requests, [nil, "page2", "page3"])
        XCTAssertEqual(videos.count, 213)
        let selection = try TVRemotePlaylistSelection(videos: videos, selectedURL: "https://youtu.be/69KAz0puy7Y")
        XCTAssertEqual(selection.startIndex, 210)
        let queue = TVRemoteQueueSession(selection: selection)
        XCTAssertEqual(queue.startIndex, 210)
        XCTAssertEqual(queue.videos.suffix(3).map(\.url), [b.url, a.url, c.url])
        let oldRevision = queue.revision
        queue.accept(c, kind: "queue_next")
        XCTAssertEqual(queue.videos[211].url, c.url)
        XCTAssertEqual(queue.revision, oldRevision)
        queue.replace(with: try TVRemotePlaylistSelection(videos: [a, b], selectedURL: b.url))
        XCTAssertEqual(queue.startIndex, 1)
        XCTAssertNotEqual(queue.revision, oldRevision)
    }

    @MainActor
    func testRemotePlaylistFailsInsteadOfSilentlyTruncatingCursorCycle() async throws {
        var requests = 0
        do {
            _ = try await TVRemotePlaylistRequest.collectPublic { _ in
                requests += 1
                return TVPublicPlaylistPage(playlist: nil, videos: [], nextpage: "same")
            }
            XCTFail("Repeated continuation cannot represent a complete playlist")
        } catch TVRemotePlaylistError.incomplete {
            XCTAssertEqual(requests, 2)
        }
        let item = TVSearchLink.seedVideo("https://www.youtube.com/watch?v=abc123def45")
        XCTAssertThrowsError(try TVRemotePlaylistSelection(videos: [item], selectedURL: "https://youtu.be/69KAz0puy7Y"))
        XCTAssertThrowsError(try TVRemotePlaylistSelection(videos: [], selectedURL: nil))
    }

    @MainActor
    func testRemoteTransportRoutesOnlyToCurrentPlaybackOwnerAndAccount() throws {
        let a = try TypeTypeAPI(address: origin.absoluteString, token: "remote-test-a")
        let b = try TypeTypeAPI(address: origin.absoluteString, token: "remote-test-b")
        let router = TVRemotePlaybackRouter()
        let old = UUID(), current = UUID()
        let seed = TVSearchLink.seedVideo("https://youtu.be/69KAz0puy7Y")
        let snapshot = TVRemotePlaybackSnapshot(video: seed, title: "Resolved title",
            positionMs: 2000, durationMs: 180_000, playing: true)
        var received: [TVRemoteTransportAction] = []
        router.attach(owner: old, api: a, command: { _ in XCTFail("Stale player") },
                      snapshot: { snapshot })
        router.attach(owner: current, api: a, command: { received.append($0) },
                      snapshot: { snapshot })
        XCTAssertFalse(router.detach(owner: old))
        router.dispatch(.play, api: b)
        router.dispatch(.pause, api: a)
        router.dispatch(.seek(15_000), api: a)
        router.dispatch(.skip(-10_000), api: b)
        router.dispatch(.skip(10_000), api: a)
        router.dispatch(.play, api: a)
        XCTAssertEqual(received, [.pause, .seek(15_000), .skip(10_000), .play])
        XCTAssertNil(router.snapshot(api: b))
        XCTAssertEqual(router.snapshot(api: a)?.durationMs, 180_000)
        XCTAssertEqual(router.snapshot(api: a)?.video.title, "Resolved title")
        XCTAssertTrue(router.detach(owner: current))
        router.dispatch(.pause, api: a)
        XCTAssertEqual(received.count, 4)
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
