import Foundation
import Combine

/// Never infer an unsaved video from an account snapshot that has not
/// been loaded. The lightweight menu can be presented during that GET.
enum TVWatchLaterMenuStatus: Equatable {
    case loading, saved, notSaved, failed

    static func resolved(loaded: Bool, failed: Bool, saved: Bool) -> Self {
        if loaded { return saved ? .saved : .notSaved }
        return failed ? .failed : .loading
    }
}

/// One membership snapshot per active server account. Do not issue an
/// independent /watch-later GET for every thumbnail's context menu.
@MainActor
final class TVWatchLaterMembership: ObservableObject {
    static let shared = TVWatchLaterMembership()
    @Published private(set) var urls = Set<String>()
    // Badges must not linearly scan a large saved-video collection per card.
    private var indexedVideoKeys = Set<String>()
    private var scope = ""
    @Published private(set) var loaded = false
    private var fetch: Task<Void, Never>?
    // A failed request must update the menu even when URLs/loaded did not change.
    @Published private var lastFailure: Date?
    private var generation = 0
    // The initial GET may still be in flight when an action saves/removes a
    // video. Never let that older snapshot overwrite a successful mutation.
    private var pendingMutations: [String: (url: String, present: Bool)] = [:]

    private init() {}

    private func scopeKey(for api: TypeTypeAPI) -> String {
        // Use exactly the same account namespace as the stream metadata cache.
        // In particular, tests and alternate sessions can inject a bearer token.
        api.metadataCacheScope
    }

    func contains(_ videoURL: String) -> Bool {
        indexedVideoKeys.contains(TVPlaylistMembership.videoKey(videoURL))
    }

    func menuStatus(for videoURL: String, api: TypeTypeAPI) -> TVWatchLaterMenuStatus {
        // No request for this scope can resolve the status; allow a retry
        // rather than displaying a permanent loading placeholder after login.
        guard scopeKey(for: api) == scope else { return .failed }
        if let pending = pendingMutations.values.first(where: {
            TVVideoIdentity.equivalent($0.url, videoURL)
        }) {
            return pending.present ? .saved : .notSaved
        }
        return .resolved(loaded: loaded, failed: lastFailure != nil,
                         saved: contains(videoURL))
    }

    /// Resolve the exact server URL only on explicit actions, never per tile.
    /// When no snapshot exists, load it once before a write to avoid alias
    /// duplicates and deleting the wrong row.
    func setSaved(_ video: VideoItem, enabled: Bool, api: TypeTypeAPI,
                  knownStored: Bool = false) async throws {
        let key = scopeKey(for: api)
        if key != scope { resetScope(key) }
        // The Watch Later library row itself proves its exact stored URL.
        if knownStored && !enabled {
            try await api.setWatchLater(video: video, enabled: false, storedURL: video.url)
            guard scope == key, scopeKey(for: api) == key else { throw CancellationError() }
            mark(video.url, present: false, api: api)
            return
        }
        await ensureLoaded(api: api)
        guard scope == key, scopeKey(for: api) == key, loaded else {
            throw TypeTypeError.unexpectedResponse
        }
        let match = urls.first { TVVideoIdentity.equivalent($0, video.url) }
        if enabled && match != nil { return }
        guard enabled || match != nil else { return }
        try await api.setWatchLater(video: video, enabled: enabled, storedURL: match)
        guard scope == key, scopeKey(for: api) == key else { throw CancellationError() }
        mark(match ?? video.url, present: enabled, api: api)
    }

    func retryLoading(api: TypeTypeAPI) async {
        if scopeKey(for: api) == scope { lastFailure = nil }
        await ensureLoaded(api: api)
    }

    func ensureLoaded(api: TypeTypeAPI) async {
        let key = scopeKey(for: api)
        if key != scope { resetScope(key) }
        guard !loaded else { return }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < 12 { return }
        if let fetch {
            await fetch.value
            return
        }
        if lastFailure != nil { lastFailure = nil }
        let expected = generation
        let task = Task { @MainActor in
            do {
                // The Go server reads membership from its database. Use a
                // shorter request timeout for this optional startup snapshot,
                // without changing library browsing or playback timeouts.
                let rows = try await api.watchLaterMembershipURLs(timeout: 12)
                guard !Task.isCancelled, key == scope, generation == expected else { return }
                guard key == scopeKey(for: api) else {
                    lastFailure = Date()
                    return
                }
                var snapshot = Set(rows)
                for mutation in pendingMutations.values {
                    snapshot = Set(snapshot.filter {
                        !TVVideoIdentity.equivalent($0, mutation.url)
                    })
                    if mutation.present { snapshot.insert(mutation.url) }
                }
                urls = snapshot
                indexedVideoKeys = Set(snapshot.map { TVPlaylistMembership.videoKey($0) })
                loaded = true
                TVVideoCardStatusCenter.changedAll(scope: key)
                lastFailure = nil
                pendingMutations.removeAll()
            } catch {
                if !Task.isCancelled, key == scope, generation == expected {
                    lastFailure = Date()
                }
            }
        }
        fetch = task
        await task.value
        if key == scope, generation == expected {
            fetch = nil
            if loaded { pendingMutations.removeAll() }
        }
    }

    func mark(_ url: String, present: Bool, api: TypeTypeAPI) {
        guard scopeKey(for: api) == scope else { return }
        let identity = VideoAddress.youtubeID(url).map { "yt:" + $0 } ?? "url:" + url
        if !loaded || fetch != nil {
            pendingMutations[identity] = (url: url, present: present)
        }
        urls = Set(urls.filter { !TVVideoIdentity.equivalent($0, url) })
        if present { urls.insert(url) }
        indexedVideoKeys = Set(urls.map { TVPlaylistMembership.videoKey($0) })
        TVVideoCardStatusCenter.changed(videoURL: url, scope: scope)
        // Do not claim an incomplete membership snapshot is fully loaded:
        // other saved videos must remain discoverable by the next GET.
    }

    private func resetScope(_ key: String) {
        generation &+= 1
        TVVideoCardStatusCenter.changedAll(scope: scope)
        fetch?.cancel()
        fetch = nil
        scope = key
        urls = []
        indexedVideoKeys = []
        loaded = false
        lastFailure = nil
        pendingMutations.removeAll()
    }

    func invalidate() { resetScope("") }
}

