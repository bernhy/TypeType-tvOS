import SwiftUI

/// The authenticated TypeType TV command stream: media sending and explicit
/// playback transport only, never navigation keys or a second Siri Remote.
struct TVRemoteVideo: Codable, Equatable {
    let url: String
    let title: String
    let channel: String
    let thumbnail: String
    var durationSeconds: Int? = nil

    init(video: VideoItem) {
        url = video.url
        title = video.title
        channel = video.uploaderName ?? ""
        thumbnail = video.thumbnailUrl.flatMap { $0.count <= 512 ? $0 : nil } ?? ""
        durationSeconds = video.duration
    }

    init(url: String, title: String, channel: String, thumbnail: String, durationSeconds: Int? = nil) {
        self.url = url
        self.title = title
        self.channel = channel
        self.thumbnail = thumbnail
        self.durationSeconds = durationSeconds
    }
}

struct TVRemoteCommand: Decodable {
    let kind: String
    let url: String?
    let video: TVRemoteVideo?
    let positionMs: Int64?
    var skipMs: Int64? = nil

    /// The official web player sends an optional absolute VOD position
    /// with open. It is not a seek command for the currently playing video.
    var openPositionMs: Int64? {
        guard kind == "open", let positionMs,
              (0...7_776_000_000).contains(positionMs) else { return nil }
        return positionMs
    }

    var transport: TVRemoteTransportAction? {
        switch kind {
        case "play": return .play
        case "pause": return .pause
        case "seek":
            guard let positionMs, positionMs >= 0 else { return nil }
            return .seek(positionMs)
        case "skip":
            guard let skipMs, (-600_000...600_000).contains(skipMs) else { return nil }
            return .skip(skipMs)
        default: return nil
        }
    }

    func playlist(origin: URL) -> TVRemotePlaylistRequest? {
        guard kind == "open", let url else { return nil }
        return TVRemotePlaylistRequest.resolve(url, origin: origin)
    }

    func playableVideo(origin: URL) -> VideoItem? {
        guard ["open", "queue", "queue_next"].contains(kind),
              let raw = kind == "open" ? url : video?.url,
              raw.count <= 512,
              let target = TVSearchLink.resolve(raw, origin: origin),
              case .video(let canonical) = target
        else { return nil }
        // Do not load arbitrary image URLs sent by another client. The
        // normal server proxy and provider thumbnail fallback supply images.
        let duration = video?.durationSeconds
        return TVSearchLink.seedVideo(canonical, title: video?.title,
            channel: video?.channel, duration: duration.flatMap {
                (1...7_776_000).contains($0) ? $0 : nil
            })
    }
}

enum TVRemoteTransportAction: Equatable {
    case play, pause, seek(Int64), skip(Int64)

    /// Resolve relative commands against the player's actual (or queued)
    /// playhead, not the sender's potentially stale published position.
    func seekTarget(positionMs: Int64, pendingMs: Int64?, durationMs: Int64) -> Int64? {
        guard durationMs > 0 else { return nil }
        switch self {
        case .seek(let milliseconds):
            return SabrSeekTargetPolicy.target(
                anchorMs: 0, offsetMs: milliseconds, durationMs: durationMs)
        case .skip(let milliseconds):
            let anchor = max(0, pendingMs ?? positionMs)
            let target = SabrSeekTargetPolicy.target(
                anchorMs: anchor, offsetMs: milliseconds, durationMs: durationMs)
            // Do not move in the opposite direction at either boundary.
            guard (milliseconds > 0 && target > anchor) ||
                  (milliseconds < 0 && target < anchor) else { return nil }
            return target
        case .play, .pause: return nil
        }
    }
}

struct TVRemotePlaybackSnapshot {
    let video: TVRemoteVideo
    let positionMs: Int64
    let durationMs: Int64
    let playing: Bool

    init(video: VideoItem, title: String? = nil, positionMs: Int64,
         durationMs: Int64, playing: Bool) {
        let duration = durationMs > 0 ? durationMs :
            Int64(max(0, min(video.duration ?? 0, Int.max / 1_000))) * 1_000
        self.video = TVRemoteVideo(url: video.url, title: title ?? video.title,
            channel: video.uploaderName ?? "",
            thumbnail: video.thumbnailUrl.flatMap { $0.count <= 512 ? $0 : nil } ?? "",
            durationSeconds: duration > 0 ? Int(clamping: duration / 1_000) : nil)
        self.positionMs = max(0, positionMs)
        self.durationMs = duration
        self.playing = playing
    }
}

/// One active media owner, independently of account history/presence.
/// The controller is captured weakly; a stale stop cannot detach its successor.
@MainActor
final class TVRemotePlaybackRouter {
    private struct Target {
        let owner: UUID
        let api: TypeTypeAPI
        let command: @MainActor (TVRemoteTransportAction) -> Void
        let snapshot: @MainActor () -> TVRemotePlaybackSnapshot?
    }
    private var target: Target?

    func attach(owner: UUID, api: TypeTypeAPI,
                command: @escaping @MainActor (TVRemoteTransportAction) -> Void,
                snapshot: @escaping @MainActor () -> TVRemotePlaybackSnapshot?) {
        target = Target(owner: owner, api: api.boundToCurrentAccount(),
                        command: command, snapshot: snapshot)
    }

    @discardableResult
    func detach(owner: UUID) -> Bool {
        guard target?.owner == owner else { return false }
        target = nil
        return true
    }

    func owns(_ owner: UUID) -> Bool { target?.owner == owner }

    private func matching(_ api: TypeTypeAPI) -> Target? {
        guard let target, target.api.isCurrentAccount, api.isCurrentAccount,
              !api.isGuestSession,
              target.api.accountIdentityScope == api.accountIdentityScope else { return nil }
        return target
    }

    func snapshot(api: TypeTypeAPI) -> TVRemotePlaybackSnapshot? {
        matching(api)?.snapshot()
    }

    func dispatch(_ action: TVRemoteTransportAction, api: TypeTypeAPI) {
        guard let target = matching(api), target.snapshot() != nil else { return }
        target.command(action)
    }
}

/// Only known provider playlists and the authenticated instance's own UUID
/// playlists are accepted. Never request arbitrary sender-controlled hosts.
struct TVRemotePlaylistRequest: Equatable {
    enum Source: Equatable { case managed(String), publicURL(String) }
    let source: Source
    let selectedURL: String?

    static func resolve(_ raw: String, origin: URL) -> Self? {
        guard raw.count <= 512, let parts = URLComponents(string: raw),
              let host = parts.host?.lowercased(), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), parts.user == nil,
              parts.password == nil else { return nil }
        let server = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        let own = host == server?.host?.lowercased() && scheme == server?.scheme?.lowercased() &&
            parts.port == server?.port
        let path = parts.path.split(separator: "/").map(String.init)
        let target = TVSearchLink.resolve(raw, origin: origin)
        let selected: String?
        if let target, case .video(let value) = target { selected = value } else { selected = nil }

        if own, path.count == 2, path[0] == "playlists", UUID(uuidString: path[1]) != nil {
            return Self(source: .managed(path[1]), selectedURL: nil)
        }
        let youtube = ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "www.youtu.be"].contains(host)
        let supportsList = own && path.count == 1 && ["watch", "playlist"].contains(path[0]) ||
            youtube && (selected != nil || path == ["playlist"])
        if supportsList, let list = parts.queryItems?.first(where: { $0.name == "list" })?.value {
            // A watch URL must identify a supported video, not just a list.
            if path == ["watch"], selected == nil { return nil }
            if own, UUID(uuidString: list) != nil {
                return Self(source: .managed(list), selectedURL: selected)
            }
            if list.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil,
               UUID(uuidString: list) == nil {
                return Self(source: .publicURL("https://www.youtube.com/playlist?list=" + list),
                            selectedURL: selected)
            }
            if own, let provider = URLComponents(string: list)?.host?.lowercased(),
               provider != host,
               let resolved = TVSearchLink.resolve(list, origin: origin),
               case .playlist(let canonical) = resolved {
                return Self(source: .publicURL(canonical), selectedURL: selected)
            }
        }
        if let target, case .playlist(let url) = target {
            return Self(source: .publicURL(url), selectedURL: nil)
        }
        return nil
    }
}

enum TVRemotePlaylistError: LocalizedError {
    case empty, selectedMissing, incomplete

    var errorDescription: String? {
        switch self {
        case .empty: return TVL10n.value("remote.playlistEmpty")
        case .selectedMissing: return TVL10n.value("remote.playlistSelectionMissing")
        case .incomplete: return TVL10n.value("remote.playlistIncomplete")
        }
    }
}

struct TVRemotePlaylistSelection {
    let videos: [VideoItem]
    let startIndex: Int

    init(videos: [VideoItem], selectedURL: String?) throws {
        guard !videos.isEmpty else { throw TVRemotePlaylistError.empty }
        if let selectedURL {
            guard let index = videos.firstIndex(where: { TVVideoIdentity.equivalent($0.url, selectedURL) }) else {
                throw TVRemotePlaylistError.selectedMissing
            }
            startIndex = index
        } else { startIndex = 0 }
        self.videos = videos
    }
}

extension TVRemotePlaylistRequest {
    // Limit only malformed/unbounded upstream pagination. Never silently
    // truncate a valid playlist to the temporary queue's 200-item limit.
    static let maximumItems = 10_000
    static let maximumPages = 200

    @MainActor
    static func collectPublic(fetch: (String?) async throws -> TVPublicPlaylistPage) async throws -> [VideoItem] {
        var result: [VideoItem] = []
        var cursor: String?
        var visited = Set<String>()
        for _ in 0..<maximumPages {
            let page = try await fetch(cursor)
            try Task.checkCancellation()
            result.append(contentsOf: page.videos)
            guard result.count <= maximumItems else { throw TVRemotePlaylistError.incomplete }
            guard let next = page.nextpage, !next.isEmpty else { return result }
            guard visited.insert(next).inserted else { throw TVRemotePlaylistError.incomplete }
            cursor = next
        }
        throw TVRemotePlaylistError.incomplete
    }

    @MainActor
    func load(api: TypeTypeAPI) async throws -> TVRemotePlaylistSelection {
        let scoped = api.boundToCurrentAccount()
        guard scoped.isCurrentAccount, !scoped.isGuestSession else { throw CancellationError() }
        let items: [VideoItem]
        switch source {
        case .managed(let id):
            items = try await scoped.playlist(id).items
        case .publicURL(let url):
            items = try await Self.collectPublic { cursor in
                try await scoped.publicPlaylist(url, nextpage: cursor)
            }
        }
        try Task.checkCancellation()
        guard scoped.isCurrentAccount else { throw CancellationError() }
        guard items.count <= Self.maximumItems else { throw TVRemotePlaylistError.incomplete }
        // The global filters also apply to a remotely opened playlist.
        return try TVRemotePlaylistSelection(
            videos: TVContentPreferences.shared.displayed(items), selectedURL: selectedURL
        )
    }
}

struct TVRemoteQueueInsertion {
    let video: VideoItem
    let kind: String
}

/// A new open supersedes an older in-flight playlist request. Queue commands
/// received meanwhile are applied only to the successfully loaded playlist.
@MainActor
final class TVRemotePlaylistLoader {
    private var task: Task<Void, Never>?
    private var requestID: UUID?
    private var insertions: [TVRemoteQueueInsertion] = []

    func cancel() {
        requestID = nil
        task?.cancel()
        task = nil
        insertions.removeAll()
    }

    func deferInsertion(video: VideoItem, kind: String) -> Bool {
        guard requestID != nil else { return false }
        if insertions.count < 200 {
            insertions.append(TVRemoteQueueInsertion(video: video, kind: kind))
        }
        return true
    }

    func open(_ request: TVRemotePlaylistRequest, api: TypeTypeAPI,
              completion: @escaping @MainActor (Result<TVRemotePlaylistSelection, Error>, [TVRemoteQueueInsertion]) -> Void) {
        cancel()
        let id = UUID()
        requestID = id
        let scoped = api.boundToCurrentAccount()
        task = Task { @MainActor [weak self] in
            let result: Result<TVRemotePlaylistSelection, Error>
            do { result = .success(try await request.load(api: scoped)) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled, self.requestID == id else { return }
            let pending = self.insertions
            self.requestID = nil
            self.task = nil
            self.insertions.removeAll()
            guard scoped.isCurrentAccount else { return }
            completion(result, pending)
        }
    }
}

struct TVRemoteState: Encodable, Equatable {
    let deviceId: String
    let name: String
    let screen: String
    let video: TVRemoteVideo?
    let positionMs: Int64
    let durationMs: Int64
    let playing: Bool
}

@MainActor
final class TVRemoteReceiver {
    static let shared = TVRemoteReceiver()
    private let identity = TVPlaybackPresenceIdentity.current
    private let playbackRouter = TVRemotePlaybackRouter()
    private var connection: UUID?
    private var connectedAPI: TypeTypeAPI?
    private var state: TVRemoteState?
    private var lastSent: TVRemoteState?
    private var pending: Task<Void, Never>?
    private var publication = UUID()

    /// One SSE connection per active foreground account. No periodic polling
    /// of devices or repeated full-screen navigation/focus updates.
    func listen(api: TypeTypeAPI, onCommand: @escaping @MainActor (TVRemoteCommand) -> Void) async {
        let scoped = api.boundToCurrentAccount()
        guard !scoped.isGuestSession, scoped.isCurrentAccount else { return }
        let owner = UUID()
        pending?.cancel()
        pending = nil
        connectedAPI = nil
        publication = UUID()
        connection = owner
        state = nil
        lastSent = nil
        defer {
            if connection == owner {
                connection = nil
                connectedAPI = nil
                publication = UUID()
                pending?.cancel()
                pending = nil
                state = nil
                lastSent = nil
            }
        }
        var delay = 2
        while !Task.isCancelled, scoped.isCurrentAccount, connection == owner {
            do {
                try await scoped.remoteCommandStream(deviceID: identity.deviceId, name: identity.deviceName) { command in
                    guard !Task.isCancelled, scoped.isCurrentAccount, self.connection == owner else { return }
                    if let command { onCommand(command) }
                    else {
                        delay = 2
                        self.connectedAPI = scoped
                        self.lastSent = nil
                        self.publishCurrentPlayback(api: scoped)
                    }
                }
            } catch is CancellationError { return }
            catch { /* a server restart, expired token or sleeping TV is normal */ }
            guard !Task.isCancelled, scoped.isCurrentAccount, connection == owner else { return }
            connectedAPI = nil
            publication = UUID()
            pending?.cancel()
            pending = nil
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            delay = min(60, delay * 2)
        }
    }

    func attachPlayback(owner: UUID, api: TypeTypeAPI,
                        command: @escaping @MainActor (TVRemoteTransportAction) -> Void,
                        snapshot: @escaping @MainActor () -> TVRemotePlaybackSnapshot?) {
        playbackRouter.attach(owner: owner, api: api, command: command, snapshot: snapshot)
        refreshPlayback(owner: owner)
    }

    func detachPlayback(owner: UUID) {
        guard playbackRouter.detach(owner: owner), let api = connectedAPI else { return }
        publishCurrentPlayback(api: api)
    }

    func refreshPlayback(owner: UUID) {
        guard playbackRouter.owns(owner), let api = connectedAPI else { return }
        publishCurrentPlayback(api: api)
    }

    func handleTransport(_ action: TVRemoteTransportAction, api: TypeTypeAPI) {
        guard let connectedAPI, connectedAPI.isCurrentAccount,
              connectedAPI.accountIdentityScope == api.accountIdentityScope else { return }
        playbackRouter.dispatch(action, api: connectedAPI)
        publishCurrentPlayback(api: connectedAPI)
    }

    private func publishCurrentPlayback(api: TypeTypeAPI) {
        guard api.isCurrentAccount else { return }
        guard let snapshot = playbackRouter.snapshot(api: api) else {
            publish(idleState())
            return
        }
        publish(TVRemoteState(deviceId: identity.deviceId, name: identity.deviceName,
            screen: "player", video: snapshot.video, positionMs: snapshot.positionMs,
            durationMs: snapshot.durationMs, playing: snapshot.playing))
    }

    private func idleState() -> TVRemoteState {
        TVRemoteState(deviceId: identity.deviceId, name: identity.deviceName,
            screen: "home", video: nil, positionMs: 0, durationMs: 0, playing: false)
    }

    private func publish(_ value: TVRemoteState) {
        state = value
        guard let api = connectedAPI, let owner = connection else { return }
        // Network writes are separate from playback and ordered. Only the
        // latest state survives slow publication (one pending task).
        if pending != nil || lastSent == value { return }
        let attempt = UUID()
        publication = attempt
        pending = Task { @MainActor in
            defer { if self.connection == owner, self.publication == attempt { self.pending = nil } }
            var last: TVRemoteState?
            while !Task.isCancelled, self.connection == owner, self.publication == attempt, api.isCurrentAccount,
                  let latest = self.state {
                if latest == last { return }
                last = latest
                do {
                    try await api.setRemoteTVState(latest)
                    guard self.connection == owner, self.publication == attempt else { return }
                    self.lastSent = latest
                } catch {
                    // The next actual playback update or reconnect retries.
                    return
                }
            }
        }
    }
}

/// A phone-origin queue is independent of the account's saved playlists.
/// Queue updates preserve the currently mounted native player.
@MainActor
final class TVRemoteQueueSession: ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var videos: [VideoItem]
    @Published private(set) var revision = UUID()
    private(set) var startIndex = 0
    private(set) var initialPositionMs: Int64?
    private var currentIndex = 0
    private var finished = false
    private var insertionLimit = 200

    init(video: VideoItem, positionMs: Int64? = nil) {
        videos = [video]
        initialPositionMs = positionMs
    }

    init(selection: TVRemotePlaylistSelection, positionMs: Int64? = nil) {
        videos = selection.videos
        initialPositionMs = positionMs
        startIndex = selection.startIndex
        currentIndex = selection.startIndex
        insertionLimit = max(200, videos.count + 200)
    }

    func replace(with selection: TVRemotePlaylistSelection, positionMs: Int64? = nil) {
        videos = selection.videos
        initialPositionMs = positionMs
        startIndex = selection.startIndex
        currentIndex = selection.startIndex
        insertionLimit = max(200, videos.count + 200)
        finished = false
        revision = UUID()
    }

    func accept(_ video: VideoItem, kind: String, positionMs: Int64? = nil) {
        if kind == "open" {
            videos = [video]
            initialPositionMs = positionMs
            startIndex = 0
            currentIndex = 0
            insertionLimit = 200
            finished = false
            revision = UUID()
        } else if videos.count < insertionLimit {
            if finished {
                initialPositionMs = nil
                startIndex = videos.count
                currentIndex = startIndex
                videos.append(video)
                finished = false
                revision = UUID()
            } else if kind == "queue_next" {
                videos.insert(video, at: min(videos.count, currentIndex + 1))
            } else {
                videos.append(video)
            }
        }
    }

    func update(index: Int, finished: Bool) {
        currentIndex = index
        self.finished = finished
    }
}

struct TVRemoteQueueView: View {
    let api: TypeTypeAPI
    @ObservedObject var queue: TVRemoteQueueSession

    var body: some View {
        let revision = queue.revision
        TVPlaylistPlaybackView(api: api, videos: queue.videos, startIndex: queue.startIndex,
            initialPositionMs: queue.initialPositionMs, followsQueueUpdates: true,
            onQueueState: { index, finished in
                guard queue.revision == revision else { return }
                queue.update(index: index, finished: finished)
            }, channelNeedsNavigationStack: true)
            .id(revision)
    }
}
