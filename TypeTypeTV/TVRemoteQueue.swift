import SwiftUI

/// The authenticated TypeType TV command stream. Only explicit open/queue
/// commands are consumed here; this is not a second Siri Remote implementation.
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

struct TVRemoteState: Encodable {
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
    private var connection: UUID?
    private var connectedAPI: TypeTypeAPI?
    private var state: TVRemoteState?
    private var pending: Task<Void, Never>?
    private var publication = UUID()

    /// One SSE connection per active foreground account. No periodic polling
    /// of devices or repeated full-screen navigation/focus updates.
    func listen(api: TypeTypeAPI, onCommand: @escaping @MainActor (TVRemoteCommand) -> Void) async {
        let scoped = api.boundToCurrentAccount()
        guard !scoped.isGuestSession, scoped.isCurrentAccount else { return }
        let owner = UUID()
        connection = owner
        state = idleState()
        defer {
            if connection == owner {
                connection = nil
                connectedAPI = nil
                publication = UUID()
                pending?.cancel()
                pending = nil
                state = nil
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
                        self.publish(self.state ?? self.idleState())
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

    func playback(api: TypeTypeAPI, video: VideoItem, positionMs: Int64, paused: Bool) {
        guard let connectedAPI, connectedAPI.isCurrentAccount,
              connectedAPI.accountIdentityScope == api.accountIdentityScope else { return }
        let duration = Int64(max(0, min(video.duration ?? 0, Int.max / 1_000))) * 1_000
        publish(TVRemoteState(deviceId: identity.deviceId, name: identity.deviceName,
            screen: "player", video: TVRemoteVideo(video: video), positionMs: max(0, positionMs),
            durationMs: duration, playing: !paused))
    }

    func idle(api: TypeTypeAPI) {
        guard let connectedAPI, connectedAPI.isCurrentAccount,
              connectedAPI.accountIdentityScope == api.accountIdentityScope else { return }
        publish(idleState())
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
        if pending != nil { return }
        let attempt = UUID()
        publication = attempt
        pending = Task { @MainActor in
            defer { if self.connection == owner, self.publication == attempt { self.pending = nil } }
            var last: String?
            while !Task.isCancelled, self.connection == owner, self.publication == attempt, api.isCurrentAccount,
                  let latest = self.state {
                let key = "\(latest.screen)|\(latest.video?.url ?? "")|\(latest.positionMs)|\(latest.playing)"
                if key == last { return }
                last = key
                try? await api.setRemoteTVState(latest)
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
    private var currentIndex = 0
    private var finished = false
    init(video: VideoItem) { videos = [video] }

    func accept(_ video: VideoItem, kind: String) {
        if kind == "open" {
            videos = [video]
            startIndex = 0
            currentIndex = 0
            finished = false
            revision = UUID()
        } else if videos.count < 200 {
            if finished {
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
        TVPlaylistPlaybackView(api: api, videos: queue.videos, startIndex: queue.startIndex,
            onQueueState: { index, finished in queue.update(index: index, finished: finished) })
            .id(queue.revision)
    }
}
