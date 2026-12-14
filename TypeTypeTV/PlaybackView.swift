import SwiftUI
import AVKit

struct PlaybackView: View {
    let api: TypeTypeAPI
    let video: VideoItem
    var onPlaybackEvent: ((TVPlaybackEvent) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var hlsURL: URL?
    @State private var hlsMetadata: StreamInfo?
    @State private var errorMessage: String?
    @State private var blockedProblem: TVStreamProblem?

    var body: some View {
        Group {
            if VideoAddress.youtubeID(video.url) != nil && !TVYouTubeStreamRouting.isLiveHLS(video) {
                SabrPlayerView(api: api, video: video, onPlaybackEvent: onPlaybackEvent)
            } else if let hlsURL {
                TVHLSPlaybackView(api: api, video: video, url: hlsURL,
                                  streamMetadata: hlsMetadata,
                                  onPlaybackEvent: onPlaybackEvent)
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
                NSLog("TypeType HLS manifest selected live=%d apiPath=%d",
                      TVLiveStreamDisplayPolicy.isOngoing(video) ? 1 : 0,
                      url.path == "/api/streams/hls-manifest" ? 1 : 0)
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

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController,
                                         coordinator: ()) {
        controller.player = nil
    }
}
