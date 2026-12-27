import SwiftUI

/// Compact second rail immediately to the right of the global navigation.
/// Once a library tab is selected the content area remains fully available
/// for a four-column video grid, just like the Android TV two-rail layout.
private enum TVLibraryDestination: Hashable {
    case standard(TVLibrarySection)
    case playlist(String)

    var emptyMessage: String {
        switch self {
        case .standard(let section): return section.emptyMessage
        case .playlist: return TVL10n.value("remote.playlistEmpty")
        }
    }
}

private struct TVLibraryLoadKey: Equatable {
    let destination: TVLibraryDestination
    let initialLoadFinished: Bool
}

struct TVLibraryRemovalFocus: Equatable {
    private(set) var focusIDsByURL: [String: String] = [:]
    private var removedTargets: [String: String] = [:]
    private var removedIDs = Set<String>()

    func knows(_ id: String, visibleIDs: [String]) -> Bool {
        visibleIDs.contains(id) || removedIDs.contains(id) || removedTargets[id] != nil
    }

    func id(for url: String) -> String { focusIDsByURL[url] ?? url }

    func target(for origin: String, visibleIDs: [String]) -> String? {
        var candidate = origin
        var visited = Set<String>()
        while visited.insert(candidate).inserted {
            if visibleIDs.contains(candidate) { return candidate }
            guard let next = removedTargets[candidate] else { break }
            candidate = next
        }
        return visibleIDs.first
    }

    mutating func remove(previousURLs: [String], remainingURLs: [String],
                         originID: String?) -> String? {
        let previous = previousURLs.map { id(for: $0) }
        let remaining = remainingURLs.map { id(for: $0) }
        let remainingSet = Set(remaining)
        // Find right-hand successors first, then left-hand predecessors
        // for trailing removals. Each list is traversed at most twice.
        var next: String?
        for id in previous.reversed() {
            if remainingSet.contains(id) { next = id }
            else {
                removedIDs.insert(id)
                removedTargets[id] = next
            }
        }
        var prior: String?
        for id in previous {
            if remainingSet.contains(id) { prior = id }
            else if removedTargets[id] == nil { removedTargets[id] = prior ?? remaining.first }
        }
        guard let originID, previous.contains(originID),
              !remainingSet.contains(originID) else { return nil }
        guard let successor = removedTargets[originID],
              let successorURL = remainingURLs.first(where: { id(for: $0) == successor }),
              let removedURL = previousURLs.first(where: { id(for: $0) == originID })
        else { return nil }
        // Keep the focus key and actual lazy-grid child identity stable.
        // Re-additions of the removed video cannot reuse the same key.
        focusIDsByURL[removedURL] = "library-slot-" + UUID().uuidString
        focusIDsByURL[successorURL] = originID
        removedTargets[successor] = originID
        removedTargets[originID] = nil
        return originID
    }
}

struct LibraryView: View {
    let api: TypeTypeAPI
    var fixedLayoutWidth: CGFloat?
    var preferPlaylists = false
    var focusRequest = 0
    var onRevealMenu: () -> Void = {}

    @State private var handledFocusRequest: Int?
    @State private var lastLoadedDestination: TVLibraryDestination?
    @State private var initialLoadStarted = false
    @State private var initialLoadFinished = false
    // Set synchronously as the detail dismisses, before tvOS chooses its
    // next native focus target; does not trigger a second grid reload.
    @State private var detailReturnVideoID: String?
    @State private var backToFirstRequest = 0
    @State private var railReturnVideoID: String?
    @State private var mutationCursor = TVVideoMutationCursor()
    @State private var removalFocus = TVLibraryRemovalFocus()
    @State private var selected: TVLibraryDestination = .standard(.watchLater)
    @State private var layout = TVLibraryLayout(items: [])
    @State private var layoutLoaded = false
    @State private var editingLayout = false
    @State private var layoutReturnDestination: TVLibraryDestination?
    @FocusState private var focusedLayout: Bool
    private var canEditLayout: Bool {
        #if DEBUG
        if api.origin.host == "preview.invalid" { return true }
        #endif
        return layoutLoaded && !api.isGuestSession
    }
    private var visibleLayoutRows: [TVLibraryLayoutItem] {
        #if DEBUG
        if api.origin.host == "preview.invalid" { return layout.rows.filter(\.visible) }
        #endif
        return api.isGuestSession ? TVLibraryLayout.defaults.filter { $0.id != "dislikes" } :
            layout.rows.filter(\.visible)
    }
    private var visibleDestinations: [TVLibraryDestination] {
        visibleLayoutRows.flatMap { row -> [TVLibraryDestination] in
            if row.id == "playlists" { return playlists.map { .playlist($0.id) } }
            return TVLibrarySection(rawValue: row.id).map { [.standard($0)] } ?? []
        }
    }
    @FocusState private var focusedDestination: TVLibraryDestination?
    // Only Up/Down moves already within this rail may visually follow the
    // native focus. Left from content is pinned to the selected destination.
    @State private var railBrowsingVertically = false
    @StateObject private var videoMenu = TVHomeMenuCoordinator()
    @FocusState private var focusedVideoURL: String?
    @FocusState private var focusedRefresh: Bool
    @FocusState private var focusedPlayAll: Bool
    @State private var listHeaderFocus = TVListHeaderFocusMemory()
    private var headerReturnVideoID: String? {
        listHeaderFocus.target(in: visibleIDs)
    }
    private var headerHasFocus: Bool {
        focusedPlayAll || focusedRefresh || focusedEditPlaylist || focusedDeletePlaylist ||
            focusedHistorySearch || focusedHistorySubmit || focusedHistoryClear
    }
    @FocusState private var focusedEditPlaylist: Bool
    @FocusState private var focusedDeletePlaylist: Bool
    @State private var playlists: [TVPlaylistDTO] = []
    @State private var firstPlaylistSelectionPending = true
    @State private var editPlaylistID: String?
    @State private var playlistToDelete: String?
    @State private var mutationError: String?
    @State private var savingPlaylist = false
    @State private var videos: [VideoItem] = []
    @ObservedObject private var contentPreferences = TVContentPreferences.shared
    private var visibleVideos: [VideoItem] {
        contentPreferences.withoutHiddenLivestreams(videos)
    }
    private var visibleIDs: [String] {
        visibleVideos.map { removalFocus.id(for: $0.url) }
    }
    private var preferredVideoID: String? {
        guard let saved = headerReturnVideoID ?? detailReturnVideoID ?? railReturnVideoID,
              visibleIDs.contains(saved) else { return nil }
        return saved
    }
    // A rail entry has its own native target, independent of the last
    // focused search/header control or a detail presentation.
    @State private var railEntryVideoID: String?
    private var contentDefaultVideoID: String? {
        guard !loading, lastLoadedDestination == selected else { return nil }
        return railEntryVideoID ?? preferredVideoID ??
            (focusedDestination == nil ? nil : visibleVideos.first.map { removalFocus.id(for: $0.url) })
    }
    @State private var statusMessage: String?
    @State private var railError: String?
    @State private var loading = false
    @State private var focusContentAfterLoad = false
    @State private var contentFocusRevision = 0
    @State private var handledContentFocusRevision = 0
    @Namespace private var contentFocusScope
    @Environment(\.resetFocus) private var resetFocus
    @State private var libraryRequestID = UUID()
    @State private var historyPagination = TVHistoryPagination()
    @State private var historyLoadingMore = false
    @State private var historyPageError: String?
    @State private var historySearchInput = ""
    @State private var historySearch = ""
    @FocusState private var focusedHistorySearch: Bool
    @FocusState private var focusedHistorySubmit: Bool
    @FocusState private var focusedHistoryClear: Bool
    private let historyPageSize = 100
    #if DEBUG
    private var historyFocusPreview: Bool {
        api.origin.host == "preview.invalid" &&
            ProcessInfo.processInfo.arguments.contains("-TypeTypeTVPreviewHistory")
    }
    #endif
    private var canSearchHistory: Bool {
        #if DEBUG
        if historyFocusPreview { return true }
        #endif
        return !api.isGuestSession
    }
    @State private var title = TVL10n.value("library.watchLater")
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 25), count: 4)

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            secondaryRail
                .frame(width: 240)
                .environment(\.isFocusEffectEnabled, false)
                .focusEffectDisabled(true)
                .focusSection()
                // Enter the currently selected library destination directly;
                // no Task.yield correction after tvOS chose a neighbor.
                .defaultFocus(
                    $focusedDestination, selected, priority: .userInitiated
                )
            GeometryReader { viewport in
            // Keep the library subrail in its original 240pt slot. Only
            // its neighboring video content visually scales as the global
            // sidebar expands, never the library's own navigation controls.
            let layoutWidth = max(0, (fixedLayoutWidth ??
                (viewport.size.width + 260)) - 260)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 23) {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("library.kicker")
                                .font(.caption.bold()).tracking(1.5)
                                .foregroundStyle(TTTheme.accent)
                            Text(title)
                                .font(.system(size: 35, weight: .bold))
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(TVL10n.formatted("common.videoCount", visibleVideos.count))
                            .font(.callout)
                            .foregroundStyle(TTTheme.muted)
                        if let queue = playbackQueue, !queue.isEmpty {
                            NavigationLink {
                                TVPlaylistPlaybackView(api: api, videos: queue)
                            } label: {
                                Label("playlist.playAll", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .focused($focusedPlayAll)
                            .accessibilityIdentifier("library-play-all")
                        }
                        Button {
                            Task { await refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .disabled(loading)
                        .focused($focusedRefresh)
                        .accessibilityIdentifier("library-refresh")
                        if case .playlist(let id) = selected {
                            Button {
                                editPlaylistID = id
                            } label: {
                                Label("action.renamePlaylist", systemImage: "pencil")
                            }
                            .buttonStyle(.bordered)
                            .disabled(savingPlaylist)
                            .focused($focusedEditPlaylist)
                            Button(role: .destructive) {
                                playlistToDelete = id
                            } label: {
                                Label("action.deletePlaylist", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .disabled(savingPlaylist)
                            .focused($focusedDeletePlaylist)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .focusSection()
                    if selected == .standard(.history), canSearchHistory {
                        HStack(spacing: 16) {
                            TextField("library.searchHistory", text: $historySearchInput)
                                .focused($focusedHistorySearch)
                                .autocorrectionDisabled()
                                .onSubmit { submitHistorySearch() }
                            Button("nav.search") { submitHistorySearch() }
                                .buttonStyle(.bordered)
                                .focused($focusedHistorySubmit)
                            // Keep the control mounted even after clearing, so
                            // the native focus engine does not lose its target.
                            Button {
                                historySearchInput = ""
                                submitHistorySearch()
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("library.clearHistorySearch")
                            .focused($focusedHistoryClear)
                        }
                        .focusSection()
                    }
                    if selected == .standard(.history), !historySearch.isEmpty,
                       !loading, statusMessage == nil {
                        TVSearchResultSummary(query: historySearch,
                            serverTotal: historyPagination.totalCount, loaded: visibleVideos.count)
                        .accessibilityIdentifier("history-search-status")
                    }
                    if let mutationError {
                        Text(mutationError).font(.callout)
                            .foregroundStyle(.orange).lineLimit(2)
                    }
                    if loading {
                        TVPulsingPlaceholder()
                            .frame(maxWidth: .infinity, minHeight: 230)
                    } else if let statusMessage {
                        TVContentMessage(
                            symbol: "wifi.exclamationmark",
                            title: selected == .standard(.history) && !historySearch.isEmpty
                                ? TVL10n.value("library.historySearchFailed") : statusMessage,
                            detail: selected == .standard(.history) && !historySearch.isEmpty
                                ? statusMessage : TVL10n.value("library.loadHelp"),
                            action: {
                                Task {
                                    if selected == .standard(.history) && !historySearch.isEmpty {
                                        await loadSelected()
                                    } else {
                                        await refresh()
                                    }
                                }
                            }
                        )
                    } else if visibleVideos.isEmpty {
                        TVContentMessage(
                            symbol: "rectangle.stack",
                            title: title,
                            detail: selected == .standard(.history) && !historySearch.isEmpty
                                ? TVL10n.formatted("search.noResultsHint", historySearch) : selected.emptyMessage
                        )
                    } else {
                        TVSharedVideoGrid(
                            snapshot: TVSharedVideoGridSnapshot(
                                videos: visibleVideos, scope: api.metadataCacheScope,
                                destination: "library-" + String(describing: selected) +
                                    (selected == .standard(.history) ? "|" + historySearch : ""),
                                focusPrefix: "",
                                accessibilityPrefix: "library-video-",
                                columns: columns.count, columnSpacing: 25,
                                rowSpacing: 28,
                                canLoadMore: selected == .standard(.history) &&
                                    historyPagination.hasMore && !loading && !historyLoadingMore,
                                loadAhead: 8,
                                lookupMissingMetadata: selected == .standard(.history) || selected == .standard(.dislikes),
                                isWatchLaterEntry: selected == .standard(.watchLater),
                                playbackQueue: playbackQueue,
                                isHistoryEntry: selected == .standard(.history),
                                highlightQuery: selected == .standard(.history) && !historySearch.isEmpty
                                    ? historySearch : nil
                            ),
                            api: api, focus: $focusedVideoURL, menu: videoMenu,
                            headerReturnID: contentDefaultVideoID,
                            focusIDsByURL: removalFocus.focusIDsByURL,
                            onReturnToList: { id in
                                // Reconcile before the detail dismisses, including
                                // changes missed while its parent was suspended.
                                reconcileMutations(TVVideoMutationCenter.shared.events)
                                restoreRemovedFocus(id, explicit: false)
                            },
                            onPrepareDirectPlayback: rememberPlaybackFocus,
                            onLeftEdge: { id in
                                railReturnVideoID = id
                                detailReturnVideoID = nil
                                focusedDestination = selected
                            },
                            // Mutations remove only affected cached entries.
                            onApproachEnd: { Task { await loadMoreHistory() } },
                            onRemoveFromPlaylist: { removalAction(for: $0) }
                        )
                        .equatable()
                        // The newly selected list may not have had any
                        // focusable tiles when Right/OK was pressed. Assign
                        // FocusState once, at the mounted native grid.
                        .onChange(of: railEntryVideoID, initial: true) { _, target in
                            guard let target else { return }
                            defer { railEntryVideoID = nil }
                            guard lastLoadedDestination == selected,
                                  visibleIDs.contains(target) else { return }
                            focusedRefresh = false
                            focusedDestination = nil
                            focusedVideoURL = target
                        }
                    }
                    if !loading, statusMessage == nil, selected == .standard(.history), historyPagination.hasMore {
                        HStack(spacing: 16) {
                            if historyLoadingMore { ProgressView() }
                            Button("library.loadMoreHistory") {
                                Task { await loadMoreHistory() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(historyLoadingMore)
                            if let historyPageError {
                                Text(historyPageError)
                                    .foregroundStyle(.orange)
                                    .font(.callout)
                            }
                        }
                        .padding(.top, 8)
                    }
                }
                .padding(.top, 38)
                .padding(.trailing, 38)
                .padding(.bottom, 100)
                .frame(width: layoutWidth, alignment: .leading)
                .scaleEffect(
                    TVHomeNavigationZoom.scale(
                        visibleWidth: viewport.size.width,
                        layoutWidth: layoutWidth
                    ),
                    anchor: .topLeading
                )
                .frame(width: viewport.size.width, alignment: .topLeading)
                }
                // Let the native focus lift extend across the secondary rail gap.
                .scrollClipDisabled(true)
                .frame(width: viewport.size.width, height: viewport.size.height)
                // Each destination owns its scroll position and native
                // focus geometry. History's extra search row must not
                // inherit another list's scrolled content offset.
                .id(selected)
                // No actionable content exists during a rail-triggered
                // load, including the History search controls.
                .disabled(loading && focusContentAfterLoad)
                .focusScope(contentFocusScope)
                .task(id: contentFocusRevision) {
                    guard contentFocusRevision != handledContentFocusRevision, !loading,
                          let target = preferredVideoID,
                          focusedDestination == nil else { return }
                    scroll.scrollTo(target, anchor: .top)
                    await Task.yield()
                    guard !Task.isCancelled, focusedDestination == nil,
                          preferredVideoID == target else { return }
                    handledContentFocusRevision = contentFocusRevision
                    resetFocus(in: contentFocusScope)
                    focusedVideoURL = target
                }
                // Native directional entry prefers the registered tile
                // over geometrically nearer header/search controls.
                .defaultFocus(
                    $focusedVideoURL, contentDefaultVideoID,
                    priority: contentDefaultVideoID == nil
                        ? .automatic : .userInitiated
                )
                // ScrollViewProxy is scoped to this existing reader. Back
                // sends one signal only; no per-tile or per-focus observer.
                .onChange(of: backToFirstRequest) { _, _ in
                    guard let first = visibleIDs.first else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        scroll.scrollTo(first, anchor: .top)
                        focusedVideoURL = first
                    }
                }
            }
            } // GeometryReader: library rail stays native; grid zooms.
        .zIndex(1) // Content above the local rail, inside this page only.
        }
        // The entire page is a native focus-entry region. A Right move
        // from the global rail should prefer the last saved video even
        // though the secondary navigation sits geometrically to its left.
        // A nil saved ID leaves first-entry rail focus unchanged.
        .defaultFocus(
            $focusedVideoURL, preferredVideoID,
            priority: preferredVideoID == nil ? .automatic : .userInitiated
        )
        .background(TTTheme.ink)
        .modifier(TVHomeMenuPresentation(model: videoMenu))
        .onReceive(TVVideoMutationCenter.shared.$events) { reconcileMutations($0) }
        .onAppear { reconcileMutations(TVVideoMutationCenter.shared.events) }
        .onChange(of: videoMenu.focusRestoreRequest) { _, _ in
            if let id = videoMenu.focusRestoreTarget {
                restoreRemovedFocus(id, explicit: true)
            }
        }
        .task { await TVWatchLaterMembership.shared.ensureLoaded(api: api) }
        .task {
            async let playlists: Void = TVPlaylistMembership.shared.ensureLoaded(api: api)
            async let favorites: Void = TVFavoriteMembership.shared.ensureLoaded(api: api)
            _ = await (playlists, favorites)
        }
        .task { await contentPreferences.ensureLoaded(api: api) }
        .task {
            // A SwiftUI .task restarts after returning from a pushed detail.
            // Never replace the visible LazyVGrid with a loading placeholder
            // or refetch playlists/history unless explicitly requested.
            guard !initialLoadStarted, !initialLoadFinished else { return }
            initialLoadStarted = true
            await refresh()
            if Task.isCancelled {
                // A detail push can cancel an initial load that has not
                // finished. Unlike a normal completed load, that must be
                // eligible for retry when the Library becomes visible again.
                initialLoadStarted = false
                return
            }
            // loadSelected records only the destination actually published.
            // Selection may have changed while refresh was suspended.
            initialLoadFinished = true
        }
        .onChange(of: focusedDestination) { previous, next in
            railBrowsingVertically = previous != nil && next != nil
            if next != nil { listHeaderFocus = TVListHeaderFocusMemory() }
        }
        .rememberListHeaderFocus($listHeaderFocus,
            context: api.metadataCacheScope + "|library|" + String(describing: selected) +
                (selected == .standard(.history) ? "|" + historySearch : ""),
            focusedID: focusedVideoURL, headerFocused: headerHasFocus,
            visibleIDs: visibleIDs)
        .task(id: focusRequest) {
            guard focusRequest >= 0, handledFocusRequest != focusRequest else { return }
            handledFocusRequest = focusRequest
            // The last tile is already registered with native defaultFocus.
            // Do not focus the subrail first and then visibly jump to it.
            if preferredVideoID != nil || focusContentAfterLoad { return }
            await Task.yield()
            guard !Task.isCancelled, !focusContentAfterLoad,
                  focusedVideoURL == nil, !headerHasFocus, !focusedLayout else { return }
            focusedDestination = selected
        }
        .onChange(of: selected) { _, _ in
            removalFocus = TVLibraryRemovalFocus()
        }
        .task(id: TVLibraryLoadKey(destination: selected, initialLoadFinished: initialLoadFinished)) {
            // If selection changes during the initial refresh, run again
            // when it finishes rather than marking an unloaded tab as ready.
            // Returning from playback still uses the mounted data snapshot.
            guard initialLoadFinished,
                  lastLoadedDestination != selected || loading else { return }
            await loadSelected()
        }
        .onExitCommand {
            if focusedDestination != nil || focusedLayout {
                onRevealMenu()
            } else if let first = TVVideoGridBackPolicy.firstTarget(
                focused: focusedVideoURL, first: visibleIDs.first
            ) {
                // First Back from a deep tile goes to the first visible tile.
                // Keep the same mounted grid and its current data snapshot.
                detailReturnVideoID = first
                backToFirstRequest &+= 1
            } else {
                if let focusedVideoURL {
                    railReturnVideoID = focusedVideoURL
                }
                detailReturnVideoID = nil
                focusedDestination = selected
            }
        }
        .sheet(isPresented: Binding(
            get: { editPlaylistID != nil },
            set: { if !$0 { editPlaylistID = nil } }
        ), onDismiss: {
            Task { @MainActor in
                await Task.yield()
                focusedEditPlaylist = true
            }
        }) {
            if let id = editPlaylistID {
                TVPlaylistRenameView(
                    api: api, playlistID: id, initialName: title,
                    onSaved: {
                        editPlaylistID = nil
                        Task { await refresh() }
                    },
                    onCancel: { editPlaylistID = nil }
                )
            }
        }
        .onChange(of: playlistToDelete) { _, current in
            if current == nil {
                Task { @MainActor in
                    await Task.yield()
                    focusedDeletePlaylist = true
                }
            }
        }
        .sheet(isPresented: $editingLayout, onDismiss: {
            if let fallback = layoutReturnDestination {
                layoutReturnDestination = nil
                focusedLayout = false
                focusedDestination = fallback
            } else {
                // The single stable rail button remains the native sheet
                // origin regardless of the currently displayed collection.
                focusedLayout = true
            }
        }) {
            TVLibraryLayoutEditor(api: api, saved: layout) { confirmed in
                layout = confirmed
                if !visibleDestinations.contains(selected),
                   let fallback = visibleDestinations.first {
                    selected = fallback
                    layoutReturnDestination = fallback
                    detailReturnVideoID = nil
                    railReturnVideoID = nil
                    listHeaderFocus = TVListHeaderFocusMemory()
                }
                editingLayout = false
            }
        }
        .confirmationDialog(
            TVL10n.value("action.deletePlaylistConfirm"),
            isPresented: Binding(
                get: { playlistToDelete != nil },
                set: { if !$0 { playlistToDelete = nil } }
            )
        ) {
            if let id = playlistToDelete {
                Button("action.deletePlaylist", role: .destructive) {
                    Task { await deletePlaylist(id) }
                }
            }
            Button("common.cancel", role: .cancel) { playlistToDelete = nil }
        }
    }

    private var playbackQueue: [VideoItem]? {
        switch selected {
        case .playlist, .standard(.watchLater):
            return visibleVideos
        case .standard:
            return nil
        }
    }

    private func removalAction(for video: VideoItem) -> (() async throws -> Void)? {
        guard case .playlist(let id) = selected else { return nil }
        return {
            try await api.removeFromPlaylist(id, videoURL: video.url)
            TVPlaylistMembership.shared.markRemoved(
                videoURL: video.url, playlistID: id, api: api
            )
            await TVVideoMutationCenter.shared.record(
                api: api, video: video, kind: .playlist(id: id, added: false)
            )
        }
    }

    @MainActor
    private func reconcileMutations(_ events: [TVVideoMutationCenter.Event]) {
        let pending = events.filter {
            $0.id > mutationCursor.lastID && $0.accountScope == api.metadataCacheScope
        }
        mutationCursor.lastID = max(mutationCursor.lastID, events.last?.id ?? 0)
        guard !pending.isEmpty else { return }
        let destination = selected
        if destination == .standard(.history), pending.contains(where: { $0.kind == .historyRemoved }) {
            // One DELETE can remove an unknown number of raw history rows.
            // Re-scan from zero on the next page, deduplicating against the
            // mounted grid instead of skipping shifted offsets or reloading it.
            let restart = loading
            let more = historyPagination.hasMore || historyLoadingMore
            libraryRequestID = UUID()
            let revision = libraryRequestID
            historyPagination.rebase(keepingMore: more)
            historyLoadingMore = false
            historyPageError = nil
            if restart {
                loading = false
                Task { @MainActor in
                    guard libraryRequestID == revision, selected == .standard(.history) else { return }
                    await loadSelected()
                }
            }
        }
        let shouldRemove: (VideoItem) -> Bool = { video in
            pending.contains { event in
                if event.removes(video) { return true }
                switch destination {
                case .standard(.watchLater):
                    return event.removesFromWatchLater(video)
                case .standard(.favorites):
                    return event.removesFromFavorites(video)
                case .standard(.dislikes):
                    return event.removesFromDislikes(video)
                case .playlist(let id):
                    return event.removesFromPlaylist(video, id: id)
                case .standard(.history):
                    return event.removesFromHistory(video)
                }
            }
        }
        guard videos.contains(where: shouldRemove) else { return }
        let previous = visibleVideos.map(\.url)
        let updated = videos.filter { !shouldRemove($0) }
        let remaining = contentPreferences.withoutHiddenLivestreams(updated).map(\.url)
        let previousIDs = previous.map { removalFocus.id(for: $0) }
        let remainingIDs = remaining.map { removalFocus.id(for: $0) }
        let menuOrigin = videoMenu.activeMutationFocusID
        // A menu/dialog can temporarily clear focus. Do not steal it if
        // the user has already moved to another tile or navigation rail.
        let origin = focusedVideoURL ?? (focusedDestination == nil && !headerHasFocus ? menuOrigin : nil)
        let removedOrigin = origin.flatMap { id in
            previousIDs.contains(id) && !remainingIDs.contains(id) ? id : nil
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            let stable = removalFocus.remove(previousURLs: previous,
                remainingURLs: remaining, originID: removedOrigin)
            videos = updated
            if let removedOrigin {
                let target = stable ?? removalFocus.target(for: removedOrigin, visibleIDs: visibleIDs)
                listHeaderFocus = TVListHeaderFocusMemory()
                detailReturnVideoID = target
                railReturnVideoID = target
                if let target {
                    focusedVideoURL = target
                    focusedDestination = nil
                    if stable == nil { contentFocusRevision &+= 1 }
                } else {
                    focusedVideoURL = nil
                    focusedDestination = nil
                    focusedRefresh = true
                }
            } else if let saved = detailReturnVideoID ?? railReturnVideoID,
                      previousIDs.contains(saved), !remainingIDs.contains(saved) {
                let target = removalFocus.target(for: saved, visibleIDs: visibleIDs)
                detailReturnVideoID = target
                railReturnVideoID = target
            }
        }
    }

    @MainActor
    private func rememberPlaybackFocus(_ id: String) {
        // Use the grid's real focus key (including reused removal slots),
        // not the video's URL. Native defaultFocus can then beat the
        // library subrail on the navigation pop without a delayed redirect.
        detailReturnVideoID = id
        railReturnVideoID = id
        if listHeaderFocus.returnID != nil { listHeaderFocus = TVListHeaderFocusMemory() }
    }

    @MainActor
    private func restoreRemovedFocus(_ origin: String, explicit: Bool) {
        let ids = visibleIDs
        guard !explicit || removalFocus.knows(origin, visibleIDs: ids) else { return }
        let target = removalFocus.target(for: origin, visibleIDs: ids)
        listHeaderFocus = TVListHeaderFocusMemory()
        detailReturnVideoID = target
        railReturnVideoID = target
        focusedDestination = nil
        focusedVideoURL = target
        focusedRefresh = target == nil
        // Reuse the current scroll/focus scope when a removed tile's popup
        // dismisses. Existing detail return gets native default focus.
        if explicit, target != nil, target != origin {
            contentFocusRevision &+= 1
        }
    }

    @MainActor
    private func deletePlaylist(_ id: String) async {
        guard !savingPlaylist else { return }
        savingPlaylist = true
        mutationError = nil
        defer { savingPlaylist = false; playlistToDelete = nil }
        do {
            try await api.deletePlaylist(id)
            TVPlaylistMembership.shared.invalidate(api: api)
            Task { await TVPlaylistMembership.shared.ensureLoaded(api: api) }
            selected = visibleDestinations.first(where: { $0 != .playlist(id) }) ?? .standard(.watchLater)
            await refresh()
        } catch {
            mutationError = error.localizedDescription
        }
    }

    private var secondaryRail: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 4) {
                Text(preferPlaylists ? TVL10n.value("nav.playlists") :
                        TVL10n.value("nav.library"))
                    .font(.system(size: 27, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                if canEditLayout {
                    Button {
                        layoutReturnDestination = nil
                        editingLayout = true
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 22, weight: .medium))
                            .frame(width: 40, height: 44)
                            .modifier(TVRailRowHighlight(focused: focusedLayout, selected: false))
                    }
                    .buttonStyle(TVRailButtonStyle())
                    .focusEffectDisabled(true)
                    .focused($focusedLayout)
                    .accessibilityLabel("library.layoutTitle")
                    .accessibilityIdentifier("library-layout")
                    .onMoveCommand { direction in
                        if direction == .left { onRevealMenu() }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.top, 38)
            .padding(.bottom, 5)
            .focusSection()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(visibleLayoutRows) { row in
                        if row.id == "playlists" {
                            Divider().padding(.vertical, 12)
                            Text("action.playlists")
                                .font(.caption.bold())
                                .foregroundStyle(TTTheme.muted)
                            ForEach(playlists) { playlist in
                                railButton(.playlist(playlist.id), title: playlist.name,
                                           symbol: "list.bullet.rectangle")
                            }
                            if playlists.isEmpty {
                                Text("action.noPlaylists")
                                    .font(.caption)
                                    .foregroundStyle(TTTheme.muted)
                            }
                        } else if let section = TVLibrarySection(rawValue: row.id) {
                            railButton(.standard(section), title: section.title, symbol: section.symbol)
                        }
                    }
                    if let railError {
                        Text(railError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 30)
        .frame(maxHeight: .infinity)
        // Same black secondary rail as Settings; the gray main icon rail
        // remains unchanged while it expands and collapses.
        .background(TTTheme.ink)
        .focusEffectDisabled(true)
    }

    private func railButton(_ destination: TVLibraryDestination,
                            title: String, symbol: String) -> some View {
        Button {
            enterDestination(destination)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 25)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
                if selected == destination {
                    Image(systemName: "chevron.right").font(.caption.bold())
                }
            }
            .font(.system(size: 19, weight: .medium))
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            .modifier(TVRailRowHighlight(
                focused: TVRailVisualFocus.highlights(
                    destination, focused: focusedDestination, selected: selected,
                    browsingWithinRail: railBrowsingVertically
                ),
                selected: selected == destination
            ))
        }
        .buttonStyle(TVRailButtonStyle())
        .focusEffectDisabled(true)
        .focused($focusedDestination, equals: destination)
        .onMoveCommand { direction in
            if direction == .right {
                railBrowsingVertically = false
                enterDestination(destination)
            } else if direction == .left {
                railBrowsingVertically = false
                onRevealMenu()
            } else if direction == .up || direction == .down {
                railBrowsingVertically = true
            }
        }
        .accessibilityAddTraits(selected == destination ? .isSelected : [])
        .accessibilityIdentifier("library-nav-" + destinationIdentifier(destination))
    }

    private func destinationIdentifier(_ item: TVLibraryDestination) -> String {
        switch item {
        case .standard(let section): return section.rawValue
        case .playlist(let id): return "playlist-" + id
        }
    }

    @MainActor
    private func enterDestination(_ destination: TVLibraryDestination) {
        railBrowsingVertically = false
        if destination != selected {
            listHeaderFocus = TVListHeaderFocusMemory()
            railEntryVideoID = nil
            railReturnVideoID = nil
            detailReturnVideoID = nil
            // A removal in the previous list must never replay its
            // restoration request in the newly selected focus scope.
            handledContentFocusRevision = contentFocusRevision
            focusContentAfterLoad = true
            loading = true
            selected = destination
        } else if lastLoadedDestination != destination || loading {
            focusContentAfterLoad = true
        } else {
            focusFirstContent()
        }
    }

    @MainActor
    private func focusFirstContent() {
        guard !loading else {
            focusContentAfterLoad = true
            return
        }
        let ids = visibleIDs
        // A fresh destination always starts at its first tile. Only a
        // genuine return from this list's rail may restore a previous tile.
        let saved = railReturnVideoID.flatMap { ids.contains($0) ? $0 : nil }
        if let target = saved ?? ids.first {
            listHeaderFocus = TVListHeaderFocusMemory()
            detailReturnVideoID = target
            railEntryVideoID = target
        } else {
            railEntryVideoID = nil
            focusedDestination = nil
            focusedVideoURL = nil
            focusedRefresh = true
        }
    }

    @MainActor
    private func refresh() async {
        #if DEBUG
        if historyFocusPreview {
            playlists = [TVPlaylistDTO(id: "focus-preview", name: "Testplaylist",
                description: nil, videos: nil, videoCount: 20)]
            await loadSelected()
            return
        }
        #endif
        let scoped = api.boundToCurrentAccount()
        let needsLayout = !layoutLoaded && !scoped.isGuestSession && scoped.origin.host != "preview.invalid"
        async let incoming: TVLibraryLayout? = needsLayout ? (try? await scoped.libraryLayout()) : nil
        do {
            let receivedPlaylists = try await scoped.playlists()
            guard !Task.isCancelled, scoped.isCurrentAccount else { return }
            playlists = receivedPlaylists
            if preferPlaylists && firstPlaylistSelectionPending,
               let first = playlists.first {
                selected = .playlist(first.id)
            }
            firstPlaylistSelectionPending = false
            railError = nil
        } catch {
            guard !Task.isCancelled, scoped.isCurrentAccount else { return }
            // The built-in tabs still work even if custom playlists fail.
            railError = error.localizedDescription
        }
        let received = await incoming
        guard !Task.isCancelled, scoped.isCurrentAccount else { return }
        if let received, !layoutLoaded {
            layout = received
            layoutLoaded = true
        }
        if !visibleDestinations.contains(selected),
           let fallback = visibleDestinations.first {
            selected = fallback
            focusedDestination = fallback
        }
        await loadSelected()
    }

    @MainActor
    private func submitHistorySearch() {
        let term = historySearchInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selected == .standard(.history),
              term != historySearch || (!loading && statusMessage != nil) else { return }
        historySearchInput = term
        historySearch = term
        libraryRequestID = UUID() // Invalidate any in-flight previous query.
        loading = true
        historyPagination.rebase()
        let revision = libraryRequestID
        removalFocus = TVLibraryRemovalFocus()
        listHeaderFocus = TVListHeaderFocusMemory()
        railReturnVideoID = nil
        detailReturnVideoID = nil
        focusedVideoURL = nil
        focusContentAfterLoad = false
        Task { @MainActor in
            guard selected == .standard(.history), libraryRequestID == revision else { return }
            await loadSelected()
        }
    }

    /// Load further raw history events until at least one *new* video is
    /// found. A whole page can contain only previously displayed videos.
    /// Never replace the existing grid: preserve focus, scroll and zoom.
    @MainActor
    private func loadMoreHistory() async {
        guard selected == .standard(.history),
              !historyLoadingMore && !loading && historyPagination.hasMore else { return }
        let scoped = api.boundToCurrentAccount()
        let requestID = libraryRequestID
        let search = historySearch
        historyLoadingMore = true
        historyPageError = nil
        defer {
            if requestID == libraryRequestID { historyLoadingMore = false }
        }
        do {
            var pagination = historyPagination
            var newVideos: [VideoItem] = []
            // Duplicated history events can span several consecutive pages.
            // This is bounded to avoid a very long blocking UI operation.
            for _ in 0..<10 {
                let page = try await scoped.historyResultPage(
                    offset: pagination.offset, limit: historyPageSize, search: search
                )
                try Task.checkCancellation()
                guard scoped.isCurrentAccount, selected == .standard(.history),
                      libraryRequestID == requestID else { return }
                pagination.receive(page, limit: historyPageSize)
                newVideos = TVHistoryDeduplicator.appendUnique(page.items, to: videos)
                if !newVideos.isEmpty || !pagination.hasMore { break }
            }
            historyPagination = pagination
            guard !newVideos.isEmpty else { return }
            videos.append(contentsOf: newVideos)
            let enriched = await scoped.withProgress(newVideos)
            guard !Task.isCancelled, scoped.isCurrentAccount, selected == .standard(.history),
                  libraryRequestID == requestID else { return }
            let lookup = Dictionary(
                enriched.map { (TVHistoryDeduplicator.key(for: $0), $0) },
                uniquingKeysWith: { newer, _ in newer }
            )
            videos = videos.map {
                lookup[TVHistoryDeduplicator.key(for: $0)] ?? $0
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, scoped.isCurrentAccount,
                  selected == .standard(.history), libraryRequestID == requestID else { return }
            historyPageError = error.localizedDescription
        }
    }

    /// Complete the exact request, including synchronous fixture/cache loads.
    /// SwiftUI can coalesce loading=true/false into one render, so a change
    /// observer on the Boolean is not a reliable signal to hand off focus.
    @MainActor
    private func finishSelectedLoad(_ destination: TVLibraryDestination, requestID: UUID) {
        guard libraryRequestID == requestID else { return }
        loading = false
        guard !Task.isCancelled, destination == selected,
              lastLoadedDestination == destination, focusContentAfterLoad else { return }
        focusContentAfterLoad = false
        guard focusRequest >= 0 else { return }
        focusFirstContent()
    }

    @MainActor
    private func loadSelected() async {
        let requested = selected
        let scoped = api.boundToCurrentAccount()
        let identifier = UUID()
        libraryRequestID = identifier
        loading = true
        statusMessage = nil
        historyPagination.rebase()
        historyLoadingMore = false
        historyPageError = nil
        defer { finishSelectedLoad(requested, requestID: identifier) }
        #if DEBUG
        // Opt-in deterministic fixture for populated library destinations,
        // History search and root player routing. Never compiled into Release.
        if historyFocusPreview {
            let prefix: String
            switch requested {
            case .standard(let section):
                title = section.title
                prefix = section.rawValue
            case .playlist:
                title = "Testplaylist"
                prefix = "playlist"
            }
            let isHistory = requested == .standard(.history)
            if isHistory, lastLoadedDestination != requested,
               !ProcessInfo.processInfo.arguments.contains("-TypeTypeTVPreviewHistoryUnfiltered") {
                historySearchInput = "Video"
                historySearch = "Video"
            }
            videos = (0..<20).map { index in
                let id = "\(prefix)-focus-preview-\(index)"
                var video = VideoItem(id: id,
                    title: isHistory ? "Video \(index + 1)" : "\(title) – Video \(index + 1)",
                    url: "https://youtu.be/\(id)",
                    thumbnailUrl: nil, uploaderName: "Beispielkanal",
                    duration: 500, isLive: false)
                video.uploaderUrl = "https://preview.invalid/channel/a"
                return video
            }
            if isHistory {
                historyPagination.receive(TVHistoryPage(items: videos, totalCount: videos.count),
                                          limit: historyPageSize)
            }
            lastLoadedDestination = requested
            return
        }
        #endif
        do {
            let loaded: [VideoItem]
            let heading: String
            switch requested {
            case .standard(let section):
                if section == .history {
                    let page = try await scoped.historyResultPage(
                        offset: 0, limit: historyPageSize, search: historySearch)
                    loaded = TVHistoryDeduplicator.unique(page.items)
                    // Do not use unique count as HTTP offset: duplicated
                    // playback events still occupy rows in the server.
                    guard !Task.isCancelled, scoped.isCurrentAccount,
                          requested == selected, libraryRequestID == identifier else { return }
                    historyPagination.receive(page, limit: historyPageSize)
                } else {
                    loaded = try await scoped.library(section)
                }
                heading = section.title
            case .playlist(let id):
                let playlist = try await scoped.playlist(id)
                loaded = playlist.items
                heading = playlist.name
            }
            guard !Task.isCancelled, scoped.isCurrentAccount, requested == selected,
                  libraryRequestID == identifier else { return }
            title = heading
            videos = loaded
            lastLoadedDestination = requested
            // Publish the loaded grid immediately; progress enrichment
            // must not postpone focus or leave the placeholder in its place.
            finishSelectedLoad(requested, requestID: identifier)
            let enriched = await scoped.withProgress(loaded)
            guard !Task.isCancelled, scoped.isCurrentAccount, requested == selected,
                  libraryRequestID == identifier else { return }
            let byURL = Dictionary(enriched.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
            videos = videos.map { byURL[$0.url] ?? $0 }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, scoped.isCurrentAccount, requested == selected,
                  libraryRequestID == identifier else { return }
            videos = []
            lastLoadedDestination = requested
            statusMessage = error.localizedDescription
        }
    }
}
