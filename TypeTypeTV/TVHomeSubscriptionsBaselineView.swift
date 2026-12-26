import SwiftUI
import Darwin

/// Native subscriptions-style Home with an optional horizontal resume shelf.
/// Recommendations use TVSharedVideoGrid. The horizontal resume rail keeps
/// its lazy layout while sharing the same video card and lightweight menu.
/// An explicit, single-use native focus transfer, separate from ordinary
/// remote navigation. The lazy shelf must mount/scroll the destination first.
private struct TVHomeFocusTransfer: Equatable {
    let id = UUID()
    let target: String
}

/// Navigation belongs to Home, not to the LazyHStack child which may be
/// removed or reordered while its destination is visible.
private struct TVHomeResumeRoute: Identifiable, Hashable {
    let id = UUID()
    let video: VideoItem
    let play: Bool
    let originalOrder: [String]
    let focusID: String

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A resume button's native identity normally follows its video. If a
/// detail action removes the origin, the surviving neighbor takes over the
/// very same button identity (including its FocusState key). Reopening
/// or undoing the removed video receives a distinct key, never a duplicate.
struct TVHomeResumeFocusIdentity: Equatable {
    private var aliases: [String: String] = [:]

    func id(for url: String) -> String {
        aliases[url] ?? "recent-" + url
    }

    @discardableResult
    mutating func replaceOrigin(_ originURL: String, with successorURL: String) -> String {
        let originID = id(for: originURL)
        guard originURL != successorURL else { return originID }
        aliases[originURL] = "recent-slot-" + UUID().uuidString
        aliases[successorURL] = originID
        return originID
    }
}

private struct TVHomeResumeGridEntry: Identifiable {
    let index: Int
    let video: VideoItem
    let focusID: String
    var id: String { focusID }
}

/**
 A stable, focus-isolated horizontal Continue Watching tile. Only the
 focused tile evaluates its own zIndex; the parent shelf is equatable and
 never reconstructs every link when navigating with the Siri Remote.
 */
private struct TVHomeResumeTile: View {
    let api: TypeTypeAPI
    let entry: TVHomeResumeGridEntry
    let focus: FocusState<String?>.Binding
    let homeMenu: TVHomeMenuCoordinator
    let onRevealMenu: (String) -> Void
    let onOpen: (VideoItem, Bool) -> Void
    let beforeWatchedProgress: (VideoItem, Int64) -> Void
    let onNavigation: () -> Void

    private var focusID: String { entry.focusID }

    var body: some View {
        let video = entry.video
        let id = focusID
        Button {
            onOpen(video, false)
        } label: {
            // Reset the *content* metadata for a replacement video, but
            // keep the surrounding native Button and its focus key intact.
            VideoCard(api: api, video: video)
                .id(video.url)
                .modifier(TVFocusedTileDepth())
        }
        // Use the system media button style with the explicit highlight
        // on the complete card. tvOS owns both the lift and menu transition.
        .buttonStyle(.borderless)
        .id(id)
        .modifier(TVHomeLightweightVideoActions(
            api: api, video: video, model: homeMenu,
            focus: focus, focusID: id, hiddenPlace: .continueWatching,
            beforeWatchedProgress: beforeWatchedProgress
        ))
        .onMoveCommand { direction in
            // No SwiftUI state change: just defer metadata-driven row updates
            // while remote navigation is active.
            onNavigation()
            if direction == .left && entry.index == 0 { onRevealMenu(id) }
        }
        .onPlayPauseCommand {
            guard focus.wrappedValue == id else { return }
            onOpen(video, true)
        }
        .accessibilityIdentifier("home-baseline-recent-\(entry.index)")
        .containerRelativeFrame(.horizontal, count: 4, spacing: 26)
    }
}

/// A real data snapshot for SwiftUI's EquatableView. Equality intentionally
/// ignores focus position, which is a *dynamic* binding in each existing tile.
/// Playlist/status/local progress changes still reach VideoCard through its
/// own @ObservedObject dependencies, independently of this snapshot.
struct TVHomeCollectionSnapshot: Equatable {
    let items: [VideoItem]
    let scope: String
    let resume: Bool
    let columns: Int
    let canLoadMore: Bool
}

/// The Home parent owns @FocusState, but these equatable collection snapshots
/// keep individual video links stable as focus changes. The horizontal resume
/// shelf uses TVHomeResumeTile; recommendations use TVSharedVideoGrid.
private struct TVHomeBaselineVideoCollection: View, Equatable {
    let snapshot: TVHomeCollectionSnapshot
    let api: TypeTypeAPI
    let focus: FocusState<String?>.Binding
    let homeMenu: TVHomeMenuCoordinator
    let onRevealMenu: (String) -> Void
    let onReturnToList: (String, ScrollViewProxy?) -> Void
    let onReturnedVideo: (VideoItem) -> Void
    let onApproachEnd: () -> Void
    let onResumeAppear: (Int, [VideoItem]) -> Void
    let onResumeDisappear: (VideoItem) -> Void
    let onOpenResume: (VideoItem, Bool) -> Void
    let beforeWatchedProgress: (VideoItem, Int64) -> Void
    let onNavigation: () -> Void
    let transfer: TVHomeFocusTransfer?
    let headerReturnID: String?
    let resumeIdentities: TVHomeResumeFocusIdentity
    private var resumeFocusTarget: String? {
        if let target = transfer?.target, target.hasPrefix("recent-") { return target }
        return headerReturnID
    }
    @Namespace private var resumeScope
    @Environment(\.resetFocus) private var resetFocus

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot && lhs.homeMenu === rhs.homeMenu &&
            lhs.transfer == rhs.transfer && lhs.headerReturnID == rhs.headerReturnID &&
            lhs.resumeIdentities == rhs.resumeIdentities
    }

    @ViewBuilder
    var body: some View {
        if snapshot.resume {
            ScrollViewReader { railScroll in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .center, spacing: 26) {
                        resumeEntries(railScroll: railScroll)
                    }
                    .padding(.vertical, 20)
                    .scrollTargetLayout()
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
                .scrollTargetBehavior(.viewAligned)
                .frame(height: 445)
                .id("home-continue-watching-row")
                .focusSection()
                .focusScope(resumeScope)
                .defaultFocus(focus, resumeFocusTarget,
                              priority: resumeFocusTarget == nil ? .automatic : .userInitiated)
                .task(id: transfer?.id) {
                    guard let transfer,
                          snapshot.items.contains(where: {
                              resumeIdentities.id(for: $0.url) == transfer.target
                          }) else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        railScroll.scrollTo(transfer.target, anchor: .center)
                    }
                    // A render-cycle handoff, not a time-based focus retry.
                    // Let the lazy row mount the target before asking tvOS
                    // to reevaluate the explicit native focus preference.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    resetFocus(in: resumeScope)
                }
            }
        } else {
            // Exactly the same video grid, focus-isolated tiles and lazy
            // context-menu host used by subscriptions, search and library.
            TVSharedVideoGrid(
                snapshot: TVSharedVideoGridSnapshot(
                    videos: snapshot.items, scope: snapshot.scope,
                    destination: "home", focusPrefix: "recommendation-",
                    accessibilityPrefix: "home-baseline-video-",
                    columns: snapshot.columns, columnSpacing: 26,
                    rowSpacing: 32, canLoadMore: snapshot.canLoadMore,
                    loadAhead: snapshot.columns + 1,
                    lookupMissingMetadata: false, isWatchLaterEntry: false,
                    playbackQueue: nil
                ),
                api: api, focus: focus, menu: homeMenu,
                headerReturnID: headerReturnID,
                onReturnToList: { onReturnToList($0, nil) },
                onReturnedVideo: onReturnedVideo,
                onLeftEdge: onRevealMenu,
                onApproachEnd: onApproachEnd,
                onNavigation: onNavigation
            )
            .equatable()
        }
    }

    private func resumeEntries(railScroll: ScrollViewProxy) -> some View {
        ForEach(snapshot.items.enumerated().map {
            TVHomeResumeGridEntry(index: $0.offset, video: $0.element,
                                  focusID: resumeIdentities.id(for: $0.element.url))
        }) { entry in
            let id = entry.focusID
            TVHomeResumeTile(
                api: api, entry: entry,
                focus: focus, homeMenu: homeMenu,
                onRevealMenu: onRevealMenu,
                onOpen: onOpenResume,
                beforeWatchedProgress: beforeWatchedProgress,
                onNavigation: onNavigation
            )
            .prefersDefaultFocus(resumeFocusTarget == id, in: resumeScope)
            .onAppear {
                onResumeAppear(entry.index, snapshot.items)
                if snapshot.canLoadMore &&
                    entry.index >= snapshot.items.count - 2 {
                    onApproachEnd()
                }
            }
            .onDisappear {
                onResumeDisappear(entry.video)
            }
            .onChange(of: entry.video.url) { _, _ in
                // The native button survived but now displays a different
                // video. Its metadata lifecycle follows the new content.
                onResumeAppear(entry.index, snapshot.items)
            }
            // Raise the complete shelf child, including the native hover
            // surface, above adjacent cards rather than only its Button.
            .modifier(TVFocusedVideoTileLayer(focus: focus, focusID: id))
        }
    }
}


/// Mirrors the Go server's explicit hasMore flag.
/// Never keep fetching a cursor when the server says pagination is complete
/// or repeats the cursor we just requested.
enum TVHomePagingPolicy {
    static func nextCursor(_ page: HomeRecommendations,
                           after previous: String? = nil) -> String? {
        guard page.hasMore,
              let cursor = page.nextCursor, !cursor.isEmpty,
              cursor != previous else { return nil }
        return cursor
    }

    // A server page is filtered AFTER its cursor has been assigned. A page
    // with no visible new cards is not an end-of-feed signal. Bound automatic
    // lookahead just as we do for the subscription feed.
    static let maximumEmptyPages = 3

    struct Batch {
        let items: [VideoItem]
        let nextCursor: String?
        let hasVisibleItems: Bool
        let deferredByMemory: Bool
    }

    @MainActor
    static func collect(
        after previous: String?, existingURLs: Set<String> = [],
        isVisible: ([VideoItem]) -> Bool,
        mayFetchAnother: () -> Bool = { true },
        fetch: (String?) async throws -> HomeRecommendations
    ) async throws -> Batch {
        var cursor = previous
        var requested = Set<String>()
        var known = existingURLs
        var items: [VideoItem] = []
        var hasVisibleItems = false
        var deferredByMemory = false
        for attempt in 0..<maximumEmptyPages {
            if let cursor { requested.insert(cursor) }
            let page = try await fetch(cursor)
            try Task.checkCancellation()
            let added = page.items.filter { known.insert($0.url).inserted }
            items.append(contentsOf: added)
            let next = nextCursor(page, after: cursor)
            cursor = next.flatMap { requested.contains($0) ? nil : $0 }
            hasVisibleItems = isVisible(added)
            if hasVisibleItems || cursor == nil || attempt + 1 == maximumEmptyPages { break }
            if !mayFetchAnother() {
                deferredByMemory = true
                break
            }
        }
        return Batch(items: items, nextCursor: cursor, hasVisibleItems: hasVisibleItems,
                     deferredByMemory: deferredByMemory)
    }

    // On tvOS a lazy cell may already be mounted when paging becomes
    // available again. Use the actual focused tail card as a second trigger,
    // with at most one row plus one card examined, not the whole feed.
    static func isNearEnd(focusedID: String?, items: [VideoItem], loadAhead: Int) -> Bool {
        guard let focusedID, focusedID.hasPrefix("recommendation-") else { return false }
        return items.suffix(loadAhead).contains { "recommendation-" + $0.url == focusedID }
    }
}

/// The sidebar keeps its native HStack layout. The Home grid's width comes
/// from the OUTER viewport (not from its animating sibling): this prevents
/// even intermediate 280-ms animation frames from reflowing the grid.
/// ScrollView, alerts, context-menu hosts and their height remain unscaled.
/// An advisory tvOS process-budget check before requesting another Home page.
/// Never evict cards or modify the existing cursor, history offset or focus.
enum TVHomeMemoryPagingPolicy {
    static let reserveBytes: UInt64 = 128 * 1_048_576

    static func allowsNextPage(availableBytes: UInt64) -> Bool {
        availableBytes >= reserveBytes
    }

    static func allowsNextPage(source: String, loadedItems: Int) -> Bool {
        let available = UInt64(os_proc_available_memory())
        guard allowsNextPage(availableBytes: available) else {
            #if DEBUG
            print("[TypeType][HomeMemory] Paging paused: \(source), " +
                  "loaded=\(loadedItems), available=\(available / 1_048_576) MiB, " +
                  "reserve=\(reserveBytes / 1_048_576) MiB")
            #endif
            return false
        }
        return true
    }
}

enum TVHomeNavigationZoom {
    static func layoutWidth(outerWidth: CGFloat) -> CGFloat {
        max(0, outerWidth - TVMainNavigationLayout.collapsedWidth)
    }

    static func scale(visibleWidth: CGFloat, layoutWidth: CGFloat) -> CGFloat {
        guard visibleWidth > 0, layoutWidth > 0 else { return 1 }
        return min(1, visibleWidth / layoutWidth)
    }
}

struct TVHomeSubscriptionsBaselineView: View {
    let api: TypeTypeAPI
    let previewVideos: [VideoItem]?
    // Measured once per parent layout, from the outer screen width.
    // This stays stable while the sidebar's own width animates.
    var fixedLayoutWidth: CGFloat?
    var focusRequest = 0
    var refreshRequest = 0
    var onRevealMenu: () -> Void = {}
    var onOpenAccount: () -> Void = {}
    var onInitialFocusReady: () -> Void = {}

    @ObservedObject private var contentPreferences = TVContentPreferences.shared
    @ObservedObject private var localProgress = TVLocalProgress.shared
    // One shared state host for Home menu dialogs/actions. Every card keeps
    // the same NavigationLink + FocusState chain throughout focus movement.
    @StateObject private var homeMenu = TVHomeMenuCoordinator()
    // Reference state is intentionally not observable: queue activity must
    // never invalidate Home or its Equatable card collections.
    @State private var resumeMetadata = TVHomeResumeMetadataLoader()
    // Updated once on leaving Home for the sidebar, never on each focus move.
    // The same card becomes the target when pressing Right to return.
    @State private var railReturnCardID: String?
    // Native tvOS default-focus priority while the pushed details pop.
    @State private var detailReturnCardID: String?
    @State private var mutationCursor = TVVideoMutationCursor()
    @State private var videos: [VideoItem]
    @State private var recentVideos: [VideoItem]
    @State private var historyLoadedOnce = false
    @State private var loadingRecent = false
    @State private var historyHasMore = false
    @State private var historyLoadingMore = false
    @State private var historyOffset = 0
    @State private var historyRequestID = UUID()
    @State private var recentError: String?
    @State private var recentNeedsLogin = false
    @State private var nextCursor: String?
    @State private var automaticPagingPaused = false
    @State private var loading = false
    @State private var refreshing = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var serverUnavailable = false
    @State private var pageError: String?
    @State private var loadedOnce = false
    @State private var handledRefreshRequest = 0
    @State private var pendingResumeFocus: String?
    @State private var resumeOrderBeforeRemoval: [String] = []
    @State private var focusTransfer: TVHomeFocusTransfer?
    @State private var resumeDetailID: String?
    @State private var resumeRoute: TVHomeResumeRoute?
    // Keep detail-origin contents stable until the pop is requested.
    // A replacement takes over the origin button rather than deleting it.
    @State private var resumeDetailShelfSnapshot: [VideoItem]?
    @State private var resumeIdentities = TVHomeResumeFocusIdentity()
    @Namespace private var homeFocusScope
    @Environment(\.resetFocus) private var resetFocus
    @FocusState private var focusedRefresh: Bool
    @State private var listHeaderFocus = TVListHeaderFocusMemory()
    private var headerReturnCardID: String? { listHeaderFocus.target(in: visibleCardIDs) }
    @State private var recommendationsLoaded = false
    @State private var handledFocusRequest: Int?
    @State private var initialFocusPending = false
    @FocusState private var focusedVideo: String?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 26), count: 4)
    private let historyPageSize = 100
    private var showRecent: Bool {
        contentPreferences.settings?.hideContinueWatching != true
    }
    private var showRecommendations: Bool {
        contentPreferences.settings?.hideHomeRecommendations != true
    }
    private var visibleVideos: [VideoItem] {
        contentPreferences.displayed(videos)
    }
    private var canAutomaticallyPageRecommendations: Bool {
        previewVideos == nil && showRecommendations && nextCursor != nil &&
            !loading && !loadingMore && !refreshing && pageError == nil && !automaticPagingPaused
    }
    private func recommendationPagingDemand(items: [VideoItem]) -> String? {
        guard canAutomaticallyPageRecommendations,
              items.isEmpty || TVHomePagingPolicy.isNearEnd(
                focusedID: focusedVideo, items: items, loadAhead: columns.count + 1
              ) else { return nil }
        return nextCursor
    }
    private var visibleRecent: [VideoItem] {
        resumeDetailShelfSnapshot ?? filteredRecent()
    }
    // Recompute on Top Shelf membership or metadata changes.
    // The playback checkpoints update the shelf directly, without
    // progress-driven image work during Home focus or scrolling.
    private var topShelfSignature: String {
        let items = showRecent ? Array(filteredRecent().prefix(5)) : []
        return api.origin.absoluteString + "|" +
            TVDeArrowPolicy.signature(contentPreferences.settings) + "|" +
            items.map {
            "\($0.url)|\($0.title)|\($0.duration ?? 0)|\($0.thumbnailUrl ?? "")"
        }.joined(separator: "\n")
    }
    @MainActor
    private func publishTopShelf() {
        // Keep the previous snapshot while the initial /history loads.
        // A cold Top Shelf deep link must not race an empty Home export.
        guard previewVideos == nil,
              !showRecent || (historyLoadedOnce && !loadingRecent) else { return }
        TVTopShelfPublisher.shared.publish(
            showRecent ? Array(filteredRecent().prefix(24)) : [], api: api
        )
    }
    private func filteredRecent() -> [VideoItem] {
        // Configured completion threshold, with local progress override.
        contentPreferences.displayed(recentVideos).filter {
            TVContinueWatchingPolicy.isEligible(
                $0, positionMs: localProgress.position(for: $0.url) ?? $0.watchPositionMs,
                thresholdPercent: contentPreferences.watchedThresholdPercent
            )
        }
    }
    private var visibleCardIDs: [String] {
        buildCardIDs()
    }
    private func buildCardIDs() -> [String] {
        visibleVideos.map { cardID($0, resume: false) } +
            (showRecent ? visibleRecent.map { cardID($0, resume: true) } : [])
    }

    private func cardID(_ video: VideoItem, resume: Bool) -> String {
        resume ? resumeIdentities.id(for: video.url) : "recommendation-" + video.url
    }

    private var firstCardID: String? {
        if showRecommendations {
            if let first = visibleVideos.first {
                return cardID(first, resume: false)
            }
            if !recommendationsLoaded { return nil }
        }
        if showRecent, let first = visibleRecent.first {
            return cardID(first, resume: true)
        }
        return nil
    }

    init(api: TypeTypeAPI, previewVideos: [VideoItem]? = nil,
         fixedLayoutWidth: CGFloat? = nil,
         focusRequest: Int = 0, refreshRequest: Int = 0,
         onRevealMenu: @escaping () -> Void = {},
         onOpenAccount: @escaping () -> Void = {},
         onInitialFocusReady: @escaping () -> Void = {}) {
        self.api = api
        self.previewVideos = previewVideos
        self.fixedLayoutWidth = fixedLayoutWidth
        self.focusRequest = focusRequest
        self.refreshRequest = refreshRequest
        self.onRevealMenu = onRevealMenu
        self.onOpenAccount = onOpenAccount
        self.onInitialFocusReady = onInitialFocusReady
        _videos = State(initialValue: previewVideos ?? [])
        _recentVideos = State(initialValue: previewVideos ?? [])
        _loadedOnce = State(initialValue: previewVideos != nil)
        _historyLoadedOnce = State(initialValue: previewVideos != nil)
        _recommendationsLoaded = State(initialValue: previewVideos != nil)
    }

    var body: some View {
        GeometryReader { viewport in
        let layoutWidth = fixedLayoutWidth ?? viewport.size.width
        let recommendationItems = visibleVideos
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 27) {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("home.forYou")
                                .font(.subheadline.bold()).tracking(2.3)
                                .foregroundStyle(TTTheme.accent)
                            Text("nav.home")
                                .font(.system(size: 45, weight: .bold))
                        }
                        Spacer()
                        Button("common.refresh") { Task { await refresh(forceCheck: true) } }
                            .buttonStyle(.bordered)
                            // Never remove the only focus target on an empty
                            // screen. refresh() coalesces repeated presses.
                            .focused($focusedRefresh)
                            .onMoveCommand { direction in
                                if direction == .left && firstCardID == nil { onRevealMenu() }
                            }
                            .accessibilityIdentifier("home-refresh")
                    }
                    // Full-width native section bridges the empty space
                    // opposite a lone refresh button without a second focus move.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .focusSection()

                    if showRecent {
                        VStack(alignment: .leading, spacing: 19) {
                            Text("home.continueWatching")
                                .font(.system(size: 35, weight: .bold))
                            if (loadingRecent || !historyLoadedOnce) && recentVideos.isEmpty && recentError == nil {
                                TVPulsingPlaceholder()
                                    .frame(maxWidth: .infinity, minHeight: 135)
                            } else if !visibleRecent.isEmpty {
                                videoCollection(visibleRecent, resume: true, scroll: scroll)
                            } else if recentNeedsLogin {
                                VStack(alignment: .leading, spacing: 15) {
                                    Text("home.signInForHistory")
                                        .foregroundStyle(TTTheme.muted)
                                    Button {
                                        onOpenAccount()
                                    } label: {
                                        Label("settings.pair",
                                              systemImage: "person.crop.circle")
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                            } else if !loadingRecent {
                                Text(recentError ??
                                     TVL10n.value("home.continueWatchingEmpty"))
                                    .foregroundStyle(TTTheme.muted)
                                    .font(.callout)
                            }
                        }
                    }

                    if showRecommendations {
                        if showRecent { Divider().padding(.vertical, 6) }
                        VStack(alignment: .leading, spacing: 19) {
                            Text("home.recommendations")
                                .font(.system(size: 35, weight: .bold))
                            if (loading || !recommendationsLoaded) && videos.isEmpty && error == nil {
                                TVPulsingPlaceholder()
                                    .frame(maxWidth: .infinity, minHeight: 180)
                            } else if let error, recommendationItems.isEmpty {
                                TVContentMessage(
                                    symbol: "wifi.exclamationmark",
                                    title: TVL10n.value(serverUnavailable
                                        ? "home.serverUnavailable" : "home.loadError"),
                                    detail: error,
                                    action: { Task { await refresh(forceCheck: true) } }
                                )
                                .focusSection()
                                .onMoveCommand { direction in
                                    if direction == .left && firstCardID == nil { onRevealMenu() }
                                }
                            } else {
                                if recommendationItems.isEmpty {
                                    if !loading && !loadingMore {
                                        TVContentMessage(
                                            symbol: "play.rectangle",
                                            title: TVL10n.value("home.noRecommendations"),
                                            detail: TVL10n.value(nextCursor == nil ? "home.emptyHelp" : "home.moreAvailable")
                                        )
                                    }
                                } else {
                                    videoCollection(recommendationItems, resume: false,
                                                    scroll: scroll)
                                }
                                if loadingMore {
                                    ProgressView("settings.remoteLoading")
                                        .frame(maxWidth: .infinity)
                                } else if nextCursor != nil {
                                    // Even an entirely filtered page has a
                                    // native retry target after bounded lookahead.
                                    Button("home.loadMore") {
                                        Task { await loadMore(manual: true) }
                                    }
                                    .buttonStyle(.bordered)
                                    .frame(maxWidth: .infinity)
                                    .focusSection()
                                    .onMoveCommand { direction in
                                        if direction == .left && firstCardID == nil { onRevealMenu() }
                                    }
                                    .accessibilityIdentifier("home-load-more")
                                }
                                if let pageError {
                                    Text(pageError)
                                        .font(.callout).foregroundStyle(.orange)
                                }
                                // Preserve the existing feed on a failed
                                // manual refresh, and report the error below
                                // the cards without disrupting scroll/focus.
                                if let error {
                                    Text(error)
                                        .font(.callout).foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 65)
                .padding(.top, 42)
                .padding(.bottom, 120)
                // The entire grid keeps the collapsed-rail width throughout
                // the sidebar animation. This layout value is constant;
                // only the presentation transform changes frame by frame.
                .frame(width: layoutWidth, alignment: .leading)
                .scaleEffect(
                    TVHomeNavigationZoom.scale(
                        visibleWidth: viewport.size.width,
                        layoutWidth: layoutWidth
                    ),
                    anchor: .topLeading
                )
                // The transformed scroll content fits the real viewport.
                // Critically, the ScrollView and its clipping/scroll height
                // are NOT scaled: no black strip at the bottom.
                .frame(width: viewport.size.width, alignment: .topLeading)
            }
            .frame(width: viewport.size.width, height: viewport.size.height)
            .background(TTTheme.ink)
            // Crucially, this native preference exists DURING sidebar preview.
            // If enabled only after Right, UIKit has already selected the
            // geometrically closer Continue Watching row; a later task then
            // caused a visible bounce to Recommendations. Keep the preferred
            // saved tile (or first recommendation) ready BEFORE the move.
            .focusScope(homeFocusScope)
            .defaultFocus(
                $focusedVideo,
                headerReturnCardID ?? detailReturnCardID ?? railReturnCardID ?? firstCardID,
                priority: (headerReturnCardID ?? detailReturnCardID ?? railReturnCardID ?? firstCardID) != nil
                    ? .userInitiated : .automatic
            )
            .task(id: focusTransfer?.id) {
                guard resumeRoute == nil, let transfer = focusTransfer,
                      focusRequest >= 0 else { return }
                if transfer.target.hasPrefix("recent-") {
                    scroll.scrollTo("home-continue-watching-row", anchor: .center)
                    // The horizontal reader owns the exact tile transfer.
                } else {
                    scroll.scrollTo(transfer.target, anchor: .center)
                    await Task.yield()
                    guard !Task.isCancelled, focusTransfer == transfer,
                          visibleCardIDs.contains(transfer.target) else { return }
                    resetFocus(in: homeFocusScope)
                }
            }
            .rememberListHeaderFocus($listHeaderFocus,
                context: api.metadataCacheScope + "|home", focusedID: focusedVideo,
                headerFocused: focusedRefresh, visibleIDs: visibleCardIDs)
            // Shared by BOTH sources. No per-card dialog or toast state.
            .modifier(TVHomeMenuPresentation(model: homeMenu))
            .onReceive(TVVideoMutationCenter.shared.$events) { reconcileMutations($0) }
            .onAppear { reconcileMutations(TVVideoMutationCenter.shared.events) }
            .onChange(of: homeMenu.focusRestoreRequest) { _, _ in
                if let id = homeMenu.focusRestoreTarget,
                   visibleCardIDs.contains(id) {
                    if id.hasPrefix("recent-") { requestHomeFocus(id) }
                    else { focusedVideo = id }
                }
            }
            .onChange(of: homeMenu.hiddenRequest?.id) { previous, current in
                // The native alert temporarily owns focus. Restore after it
                // dismisses, not while the deleted tile is still its anchor.
                if previous != nil, current == nil { restorePendingResumeFocus() }
            }
            .task {
                await TVWatchLaterMembership.shared.ensureLoaded(api: api)
            }
            .task {
                async let playlists: Void = TVPlaylistMembership.shared.ensureLoaded(api: api)
                async let favorites: Void = TVFavoriteMembership.shared.ensureLoaded(api: api)
                _ = await (playlists, favorites)
            }
            .task(id: refreshRequest) {
                guard previewVideos == nil, !Task.isCancelled else { return }
                guard !loadedOnce || handledRefreshRequest != refreshRequest else { return }
                await refresh()
                guard !Task.isCancelled else { return }
                loadedOnce = true
                handledRefreshRequest = refreshRequest
            }
            .onChange(of: topShelfSignature) { _, _ in publishTopShelf() }
            .onChange(of: loadingRecent) { _, loading in
                if !loading { publishTopShelf() }
            }
            .onAppear { publishTopShelf() }
            .onChange(of: showRecent) { _, enabled in
                if !enabled { resumeMetadata.stop() }
                if enabled && !historyLoadedOnce && previewVideos == nil {
                    Task { await loadHistory() }
                }
            }
            .onChange(of: showRecommendations) { _, enabled in
                if !enabled {
                    // An intentionally hidden source must never keep Home's
                    // startup focus gate waiting on a request we did not make.
                    recommendationsLoaded = true
                    claimInitialFocus()
                } else if videos.isEmpty && loadedOnce && previewVideos == nil {
                    Task { await reload() }
                }
            }
            .task(id: focusRequest) {
                guard focusRequest > 0,
                      handledFocusRequest != focusRequest else { return }
                handledFocusRequest = focusRequest
                if let saved = railReturnCardID {
                    // Default focus is already installed BEFORE UIKit begins
                    // navigating Right into Home. A later focus assignment
                    // would visibly jump from its geometric first choice.
                    // Check availability only on an explicit rail entry,
                    // never on each ordinary card-to-card focus movement.
                    if visibleCardIDs.contains(saved) {
                        initialFocusPending = false
                        onInitialFocusReady()
                        return
                    }
                    // The saved item was removed/hidden while the menu was
                    // open; retain the original first-card fallback instead.
                    railReturnCardID = nil
                }
                if firstCardID != nil {
                    // The target already exists in the focus tree. Let native
                    // defaultFocus choose it on the original Right/OK event;
                    // assigning focusedVideo from this task afterward was
                    // precisely the visible resume -> recommendation bounce.
                    initialFocusPending = false
                    onInitialFocusReady()
                } else {
                    // Cold/async load only: wait for a focusable video to exist.
                    // No timer or correction when returning to a loaded Home.
                    initialFocusPending = true
                    claimInitialFocus()
                }
            }
            .onChange(of: visibleCardIDs) { previous, ids in
                // Detail pop owns its own original source/order. Do not let
                // an offscreen progress mutation steal focus from the detail.
                guard resumeDetailID == nil else { return }
                if let transfer = focusTransfer, ids.contains(transfer.target),
                   pendingResumeFocus == nil {
                    // A detail callback has already selected the precise
                    // successor. Do not recalculate with a stale menu ID.
                    return
                }
                if pendingResumeFocus != nil {
                    restorePendingResumeFocus()
                } else if initialFocusPending {
                    claimInitialFocus()
                } else {
                    let oldResume = previous.filter { $0.hasPrefix("recent-") }
                    // FocusState may be cleared or already moved by UIKit
                    // after the context menu. Prefer the actual action ID.
                    let removed = [homeMenu.hiddenRequest?.focusID,
                                   homeMenu.lastFocusID, focusedVideo]
                        .compactMap { $0 }
                        .first { oldResume.contains($0) && !ids.contains($0) }
                    if let removed {
                        rememberResumeRemoval(removed, previous: oldResume)
                        restorePendingResumeFocus()
                    } else if let current = focusedVideo, !ids.contains(current) {
                        requestHomeFocus(firstCardID)
                    }
                }
            }
            .onChange(of: resumeRoute) { previous, current in
                guard current == nil, let previous else { return }
                finishResumeRoute(previous)
            }
            .onChange(of: focusedVideo) { _, current in
                #if DEBUG
                guard let transfer = focusTransfer else { return }
                let targetIndex = visibleCardIDs.firstIndex(of: transfer.target) ?? -1
                let actualIndex = current.flatMap { visibleCardIDs.firstIndex(of: $0) } ?? -1
                NSLog("TypeType HOME FOCUS transfer target=%d actual=%d matched=%d",
                      targetIndex, actualIndex, current == transfer.target ? 1 : 0)
                #endif
            }
            .onChange(of: recommendationPagingDemand(items: recommendationItems), initial: true) { _, cursor in
                guard let cursor else { return }
                Task {
                    // Ignore a demand captured before another load advanced
                    // the cursor. The grid's onAppear remains our prefetch.
                    guard nextCursor == cursor else { return }
                    await loadMore()
                }
            }
            .onChange(of: loading) { _, _ in claimInitialFocus() }
            .onChange(of: loadingRecent) { _, _ in claimInitialFocus() }
            .onChange(of: recommendationsLoaded) { _, _ in claimInitialFocus() }
            .onChange(of: historyLoadedOnce) { _, _ in claimInitialFocus() }
            .onExitCommand { handleHomeBack(scroll: scroll) }
            .onDisappear { resumeMetadata.stop() }
        }
        } // GeometryReader: original ScrollView height; zoom its content only.
        // Register on the stable screen outside both lazy collections.
        .navigationDestination(item: $resumeRoute) { route in
            if route.play {
                TVDirectPlaybackDestination(api: api, video: route.video, playbackQueue: nil)
            } else {
                VideoDetailView(api: api, video: route.video,
                    onReturnToList: { prepareResumeReturn(route) },
                    onReturnedVideo: { updateResumeAfterDetail($0) })

            }
        }
    }

    private func openResume(_ video: VideoItem, play: Bool) {
        guard resumeRoute == nil, !TVPlaybackVisibility.shared.isVisible,
              TVPlaylistPopupPresenter.shared.request == nil else { return }
        let route = TVHomeResumeRoute(video: video, play: play,
            originalOrder: visibleRecent.map { cardID($0, resume: true) },
            focusID: cardID(video, resume: true))
        focusTransfer = nil
        pendingResumeFocus = nil
        resumeDetailID = route.focusID
        detailReturnCardID = route.focusID
        resumeDetailShelfSnapshot = play ? nil : visibleRecent
        resumeRoute = route
    }

    private func resumeReturnTarget(_ route: TVHomeResumeRoute) -> String? {
        let remaining = showRecent ? filteredRecent().map { cardID($0, resume: true) } : []
        if remaining.contains(route.focusID) { return route.focusID }
        return TVHomeReturnFocusPolicy.afterRemoving(route.focusID,
            previous: route.originalOrder, remaining: remaining)
            ?? remaining.first ?? firstCardID
    }

    private func prepareResumeReturn(_ route: TVHomeResumeRoute) {
        guard resumeRoute?.id == route.id else { return }
        // Commit the new list before dismissing, without destroying the
        // original focusable Button. SwiftUI can restore that same native
        // control even when its displayed video has changed.
        let target = releaseDetailShelf(route)
        detailReturnCardID = target
        railReturnCardID = target
    }

    private func finishResumeRoute(_ route: TVHomeResumeRoute) {
        // The navigation binding is nil only after its destination is popped,
        // not when the detail temporarily opens a player or another screen.
        if route.play {
            updateResumeAfterDetail(route.video)
            let target = resumeReturnTarget(route)
            resumeDetailID = nil
            pendingResumeFocus = nil
            requestHomeFocus(target)
            return
        }
        // Also handles a system-initiated pop without the detail callback.
        let target = releaseDetailShelf(route)
        resumeDetailID = nil
        pendingResumeFocus = nil
        detailReturnCardID = target
        railReturnCardID = target
        if let target, target == route.focusID,
           resumeIdentities.id(for: route.video.url) != route.focusID {
            // Only a replaced video uses the stable-button handover.
            // Do not reset focus or schedule a competing directional update.
            focusTransfer = nil
            #if DEBUG
            NSLog("TypeType HOME FOCUS detail return preserved native button")
            #endif
        } else {
            // Ordinary detail returns and an empty shelf retain their
            // existing explicit focus path.
            requestHomeFocus(target)
        }
    }

    /// Same identity handover for the native context menu and detail pop.
    /// Must happen before the observable collection loses the origin.
    private func preserveResumeOrigin(_ origin: VideoItem, originalOrder: [String],
                                      remaining: [VideoItem]) -> String? {
        let originID = cardID(origin, resume: true)
        let remainingIDs = remaining.map { cardID($0, resume: true) }
        guard !remainingIDs.contains(originID),
              let target = TVHomeReturnFocusPolicy.afterRemoving(originID,
                  previous: originalOrder, remaining: remainingIDs) ?? remainingIDs.first,
              let successor = remaining.first(where: { cardID($0, resume: true) == target })
        else { return nil }
        return resumeIdentities.replaceOrigin(origin.url, with: successor.url)
    }

    private func prepareMenuWatchedProgress(_ video: VideoItem, _ position: Int64) {
        guard resumeRoute == nil, resumeDetailID == nil, showRecent,
              !TVContinueWatchingPolicy.isEligible(video, positionMs: position,
                  thresholdPercent: contentPreferences.watchedThresholdPercent) else { return }
        let items = visibleRecent
        guard let origin = items.first(where: { $0.url == video.url }) else { return }
        let originID = cardID(origin, resume: true)
        // Do not steal focus if the user moved elsewhere while saving.
        guard focusedVideo == nil || focusedVideo == originID else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let target = preserveResumeOrigin(origin,
                originalOrder: items.map { cardID($0, resume: true) },
                remaining: items.filter { $0.url != video.url }) {
                pendingResumeFocus = nil
                focusTransfer = nil
                detailReturnCardID = target
                railReturnCardID = target
                #if DEBUG
                NSLog("TypeType HOME FOCUS context watched preserved native button")
                #endif
            }
        }
    }

    private func releaseDetailShelf(_ route: TVHomeResumeRoute) -> String? {
        // Idempotent: the detail callback and navigation binding may both
        // arrive. Only the first invocation can replace the origin.
        guard resumeDetailShelfSnapshot != nil else { return resumeReturnTarget(route) }
        let remaining = showRecent ? filteredRecent() : []
        var target = resumeReturnTarget(route)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let preserved = preserveResumeOrigin(route.video,
                originalOrder: route.originalOrder, remaining: remaining) {
                target = preserved
                #if DEBUG
                NSLog("TypeType HOME FOCUS reused removed origin button for surviving neighbor")
                #endif
            }
            resumeDetailShelfSnapshot = nil
        }
        return target
    }

    /// The two Home video sources use different native layouts, but both
    /// retain a stable equatable snapshot and shared lightweight menu host.
    /// .equatable() prevents rebuilding the entire lazy card factory when
    /// @FocusState changes, while each tile's own focus binding and badges
    /// continue updating normally. Never compare closure identities.
    private func videoCollection(_ items: [VideoItem], resume: Bool,
                                 scroll: ScrollViewProxy) -> some View {
        let snapshot = TVHomeCollectionSnapshot(
            items: items, scope: api.metadataCacheScope, resume: resume,
            columns: columns.count,
            canLoadMore: resume
                ? (historyHasMore && !loadingRecent && !historyLoadingMore)
                : canAutomaticallyPageRecommendations
        )
        return TVHomeBaselineVideoCollection(
            snapshot: snapshot, api: api, focus: $focusedVideo,
            homeMenu: homeMenu,
            onRevealMenu: { id in
                focusTransfer = nil
                detailReturnCardID = nil
                railReturnCardID = id
                onRevealMenu()
            },
            onReturnToList: { id, _ in
                // Recommendations keep their ordinary link/return path.
                let target = visibleCardIDs.contains(id) ? id : firstCardID
                detailReturnCardID = target
                railReturnCardID = target
                focusedVideo = target
            },
            onReturnedVideo: { updateResumeAfterDetail($0) },
            onApproachEnd: {
                Task {
                    if resume { await loadMoreHistory() }
                    else { await loadMore() }
                }
            },
            onResumeAppear: { index, items in
                guard previewVideos == nil else { return }
                resumeMetadata.cardAppeared(
                    at: index, visibleHistory: items, api: api,
                    onBatch: { details in applyResumeMetadata(details) }
                )
            },
            onResumeDisappear: { video in
                resumeMetadata.disappear(video)
            },
            onOpenResume: openResume,
            beforeWatchedProgress: prepareMenuWatchedProgress,
            onNavigation: {
                // Clear a completed explicit transfer on the next real move.
                if focusTransfer != nil { focusTransfer = nil }
                if resume { resumeMetadata.noteNavigation() }
            },
            transfer: focusTransfer,
            headerReturnID: listHeaderFocus.target(in: items.map { cardID($0, resume: resume) }),
            resumeIdentities: resume ? resumeIdentities : TVHomeResumeFocusIdentity()
        )
        .equatable()
    }

    // Local SABR/HLS progress is recorded on player stop. Promote just this
    // video into Continue Watching, without fetching /history or touching
    // Home recommendations. No change is emitted when progress is unchanged.
    @MainActor
    private func updateResumeAfterDetail(_ video: VideoItem) {
        guard previewVideos == nil, showRecent else { return }
        let updated = TVContinueWatchingLocalUpdate.applying(
            recentVideos, video: video,
            positionMs: TVLocalProgress.shared.position(for: video.url),
            thresholdPercent: contentPreferences.watchedThresholdPercent
        )
        guard updated != recentVideos else { return }
        recentVideos = updated
        resumeMetadata.reconcile(with: updated)
    }

    @MainActor
    private func claimInitialFocus() {
        guard initialFocusPending, focusRequest > 0 else { return }
        if let firstCardID {
            initialFocusPending = false
            // Re-enter the exact row/card we left; use the first only if
            // that video disappeared from the newly loaded collection.
            focusedVideo = TVHomeReturnFocusPolicy.target(
                saved: railReturnCardID,
                visibleIDs: Set(visibleCardIDs),
                fallback: firstCardID
            )
            onInitialFocusReady()
        } else if recommendationsLoaded &&
                  (!showRecent || (!loadingRecent && historyLoadedOnce)) {
            initialFocusPending = false
            // A successful empty feed and an offline feed both have no
            // video target. Hand focus to the actual native Refresh button.
            focusedRefresh = true
            onInitialFocusReady()
        }
    }

    @MainActor
    private func handleHomeBack(scroll: ScrollViewProxy) {
        guard let firstCardID else { onRevealMenu(); return }
        if focusedVideo == firstCardID {
            detailReturnCardID = nil
            railReturnCardID = firstCardID
            onRevealMenu()
        } else {
            detailReturnCardID = firstCardID
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                scroll.scrollTo(
                    firstCardID.hasPrefix("recent-")
                        ? "home-continue-watching-row" : firstCardID,
                    anchor: .center
                )
                focusedVideo = firstCardID
            }
        }
    }

    @MainActor
    private func reconcileMutations(_ events: [TVVideoMutationCenter.Event]) {
        let pending = events.filter {
            $0.id > mutationCursor.lastID && $0.accountScope == api.metadataCacheScope
        }
        mutationCursor.lastID = max(mutationCursor.lastID, events.last?.id ?? 0)
        guard !pending.isEmpty else { return }
        if videos.contains(where: { item in pending.contains { $0.removes(item) } }) {
            videos.removeAll { item in pending.contains { $0.removes(item) } }
        }
        if pending.contains(where: { $0.kind == .historyRemoved }) {
            // Do not keep an offset from before the server removed all
            // viewings. A pending page must not resurrect the deleted row.
            let restart = loadingRecent
            let more = historyHasMore || historyLoadingMore
            historyRequestID = UUID()
            let revision = historyRequestID
            historyOffset = 0
            historyHasMore = more
            historyLoadingMore = false
            if restart {
                loadingRecent = false
                Task { @MainActor in
                    guard historyRequestID == revision else { return }
                    await loadHistory()
                }
            }
        }
        let updated = recentVideos.filter { item in
            !pending.contains { $0.removes(item) || $0.removesFromHistory(item) }
        }
            .map { item in
                pending.reduce(item) { row, event in event.applyingHidden(to: row, place: .continueWatching) }
            }
        if updated != recentVideos {
            let previous = visibleRecent.map { cardID($0, resume: true) }
            // A context menu can clear FocusState before its async mutation
            // returns. Use the actual action origin, not a stale restore ID.
            let removedTarget = homeMenu.hiddenRequest?.focusID ?? homeMenu.lastFocusID ?? focusedVideo
            recentVideos = updated
            let remaining = visibleRecent.map { cardID($0, resume: true) }
            if resumeDetailID == nil, let removedTarget, previous.contains(removedTarget),
               !remaining.contains(removedTarget) {
                rememberResumeRemoval(removedTarget, previous: previous)
            }
            resumeMetadata.reconcile(with: recentVideos)
            publishTopShelf()
        }
    }

    private func rememberResumeRemoval(_ id: String, previous: [String]) {
        pendingResumeFocus = id
        resumeOrderBeforeRemoval = previous
        let remaining = visibleRecent.map { cardID($0, resume: true) }
        let target = TVHomeReturnFocusPolicy.afterRemoving(id,
            previous: previous, remaining: remaining) ?? remaining.first ?? firstCardID
        // Native default focus must already point at the replacement when
        // the alert or pushed detail releases the focus engine.
        detailReturnCardID = target
        railReturnCardID = target
    }

    private func restorePendingResumeFocus() {
        guard resumeDetailID == nil, let id = pendingResumeFocus,
              homeMenu.hiddenRequest == nil else { return }
        let remaining = visibleRecent.map { cardID($0, resume: true) }
        let target = remaining.contains(id) ? id :
            TVHomeReturnFocusPolicy.afterRemoving(id, previous: resumeOrderBeforeRemoval,
                                                  remaining: remaining)
            ?? remaining.first ?? firstCardID
        #if DEBUG
        NSLog("TypeType HOME FOCUS removal oldIndex=%d targetIndex=%d remaining=%d",
              resumeOrderBeforeRemoval.firstIndex(of: id) ?? -1,
              target.flatMap { remaining.firstIndex(of: $0) } ?? -1,
              remaining.count)
        #endif
        pendingResumeFocus = nil
        requestHomeFocus(target)
    }

    private func requestHomeFocus(_ target: String?) {
        detailReturnCardID = target
        railReturnCardID = target
        if let target {
            focusedRefresh = false
            focusTransfer = TVHomeFocusTransfer(target: target)
        } else {
            focusTransfer = nil
            focusedVideo = nil
            focusedRefresh = true
        }
    }

    @MainActor
    private func refresh(forceCheck: Bool = false) async {
        guard !refreshing, !loading, !loadingMore, !loadingRecent,
              !historyLoadingMore else { return }
        refreshing = true
        defer { refreshing = false }
        // Confirm reachability before waiting on several slow data requests
        // or showing an empty recommendation collection. On normal startup
        // the browse shell shares this same lightweight check.
        let available = await TVServerAvailability.shared.check(api: api, force: forceCheck)
        guard !Task.isCancelled else { return }
        serverUnavailable = !available
        guard available else {
            error = TVL10n.value("home.offlineHelp")
            recentError = TVL10n.value("home.serverUnavailable")
            recentNeedsLogin = false
            recommendationsLoaded = true
            historyLoadedOnce = true
            TVTopShelfPublisher.shared.serverUnavailable(api: api, unauthorized: false)
            claimInitialFocus()
            return
        }
        await contentPreferences.ensureLoaded(api: api)
        guard !Task.isCancelled else { return }
        if !showRecommendations {
            // Honor the setting without ever querying /recommendations/home.
            recommendationsLoaded = true
        }
        if showRecent && showRecommendations {
            async let recommendations: Void = reload()
            async let history: Void = loadHistory()
            _ = await (recommendations, history)
        } else if showRecent {
            await loadHistory()
        } else if showRecommendations {
            await reload()
        }
    }

    // One data mutation per idle metadata batch. This runs only after
    // background extraction and never from the focus/event rendering path.
    @MainActor
    private func applyResumeMetadata(_ details: [String: StreamInfo]) {
        guard !details.isEmpty, showRecent else { return }
        let updated = recentVideos.map { video in
            guard let stream = details[TVHistoryDeduplicator.key(for: video)] else {
                return video
            }
            return TVVideoMetadata.merged(video, stream: stream)
        }
        if updated != recentVideos { recentVideos = updated }
    }

    @MainActor
    private func reload() async {
        guard !loading else { return }
        loading = true
        error = nil
        pageError = nil
        // Keep the old cursor until the replacement feed succeeds. A
        // transient refresh failure must not disable paging existing cards.
        defer {
            loading = false
            if !Task.isCancelled { recommendationsLoaded = true }
        }
        #if DEBUG
        if api.origin.host == "preview.invalid" {
            videos = TVShowcaseFixtures.videos
            return
        }
        #endif
        do {
            let batch = try await TVHomePagingPolicy.collect(
                after: nil,
                isVisible: { !contentPreferences.displayed($0).isEmpty },
                mayFetchAnother: {
                    TVHomeMemoryPagingPolicy.allowsNextPage(
                        source: "recommendations", loadedItems: videos.count
                    )
                },
                fetch: { try await api.home(cursor: $0) }
            )
            try Task.checkCancellation()
            serverUnavailable = false
            videos = batch.items
            nextCursor = batch.nextCursor
            automaticPagingPaused = !batch.hasVisibleItems && batch.nextCursor != nil
            if batch.deferredByMemory { pageError = TVL10n.value("home.pagingMemory") }
            // Publication/view fields already arrived in the feed. Reuse
            // them before progress/batch, so matching history cards can
            // discard queued stream metadata lookups as early as possible.
            let updated = TVVideoMetadata.reusingRecommendationMetadata(
                recentVideos, from: batch.items
            )
            if updated != recentVideos {
                recentVideos = updated
                resumeMetadata.reconcile(with: updated)
            }
            let enriched = await api.withProgress(batch.items)
            guard !Task.isCancelled else { return }
            videos = enriched
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            // A provider or account error is not automatically an outage.
            if TVServerAvailability.warrantsProbe(error) ||
                [502, 503, 504].contains(TVServerErrorMapping.httpStatus(error) ?? 0) {
                let available = await TVServerAvailability.shared.check(api: api, force: true)
                guard !Task.isCancelled else { return }
                serverUnavailable = !available
            }
            self.error = error.localizedDescription
        }
    }

    @MainActor
    private func loadMore(manual: Bool = false) async {
        guard previewVideos == nil, showRecommendations, !refreshing,
              !loading, !loadingMore, let cursor = nextCursor,
              manual || canAutomaticallyPageRecommendations else { return }
        guard TVHomeMemoryPagingPolicy.allowsNextPage(
            source: "recommendations", loadedItems: videos.count
        ) else {
            // Keep the cursor and existing cards; no silent dead end.
            pageError = TVL10n.value("home.pagingMemory")
            return
        }
        loadingMore = true
        pageError = nil
        defer { loadingMore = false }
        do {
            let batch = try await TVHomePagingPolicy.collect(
                after: cursor, existingURLs: Set(videos.map(\.url)),
                isVisible: { !contentPreferences.displayed($0).isEmpty },
                mayFetchAnother: {
                    TVHomeMemoryPagingPolicy.allowsNextPage(
                        source: "recommendations", loadedItems: videos.count
                    )
                },
                fetch: { try await api.home(cursor: $0) }
            )
            try Task.checkCancellation()
            guard nextCursor == cursor else { return }
            // One progress batch and one grid append even if hidden or
            // duplicate-only server pages had to be traversed first.
            let enriched = await api.withProgress(batch.items)
            // A manual refresh or another navigation may invalidate this
            // request while the progress/batch endpoint is in flight.
            guard !Task.isCancelled, !loading, nextCursor == cursor else { return }
            nextCursor = batch.nextCursor
            automaticPagingPaused = !batch.hasVisibleItems && batch.nextCursor != nil
            if batch.deferredByMemory { pageError = TVL10n.value("home.pagingMemory") }
            if !enriched.isEmpty { videos.append(contentsOf: enriched) }
            // Paginated recommendations may match older resume entries.
            let updated = TVVideoMetadata.reusingRecommendationMetadata(
                recentVideos, from: enriched
            )
            if updated != recentVideos {
                recentVideos = updated
                resumeMetadata.reconcile(with: updated)
            }
        } catch is CancellationError {
            return
        } catch {
            pageError = error.localizedDescription
        }
    }

    // History is entirely opt-in. Its data source is independent of
    // recommendation pagination and never causes a per-card network call.
    @MainActor
    private func loadHistory() async {
        guard previewVideos == nil && showRecent && !loadingRecent else { return }
        let request = UUID()
        historyRequestID = request
        loadingRecent = true
        historyHasMore = false
        defer {
            if historyRequestID == request {
                loadingRecent = false
                if !Task.isCancelled { historyLoadedOnce = true }
            }
        }
        do {
            let page = try await api.historyResultPage(offset: 0, limit: historyPageSize)
            let raw = page.items
            guard !Task.isCancelled && historyRequestID == request else { return }
            let unique = TVHistoryDeduplicator.unique(raw)
            let enriched = await api.withProgress(unique)
            guard !Task.isCancelled && historyRequestID == request else { return }
            recentVideos = TVVideoMetadata.reusingRecommendationMetadata(
                enriched, from: videos
            )
            resumeMetadata.reconcile(with: recentVideos)
            // Do not wait for LazyHStack.onAppear. The first visible cards
            // and three lookahead cards can start fetching as soon as the
            // history/progress response is ready, even before TV focus moves.
            resumeMetadata.prime(
                visibleHistory: filteredRecent(), api: api,
                onBatch: { details in applyResumeMetadata(details) }
            )
            historyOffset = raw.count
            historyHasMore = page.hasMore(offset: 0, limit: historyPageSize)
            recentNeedsLogin = false
            recentError = nil
            TVTopShelfPublisher.shared.serverRecovered(api: api)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, historyRequestID == request else { return }
            // Preserve a previously loaded shelf through a transient error.
            // A retry refreshes both Home sources.
            if recentVideos.isEmpty {
                historyOffset = 0
                historyHasMore = false
            }
            let status = TVServerErrorMapping.httpStatus(error)
            recentNeedsLogin = status == 401 || status == 403
            recentError = recentNeedsLogin ? nil : error.localizedDescription
            TVTopShelfPublisher.shared.serverUnavailable(
                api: api, unauthorized: recentNeedsLogin
            )
        }
    }

    @MainActor
    private func loadMoreHistory() async {
        guard previewVideos == nil && showRecent && historyHasMore &&
              !loadingRecent && !historyLoadingMore else { return }
        guard TVHomeMemoryPagingPolicy.allowsNextPage(
            source: "continue-watching", loadedItems: recentVideos.count
        ) else { return }
        let request = historyRequestID
        historyLoadingMore = true
        defer {
            if historyRequestID == request { historyLoadingMore = false }
        }
        do {
            var offset = historyOffset
            var hasMore = historyHasMore
            var fresh: [VideoItem] = []
            // Multiple raw history events may describe the same video.
            // Do not replace the existing shelf or repeatedly fetch its
            // membership/metadata when paginating over duplicates.
            for _ in 0..<10 {
                let page = try await api.historyResultPage(
                    offset: offset, limit: historyPageSize
                )
                try Task.checkCancellation()
                guard historyRequestID == request else { return }
                hasMore = page.hasMore(offset: offset, limit: historyPageSize)
                offset += page.items.count
                fresh = TVHistoryDeduplicator.appendUnique(
                    page.items, to: recentVideos
                )
                if !fresh.isEmpty || !hasMore { break }
            }
            historyOffset = offset
            historyHasMore = hasMore
            guard !fresh.isEmpty else { return }
            let enriched = await api.withProgress(fresh)
            guard !Task.isCancelled && historyRequestID == request else { return }
            recentVideos.append(contentsOf:
                TVVideoMetadata.reusingRecommendationMetadata(enriched, from: videos)
            )
            resumeMetadata.reconcile(with: recentVideos)
        } catch is CancellationError {
            return
        } catch {
            guard historyRequestID == request else { return }
            historyHasMore = false
            let status = TVServerErrorMapping.httpStatus(error)
            TVTopShelfPublisher.shared.serverUnavailable(
                api: api, unauthorized: status == 401 || status == 403
            )
        }
    }

}

/// Metadata is primed from Home's loaded history, not by cell appearance.
/// LazyHStack.onAppear is only needed when scrolling to additional videos.
enum TVHomeResumeMetadataPolicy {
    static let visibleCards = 4
    static let preloadCards = 3
    static let maxTrackedCards = visibleCards + preloadCards
    static func needsLookup(_ video: VideoItem) -> Bool {
        video.viewCount == nil || (video.viewCount ?? -1) <= 0 ||
            TVVideoMetadata.publicationDate(for: video) == nil
    }
}

@MainActor
final class TVHomeResumeMetadataLoader {
    private struct Request {
        let key: String
        let video: VideoItem
    }

    private let fetch: @MainActor (VideoItem, TypeTypeAPI) async -> StreamInfo?
    private var scope = ""
    private var generation = 0
    private var activeKeys: [String] = []
    private var pending: [Request] = []
    private var attempted = Set<String>()
    // Keep metadata for the tiny visible window across history refreshes.
    // The global TVStreamMetadataCache provides the broader 128-entry cache.
    private var known: [String: StreamInfo] = [:]
    private var completed: [String: StreamInfo] = [:]
    // Three bounded concurrent lookups from the existing stream cache.
    // No startup timer, SwiftUI per-card task or observer.
    private var inFlight: [String: Task<Void, Never>] = [:]
    private var flushTask: Task<Void, Never>?
    private var lastNavigation = Date.distantPast
    private var onBatch: (@MainActor ([String: StreamInfo]) -> Void)?

    init(fetch: @escaping @MainActor (VideoItem, TypeTypeAPI) async -> StreamInfo? = {
        video, api in
        await TVStreamMetadataCache.shared.details(for: video, api: api)
    }) {
        self.fetch = fetch
    }

    // Called after initial /history and progress enrichment; works even
    // when SwiftUI has not emitted a single LazyHStack.onAppear event.
    func prime(visibleHistory: [VideoItem], api: TypeTypeAPI,
               onBatch: @escaping @MainActor ([String: StreamInfo]) -> Void) {
        for video in visibleHistory.prefix(TVHomeResumeMetadataPolicy.maxTrackedCards) {
            appear(video: video, api: api, onBatch: onBatch)
        }
    }

    // Scrolling extends the already-prefetched window by three more
    // candidates. Before the first seven have appeared, no extra work is
    // scheduled: the initial prime() already handles that entire window.
    func cardAppeared(at index: Int, visibleHistory: [VideoItem], api: TypeTypeAPI,
                      onBatch: @escaping @MainActor ([String: StreamInfo]) -> Void) {
        guard index >= 0, index < visibleHistory.count else { return }
        let count = index < TVHomeResumeMetadataPolicy.maxTrackedCards
            ? 1 : TVHomeResumeMetadataPolicy.preloadCards + 1
        for video in visibleHistory.dropFirst(index).prefix(count) {
            appear(video: video, api: api, onBatch: onBatch)
        }
    }

    func appear(video: VideoItem, api: TypeTypeAPI,
                onBatch: @escaping @MainActor ([String: StreamInfo]) -> Void) {
        let nextScope = api.metadataCacheScope
        if scope != nextScope {
            stop()
            scope = nextScope
        }
        self.onBatch = onBatch
        let key = TVHistoryDeduplicator.key(for: video)
        // A prefetched card may later receive onAppear. Do not reorder
        // it and evict another visible card just for that appearance event.
        if !activeKeys.contains(key) { activeKeys.append(key) }
        // Keep just four visible cards plus three forward candidates.
        while activeKeys.count > TVHomeResumeMetadataPolicy.maxTrackedCards {
            let discarded = activeKeys.removeFirst()
            pending.removeAll { $0.key == discarded }
            completed[discarded] = nil
            known[discarded] = nil
        }
        guard TVHomeResumeMetadataPolicy.needsLookup(video) else {
            pending.removeAll { $0.key == key }
            completed[key] = nil
            return
        }
        if let cached = known[key] {
            completed[key] = cached
            scheduleFlush()
            return
        }
        guard !attempted.contains(key), !pending.contains(where: { $0.key == key }) else {
            return
        }
        pending.append(Request(key: key, video: video))
        start(api: api)
    }

    func disappear(_ video: VideoItem) {
        let key = TVHistoryDeduplicator.key(for: video)
        activeKeys.removeAll { $0 == key }
        pending.removeAll { $0.key == key }
        completed[key] = nil
    }

    func reconcile(with history: [VideoItem]) {
        let complete = Set(history.filter { !TVHomeResumeMetadataPolicy.needsLookup($0) }
            .map { TVHistoryDeduplicator.key(for: $0) })
        pending.removeAll { complete.contains($0.key) }
        for key in complete { completed[key] = nil }
        // History refreshes do not promise metadata. Reapply just the small
        // visible cache without fetching or depending on cell reappearance.
        for row in history where TVHomeResumeMetadataPolicy.needsLookup(row) {
            let key = TVHistoryDeduplicator.key(for: row)
            if activeKeys.contains(key), let details = known[key] {
                completed[key] = details
            }
        }
        scheduleFlush()
    }

    func noteNavigation() {
        // Plain reference mutation, no @Published, @State or new Task.
        lastNavigation = Date()
    }

    func stop() {
        generation &+= 1
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
        activeKeys.removeAll()
        attempted.removeAll()
        known.removeAll()
        completed.removeAll()
        onBatch = nil
        scope = ""
    }

    private func start(api: TypeTypeAPI) {
        // Loading starts immediately from the /history completion, not
        // from a remote movement or a 350-ms grace period.
        fillSlots(api: api)
    }

    private func fillSlots(api: TypeTypeAPI) {
        // The shared TVStreamMetadataCache already caps total stream
        // extractions at three. This view also caps its own outstanding work
        // at three, instead of awaiting each lookup sequentially.
        while inFlight.count < 3 && !pending.isEmpty {
            let request = pending.removeFirst()
            guard activeKeys.contains(request.key),
                  !attempted.contains(request.key) else { continue }
            attempted.insert(request.key)
            let expected = generation
            inFlight[request.key] = Task(priority: .utility) { [weak self] in
                guard let self, self.generation == expected else { return }
                // A cell can disappear before this task gets CPU time.
                // Free its reserved slot instead of permanently stalling
                // the remaining visible window.
                guard !Task.isCancelled,
                      self.activeKeys.contains(request.key) else {
                    self.inFlight[request.key] = nil
                    self.attempted.remove(request.key)
                    self.fillSlots(api: api)
                    return
                }
                // The await suspends this task, not the Home render or the
                // other two lookups. Identical URLs share the existing cache.
                let details = await self.fetch(request.video, api)
                guard self.generation == expected else { return }
                self.inFlight[request.key] = nil

                if !Task.isCancelled {
                    if let details, self.activeKeys.contains(request.key) {
                        self.known[request.key] = details
                        self.completed[request.key] = details
                        self.scheduleFlush()
                    } else if !self.activeKeys.contains(request.key) {
                        // A recycled/offscreen tile is eligible on re-entry.
                        self.attempted.remove(request.key)
                    }
                }

                // Refill only a released slot. A single slow server request
                // cannot block metadata for the other visible cards.
                self.fillSlots(api: api)
            }
        }
    }

    private func scheduleFlush() {
        guard !completed.isEmpty, flushTask == nil else { return }
        let expected = generation
        flushTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, self.generation == expected else {
                return
            }
            // Do not invalidate EquatableView while the remote is moving.
            // Navigation just updates a timestamp; only this one task waits.
            while self.generation == expected && !Task.isCancelled &&
                  Date().timeIntervalSince(self.lastNavigation) < 0.55 {
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard self.generation == expected && !Task.isCancelled else { return }
            let batch = self.completed.filter { self.activeKeys.contains($0.key) }
            self.completed.removeAll()
            self.flushTask = nil
            if !batch.isEmpty {
                self.onBatch?(batch)
            }
        }
    }
}

