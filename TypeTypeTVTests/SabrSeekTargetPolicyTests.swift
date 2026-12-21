import XCTest
@testable import TypeTypeTV

final class SabrSeekTargetPolicyTests: XCTestCase {
    func testCreatorChaptersDecodeSortAndIgnoreInvalidOrDuplicateStarts() throws {
        let metadata = try JSONDecoder().decode(StreamInfo.self, from: Data("""
        {"title":"Example","streamSegments":[
          {"title":" Middle ","startTimeSeconds":10,"previewUrl":"https://i.ytimg.com/vi/test/1.jpg"},
          {"title":"Intro","startTimeSeconds":0},
          {"title":"Duplicate","startTimeSeconds":10},
          {"title":"End","startTimeSeconds":20},
          {"title":"Negative","startTimeSeconds":-1},
          {"title":"Overflow","startTimeSeconds":9223372036854775807},
          {"title":" ","startTimeSeconds":4},
          {"title":"Bad timestamp","startTimeSeconds":"no"},
          null
        ]}
        """.utf8))
        let chapters = TVChapterTimeline.normalized(metadata.streamSegments ?? [])
        XCTAssertEqual(metadata.title, "Example")
        XCTAssertEqual(chapters.map(\.startMs), [0, 10_000, 20_000])
        XCTAssertEqual(chapters.map(\.title), ["Intro", "Middle", "End"])
        XCTAssertEqual(chapters[1].previewUrl, "https://i.ytimg.com/vi/test/1.jpg")
        XCTAssertEqual(TVChapterTimeline.playable(chapters, durationMs: 20_000, live: false),
                       Array(chapters.prefix(2)))
        XCTAssertTrue(TVChapterTimeline.playable(chapters, durationMs: 30_000, live: true).isEmpty)
        XCTAssertTrue(TVChapterTimeline.playable(chapters, durationMs: 0, live: false).isEmpty)
    }

    func testChapterAtExactBoundaryAndScrubTarget() {
        let chapters = [TVVideoChapter(title: "First", startMs: 3_000),
                        TVVideoChapter(title: "Second", startMs: 12_000)]
        XCTAssertNil(TVChapterTimeline.index(in: [], at: 0))
        XCTAssertNil(TVChapterTimeline.index(in: chapters, at: 2_999))
        XCTAssertEqual(TVChapterTimeline.index(in: chapters, at: 3_000), 0)
        XCTAssertEqual(TVChapterTimeline.index(in: chapters, at: 11_999), 0)
        XCTAssertEqual(TVChapterTimeline.index(in: chapters, at: 12_000), 1)
        XCTAssertEqual(TVChapterTimeline.index(in: chapters, at: Int64.max), 1)
    }

    func testChapterFocusRangeUsesExactMarkersAndVideoEnd() {
        let chapters = [TVVideoChapter(title: "First", startMs: 3_000),
                        TVVideoChapter(title: "Second", startMs: 12_000)]
        func range(_ id: Int64, duration: Int64 = 20_000) -> Range<Int64>? {
            TVChapterTimeline.focusedRange(in: chapters, id: id, durationMs: duration)
        }
        XCTAssertEqual(range(3_000), 3_000..<12_000)
        XCTAssertEqual(range(12_000), 12_000..<20_000)
        XCTAssertEqual(range(3_000, duration: 9_000), 3_000..<9_000)
        XCTAssertNil(range(11_999))
        XCTAssertNil(range(12_000, duration: 12_000))
    }

    func testChapterImagesGoThroughTypeTypeInsteadOfExternalURLs() throws {
        let origin = try XCTUnwrap(URL(string: "https://typetype.example"))
        let raw = "https://i.ytimg.com/vi/test/1.jpg?rs=preview"
        let url = try XCTUnwrap(TVChapterTimeline.previewURL(raw, origin: origin))
        XCTAssertEqual(url.host, origin.host)
        XCTAssertEqual(url.path, "/api/proxy")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first?.value, raw)
        XCTAssertNil(TVChapterTimeline.previewURL(nil, origin: origin))
        XCTAssertNil(TVChapterTimeline.previewURL("https://i.ytimg.com.evil.example/a.jpg", origin: origin))
        XCTAssertNil(TVChapterTimeline.previewURL("http://i.ytimg.com/a.jpg", origin: origin))
        XCTAssertNil(TVChapterTimeline.previewURL("https://user@i.ytimg.com/a.jpg", origin: origin))
        XCTAssertNil(TVChapterTimeline.previewURL("//i.ytimg.com/a.jpg", origin: origin))
        XCTAssertNil(TVChapterTimeline.previewURL("/api/proxy?url=https://evil.example/a.jpg", origin: origin))
        let relative = url.path + "?" + (url.query ?? "")
        XCTAssertEqual(TVChapterTimeline.previewURL(relative, origin: origin), url)
        XCTAssertEqual(TVChapterTimeline.previewURL(url.absoluteString, origin: origin), url)
        XCTAssertNil(TVChapterTimeline.previewURL(
            "https://evil.example/api/proxy?url=https://i.ytimg.com/a.jpg", origin: origin))
    }

    func testStoryboardSelectsSpriteCellAndUsesOnlyServerProxy() throws {
        let board = TVSeekStoryboard(urls: [
            "https://i.ytimg.com/sb/example/storyboard/0.jpg?sigh=one",
            "https://i.ytimg.com/sb/example/storyboard/1.jpg?sigh=two"
        ], frameWidth: 160, frameHeight: 90, totalCount: 7,
           durationPerFrame: 5_000, framesPerPageX: 2, framesPerPageY: 2)
        let origin = try XCTUnwrap(URL(string: "https://example.invalid"))
        let frame = try XCTUnwrap(TVSeekStoryboard.frame(in: [board], at: 30_000, origin: origin))
        XCTAssertEqual(frame.x, 0)
        XCTAssertEqual(frame.y, 90)
        XCTAssertEqual(frame.url.host, origin.host)
        XCTAssertEqual(frame.url.path, "/api/proxy/image")
        XCTAssertEqual(URLComponents(url: frame.url, resolvingAgainstBaseURL: false)?
            .queryItems?.first?.value, board.urls[1])
        XCTAssertEqual(TVSeekStoryboard.frame(in: [board], at: 999_000, origin: origin), frame)
    }

    func testConfiguredTenSecondStepsAccumulate() {
        let first = SabrSeekTargetPolicy.target(
            anchorMs: 4_395, offsetMs: 10_000, durationMs: 200_000
        )
        XCTAssertEqual(first, 14_395)
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: first, offsetMs: 10_000, durationMs: 200_000
        ), 24_395)
    }

    func testSeekClampsAtBoundsAndDoesNotOverflow() {
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: 2_000, offsetMs: -10_000, durationMs: 20_000), 0)
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: 19_000, offsetMs: 10_000, durationMs: 20_000), 19_000)
        XCTAssertEqual(SabrSeekTargetPolicy.target(
            anchorMs: Int64.max - 10, offsetMs: 10_000,
            durationMs: 0), Int64.max)
    }

    func testTimelineSelectionClampsAndUsesLargeSteps() {
        XCTAssertEqual(SabrSeekTargetPolicy.scrubStep(anchorMs: 100_000,
            direction: 1, durationMs: 3_600_000), 136_000)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubStep(anchorMs: 5_000,
            direction: -1, durationMs: 120_000), 0)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubFraction(1.2, durationMs: 120_000), 119_000)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubFraction(0.5, durationMs: 121_000), 60_000)
        XCTAssertEqual(SabrSeekTargetPolicy.scrubFraction(.nan, durationMs: 120_000), 0)
    }

    func testRecoveryNeverFallsBackToTransportBeforeFirstPicture() {
        XCTAssertEqual(SabrSeekTargetPolicy.recoveryPresentation(
            desiredMs: 56_243, transportMs: 51_243,
            initialized: false), 56_243)
        XCTAssertEqual(SabrSeekTargetPolicy.recoveryPresentation(
            desiredMs: 56_243, transportMs: 52_000,
            initialized: true), 52_000)
    }
}
