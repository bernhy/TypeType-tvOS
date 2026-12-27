import Foundation
import SwiftUI

/// The server exposes two stable cursor orders for the account's feed.
/// Unlike grouping/ordering, date selection is intentionally local: changing
/// it does not invalidate or rebuild the server's subscription snapshot.
enum TVSubscriptionFeedOrder: String, CaseIterable {
    case newest, oldest
}

enum TVSubscriptionFeedDateRange: String, CaseIterable {
    case all, today, week, month
}

/// Shared display semantics for the channel and subscription feed. Partial
/// means started but not complete at the account's existing watched threshold.
enum TVWatchedDisplayMode: String, CaseIterable {
    case all, hideWatched, partial

    var titleKey: String {
        switch self {
        case .all: return "videos.filterAll"
        case .hideWatched: return "subscriptions.feedHideWatched"
        case .partial: return "videos.filterPartial"
        }
    }

    var symbol: String {
        switch self {
        case .all: return "eye"
        case .hideWatched: return "eye.slash"
        case .partial: return "eye.circle"
        }
    }

    var emptyTitleKey: String {
        self == .partial ? "videos.filterPartialEmpty" : "channels.unwatchedEmpty"
    }

    func includes(_ video: VideoItem, positionMs: Int64?, thresholdPercent: Int) -> Bool {
        guard self != .all else { return true }
        if self == .partial {
            guard !TVLiveStreamDisplayPolicy.isOngoing(video),
                  (video.duration ?? 0) > 0, let positionMs, positionMs > 0 else {
                return false
            }
        }
        return !TVWatchedState.isWatched(video, positionMs: positionMs,
                                         thresholdPercent: thresholdPercent)
    }
}

/// A single native, icon-only Liquid Glass menu on both screens. Selection
/// is passed to the owner rather than automatically changing a server setting.
struct TVWatchedFilterMenu: View {
    let selection: TVWatchedDisplayMode
    let onSelect: (TVWatchedDisplayMode) -> Void

    var body: some View {
        Menu {
            ForEach(TVWatchedDisplayMode.allCases, id: \.self) { mode in
                Button {
                    if selection != mode { onSelect(mode) }
                } label: {
                    Label(TVL10n.value(mode.titleKey),
                          systemImage: selection == mode ? "checkmark" : mode.symbol)
                }
                .accessibilityIdentifier("watched-filter-" + mode.rawValue)
            }
        } label: {
            Image(systemName: selection.symbol)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(Text("videos.filterWatched"))
        .accessibilityValue(Text(TVL10n.value(selection.titleKey)))
    }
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
                        mode: TVWatchedDisplayMode,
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
            return mode == .all || mode.includes(
                item, positionMs: position(item), thresholdPercent: thresholdPercent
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
    private var selection: TVWatchedDisplayMode = .all
    private(set) var emptyPageStreak = 0
    private(set) var revision = 0

    func mode(for channel: String?) -> TVWatchedDisplayMode {
        channelURL != nil && channelURL == channel ? selection : .all
    }

    func isEnabled(for channel: String?) -> Bool { mode(for: channel) != .all }

    var mayAutoLoad: Bool {
        TVSubscriptionAutoLoadPolicy.mayAutoLoad(emptyPageStreak)
    }

    mutating func select(_ mode: TVWatchedDisplayMode, for channel: String) {
        guard self.mode(for: channel) != mode else { return }
        channelURL = mode == .all ? nil : channel
        selection = mode
        restartPagination()
    }

    mutating func resetForChannelChange() {
        guard channelURL != nil || emptyPageStreak != 0 else { return }
        channelURL = nil
        selection = .all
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

}

/// Shared local filtering/progress reconciliation. Neither view issues extra
/// history requests or subscribes each tile to playback progress.
enum TVWatchedDisplayFilter {
    static func visible(_ videos: [VideoItem], mode: TVWatchedDisplayMode,
                        thresholdPercent: Int) -> [VideoItem] {
        guard mode != .all else { return videos }
        return videos.filter {
            mode.includes($0, positionMs: $0.watchPositionMs,
                          thresholdPercent: thresholdPercent)
        }
    }

    /// Copy on write only when a local watched-state change matters to the
    /// filter. A full synchronization is reserved for enabling the filter,
    /// newly fetched pages and a changed account threshold.
    static func applyingProgress(
        _ videos: [VideoItem], mode: TVWatchedDisplayMode, thresholdPercent: Int,
        synchronizeAll: Bool = false,
        position: (VideoItem) -> Int64?
    ) -> [VideoItem]? {
        var changed: [VideoItem]?
        for index in videos.indices {
            let video = videos[index]
            guard let local = position(video), video.watchPositionMs != local else { continue }
            if !synchronizeAll &&
                mode.includes(video, positionMs: video.watchPositionMs,
                              thresholdPercent: thresholdPercent) ==
                mode.includes(video, positionMs: local,
                              thresholdPercent: thresholdPercent) {
                continue
            }
            if changed == nil { changed = videos }
            changed?[index] = video.withProgress(local, thresholdPercent: thresholdPercent)
        }
        return changed
    }
}
