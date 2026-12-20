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
    // Index exact stored aliases once; badges and individual mutations
    // must not scan the entire library.
    private var storedURLsByKey: [String: Set<String>] = [:]
    private var changing = Set<String>()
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

    func contains(_ videoURL: String, scope: String? = nil) -> Bool {
        guard scope == nil || self.scope == scope else { return false }
        return storedURLsByKey[TVPlaylistMembership.videoKey(videoURL)]?.isEmpty == false
    }

    func menuStatus(for videoURL: String, api: TypeTypeAPI) -> TVWatchLaterMenuStatus {
        // No request for this scope can resolve the status; allow a retry
        // rather than displaying a permanent loading placeholder after login.
        guard scopeKey(for: api) == scope else { return .failed }
        if let pending = pendingMutations[TVPlaylistMembership.videoKey(videoURL)] {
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
        let expected = generation
        let identity = TVPlaylistMembership.videoKey(video.url)
        let scoped = api.boundToCurrentAccount()
        guard changing.insert(identity).inserted else { throw CancellationError() }
        defer {
            if generation == expected { changing.remove(identity) }
        }
        // The Watch Later library row itself proves its exact stored URL.
        if knownStored && !enabled {
            try await scoped.setWatchLater(video: video, enabled: false, storedURL: video.url)
            guard generation == expected, scope == key,
                  scopeKey(for: api) == key else { throw CancellationError() }
            mark(video.url, present: false, api: api)
            return
        }
        await ensureLoaded(api: api)
        guard generation == expected, scope == key, scopeKey(for: api) == key,
              scoped.isCurrentAccount else { throw CancellationError() }
        guard loaded else { throw TypeTypeError.unexpectedResponse }
        let aliases = storedURLsByKey[identity]
        let match = aliases?.contains(video.url) == true ? video.url : aliases?.min()
        if enabled && match != nil { return }
        guard enabled || match != nil else { return }
        try await scoped.setWatchLater(video: video, enabled: enabled, storedURL: match)
        guard generation == expected, scope == key,
              scopeKey(for: api) == key else { throw CancellationError() }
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
        let scoped = api.boundToCurrentAccount()
        let task = Task { @MainActor in
            do {
                // The Go server reads membership from its database. Use a
                // shorter request timeout for this optional startup snapshot,
                // without changing library browsing or playback timeouts.
                let rows = try await scoped.watchLaterMembershipURLs(timeout: 12)
                guard !Task.isCancelled, key == scope, generation == expected else { return }
                guard key == scopeKey(for: api) else {
                    lastFailure = Date()
                    return
                }
                var index: [String: Set<String>] = [:]
                for url in rows {
                    index[TVPlaylistMembership.videoKey(url), default: []].insert(url)
                }
                for (identity, mutation) in pendingMutations {
                    index[identity] = mutation.present ? Set([mutation.url]) : nil
                }
                storedURLsByKey = index
                urls = Set(index.values.flatMap { $0 })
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
        let identity = TVPlaylistMembership.videoKey(url)
        if !loaded || fetch != nil {
            pendingMutations[identity] = (url: url, present: present)
        }
        var updated = urls
        if let previous = storedURLsByKey.removeValue(forKey: identity) {
            updated.subtract(previous)
        }
        if present {
            storedURLsByKey[identity] = [url]
            updated.insert(url)
        }
        urls = updated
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
        storedURLsByKey = [:]
        changing.removeAll()
        loaded = false
        lastFailure = nil
        pendingMutations.removeAll()
    }

    func invalidate() { resetScope("") }
}

