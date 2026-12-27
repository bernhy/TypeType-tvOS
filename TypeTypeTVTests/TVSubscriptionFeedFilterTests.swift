import Foundation
import XCTest
@testable import TypeTypeTV

final class TVSubscriptionFeedFilterTests: XCTestCase {
    private func item(_ id: String, date: Date?, watched: Bool = false,
                      position: Int64? = nil, live: Bool = false) -> VideoItem {
        var video = VideoItem(
            id: id, title: id, url: "https://youtu.be/\(id)",
            thumbnailUrl: nil, uploaderName: nil,
            duration: 600, isLive: live
        )
        video.publishedAt = date.map {
            Int64($0.timeIntervalSince1970 * 1_000)
        }
        video.watchPositionMs = position
        video.watched = watched
        return video
    }

    func testDateRangesUseCalendarDayWeekAndMonthNotFetchedPageNumber() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.firstWeekday = 2 // Monday
        let now = try XCTUnwrap(calendar.date(from:
            DateComponents(year: 2026, month: 11, day: 26, hour: 12)))
        func date(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(
                year: 2026, month: month, day: day, hour: 10
            ))!
        }
        let videos = [
            item("today", date: date(11, 26)),
            item("thisweek", date: date(11, 23)),
            item("thismonth", date: date(11, 2)),
            item("older", date: date(10, 31)),
            item("nodate", date: nil)
        ]
        func filtered(_ range: TVSubscriptionFeedDateRange) -> [String] {
            TVSubscriptionFeedFilter.visible(
                videos, mode: .all, dateRange: range,
                thresholdPercent: 0, now: now, calendar: calendar,
                position: { $0.watchPositionMs }
            ).map(\.id)
        }
        XCTAssertEqual(filtered(.all),
                       ["today", "thisweek", "thismonth", "older", "nodate"])
        XCTAssertEqual(filtered(.today), ["today"])
        XCTAssertEqual(filtered(.week), ["today", "thisweek"])
        XCTAssertEqual(filtered(.month), ["today", "thisweek", "thismonth"])
    }

    func testWatchedFilterUsesSameAccountThresholdAndKeepsLive() {
        let videos = [
            item("watched", date: nil, position: 550_000),
            item("unwatched", date: nil, position: 490_000),
            item("live", date: nil, position: 600_000, live: true)
        ]
        let hidden = TVSubscriptionFeedFilter.visible(
            videos, mode: .hideWatched, dateRange: .all,
            thresholdPercent: 0, position: { $0.watchPositionMs }
        )
        XCTAssertEqual(hidden.map(\.id), ["unwatched", "live"])
        let strict = TVSubscriptionFeedFilter.visible(
            videos, mode: .hideWatched, dateRange: .all,
            thresholdPercent: 100, position: { $0.watchPositionMs }
        )
        XCTAssertEqual(strict.map(\.id),
                       ["watched", "unwatched", "live"])
        let displayed = TVSubscriptionFeedFilter.visible(
            videos, mode: .all, dateRange: .all,
            thresholdPercent: 0, position: { $0.watchPositionMs }
        )
        XCTAssertEqual(displayed.count, 3)
    }

    func testLocalProgressOverridesStaleServerCompletionForUnwatch() {
        let video = item("watched", date: nil, watched: true, position: 600_000)
        let filtered = TVSubscriptionFeedFilter.visible(
            [video], mode: .hideWatched, dateRange: .all, thresholdPercent: 0,
            position: { _ in 0 }
        )
        XCTAssertEqual(filtered.count, 1,
                       "Explicit zero progress must restore a previously watched card")
    }

    func testThreeConsecutiveEmptyPagesRequireManualResume() {
        var streak = 0
        for _ in 0..<3 {
            XCTAssertTrue(TVSubscriptionAutoLoadPolicy.mayAutoLoad(streak))
            streak = TVSubscriptionAutoLoadPolicy.nextStreak(
                streak, visibleBefore: 2, visibleAfter: 2
            )
        }
        XCTAssertEqual(streak, 3)
        XCTAssertFalse(TVSubscriptionAutoLoadPolicy.mayAutoLoad(streak))
        XCTAssertEqual(TVSubscriptionAutoLoadPolicy.nextStreak(
            streak, visibleBefore: 2, visibleAfter: 4
        ), 0, "A page containing visible videos must reset the streak")
        XCTAssertTrue(TVSubscriptionAutoLoadPolicy.mayAutoLoad(0))
    }

    func testChannelFilterSessionResetsOnChannelChangeNotOnTabOrManualPaging() {
        var filter = TVChannelWatchedFilter()
        XCTAssertFalse(filter.isEnabled(for: "channel-a"))
        filter.select(.hideWatched, for: "channel-a")
        XCTAssertTrue(filter.isEnabled(for: "channel-a"))
        XCTAssertFalse(filter.isEnabled(for: "channel-b"))
        let revision = filter.revision
        filter.receivedPage(visibleCount: 0)
        filter.restartPagination() // Refresh, sort, Shorts or manual continuation.
        XCTAssertTrue(filter.isEnabled(for: "channel-a"))
        XCTAssertEqual(filter.emptyPageStreak, 0)
        XCTAssertNotEqual(filter.revision, revision)
        filter.resetForChannelChange()
        XCTAssertFalse(filter.isEnabled(for: "channel-b"))
        XCTAssertFalse(filter.isEnabled(for: "channel-a"), "Reopening an old channel starts unfiltered")
        filter.select(.partial, for: "channel-a")
        XCTAssertEqual(filter.mode(for: "channel-a"), .partial)
        XCTAssertEqual(filter.mode(for: "channel-b"), .all)
        filter.select(.all, for: "channel-a")
        XCTAssertFalse(filter.isEnabled(for: "channel-a"))
    }

    func testChannelFilterTailSkipsThreeEmptyPagesThenManualResumes() {
        var filter = TVChannelWatchedFilter()
        filter.select(.hideWatched, for: "channel-a")
        // The existing grid may already contain visible cards. Only new
        // visible videos count as a hit, not the total number of old cards.
        for _ in 0..<3 {
            XCTAssertTrue(filter.mayAutoLoad)
            filter.receivedPage(visibleCount: 0)
        }
        XCTAssertFalse(filter.mayAutoLoad)
        filter.restartPagination() // A deliberate "Load more" starts another bounded batch.
        for _ in 0..<2 { filter.receivedPage(visibleCount: 0) }
        filter.receivedPage(visibleCount: 1)
        XCTAssertEqual(filter.emptyPageStreak, 0)
        XCTAssertTrue(filter.mayAutoLoad)
    }

    func testChannelFilterPreservesLoadedRowsAndSyncsOnlyMeaningfulProgress() throws {
        let videos = [
            item("watched", date: nil, position: 560_000),
            item("partial", date: nil, position: 100_000),
            item("unknown", date: nil),
            item("live", date: nil, position: 600_000, live: true)
        ]
        XCTAssertEqual(TVWatchedDisplayFilter.visible(videos, mode: .hideWatched, thresholdPercent: 0).map(\.id),
                       ["partial", "unknown", "live"])
        XCTAssertNil(TVWatchedDisplayFilter.applyingProgress(videos, mode: .hideWatched, thresholdPercent: 0,
            position: { $0.id == "partial" ? 110_000 : nil }),
            "Do not replace a grid when the watched state has not changed")
        let updated = try XCTUnwrap(TVWatchedDisplayFilter.applyingProgress(
            videos, mode: .hideWatched, thresholdPercent: 0, position: {
                switch $0.id {
                case "watched": return 0
                case "partial": return 550_000
                default: return nil
                }
            }))
        XCTAssertEqual(updated.count, videos.count, "Keep hidden originals for immediate show")
        XCTAssertEqual(TVWatchedDisplayFilter.visible(updated, mode: .hideWatched, thresholdPercent: 0).map(\.id),
                       ["watched", "unknown", "live"])
        XCTAssertEqual(TVWatchedDisplayFilter.visible(updated, mode: .hideWatched, thresholdPercent: 100).count, 4)
    }

    func testPartialModeUsesAccountThresholdAndExcludesUnknownAndLive() throws {
        var unknown = item("unknown", date: nil, position: 100_000)
        unknown.duration = nil
        let videos = [
            item("never", date: nil, position: 0),
            item("partial", date: nil, position: 100_000),
            item("completed", date: nil, position: 550_000),
            item("live", date: nil, position: 100_000, live: true),
            unknown
        ]
        for threshold in [0, 100] {
            let expected = threshold == 0 ? ["partial"] : ["partial", "completed"]
            XCTAssertEqual(TVWatchedDisplayFilter.visible(videos, mode: .partial,
                thresholdPercent: threshold).map(\.id), expected)
            XCTAssertEqual(TVSubscriptionFeedFilter.visible(videos, mode: .partial,
                dateRange: .all, thresholdPercent: threshold,
                position: { $0.watchPositionMs }).map(\.id), expected)
        }
        let updated = try XCTUnwrap(TVWatchedDisplayFilter.applyingProgress(
            videos, mode: .partial, thresholdPercent: 0, position: {
                switch $0.id {
                case "never": return 10_000
                case "partial": return 0
                default: return nil
                }
            }))
        XCTAssertEqual(TVWatchedDisplayFilter.visible(updated, mode: .partial,
            thresholdPercent: 0).map(\.id), ["never"])
        XCTAssertNil(TVWatchedDisplayFilter.applyingProgress(updated, mode: .partial,
            thresholdPercent: 0, position: { $0.id == "never" ? 11_000 : nil }))
    }

    func testServerWatchedPreferenceDefaultsToShowAndDecodesTrue() throws {
        let missing = try JSONDecoder().decode(
            TVServerSettings.self, from: Data("{}".utf8)
        )
        XCTAssertNil(missing.hideWatchedSubscriptionVideos)
        let enabled = try JSONDecoder().decode(
            TVServerSettings.self,
            from: Data(#"{"hideWatchedSubscriptionVideos":true}"#.utf8)
        )
        XCTAssertEqual(enabled.hideWatchedSubscriptionVideos, true)
    }
}
