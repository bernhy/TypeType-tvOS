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
    private var favoriteURLs: [String: String] = [:]
    private var dislikedURLs: [String: String] = [:]
    private var changing = Set<String>()

    func hasSnapshot(api: TypeTypeAPI) -> Bool {
        favoritesLoaded && dislikesLoaded && scope == api.metadataCacheScope
    }

    func dislikes(_ url: String, scope: String? = nil) -> Bool {
        guard scope == nil || self.scope == scope else { return false }
        return dislikedKeys.contains(Self.videoKey(url))
    }

    /// Keep the exact stored URL so a Go server can remove the opposite
    /// reaction atomically, even when cards use different YouTube aliases.
    func setReaction(video: VideoItem, dislike: Bool, enabled: Bool, api: TypeTypeAPI) async throws {
        let requestScope = api.metadataCacheScope
        let expected = generation
        let scoped = api.boundToCurrentAccount()
        let key = Self.videoKey(video.url)
        guard !api.isGuestSession, hasSnapshot(api: api) else { throw TypeTypeError.unexpectedResponse }
        guard changing.insert(key).inserted else { throw CancellationError() }
        defer { if generation == expected { changing.remove(key) } }
        let storedURL = (dislike ? (dislikedURLs[key] ?? favoriteURLs[key]) :
                            (favoriteURLs[key] ?? dislikedURLs[key])) ?? video.url
        if dislike {
            try await scoped.setDislike(videoURL: storedURL, enabled: enabled)
        } else {
            try await scoped.setFavorite(videoURL: storedURL, enabled: enabled)
        }
        guard generation == expected, scope == requestScope,
              api.metadataCacheScope == requestScope else {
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
    private var favoritesLoaded = false
    private var dislikesLoaded = false
    private var fetch: Task<Void, Never>?
    private var generation = 0
    private var lastFailure: Date?
    // Changes during the initial GET must override its potentially older data.
    private var pendingMutations: [String: (url: String, present: Bool)] = [:]

    private init() {}

    static func videoKey(_ url: String) -> String {
        TVPlaylistMembership.videoKey(url)
    }

    func contains(_ videoURL: String, scope: String? = nil) -> Bool {
        guard scope == nil || self.scope == scope else { return false }
        return videoKeys.contains(Self.videoKey(videoURL))
    }

    func ensureLoaded(api: TypeTypeAPI) async {
        let key = api.metadataCacheScope
        if key != scope {
            invalidate()
            scope = key
        }
        guard !favoritesLoaded || !dislikesLoaded else { return }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < 12 { return }
        if let fetch {
            await fetch.value
            return
        }

        let expected = generation
        let needsFavorites = !favoritesLoaded
        let needsDislikes = !dislikesLoaded
        let scoped = api.boundToCurrentAccount()
        let task = Task { @MainActor in
            async let likes = Self.loadFavorites(api: scoped, needed: needsFavorites)
            async let dislikes = Self.loadDislikes(api: scoped, needed: needsDislikes)
            let (items, negative) = await (likes, dislikes)
            guard !Task.isCancelled, scope == key, generation == expected,
                  api.metadataCacheScope == key else { return }
            if let items {
                favoriteURLs = Dictionary(items.map { (Self.videoKey($0), $0) },
                                          uniquingKeysWith: { first, _ in first })
                for (videoKey, mutation) in pendingMutations {
                    if mutation.present { favoriteURLs[videoKey] = mutation.url }
                    else { favoriteURLs.removeValue(forKey: videoKey) }
                }
                videoKeys = Set(favoriteURLs.keys)
                favoritesLoaded = true
                pendingMutations.removeAll()
            }
            if let negative {
                dislikedURLs = Dictionary(negative.map { (Self.videoKey($0.videoUrl), $0.videoUrl) },
                                          uniquingKeysWith: { first, _ in first })
                dislikedKeys = Set(dislikedURLs.keys)
                dislikesLoaded = true
            }
            if items != nil || negative != nil {
                TVVideoCardStatusCenter.changedAll(scope: key)
            }
            lastFailure = favoritesLoaded && dislikesLoaded ? nil : Date()
        }
        fetch = task
        await task.value
        if scope == key, generation == expected {
            fetch = nil
            if favoritesLoaded { pendingMutations.removeAll() }
        }
    }

    private static func loadFavorites(api: TypeTypeAPI, needed: Bool) async -> [String]? {
        guard needed else { return nil }
        return try? await api.favoriteMembershipURLs(timeout: 12)
    }

    private static func loadDislikes(api: TypeTypeAPI, needed: Bool) async -> [TVDislikedDTO]? {
        guard needed else { return nil }
        return try? await api.dislikes(timeout: 12)
    }

    func mark(_ url: String, present: Bool, api: TypeTypeAPI) {
        guard api.metadataCacheScope == scope else { return }
        let key = Self.videoKey(url)
        if !favoritesLoaded || fetch != nil {
            pendingMutations[key] = (url, present)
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
        generation &+= 1
        TVVideoCardStatusCenter.changedAll(scope: scope)
        fetch?.cancel()
        fetch = nil
        scope = ""
        videoKeys = []
        dislikedKeys = []
        favoriteURLs = [:]
        dislikedURLs = [:]
        changing.removeAll()
        favoritesLoaded = false
        dislikesLoaded = false
        lastFailure = nil
        pendingMutations.removeAll()
    }
}
