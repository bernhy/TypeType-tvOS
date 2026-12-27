import SwiftUI

/// Shared memory for a native header-to-list round trip. It never writes
/// FocusState, intercepts a direction or schedules a delayed focus update.
/// Only the preferred destination INSIDE a list changes while its header
/// owns focus. List identity and current membership prevent stale targets.
struct TVListHeaderFocusMemory: Equatable {
    private var context: String?
    private(set) var lastCardID: String?
    private(set) var returnID: String?

    mutating func update(context: String, focusedID: String?,
                         headerFocused: Bool, visibleIDs: [String]) {
        if self.context != context {
            self.context = context
            lastCardID = nil
            returnID = nil
        }
        if let lastCardID, !visibleIDs.contains(lastCardID) {
            self.lastCardID = nil
        }
        if let focusedID, visibleIDs.contains(focusedID) {
            lastCardID = focusedID
            returnID = nil
        } else {
            returnID = headerFocused ? lastCardID : nil
        }
    }

    func target(in visibleIDs: [String]) -> String? {
        guard let returnID, visibleIDs.contains(returnID) else { return nil }
        return returnID
    }
}

private struct TVListHeaderFocusInput: Equatable {
    let context: String
    let focusedID: String?
    let headerFocused: Bool
    let visibleIDs: [String]
}

extension View {
    /// Observe the screen's real native focus bindings at their owner, not
    /// inside an Equatable lazy grid that intentionally skips focus renders.
    func rememberListHeaderFocus(_ memory: Binding<TVListHeaderFocusMemory>,
                                 context: String, focusedID: String?,
                                 headerFocused: Bool, visibleIDs: [String]) -> some View {
        onChange(of: TVListHeaderFocusInput(context: context, focusedID: focusedID,
            headerFocused: headerFocused, visibleIDs: visibleIDs), initial: true) { _, value in
            var next = memory.wrappedValue
            next.update(context: value.context, focusedID: value.focusedID,
                        headerFocused: value.headerFocused, visibleIDs: value.visibleIDs)
            if next != memory.wrappedValue { memory.wrappedValue = next }
        }
    }
}

/// A single immutable collection snapshot for all four-column video grids.
/// Focus is intentionally NOT part of equality: one Siri Remote move must
/// never rebuild every tile, its context menu or its thumbnail requests.
struct TVSharedVideoGridSnapshot: Equatable {
    let videos: [VideoItem]
    let scope: String
    let destination: String
    let focusPrefix: String
    let accessibilityPrefix: String
    let columns: Int
    let columnSpacing: CGFloat
    let rowSpacing: CGFloat
    let canLoadMore: Bool
    let loadAhead: Int
    let lookupMissingMetadata: Bool
    let isWatchLaterEntry: Bool
    let playbackQueue: [VideoItem]?
    var isHistoryEntry = false
    var highlightQuery: String? = nil
}

private struct TVSharedVideoGridEntry: Identifiable {
    let index: Int
    let video: VideoItem
    let id: String
}

/// The card keeps the same native NavigationLink and focus binding for its
/// entire lifetime. Menus observe shared status ONLY when opened; there are
/// no per-card timers, presentation states or mutation of parent focus state.
private struct TVSharedVideoGridTile: View {
    let entry: TVSharedVideoGridEntry
    let api: TypeTypeAPI
    let focus: FocusState<String?>.Binding
    let menu: TVHomeMenuCoordinator
    let focusID: String
    let columns: Int
    let accessibilityPrefix: String
    let lookupMissingMetadata: Bool
    let isWatchLaterEntry: Bool
    let isHistoryEntry: Bool
    let highlightQuery: String?
    let hiddenPlace: TVHiddenVideoPlace?
    let playbackQueue: [VideoItem]?
    let onReturnToList: (String) -> Void
    let onReturnedVideo: ((VideoItem) -> Void)?
    let onPrepareDirectPlayback: ((String) -> Void)?
    let beforeWatchedProgress: ((VideoItem, Int64) -> Void)?
    let onLeftEdge: (String) -> Void
    let onNavigation: () -> Void
    let onRemoveFromPlaylist: (() async throws -> Void)?
    @Environment(\.tvDirectPlayback) private var directPlayback

    var body: some View {
        let video = entry.video
        NavigationLink {
            VideoDetailView(
                api: api, video: video, playbackQueue: playbackQueue,
                onReturnToList: { onReturnToList(focusID) },
                onReturnedVideo: onReturnedVideo
            )
        } label: {
            VideoCard(
                api: api, video: video,
                lookupMissingMetadata: lookupMissingMetadata,
                highlightQuery: highlightQuery
            )
            .id(video.url)
            .modifier(TVFocusedTileDepth())
        }
        // Use the system media button style with the explicit highlight
        // on the complete card. tvOS owns both the lift and menu transition.
        .buttonStyle(.borderless)
        .id(focusID)
        .modifier(TVHomeLightweightVideoActions(
            api: api, video: video, model: menu,
            focus: focus, focusID: focusID,
            isWatchLaterEntry: isWatchLaterEntry, isHistoryEntry: isHistoryEntry,
            hiddenPlace: hiddenPlace, onRemoveFromPlaylist: onRemoveFromPlaylist,
            beforeWatchedProgress: beforeWatchedProgress
        ))
        .onMoveCommand { direction in
            onNavigation()
            if direction == .left && entry.index % columns == 0 {
                onLeftEdge(focusID)
            }
        }
        .onPlayPauseCommand {
            // Only the actually focused video card may consume the command.
            // Select/OK still opens details via the original NavigationLink.
            guard focus.wrappedValue == focusID else { return }
            let prepare: (() -> Void)? = onPrepareDirectPlayback.map { callback in
                { callback(focusID) }
            }
            directPlayback(
                video, playbackQueue: playbackQueue,
                onWillPresent: prepare, onReturnedVideo: onReturnedVideo
            )
        }
        .accessibilityLabel(TTTheme.accessibilityText(for: video))
        .accessibilityIdentifier(accessibilityPrefix + String(entry.index))
    }
}

/// Equatable lazy grid shared by Home recommendations, subscription feed,
/// search videos and the library. The caller owns network, filters, paging,
/// nested rails and focus requests; the reusable layer owns only stable tile
/// identity, visual style, menu and local directional focus behavior.
struct TVSharedVideoGrid: View, Equatable {
    let snapshot: TVSharedVideoGridSnapshot
    let api: TypeTypeAPI
    let focus: FocusState<String?>.Binding
    let menu: TVHomeMenuCoordinator
    var headerReturnID: String? = nil
    var focusIDsByURL: [String: String] = [:]
    let onReturnToList: (String) -> Void
    var onReturnedVideo: ((VideoItem) -> Void)? = nil
    var onPrepareDirectPlayback: ((String) -> Void)? = nil
    var beforeWatchedProgress: ((VideoItem, Int64) -> Void)? = nil
    let onLeftEdge: (String) -> Void
    let onApproachEnd: () -> Void
    var onNavigation: () -> Void = {}
    var onRemoveFromPlaylist: ((VideoItem) -> (() async throws -> Void)?)? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot && lhs.menu === rhs.menu &&
            lhs.headerReturnID == rhs.headerReturnID &&
            lhs.focusIDsByURL == rhs.focusIDsByURL
    }

    private func focusID(for video: VideoItem) -> String {
        focusIDsByURL[video.url] ?? snapshot.focusPrefix + video.url
    }

    var body: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(
                .flexible(), spacing: snapshot.columnSpacing
            ), count: snapshot.columns),
            spacing: snapshot.rowSpacing
        ) {
            ForEach(snapshot.videos.enumerated().map {
                TVSharedVideoGridEntry(index: $0.offset, video: $0.element,
                    id: focusIDsByURL[$0.element.url] ?? $0.element.url)
            }) { entry in
                TVSharedVideoGridTile(
                    entry: entry, api: api, focus: focus, menu: menu,
                    focusID: focusID(for: entry.video),
                    columns: snapshot.columns,
                    accessibilityPrefix: snapshot.accessibilityPrefix,
                    lookupMissingMetadata: snapshot.lookupMissingMetadata,
                    isWatchLaterEntry: snapshot.isWatchLaterEntry,
                    isHistoryEntry: snapshot.isHistoryEntry,
                    highlightQuery: snapshot.highlightQuery,
                    hiddenPlace: snapshot.destination == "subscriptions-feed" ? .subscriptions : nil,
                    playbackQueue: snapshot.playbackQueue,
                    onReturnToList: onReturnToList,
                    onReturnedVideo: onReturnedVideo,
                    onPrepareDirectPlayback: onPrepareDirectPlayback,
                    beforeWatchedProgress: beforeWatchedProgress,
                    onLeftEdge: onLeftEdge,
                    onNavigation: onNavigation,
                    onRemoveFromPlaylist: onRemoveFromPlaylist?(entry.video)
                )
                .onAppear {
                    guard snapshot.canLoadMore,
                          entry.index >= snapshot.videos.count -
                              snapshot.loadAhead else { return }
                    onApproachEnd()
                }
                // LazyVGrid must see the focus depth on its direct child.
                .modifier(TVFocusedVideoTileLayer(
                    focus: focus, focusID: focusID(for: entry.video)
                ))
            }
        }
        .focusSection()
        .defaultFocus(focus, headerReturnID,
                      priority: headerReturnID == nil ? .automatic : .userInitiated)
    }
}

/// Pure Back policy for every native video-tile grid. Work only on remote
/// Back presses, never while focus moves or the lazy grid is rendering.
enum TVVideoGridBackPolicy {
    static func firstTarget(focused: String?, first: String?) -> String? {
        guard let focused, let first, focused != first else { return nil }
        return first
    }
}
