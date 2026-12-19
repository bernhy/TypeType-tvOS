import Foundation
import Combine

/// Account-scoped shared display preferences. A setting written by the TV or
/// by a different client is read on entry. Library history remains accessible.
/// Canonical ongoing-vs-post-live classification for cards, filtering,
/// playback routing and progress. The server's isLiveContent also covers
/// post-live recordings; isPostLive therefore always takes precedence.
/// Uses the account's independent live and upcoming broadcast settings.
enum TVLiveStreamDisplayPolicy {
    /// Go 1.23 also marks archived broadcasts via isLiveContent and duration.
    static func isRecording(_ item: VideoItem) -> Bool {
        item.isPostLive == true ||
            (item.isLive != true && item.isLiveContent == true && (item.duration ?? 0) > 0)
    }

    static func isOngoing(_ item: VideoItem) -> Bool {
        !isRecording(item) &&
        (item.isLive == true || item.isLiveContent == true)
    }

    // The 1.22 feed contract uses a negative duration for scheduled lives.
    // Unknown duration alone is not evidence that a stream is upcoming.
    static func isUpcoming(_ item: VideoItem) -> Bool {
        item.isPostLive != true && item.isLiveContent == true &&
            item.isLive != true && (item.duration ?? 0) < 0
    }

    static func visible(_ items: [VideoItem], hideLiveStreams: Bool,
                        hideUpcomingStreams: Bool = false) -> [VideoItem] {
        guard hideLiveStreams || hideUpcomingStreams else { return items }
        return items.filter { item in
            if isUpcoming(item) { return !hideUpcomingStreams }
            return !hideLiveStreams || !isOngoing(item)
        }
    }
}

@MainActor
final class TVContentPreferences: ObservableObject {
    static let shared = TVContentPreferences()
    @Published private(set) var settings: TVServerSettings?
    private var scope = ""
    private var loaded = false
    private var fetch: Task<Void, Never>?
    private var generation = 0

    private init() {}

    var watchedThresholdPercent: Int {
        settings?.effectiveWatchedThresholdPercent ?? TVWatchedThresholdPolicy.defaultPercent
    }

    func cachedSettings(api: TypeTypeAPI) -> TVServerSettings? {
        scope == api.metadataCacheScope ? settings : nil
    }

    func ensureLoaded(api: TypeTypeAPI) async {
        let key = api.metadataCacheScope
        if scope != key {
            invalidate()
            scope = key
        }
        if loaded { return }
        if let fetch { await fetch.value; return }
        let expected = generation
        let scoped = api.boundToCurrentAccount()
        let task = Task { @MainActor in
            let result = try? await scoped.accountSettings()
            guard !Task.isCancelled, self.scope == key, self.generation == expected,
                  scoped.isCurrentAccount, api.metadataCacheScope == key else { return }
            let oldThreshold = self.watchedThresholdPercent
            let oldDeArrow = TVDeArrowPolicy.signature(self.settings)
            settings = result
            loaded = result != nil
            if self.watchedThresholdPercent != oldThreshold ||
                TVDeArrowPolicy.signature(self.settings) != oldDeArrow {
                TVVideoCardStatusCenter.changedAll(scope: key)
            }
        }
        fetch = task
        await task.value
        if scope == key, generation == expected { fetch = nil }
    }

    func apply(_ value: TVServerSettings, api: TypeTypeAPI) {
        guard scope.isEmpty || scope == api.metadataCacheScope else { return }
        // A successful PUT response is newer than an earlier in-flight GET.
        generation &+= 1
        fetch?.cancel()
        fetch = nil
        let oldThreshold = watchedThresholdPercent
        let oldDeArrow = TVDeArrowPolicy.signature(settings)
        scope = api.metadataCacheScope
        settings = value
        loaded = true
        if watchedThresholdPercent != oldThreshold ||
            TVDeArrowPolicy.signature(settings) != oldDeArrow {
            TVVideoCardStatusCenter.changedAll(scope: scope)
        }
    }

    func invalidate() {
        generation &+= 1
        let oldThreshold = watchedThresholdPercent
        let oldDeArrow = TVDeArrowPolicy.signature(settings)
        let oldScope = scope
        fetch?.cancel()
        fetch = nil
        scope = ""
        loaded = false
        settings = nil
        if watchedThresholdPercent != oldThreshold ||
            TVDeArrowPolicy.signature(settings) != oldDeArrow {
            TVVideoCardStatusCenter.changedAll(scope: oldScope)
        }
    }

    /// Library/public-playlist screens preserve Shorts and members-only
    /// items but respect the user's globally disabled live broadcasts.
    func withoutHiddenLivestreams(_ items: [VideoItem]) -> [VideoItem] {
        TVLiveStreamDisplayPolicy.visible(
            items, hideLiveStreams: settings?.hideSubscriptionLiveStreams == true,
            hideUpcomingStreams: settings?.hideSubscriptionUpcomingStreams == true
        )
    }

    /// The same filters now apply in Home, search, channels and subscriptions.
    func displayed(_ items: [VideoItem]) -> [VideoItem] {
        withoutHiddenLivestreams(items).filter { item in
            if settings?.hideShorts == true && item.isShort { return false }
            if settings?.hideMembersOnlyContent == true && item.requiresMembership == true {
                return false
            }
            return true
        }
    }
}
