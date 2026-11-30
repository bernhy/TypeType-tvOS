import Foundation

/// Experimental startup optimization. Off is the explicit default:
/// normal SABR playback and all seek/recovery paths stay unchanged.
enum TVSabrStartupExperiment {
    static let settingsKey = "typetype.sabrEarlyBootstrap"

    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: settingsKey)
    }

    static func allows(_ video: VideoItem, enabled: Bool) -> Bool {
        enabled && VideoAddress.youtubeID(video.url) != nil &&
            !TVYouTubeStreamRouting.isLiveHLS(video)
    }
}

/// A single one-shot request, initiated only when playback is confirmed.
/// It carries no player session and downloads no media fragments. The existing
/// SabrPlayerController consumes its result and still owns session creation,
/// format selection, progress/privacy policy and all renderer state.
@MainActor
final class TVSabrBootstrapHandoff {
    /// Completion time belongs to the fetch, not to the later consumer:
    /// settings/resume may finish long after the HTTP response did.
    struct TimedBootstrap {
        let response: SabrBootstrap
        let completedUptime: TimeInterval
    }

    struct Prepared {
        let service: SabrService
        let task: Task<TimedBootstrap, Error>
        let startedUptime: TimeInterval
        fileprivate let origin: String
        fileprivate let videoURL: String
        fileprivate let credential: String?

        fileprivate func matches(api: TypeTypeAPI, video: VideoItem) -> Bool {
            origin == api.origin.absoluteString && videoURL == video.url &&
                credential == TypeTypeCredentials.shared.token(for: api.origin)
        }
    }

    static let shared = TVSabrBootstrapHandoff()
    private static let maxUnclaimedAge: TimeInterval = 30
    private var pending: Prepared?

    private static func fresh(_ preparation: Prepared) -> Bool {
        ProcessInfo.processInfo.systemUptime - preparation.startedUptime <
            maxUnclaimedAge
    }

    /// When a new Play/Pause press selects a different tile, abandon only
    /// the previous unclaimed preparation. No request on navigation/focus.
    func prepare(api: TypeTypeAPI, video: VideoItem) {
        guard TVSabrStartupExperiment.allows(
            video, enabled: TVSabrStartupExperiment.enabled
        ) else {
            pending?.task.cancel()
            pending = nil
            return
        }
        if let pending, Self.fresh(pending),
           pending.matches(api: api, video: video) { return }
        pending?.task.cancel()
        pending = Self.make(api: api, video: video)
    }

    /// Creates a preparation when playback starts through a native
    /// NavigationLink (details) and no earlier direct-play request exists.
    static func make(api: TypeTypeAPI, video: VideoItem,
                     injectedService: SabrService? = nil) -> Prepared {
        // Injection is used only by the URLProtocol wire test; production
        // always uses the same real SabrService for fetch and session setup.
        let service = injectedService ?? SabrService(api: api)
        let started = ProcessInfo.processInfo.systemUptime
        let url = video.url
        // Bind the request to the account at the same instant the one-shot
        // network task starts, not after it may have already completed.
        let credential = TypeTypeCredentials.shared.token(for: api.origin)
        let task = Task {
            let response = try await service.bootstrap(videoURL: url)
            return TimedBootstrap(
                response: response,
                completedUptime: ProcessInfo.processInfo.systemUptime
            )
        }
        return Prepared(
            service: service, task: task, startedUptime: started,
            origin: api.origin.absoluteString, videoURL: url,
            credential: credential
        )
    }

    func take(api: TypeTypeAPI, video: VideoItem) -> Prepared? {
        guard let prepared = pending else { return nil }
        pending = nil
        guard Self.fresh(prepared), prepared.matches(api: api, video: video) else {
            prepared.task.cancel()
            return nil
        }
        return prepared
    }

    func cancelUnclaimed(api: TypeTypeAPI, video: VideoItem) {
        guard let prepared = pending,
              prepared.origin == api.origin.absoluteString,
              prepared.videoURL == video.url else { return }
        // Even if the account switched while navigating, a pending
        // request to this video should be cancelled when leaving it.
        pending = nil
        prepared.task.cancel()
    }
}
