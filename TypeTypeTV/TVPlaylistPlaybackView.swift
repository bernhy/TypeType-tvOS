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

    static func selectionIndex(_ target: Int, current: Int, count: Int) -> Int? {
        guard target != current else { return nil }
        return validIndex(target, count: count)
    }
}

/// Shared track categories for icon and hamburger submenus.
enum SabrPlayerOptionSection: String, CaseIterable, Hashable {
    case quality, audio, subtitles

    var titleKey: String {
        switch self {
        case .quality: return "player.optionsQuality"
        case .audio: return "player.optionsAudio"
        case .subtitles: return "player.optionsSubtitles"
        }
    }

    var symbol: String {
        switch self {
        case .quality: return "video"
        case .audio: return "waveform"
        case .subtitles: return "captions.bubble"
        }
    }
}

/// Selection within the passive HUD is owned by the remote capture,
/// not a second focus environment. Direction clicks keep their semantics.
enum TVPlayerHUDSelection: Hashable {
    case menu, like, dislike, chapters, queue, previous, next
    case track(SabrPlayerOptionSection)

    var iconOnly: Bool {
        switch self {
        case .menu, .chapters, .queue, .track: return true
        default: return false
        }
    }

    /// The rendered row and the remote-navigation policy share this exact order.
    static func actions(hasPrevious: Bool, hasNext: Bool, hasReactions: Bool = false,
                        hasChapters: Bool = false, hasQueue: Bool = false,
                        tracks: [SabrPlayerOptionSection] = SabrPlayerOptionSection.allCases) -> [Self] {
        var available: [Self] = [.menu]
        if hasReactions { available += [.like, .dislike] }
        if hasChapters { available.append(.chapters) }
        available += tracks.map(Self.track)
        if hasQueue { available.append(.queue) }
        if hasPrevious { available.append(.previous) }
        if hasNext { available.append(.next) }
        return available
    }

    static func moved(from selection: Self?, swipe: TVRemoteSwipeDirection,
                      hasPrevious: Bool, hasNext: Bool, hasReactions: Bool = false,
                      hasChapters: Bool = false, hasQueue: Bool = false,
                      tracks: [SabrPlayerOptionSection] = SabrPlayerOptionSection.allCases) -> Self? {
        moved(from: selection, swipe: swipe, available: actions(
            hasPrevious: hasPrevious, hasNext: hasNext, hasReactions: hasReactions,
            hasChapters: hasChapters, hasQueue: hasQueue, tracks: tracks))
    }

    static func moved(from selection: Self?, swipe: TVRemoteSwipeDirection,
                      available: [Self]) -> Self? {
        guard !available.isEmpty else { return nil }
        let current = selection.flatMap { available.firstIndex(of: $0) }
        let hasPrevious = available.contains(.previous)
        let hasNext = available.contains(.next)
        let hasReactions = available.contains(.like)
        let hasQueue = available.contains(.queue)
        switch swipe {
        case .down: return nil
        case .up:
            if let current { return available[current] }
            // Preserve the established entry into the playlist controls.
            return hasPrevious ? .previous : (hasNext ? .next : (hasQueue ? .queue : (hasReactions ? .like : .menu)))
        case .left:
            if let current { return available[max(0, current - 1)] }
            return hasReactions ? .dislike : (hasPrevious ? .previous : (hasNext ? .next : (hasQueue ? .queue : .menu)))
        case .right:
            if let current { return available[min(available.count - 1, current + 1)] }
            return available.last
        }
    }
}

/// Keep the old five-second default and the same preference keys on every
/// custom SABR player, including playlist and remotely opened playback.
enum TVPlayerHUDPreferences {
    static let durationKey = "typetype.hudSeconds"
    static let diagnosticsKey = "typetype.hudShowDiagnostics"
    static let defaultSeconds = 5
    static let defaultDiagnostics = true
    static let choices = [3, 5, 8, 10, 15, 20, 30]
    static let skipChoices = [5, 10, 15, 20]

    static func seconds(_ selected: Int) -> Int {
        choices.contains(selected) ? selected : defaultSeconds
    }
}

enum TVSabrHUDPanel: Hashable {
    case menu, duration, skip, noticeDuration, playlist, description
    case queue(fromMenu: Bool)
    case helpOSD, helpControls, helpDeArrow, helpSponsorBlock
    case chapters(fromMenu: Bool)
    case tracks(SabrPlayerOptionSection, fromMenu: Bool)

    var isHelp: Bool {
        switch self {
        case .helpOSD, .helpControls, .helpDeArrow, .helpSponsorBlock: return true
        default: return false
        }
    }

    var isChapterBrowser: Bool {
        if case .chapters = self { return true }
        return false
    }

    var isQueueBrowser: Bool {
        if case .queue = self { return true }
        return false
    }

    var backTarget: Self? {
        switch self {
        case .menu: return nil
        case .chapters(let fromMenu), .tracks(_, let fromMenu), .queue(let fromMenu):
            return fromMenu ? .menu : nil
        default: return .menu
        }
    }

    var returnSelection: TVPlayerHUDSelection {
        switch self {
        case .chapters(fromMenu: false): return .chapters
        case .queue(fromMenu: false): return .queue
        case .tracks(let section, fromMenu: false): return .track(section)
        default: return .menu
        }
    }
}

/// A change of eligibility (pause, options, timeline selection) invalidates
/// the existing one-shot task, even if no remote contact occurred.
struct TVPlayerHUDAutoHideSchedule: Equatable {
    let revealIndex: Int
    let seconds: Int
    let eligible: Bool

    init(revealIndex: Int, selectedSeconds: Int, visible: Bool, playing: Bool,
         optionsVisible: Bool, scrubbing: Bool, failed: Bool) {
        self.revealIndex = revealIndex
        seconds = TVPlayerHUDPreferences.seconds(selectedSeconds)
        eligible = visible && playing && !optionsVisible && !scrubbing && !failed
    }
}

/// Back must not dismiss the video while the HUD is still fading out.
/// A second intentional press is consumed until actual animation completion;
/// an automatically hidden HUD has a short accidental-exit protection.
struct TVPlayerHUDVisibility: Equatable {
    enum Phase: Equatable { case visible, fadingOut, hidden }
    enum BackAction: Equatable { case hide, wait, exit }

    private(set) var phase: Phase = .visible
    private(set) var revision = 0
    private var armed = false
    private var exitPending = false
    private var hiddenAt: TimeInterval = 0
    static let exitGrace: TimeInterval = 1

    var isVisible: Bool { phase == .visible }
    // Target opacity of the permanently mounted HUD, not a removal transition.
    var opacity: Double { isVisible ? 1 : 0 }

    mutating func show() {
        guard phase != .visible else { return }
        revision &+= 1
        phase = .visible
        armed = false
        exitPending = false
    }

    mutating func beginHide(manual: Bool) {
        guard phase == .visible else { return }
        revision &+= 1
        phase = .fadingOut
        armed = manual
        exitPending = false
    }

    mutating func finishHide(revision: Int, now: TimeInterval) -> Bool {
        guard self.revision == revision, phase == .fadingOut else { return false }
        phase = .hidden
        hiddenAt = now
        let exit = exitPending
        exitPending = false
        return exit
    }

    mutating func back(now: TimeInterval) -> BackAction {
        switch phase {
        case .visible: return .hide
        case .fadingOut:
            if armed { exitPending = true }
            armed = true
            return .wait
        case .hidden:
            if armed || now - hiddenAt >= Self.exitGrace { return .exit }
            armed = true
            return .wait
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
    // Copy-on-write snapshot of the existing queue, not a second list.
    var videos: [VideoItem] = []
    var onSelect: ((Int) -> Void)? = nil

    var canBrowseQueue: Bool {
        !videos.isEmpty && onSelect != nil && videos.indices.contains(index)
    }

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
    // Freeze the ordered selection at presentation. Progress/filter updates
    // in the source grid must never shift the active queue index.
    @State private var frozenVideos: [VideoItem]
    private let sourceVideos: [VideoItem]
    private let followsQueueUpdates: Bool
    private var videos: [VideoItem] { followsQueueUpdates ? sourceVideos : frozenVideos }
    @State private var initialPositionMs: Int64?
    var startIndex = 0
    var onQueueState: ((Int, Bool) -> Void)? = nil
    var channelNeedsNavigationStack = false

    @Environment(\.dismiss) private var dismiss
    @State private var openedChannel: TVPlayerChannelRoute?
    @State private var index: Int
    @State private var finished: Bool
    @State private var skipNotice = false
    @State private var skipTask: Task<Void, Never>?

    init(api: TypeTypeAPI, videos: [VideoItem], startIndex: Int = 0,
         initialPositionMs: Int64? = nil, followsQueueUpdates: Bool = false,
         onQueueState: ((Int, Bool) -> Void)? = nil,
         channelNeedsNavigationStack: Bool = false) {
        self.api = api
        sourceVideos = videos
        self.followsQueueUpdates = followsQueueUpdates
        _frozenVideos = State(initialValue: followsQueueUpdates ? [] : videos)
        _initialPositionMs = State(initialValue: initialPositionMs)
        self.startIndex = startIndex
        self.onQueueState = onQueueState
        self.channelNeedsNavigationStack = channelNeedsNavigationStack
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
            },
            videos: videos,
            onSelect: { target in
                guard index == playingIndex, !finished,
                      let selected = TVPlaylistAdvancePolicy.selectionIndex(
                        target, current: playingIndex, count: videos.count
                      ) else { return }
                go(to: selected)
            })
    }

    private var active: VideoItem? {
        guard !finished, videos.indices.contains(index) else { return nil }
        return videos[index]
    }

    var body: some View {
        if let openedChannel {
            if channelNeedsNavigationStack {
                NavigationStack {
                    channelView(openedChannel)
                }
            } else {
                channelView(openedChannel)
            }
        } else {
            queueContent
        }
    }

    private func channelView(_ channel: TVPlayerChannelRoute) -> some View {
        TVSubscriptionsView(api: api, directChannelURL: channel.url,
                            directChannelName: channel.name)
    }

    private var queueContent: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let active {
                let playingIndex = index
                PlaybackView(api: api, video: active,
                             playlist: playlistContext(for: playingIndex),
                             initialPositionMs: initialPositionMs,
                             onOpenChannel: { channel in
                                 openChannel(channel, from: playingIndex)
                             },
                             onPlaybackEvent: { event in
                                 handle(event, from: playingIndex)
                             })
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
            onQueueState?(index, finished)
        }
        .onChange(of: index) { _, _ in onQueueState?(index, finished) }
        .onChange(of: finished) { _, _ in
            if openedChannel == nil { onQueueState?(index, finished) }
        }
        .onDisappear {
            TVPlaybackVisibility.shared.leave()
            skipTask?.cancel()
            skipTask = nil
        }
        .onExitCommand { dismiss() }
    }

    private func openChannel(_ channel: TVPlayerChannelRoute, from playingIndex: Int) {
        guard openedChannel == nil, playingIndex == index, !finished else { return }
        skipTask?.cancel()
        skipTask = nil
        skipNotice = false
        openedChannel = channel
        // End the queue without advancing; remote queue ownership is notified
        // even though the playback subtree (and its onChange) disappears.
        finished = true
        onQueueState?(index, true)
    }

    private func handle(_ event: TVPlaybackEvent, from playingIndex: Int) {
        guard openedChannel == nil, playingIndex == index, !finished else { return }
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
        // Explicit handoff position belongs only to the initial video.
        // Previous/Next and selecting other queue entries use normal resume.
        initialPositionMs = nil
        index = validated
    }
}
