import SwiftUI

/// One navigation request per remote Play/Pause press. The identity is
/// independent of a video's URL so reopening the same video after returning
/// from playback always creates a fresh navigation destination.
struct TVDirectPlaybackRequest: Identifiable, Hashable {
    let id = UUID()
    let video: VideoItem
    let playbackQueue: [VideoItem]?
    let onReturnedVideo: ((VideoItem) -> Void)?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A small environment action rather than per-thumbnail @State or observers.
/// Only an accepted remote command changes route or return-focus state.
struct TVDirectPlaybackAction {
    let perform: @MainActor (VideoItem, [VideoItem]?, (() -> Void)?, ((VideoItem) -> Void)?) -> Void

    @MainActor
    func callAsFunction(_ video: VideoItem, playbackQueue: [VideoItem]? = nil,
                        onWillPresent: (() -> Void)? = nil,
                        onReturnedVideo: ((VideoItem) -> Void)? = nil) {
        perform(video, playbackQueue, onWillPresent, onReturnedVideo)
    }

    /// The focus owner can register its exact native return preference
    /// before the accepted push, not during the return transition. Root and
    /// nested routes use the same guard and immutable navigation request.
    @MainActor
    static func navigation(_ selection: Binding<TVDirectPlaybackRequest?>) -> Self {
        navigation(selection, wrap: { $0 })
    }

    @MainActor
    static func navigation<Route>(_ selection: Binding<Route?>,
                                  wrap: @escaping (TVDirectPlaybackRequest) -> Route) -> Self {
        Self { video, queue, onWillPresent, onReturn in
            guard selection.wrappedValue == nil, !TVPlaybackVisibility.shared.isVisible,
                  TVPlaylistPopupPresenter.shared.request == nil else { return }
            onWillPresent?()
            selection.wrappedValue = wrap(TVDirectPlaybackRequest(
                video: video, playbackQueue: queue, onReturnedVideo: onReturn
            ))
        }
    }
}

private struct TVDirectPlaybackActionKey: EnvironmentKey {
    static let defaultValue = TVDirectPlaybackAction { _, _, _, _ in }
}

extension EnvironmentValues {
    var tvDirectPlayback: TVDirectPlaybackAction {
        get { self[TVDirectPlaybackActionKey.self] }
        set { self[TVDirectPlaybackActionKey.self] = newValue }
    }
}

/// A pushed screen must own its Play/Pause destination. Toggling the
/// browser's root navigation binding from a nested screen can replace
/// the intervening navigation history instead of pushing onto that screen.
struct TVScopedDirectPlayback<Owner>: ViewModifier {
    let api: TypeTypeAPI
    // Distinct route types for different screen owners avoid overlapping
    // destination registrations when a pushed channel opens channel search.
    // Every owner carries the same immutable playback request.
    private struct ScopedRoute: Hashable {
        let playback: TVDirectPlaybackRequest
    }
    @State private var request: ScopedRoute?

    func body(content: Content) -> some View {
        content
            // Match the root's item-based push. On a pop, SwiftUI retains
            // the destination value during its transition; it must not
            // replace the outgoing player with an empty conditional view.
            .navigationDestination(item: $request) { route in
                let current = route.playback
                TVDirectPlaybackDestination(api: api, video: current.video,
                                            playbackQueue: current.playbackQueue)
                    .onDisappear { current.onReturnedVideo?(current.video) }
            }
            .environment(\.tvDirectPlayback, TVDirectPlaybackAction.navigation(
                $request, wrap: { ScopedRoute(playback: $0) }
            ))
    }
}

/// Keep remote Play/Pause identical to the detail screen's Play button:
/// playlist/Watch Later queues start at the selected item; otherwise use
/// the existing SABR/HLS player, which owns transport controls during video.
enum TVDirectPlaybackPolicy {
    static func queueIndex(for video: VideoItem,
                           in queue: [VideoItem]?) -> Int? {
        queue?.firstIndex(where: { $0.url == video.url })
    }
}

struct TVDirectPlaybackDestination: View {
    let api: TypeTypeAPI
    let video: VideoItem
    let playbackQueue: [VideoItem]?

    @ViewBuilder
    var body: some View {
        if let playbackQueue,
           let index = TVDirectPlaybackPolicy.queueIndex(
               for: video, in: playbackQueue
           ) {
            TVPlaylistPlaybackView(
                api: api, videos: playbackQueue, startIndex: index
            )
        } else {
            PlaybackView(api: api, video: video)
        }
    }
}
