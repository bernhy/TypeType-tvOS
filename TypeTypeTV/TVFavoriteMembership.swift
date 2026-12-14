import Foundation
import Combine

/// Process-local favorites for thumbnail indicators, scoped to one server
/// account. Canonical video keys allow constant-time membership checks for
/// large thumbnail grids without repeated YouTube URL comparisons.
@MainActor
final class TVFavoriteMembership: ObservableObject {
    static let shared = TVFavoriteMembership()

    @Published private(set) var videoKeys = Set<String>()
    @Published private(set) var dislikedKeys = Set<String>()
    @Published private(set) var supportsDislikes = false
    private var favoriteURLs: [String: String] = [:]
    private var dislikedURLs: [String: String] = [:]
    private var changing = Set<String>()

    func hasSnapshot(api: TypeTypeAPI) -> Bool {
        loaded && scope == api.metadataCacheScope
    }

    func dislikes(_ url: String) -> Bool { dislikedKeys.contains(Self.videoKey(url)) }

    /// Keep the exact stored URL so a Go server can remove the opposite
    /// reaction atomically, even when cards use different YouTube aliases.
    func setReaction(video: VideoItem, dislike: Bool, enabled: Bool, api: TypeTypeAPI) async throws {
        let requestScope = api.metadataCacheScope
        let key = Self.videoKey(video.url)
        guard !api.isGuestSession, hasSnapshot(api: api),
              !dislike || supportsDislikes else { throw TypeTypeError.unexpectedResponse }
        guard changing.insert(key).inserted else { throw CancellationError() }
        defer { if scope == requestScope { changing.remove(key) } }
        let storedURL = (dislike ? (dislikedURLs[key] ?? favoriteURLs[key]) :
                            (favoriteURLs[key] ?? dislikedURLs[key])) ?? video.url
        if dislike {
            try await api.setDislike(videoURL: storedURL, enabled: enabled)
        } else {
            try await api.setFavorite(videoURL: storedURL, enabled: enabled)
        }
        guard scope == requestScope, api.metadataCacheScope == requestScope else {
            throw CancellationError()
        }
        if dislike {
            if enabled {
                dislikedURLs[key] = storedURL
                dislikedKeys.insert(key)
                mark(storedURL, present: false, api: api)
                TVVideoMutationCenter.shared.record(api: api, video: video, kind: .favorite(added: false))
            } else {
                dislikedURLs.removeValue(forKey: key)
                dislikedKeys.remove(key)
            }
            TVVideoMutationCenter.shared.record(api: api, video: video, kind: .dislike(added: enabled))
        } else {
            mark(storedURL, present: enabled, api: api)
            if enabled {
                dislikedURLs.removeValue(forKey: key)
                dislikedKeys.remove(key)
                TVVideoMutationCenter.shared.record(api: api, video: video, kind: .dislike(added: false))
            }
            TVVideoMutationCenter.shared.record(api: api, video: video, kind: .favorite(added: enabled))
        }
        TVVideoCardStatusCenter.changed(videoURL: video.url, scope: requestScope)
    }
    private var scope = ""
    private var loaded = false
    private var fetch: Task<Void, Never>?
    private var lastFailure: Date?
    // Changes during the initial GET must override its potentially older data.
    private var pendingMutations: [String: Bool] = [:]

    private init() {}

    static func videoKey(_ url: String) -> String {
        TVPlaylistMembership.videoKey(url)
    }

    func contains(_ videoURL: String) -> Bool {
        videoKeys.contains(Self.videoKey(videoURL))
    }

    func ensureLoaded(api: TypeTypeAPI) async {
        let key = api.metadataCacheScope
        if key != scope {
            invalidate()
            scope = key
        }
        guard !loaded else { return }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < 12 { return }
        if let fetch {
            await fetch.value
            return
        }

        let task = Task { @MainActor in
            do {
                async let likes = api.library(.favorites)
                async let dislikes = try? api.dislikes()
                let (items, negative) = try await (likes, dislikes)
                guard !Task.isCancelled, scope == key, api.metadataCacheScope == key else { return }
                favoriteURLs = Dictionary(items.map { (Self.videoKey($0.url), $0.url) },
                                          uniquingKeysWith: { first, _ in first })
                dislikedURLs = Dictionary((negative ?? []).map { (Self.videoKey($0.videoUrl), $0.videoUrl) },
                                          uniquingKeysWith: { first, _ in first })
                dislikedKeys = Set(dislikedURLs.keys)
                supportsDislikes = negative != nil && !api.isGuestSession
                var snapshot = Set(items.map { Self.videoKey($0.url) })
                for (videoKey, present) in pendingMutations {
                    if present { snapshot.insert(videoKey) }
                    else { snapshot.remove(videoKey) }
                }
                videoKeys = snapshot
                loaded = true
                TVVideoCardStatusCenter.changedAll(scope: key)
                lastFailure = nil
                pendingMutations.removeAll()
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled && scope == key {
                    lastFailure = Date()
                }
            }
        }
        fetch = task
        await task.value
        if scope == key {
            fetch = nil
            if loaded { pendingMutations.removeAll() }
        }
    }

    func mark(_ url: String, present: Bool, api: TypeTypeAPI) {
        guard api.metadataCacheScope == scope else { return }
        let key = Self.videoKey(url)
        if !loaded || fetch != nil {
            pendingMutations[key] = present
        }
        if present {
            videoKeys.insert(key)
            favoriteURLs[key] = url
        } else {
            videoKeys.remove(key)
            favoriteURLs.removeValue(forKey: key)
        }
        TVVideoCardStatusCenter.changed(videoURL: url, scope: scope)
    }

    func invalidate() {
        TVVideoCardStatusCenter.changedAll(scope: scope)
        fetch?.cancel()
        fetch = nil
        scope = ""
        videoKeys = []
        dislikedKeys = []
        favoriteURLs = [:]
        dislikedURLs = [:]
        supportsDislikes = false
        changing.removeAll()
        loaded = false
        lastFailure = nil
        pendingMutations.removeAll()
    }
}
