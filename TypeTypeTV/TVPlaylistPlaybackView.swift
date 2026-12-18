import SwiftUI

/// Emitted only after confirmed media completion or a permanent server error.
/// Network stalls and decode issues remain recoverable, not "unavailable".
enum TVPlaybackEvent: Equatable {
    case finished
    case unavailable
}

enum TVPlaylistAdvancePolicy {
    static func nextIndex(after index: Int, count: Int) -> Int? {
        guard count > 0, index >= 0, index < count - 1 else { return nil }
        return index + 1
    }

    static func previousIndex(before index: Int, count: Int) -> Int? {
        guard count > 0, index > 0, index < count else { return nil }
        return index - 1
    }

    static func validIndex(_ index: Int, count: Int) -> Int? {
        (0..<count).contains(index) ? index : nil
    }
}

/// Selection within the passive HUD is owned by the remote capture,
/// not a second focus environment. Direction clicks keep their semantics.
enum TVPlaylistHUDSelection: Equatable {
    case previous, next

    static func moved(from selection: Self?, swipe: TVRemoteSwipeDirection,
                      hasPrevious: Bool, hasNext: Bool) -> Self? {
        switch swipe {
        case .down: return nil
        case .up:
            if let selection { return selection }
            return hasPrevious ? .previous : (hasNext ? .next : nil)
        case .left:
            return hasPrevious ? .previous : (hasNext ? .next : nil)
        case .right:
            return hasNext ? .next : (hasPrevious ? .previous : nil)
        }
    }
}

/// The player owns transport UI; the queue owns only the selection and
/// advancement. No competing focusable overlay above the player.
struct TVPlaylistPlayerContext {
    let index: Int
    let count: Int
    var onPrevious: (() -> Void)? = nil
    var onNext: (() -> Void)? = nil

    var progressLabel: String {
        TVL10n.formatted("playlist.progress", index + 1, count)
    }
}

/// A continuous Watch Later / playlist player. Failed stream lookups with a
/// permanent server code are skipped after three seconds, but the account
/// playlist itself is never mutated. Transient errors stay on screen with
/// the individual player's Retry action.
struct TVPlaylistPlaybackView: View {
    let api: TypeTypeAPI
    let videos: [VideoItem]
    var startIndex = 0

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var finished: Bool
    @State private var skipNotice = false
    @State private var skipTask: Task<Void, Never>?

    init(api: TypeTypeAPI, videos: [VideoItem], startIndex: Int = 0) {
        self.api = api
        self.videos = videos
        self.startIndex = startIndex
        _index = State(initialValue: TVPlaylistAdvancePolicy.validIndex(startIndex,
            count: videos.count) ?? 0)
        _finished = State(initialValue: videos.isEmpty)
    }

    private func playlistContext(for playingIndex: Int) -> TVPlaylistPlayerContext {
        let previous = TVPlaylistAdvancePolicy.previousIndex(before: playingIndex, count: videos.count)
        let next = TVPlaylistAdvancePolicy.nextIndex(after: playingIndex, count: videos.count)
        return TVPlaylistPlayerContext(index: playingIndex, count: videos.count,
            onPrevious: previous.map { target in
                { if index == playingIndex && !finished { go(to: target) } }
            },
            onNext: next.map { target in
                { if index == playingIndex && !finished { go(to: target) } }
            })
    }

    private var active: VideoItem? {
        guard !finished, videos.indices.contains(index) else { return nil }
        return videos[index]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let active {
                let playingIndex = index
                PlaybackView(api: api, video: active,
                             playlist: playlistContext(for: playingIndex)) { event in
                    handle(event, from: playingIndex)
                }
                .id("\(playingIndex)|\(active.url)")

                // Only an actual unavailable-item notification can appear
                // outside the normal playback HUD, never transport buttons.
                if skipNotice {
                    Text("playlist.skippingUnavailable")
                        .font(.callout.bold())
                        .foregroundStyle(.orange)
                        .padding(18)
                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(30)
                        .allowsHitTesting(false)
                }
            } else {
                VStack(spacing: 18) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 50))
                    Text("playlist.end").font(.largeTitle.bold())
                    Text("playlist.noMore").foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            TVPlaybackVisibility.shared.enter()
        }
        .onDisappear {
            TVPlaybackVisibility.shared.leave()
            skipTask?.cancel()
            skipTask = nil
        }
        .onExitCommand { dismiss() }
    }

    private func handle(_ event: TVPlaybackEvent, from playingIndex: Int) {
        guard playingIndex == index && !finished else { return }
        switch event {
        case .finished:
            advance()
        case .unavailable:
            guard skipTask == nil else { return }
            skipNotice = true
            skipTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 3_000_000_000) }
                catch { return }
                guard !Task.isCancelled, playingIndex == index else { return }
                advance()
            }
        }
    }

    private func advance() {
        guard let next = TVPlaylistAdvancePolicy.nextIndex(
            after: index, count: videos.count
        ) else {
            skipTask?.cancel()
            skipTask = nil
            skipNotice = false
            finished = true
            return
        }
        go(to: next)
    }

    private func go(to target: Int) {
        guard let validated = TVPlaylistAdvancePolicy.validIndex(
            target, count: videos.count
        ) else { return }
        skipTask?.cancel()
        skipTask = nil
        skipNotice = false
        finished = false
        index = validated
    }
}
