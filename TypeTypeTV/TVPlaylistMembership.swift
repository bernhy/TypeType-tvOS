import Foundation
import Combine

/// Process-local, account-scoped playlist membership for thumbnail badges.
/// GET /playlists only contains summaries, so each playlist's videos must be
/// read once with GET /playlists/{id}. Reuse this index for all visible cards.
/// Never persist one account's memberships in another account's device data.
@MainActor
final class TVPlaylistMembership: ObservableObject {
    static let shared = TVPlaylistMembership()

    @Published private(set) var playlistIDsByVideo: [String: Set<String>] = [:]
    @Published private(set) var playlists: [TVPlaylistDTO] = []
    // The server removes entries by their *stored* URL, not by YouTube ID.
    // Preserve that exact URL when the currently viewed video uses a different
    // but equivalent youtube.com / youtu.be representation.
    private var storedURLByVideoAndPlaylist: [String: [String: String]] = [:]
    @Published private(set) var loading = false
    @Published private(set) var error: String?

    private var loaded = false
    private var scope: String?
    private var loadTask: Task<Void, Never>?
    private var generation = 0

    static func videoKey(_ url: String) -> String {
        if let id = VideoAddress.youtubeID(url) { return "yt:" + id }
        return "url:" + url
    }

    func count(for videoURL: String, scope: String? = nil) -> Int {
        guard scope == nil || self.scope == scope else { return 0 }
        return playlistIDsByVideo[Self.videoKey(videoURL)]?.count ?? 0
    }

    func contains(_ videoURL: String, in playlistID: String) -> Bool {
        playlistIDsByVideo[Self.videoKey(videoURL)]?.contains(playlistID) == true
    }

    func storedURL(_ videoURL: String, in playlistID: String) -> String {
        storedURLByVideoAndPlaylist[Self.videoKey(videoURL)]?[playlistID] ?? videoURL
    }

    /// One shared network request chain even when many thumbnails appear at
    /// once. A failed load remains retryable; never present empty membership
    /// as confirmed if any playlist detail could not be retrieved.
    func ensureLoaded(api: TypeTypeAPI) async {
        let account = api.metadataCacheScope
        if scope != account {
            generation &+= 1
            loadTask?.cancel()
            loadTask = nil
            scope = account
            loaded = false
            playlists = []
            playlistIDsByVideo = [:]
            storedURLByVideoAndPlaylist = [:]
            error = nil
            loading = false
        }
        // A failed refresh is retryable in the picker, but must not trigger
        // a new failed HTTP request for every thumbnail entering the grid.
        if loaded || error != nil { return }
        if let loadTask {
            await loadTask.value
            return
        }
        loading = true
        let expected = generation
        let scoped = api.boundToCurrentAccount()
        let task = Task { @MainActor in
            defer {
                if self.scope == account, self.generation == expected {
                    self.loading = false
                }
            }
            do {
                let summaries = try await scoped.playlists()
                var result: [String: Set<String>] = [:]
                var storedURLs: [String: [String: String]] = [:]
                for playlist in summaries where playlist.count > 0 {
                    try Task.checkCancellation()
                    let detail = try await scoped.playlist(playlist.id)
                    for video in detail.items {
                        let key = Self.videoKey(video.url)
                        result[key, default: []].insert(playlist.id)
                        storedURLs[key, default: [:]][playlist.id] = video.url
                    }
                }
                try Task.checkCancellation()
                guard self.scope == account, self.generation == expected,
                      scoped.isCurrentAccount, api.metadataCacheScope == account else { return }
                self.playlists = summaries
                self.playlistIDsByVideo = result
                self.storedURLByVideoAndPlaylist = storedURLs
                self.loaded = true
                TVVideoCardStatusCenter.changedAll(scope: account)
                self.error = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.scope == account,
                      self.generation == expected, scoped.isCurrentAccount else { return }
                self.error = error.localizedDescription
                self.loaded = false
            }
        }
        loadTask = task
        await task.value
        if scope == account, generation == expected { loadTask = nil }
    }

    func retry(api: TypeTypeAPI) async {
        if scope == api.metadataCacheScope, let loadTask {
            await loadTask.value
            return
        }
        loaded = false
        error = nil
        await ensureLoaded(api: api)
    }

    func markAdded(videoURL: String, playlist: TVPlaylistDTO, api: TypeTypeAPI) {
        guard scope == api.metadataCacheScope else { return }
        playlistIDsByVideo[Self.videoKey(videoURL), default: []].insert(playlist.id)
        storedURLByVideoAndPlaylist[Self.videoKey(videoURL), default: [:]][playlist.id] =
            videoURL
        if !playlists.contains(where: { $0.id == playlist.id }) {
            playlists.append(playlist)
        }
        TVVideoCardStatusCenter.changed(videoURL: videoURL, scope: api.metadataCacheScope)
    }

    func markRemoved(videoURL: String, playlistID: String, api: TypeTypeAPI) {
        guard scope == api.metadataCacheScope else { return }
        playlistIDsByVideo[Self.videoKey(videoURL)]?.remove(playlistID)
        storedURLByVideoAndPlaylist[Self.videoKey(videoURL)]?.removeValue(
            forKey: playlistID
        )
        if storedURLByVideoAndPlaylist[Self.videoKey(videoURL)]?.isEmpty == true {
            storedURLByVideoAndPlaylist.removeValue(forKey: Self.videoKey(videoURL))
        }
        if playlistIDsByVideo[Self.videoKey(videoURL)]?.isEmpty == true {
            playlistIDsByVideo.removeValue(forKey: Self.videoKey(videoURL))
        }
        TVVideoCardStatusCenter.changed(videoURL: videoURL, scope: api.metadataCacheScope)
    }

    func invalidate(api: TypeTypeAPI) {
        guard scope == api.metadataCacheScope else { return }
        generation &+= 1
        TVVideoCardStatusCenter.changedAll(scope: api.metadataCacheScope)
        loaded = false
        error = nil
        loadTask?.cancel()
        loadTask = nil
        // Cancellation may exit the loader before its normal cleanup;
        // don't leave a stale loading spinner after invalidation.
        loading = false
        playlists = []
        playlistIDsByVideo = [:]
        storedURLByVideoAndPlaylist = [:]
    }
}
