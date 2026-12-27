import Foundation

/// The server exposes two stable cursor orders for the account's feed.
/// Unlike grouping/ordering, date selection is intentionally local: changing
/// it does not invalidate or rebuild the server's subscription snapshot.
enum TVSubscriptionFeedOrder: String, CaseIterable {
    case newest, oldest
}

enum TVSubscriptionFeedDateRange: String, CaseIterable {
    case all, today, week, month
}

enum TVSubscriptionFeedFilter {
    private static func dateWindow(
        for dateRange: TVSubscriptionFeedDateRange,
        now: Date, calendar: Calendar
    ) -> DateInterval? {
        switch dateRange {
        case .all: return nil
        case .today: return calendar.dateInterval(of: .day, for: now)
        case .week: return calendar.dateInterval(of: .weekOfYear, for: now)
        case .month: return calendar.dateInterval(of: .month, for: now)
        }
    }

    static func contains(_ video: VideoItem, dateRange: TVSubscriptionFeedDateRange,
                         now: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard dateRange != .all else { return true }
        guard let window = dateWindow(for: dateRange, now: now, calendar: calendar),
              let date = TVVideoMetadata.publicationDate(for: video) else {
            // Missing dates are not evidence of this day/week/month.
            return false
        }
        return window.contains(date)
    }

    static func visible(_ videos: [VideoItem],
                        hideWatched: Bool,
                        dateRange: TVSubscriptionFeedDateRange,
                        thresholdPercent: Int,
                        now: Date = Date(),
                        calendar: Calendar = .current,
                        position: (VideoItem) -> Int64?) -> [VideoItem] {
        // Calculate the local calendar boundary ONCE per grid snapshot,
        // not separately for every thumbnail on a Siri Remote focus move.
        let window = dateWindow(for: dateRange, now: now, calendar: calendar)
        return videos.filter { item in
            if dateRange != .all {
                guard let window,
                      let published = TVVideoMetadata.publicationDate(for: item),
                      window.contains(published) else { return false }
            }
            return !hideWatched || !TVWatchedState.isWatched(
                item, positionMs: position(item),
                thresholdPercent: thresholdPercent
            )
        }
    }
}

/// Shared subscription/channel limit: the end-of-list sentinel may fetch
/// at most three consecutive pages that add no visible videos. A manual "Load more"
/// remains available, even when the entire current page is filtered out.
enum TVSubscriptionAutoLoadPolicy {
    static let maximumEmptyPages = 3

    static func nextStreak(_ current: Int, visibleBefore: Int,
                           visibleAfter: Int) -> Int {
        visibleAfter > visibleBefore ? 0 : current + 1
    }

    static func mayAutoLoad(_ streak: Int) -> Bool {
        streak < maximumEmptyPages
    }
}

/// A filter session belongs to an open channel, not to the account or
/// device preferences. Refresh/sort/tab changes reset only paging; opening
/// another channel clears the filter itself.
struct TVChannelWatchedFilter: Equatable {
    private(set) var channelURL: String?
    private(set) var emptyPageStreak = 0
    private(set) var revision = 0

    func isEnabled(for channel: String?) -> Bool {
        channelURL != nil && channelURL == channel
    }

    var mayAutoLoad: Bool {
        TVSubscriptionAutoLoadPolicy.mayAutoLoad(emptyPageStreak)
    }

    mutating func toggle(for channel: String) {
        channelURL = isEnabled(for: channel) ? nil : channel
        restartPagination()
    }

    mutating func resetForChannelChange() {
        guard channelURL != nil || emptyPageStreak != 0 else { return }
        channelURL = nil
        restartPagination()
    }

    mutating func restartPagination() {
        emptyPageStreak = 0
        revision &+= 1
    }

    mutating func receivedPage(visibleCount: Int) {
        emptyPageStreak = TVSubscriptionAutoLoadPolicy.nextStreak(
            emptyPageStreak, visibleBefore: 0, visibleAfter: visibleCount
        )
    }

    static func visible(_ videos: [VideoItem], thresholdPercent: Int) -> [VideoItem] {
        videos.filter {
            !TVWatchedState.isWatched($0, positionMs: $0.watchPositionMs,
                                      thresholdPercent: thresholdPercent)
        }
    }

    /// Copy on write only when a local watched-state change matters to the
    /// filter. A full synchronization is reserved for enabling the filter,
    /// newly fetched pages and a changed account threshold.
    static func applyingProgress(
        _ videos: [VideoItem], thresholdPercent: Int, synchronizeAll: Bool = false,
        position: (VideoItem) -> Int64?
    ) -> [VideoItem]? {
        var changed: [VideoItem]?
        for index in videos.indices {
            let video = videos[index]
            guard let local = position(video), video.watchPositionMs != local else { continue }
            if !synchronizeAll &&
                TVWatchedState.isWatched(video, positionMs: video.watchPositionMs,
                                         thresholdPercent: thresholdPercent) ==
                TVWatchedState.isWatched(video, positionMs: local,
                                         thresholdPercent: thresholdPercent) {
                continue
            }
            if changed == nil { changed = videos }
            changed?[index] = video.withProgress(local, thresholdPercent: thresholdPercent)
        }
        return changed
    }
}
