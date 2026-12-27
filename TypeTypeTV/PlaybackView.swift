import SwiftUI
import AVKit
import UIKit

/// A resolved, provider-supplied channel destination. Replace playback in
/// the existing navigation destination instead of presenting a player behind it.
struct TVPlayerChannelRoute: Equatable {
    let url: String
    let name: String

    static func resolved(video: VideoItem, stream: StreamInfo?) -> Self? {
        guard let url = TVVideoMetadata.channelURL(for: video, stream: stream) else { return nil }
        let name = [video.uploaderName, stream?.uploaderName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        return Self(url: url, name: name)
    }
}

struct PlaybackView: View {
    let api: TypeTypeAPI
    let video: VideoItem
    var playlist: TVPlaylistPlayerContext? = nil
    var initialPositionMs: Int64? = nil
    var onOpenChannel: ((TVPlayerChannelRoute) -> Void)? = nil
    var onPlaybackEvent: ((TVPlaybackEvent) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var openedChannel: TVPlayerChannelRoute?
    @State private var hlsURL: URL?
    @State private var liveBootstrap: SabrBootstrap?
    @State private var hlsMetadata: StreamInfo?
    @State private var errorMessage: String?
    @State private var blockedProblem: TVStreamProblem?

    var body: some View {
        if let openedChannel {
            TVSubscriptionsView(api: api, directChannelURL: openedChannel.url,
                                directChannelName: openedChannel.name)
        } else {
            playbackContent
        }
    }

    private func openChannel(_ channel: TVPlayerChannelRoute) {
        if let onOpenChannel { onOpenChannel(channel) }
        else { openedChannel = channel }
    }

    private var playbackContent: some View {
        Group {
            if VideoAddress.youtubeID(video.url) != nil && !TVYouTubeStreamRouting.isLiveHLS(video) {
                SabrPlayerView(api: api, video: video, playlist: playlist,
                               onPlaybackEvent: onPlaybackEvent,
                               initialPositionMs: initialPositionMs, onOpenChannel: openChannel)
            } else if let liveBootstrap {
                SabrPlayerView(api: api, video: video, playlist: playlist,
                               onPlaybackEvent: onPlaybackEvent, initialBootstrap: liveBootstrap,
                               onOpenChannel: openChannel)
            } else if let hlsURL {
                TVHLSPlaybackView(api: api,
                                  video: TVPlaybackMetadata(video: video).merging(stream: hlsMetadata).video,
                                  url: hlsURL,
                                  streamMetadata: hlsMetadata, playlist: playlist,
                                  initialPositionMs: initialPositionMs, onPlaybackEvent: onPlaybackEvent)
                    .ignoresSafeArea()
            } else if let errorMessage {
                SabrPlaybackErrorDialog(
                    unavailable: blockedProblem?.isPermanentlyUnavailable == true,
                    failure: errorMessage,
                    youtubeURL: blockedProblem?.youtubeWatchURL(for: video.url),
                    connectionURL: blockedProblem?.permitsYoutubeConnection == true
                        ? api.origin.appendingPathComponent("youtube-session") : nil,
                    onRetry: { Task { await prepare() } },
                    onBack: { dismiss() }
                )
            } else {
                ProgressView("player.preparing")
            }
        }
        .onAppear { TVPlaybackVisibility.shared.enter() }
        .onDisappear { TVPlaybackVisibility.shared.leave() }
        .onExitCommand { dismiss() }
        .task {
            if VideoAddress.youtubeID(video.url) == nil || TVYouTubeStreamRouting.isLiveHLS(video) {
                await prepare()
            }
        }
    }

    @MainActor
    private func prepare() async {
        errorMessage = nil
        blockedProblem = nil
        liveBootstrap = nil
        #if DEBUG
        // Exercise the real direct-play navigation and Back path without
        // network retries in the channel focus UI regression.
        if api.origin.host == "preview.invalid" {
            errorMessage = "Preview playback"
            return
        }
        #endif
        // Explicit playback only. Use the same hardware/codec eligibility
        // as VOD. Upstream exposes live SABR only for suitable broadcasts;
        // low-resolution or unsupported broadcasts keep native HLS.
        if VideoAddress.youtubeID(video.url) != nil,
           TVLiveStreamDisplayPolicy.isLiveHLSCandidateForExperiment(video) {
            do {
                let bootstrap = try await SabrService(api: api, live: true, bindAccount: true).bootstrap(videoURL: video.url)
                try Task.checkCancellation()
                let maximum = SabrPlaybackPreferences.resolutionLimit(
                    SabrPlaybackPreferences.currentResolution, displayHeight: TVHardwareDiagnostics.maximumDisplayHeight)
                let mode = SabrDecoderMode.current
                let options = HardwareCodec.candidates(from: bootstrap,
                    maxHeight: maximum, allowSoftware: mode.allowSystemSoftware,
                    allowIntegratedVP9: mode.allowIntegratedVP9)
                #if DEBUG
                NSLog("TypeType LIVE probe isLive=%d advertised=%d playable=%d",
                      bootstrap.isLive == true ? 1 : 0, bootstrap.videoOnlyStreams?.count ?? 0, options.count)
                #endif
                if bootstrap.isLive == true, !options.isEmpty {
                    liveBootstrap = bootstrap
                    return
                }
            } catch is CancellationError { return }
            catch {
                #if DEBUG
                NSLog("TypeType LIVE SABR probe failed kind=%@", String(describing: type(of: error)))
                #endif
            }
        }
        let policy = TVStreamRecoveryPolicy()
        let started = Date()
        for attempt in 1...policy.maxAttempts {
            do {
                try Task.checkCancellation()
                let stream = try await api.stream(for: video)
                guard let url = api.hlsPlaybackURL(stream.hlsUrl) else {
                    throw TypeTypeError.unavailableFormat
                }
                guard !Task.isCancelled else { return }
                #if DEBUG
                NSLog("TypeType HLS manifest selected live=%d apiPath=%d",
                      TVLiveStreamDisplayPolicy.isOngoing(video) ? 1 : 0,
                      url.path == "/api/streams/hls-manifest" ? 1 : 0)
                #endif
                hlsMetadata = stream
                hlsURL = url
                return
            } catch is CancellationError {
                return
            } catch TypeTypeError.videoUnavailable {
                errorMessage = TVL10n.value("player.videoUnavailable")
                onPlaybackEvent?(.unavailable)
                return
            } catch TypeTypeError.blocked(_, let message, let problem) {
                guard !Task.isCancelled else { return }
                blockedProblem = problem
                errorMessage = message
                if problem.isPermanentlyUnavailable { onPlaybackEvent?(.unavailable) }
                return
            } catch {
                guard let delay = policy.delayNanoseconds(
                    error: error, attempt: attempt,
                    elapsedSeconds: Date().timeIntervalSince(started)
                ) else {
                    errorMessage = error.localizedDescription
                    return
                }
                do { try await Task.sleep(nanoseconds: delay) }
                catch { return }
            }
        }
    }
}

/// The system AVPlayerViewController owns focus, Siri Remote play/pause,
/// transport controls and system-provided audio/subtitle track selection.
/// Playback state and account progress are managed by TVHLSPlaybackController.
struct SystemVideoPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    var playlist: TVPlaylistPlayerContext? = nil
    var onBrowseQueue: (() -> Void)? = nil

    final class Coordinator {
        var playlist: TVPlaylistPlayerContext?
        var menuKey: String?
        var onBrowseQueue: (() -> Void)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    // AVKit owns visibility and focus for the remaining native HLS route.
    // Avoid rebuilding its menu during periodic playback state updates.
    private func updatePlaylistMenu(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.playlist = playlist
        coordinator.onBrowseQueue = onBrowseQueue
        let key = playlist.map { "\($0.index)|\($0.count)|\($0.onPrevious != nil)|\($0.onNext != nil)" }
        guard key != coordinator.menuKey else { return }
        coordinator.menuKey = key
        guard let playlist else {
            controller.transportBarCustomMenuItems = []
            return
        }
        var actions: [UIMenuElement] = []
        if playlist.onPrevious != nil {
            actions.append(UIAction(title: TVL10n.value("playlist.previous"),
                image: UIImage(systemName: "backward.end.fill")) { [weak coordinator] _ in
                    coordinator?.playlist?.onPrevious?()
                })
        }
        if playlist.onNext != nil {
            actions.append(UIAction(title: TVL10n.value("playlist.next"),
                image: UIImage(systemName: "forward.end.fill")) { [weak coordinator] _ in
                    coordinator?.playlist?.onNext?()
                })
        }
        if playlist.canBrowseQueue && onBrowseQueue != nil {
            actions.append(UIAction(title: TVL10n.value("player.currentQueue"),
                image: UIImage(systemName: "list.bullet")) { [weak coordinator] _ in
                    coordinator?.onBrowseQueue?()
                })
        }
        controller.transportBarCustomMenuItems = [
            UIMenu(title: playlist.progressLabel, image: UIImage(systemName: "list.bullet"),
                   children: actions)
        ]
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        updatePlaylistMenu(controller, coordinator: context.coordinator)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        updatePlaylistMenu(controller, coordinator: context.coordinator)
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController,
                                         coordinator: Coordinator) {
        controller.player = nil
    }
}

private extension TVLiveStreamDisplayPolicy {
    static func isLiveHLSCandidateForExperiment(_ video: VideoItem) -> Bool {
        isOngoing(video) && !isUpcoming(video)
    }
}
