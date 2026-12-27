import SwiftUI

/// Account subscriptions are their own destination, not a second shortcut to
/// Playlists. Source: GET /api/subscriptions + GET /api/channel?url=...
struct TVSubscriptionsView: View {
    let api: TypeTypeAPI
    @ObservedObject private var contentPreferences = TVContentPreferences.shared
    var focusRequest = 0
    var fixedLayoutWidth: CGFloat?
    var onRevealMenu: () -> Void = {}
    /// When opened from a video's channel link, show this specific channel
    /// even if it is not part of the signed-in user's subscriptions.
    var directChannelURL: String? = nil
    var directChannelName: String? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var subscriptions: [TVSubscription] = []
    // A nil membership list means "not checked", not "not subscribed".
    @State private var knownMemberships: [TVSubscription]?
    @State private var checkingMembership = false
    @State private var changingSubscription = false
    @State private var subscriptionErrorMessage: String?
    @State private var membershipRequestID = UUID()
    @State private var channelAvatarURL = ""
    @State private var channelBannerURL = ""
    @State private var selectedChannelURL: String?
    @State private var videos: [VideoItem] = []
    @State private var showingShorts = false
    @State private var videoSort = "latest"
    @State private var hasCourses = false
    @State private var channelTitle = ""
    @State private var channelDescription = ""
    @State private var nextPage: String?
    @State private var watchedFilter = TVChannelWatchedFilter()
    @State private var firstPageProgressPending = false

    private struct PageContext: Equatable {
        let channelURL: String
        let shorts: Bool
        let sort: String
    }
    @State private var loadedPageContext: PageContext?
    private var pageContext: PageContext? {
        selectedChannelURL.map { PageContext(channelURL: $0, shorts: showingShorts, sort: videoSort) }
    }
    @State private var loadingSubscriptions = false
    @State private var loadingVideos = false
    @State private var channelRequestID = UUID()
    @State private var pageRequestID = UUID()
    @State private var initializedOnce = false
    @State private var handledFocusRequest: Int?
    @State private var lastLoadedChannelURL: String?
    @State private var displayedChannelURL: String?
    @State private var loadingMore = false
    @State private var enterGridAfterLoad = false
    @State private var error: String?
    @State private var pageError: String?
    @FocusState private var focusedSubscription: String?
    // Suppress a geometrically chosen neighbor while returning from video
    // content; browsing Up/Down within this rail still works normally.
    @State private var railBrowsingVertically = false
    @State private var railReturnVideoID: String?
    @State private var detailReturnVideoID: String?
    @State private var gridBackScrollRequest = 0
    @Namespace private var channelContentFocusScope
    @Environment(\.resetFocus) private var resetFocus
    @State private var mutationCursor = TVVideoMutationCursor()
    @StateObject private var videoMenu = TVHomeMenuCoordinator(restoresFocusOnAction: true)
    @FocusState private var focusedVideo: String?
    @FocusState private var loadingRailFocused: Bool
    @FocusState private var subscriptionButtonFocused: Bool
    @FocusState private var focusedChannelTab: ChannelTab?
    @FocusState private var focusedAction: String?
    @State private var listHeaderFocus = TVListHeaderFocusMemory()
    private var headerReturnVideoID: String? {
        listHeaderFocus.target(in: visibleVideos.map(\.url))
    }

    private enum ChannelTab: Hashable {
        case videos, shorts
    }

    private var currentSubscription: TVSubscription? {
        guard let selectedChannelURL, let knownMemberships else { return nil }
        return TVChannelSubscriptionMembership.entry(
            for: selectedChannelURL, in: knownMemberships
        )
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 22), count: 3)
    private var watchDisplayMode: TVWatchedDisplayMode { watchedFilter.mode(for: selectedChannelURL) }
    private var watchFilterActive: Bool { watchDisplayMode != .all }

    private func visibleRows(_ rows: [VideoItem]) -> [VideoItem] {
        let displayed = contentPreferences.displayed(rows)
        guard watchFilterActive else { return displayed }
        return TVWatchedDisplayFilter.visible(displayed, mode: watchDisplayMode,
            thresholdPercent: contentPreferences.watchedThresholdPercent)
    }

    private var visibleVideos: [VideoItem] { visibleRows(videos) }
    private var canAutomaticallyLoad: Bool {
        nextPage != nil && !loadingMore && !loadingVideos && error == nil && pageError == nil &&
            loadedPageContext != nil && loadedPageContext == pageContext &&
            (!watchFilterActive || (!firstPageProgressPending && watchedFilter.mayAutoLoad))
    }
    private var savedRailVideoID: String? {
        guard error == nil, let target = railReturnVideoID,
              visibleVideos.contains(where: { $0.url == target }) else { return nil }
        return target
    }

    private var headerHasFocus: Bool {
        subscriptionButtonFocused || focusedChannelTab != nil || focusedAction != nil
    }

    private var preferredVideoID: String? {
        // Keep the remembered rail destination independent of whether it is
        // currently registered as a native default. A transient focus update
        // after global entry must not erase the next secondary-rail return.
        let railTarget: String?
        if focusedSubscription != nil {
            railTarget = railReturnVideoID
        } else if focusedVideo == nil && !headerHasFocus {
            // Menus and pushed playback temporarily clear native focus.
            // Prefer the actual last card, not an earlier rail round trip.
            railTarget = listHeaderFocus.lastCardID ?? railReturnVideoID
        } else {
            railTarget = nil
        }
        guard error == nil,
              let target = detailReturnVideoID ?? headerReturnVideoID ?? railTarget,
              visibleVideos.contains(where: { $0.url == target }) else { return nil }
        return target
    }
    private var supportsShorts: Bool {
        guard let url = selectedChannelURL else { return false }
        #if DEBUG
        if api.origin.host == "preview.invalid" { return true }
        #endif
        let host = URLComponents(string: url)?.host?.lowercased() ?? ""
        return host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    var body: some View {
        if directChannelURL != nil {
            // A channel opened from details, search or playback is a
            // nested destination, not the browser's main Channels section.
            // Push playback above this screen without replacing its parents.
            channelContent.modifier(TVScopedDirectPlayback<TVSubscriptionsView>(api: api))
        } else {
            channelContent
        }
    }

    @ViewBuilder
    private var channelContent: some View {
        // Reuse the same filtered snapshot for the grid, status and footer.
        let displayedVideos = visibleVideos
        let entryVideoID = preferredVideoID
        // Always advertise the current card to the native page/content
        // scopes, even before a modal or direct-play transition starts.
        // Leave the Equatable grid snapshot independent of ordinary moves.
        let nativeVideoID = entryVideoID ?? focusedVideo
        // The global rail and the secondary rail otherwise compete with the
        // saved video during the same native focus update. Keep the two
        // secondary/header regions out of that update until a video takes
        // focus. First entry, explicit channel entry and normal moves are
        // unaffected, including an empty/error state with no valid target.
        let restoringGlobalVideo = directChannelURL == nil && focusRequest > 0 &&
            handledFocusRequest != focusRequest && entryVideoID != nil
        HStack(alignment: .top, spacing: 25) {
            if directChannelURL == nil {
                channelRail
                    .frame(width: 285)
                    .disabled(restoringGlobalVideo)
                    .environment(\.isFocusEffectEnabled, false)
                    .focusEffectDisabled(true)
                    .focusSection()
                    .defaultFocus(
                        $focusedSubscription, selectedChannelURL,
                        priority: nativeVideoID == nil ? .userInitiated : .automatic
                    )
            }
            GeometryReader { viewport in
            let railWidth: CGFloat = directChannelURL == nil ? 310 : 0
            let layoutWidth = max(0, (fixedLayoutWidth ??
                (viewport.size.width + railWidth)) - railWidth)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(directChannelURL == nil
                             ? "subscriptions.kicker" : "channels.videos")
                            .font(.subheadline.bold())
                            .tracking(2)
                            .foregroundStyle(TTTheme.accent)
                        HStack(alignment: .center, spacing: 22) {
                            Text(channelTitle.isEmpty
                                 ? TVL10n.value("subscriptions.title") : channelTitle)
                                .font(.system(size: 39, weight: .bold))
                                .lineLimit(2)
                            Spacer(minLength: 12)
                            if let selectedChannelURL {
                                subscriptionButton(channelURL: selectedChannelURL)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                        if let subscriptionErrorMessage {
                            Text(subscriptionErrorMessage)
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .lineLimit(3)
                                .accessibilityIdentifier("channel-subscription-error")
                        }
                        if !channelDescription.isEmpty {
                            Text(channelDescription)
                                .font(.callout)
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(3)
                        }
                    }
                    if let selectedChannelURL {
                        HStack(spacing: 12) {
                            NavigationLink {
                                TVChannelExtrasView(api: api, channelURL: selectedChannelURL,
                                                    kind: .playlists)
                            } label: {
                                Label("channels.playlists", systemImage: "list.bullet.rectangle")
                            }
                            .focused($focusedAction, equals: "playlists")
                            .accessibilityIdentifier("channel-action-playlists")
                            NavigationLink {
                                TVChannelExtrasView(api: api, channelURL: selectedChannelURL,
                                                    kind: .community)
                            } label: {
                                Label("channels.community", systemImage: "text.bubble")
                            }
                            .focused($focusedAction, equals: "community")
                            NavigationLink {
                                TVChannelExtrasView(api: api, channelURL: selectedChannelURL,
                                                    kind: .podcasts)
                            } label: {
                                Label("channels.podcasts", systemImage: "mic")
                            }
                            .focused($focusedAction, equals: "podcasts")
                            if supportsShorts {
                                NavigationLink {
                                    TVChannelSearchView(api: api, channelURL: selectedChannelURL,
                                                        channelName: channelTitle)
                                } label: {
                                    Label("channels.search", systemImage: "magnifyingglass")
                                }
                                .focused($focusedAction, equals: "channel-search")
                                .accessibilityIdentifier("channel-action-search")
                            }
                            if hasCourses {
                                NavigationLink {
                                    TVChannelExtrasView(api: api, channelURL: selectedChannelURL,
                                                        kind: .courses)
                                } label: {
                                    Label("channels.courses", systemImage: "books.vertical")
                                }
                                .focused($focusedAction, equals: "courses")
                            }
                            Spacer(minLength: 0)
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()

                        // A dedicated full-width list-control row, just like
                        // the subscription feed. Avoid cramming navigation,
                        // sort and reload into one overflowing hero row.
                        HStack(spacing: 15) {
                            if supportsShorts && contentPreferences.settings?.hideShorts != true {
                                // Keep the first tile's horizontal center inside the
                                // Videos tab's native focus region. With intrinsic
                                // label widths, Up chose the adjacent Shorts tab.
                                // Widen the button labels, not the surrounding row:
                                // no focus redirects, delays or per-card work.
                                Button {
                                    showingShorts = false
                                } label: {
                                    Text("channels.videos")
                                        .frame(minWidth: 200)
                                }
                                .tint(showingShorts ? TTTheme.muted : TTTheme.accent)
                                .focused($focusedChannelTab, equals: .videos)
                                Button {
                                    showingShorts = true
                                } label: {
                                    Text("channels.shorts")
                                        .frame(minWidth: 200)
                                }
                                .tint(showingShorts ? TTTheme.accent : TTTheme.muted)
                                .focused($focusedChannelTab, equals: .shorts)
                            }
                            Spacer(minLength: 0)
                            watchedFilterButton(channelURL: selectedChannelURL)
                            NavigationLink {
                                TVPlaylistPlaybackView(api: api, videos: displayedVideos)
                            } label: {
                                Label("playlist.playAll", systemImage: "play.fill")
                            }
                            .disabled(displayedVideos.isEmpty || loadingVideos)
                            .focused($focusedAction, equals: "play-all")
                            .accessibilityIdentifier("channel-play-all")
                            if !showingShorts {
                                Picker("channels.sort", selection: $videoSort) {
                                    Text("channels.sortLatest").tag("latest")
                                    Text("channels.sortPopular").tag("popular")
                                    Text("channels.sortOldest").tag("oldest")
                                }
                                .pickerStyle(.menu)
                                .focused($focusedAction, equals: "sort")
                            }
                            Button {
                                guard !loadingVideos else { return }
                                Task { await loadChannel(selectedChannelURL) }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .accessibilityLabel("common.refresh")
                            .accessibilityIdentifier("channel-refresh")
                            .focused($focusedAction, equals: "refresh")
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                    }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 26)
                    .background {
                        TVChannelHeroBackdrop(
                            api: api,
                            avatarURL: channelAvatarURL,
                            bannerURL: channelBannerURL
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .disabled(restoringGlobalVideo)
                    if loadingVideos && videos.isEmpty {
                        ProgressView("settings.remoteLoading")
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                    if let error {
                        TVContentMessage(
                            symbol: "wifi.exclamationmark",
                            title: error,
                            detail: TVL10n.value("subscriptions.loadError"),
                            action: {
                                Task {
                                    if let selectedChannelURL {
                                        await loadChannel(selectedChannelURL)
                                    } else {
                                        await reload()
                                    }
                                }
                            }
                        )
                    } else if !loadingVideos && displayedVideos.isEmpty {
                        TVContentMessage(
                            symbol: "play.rectangle",
                            title: TVL10n.value(watchFilterActive
                                ? watchDisplayMode.emptyTitleKey : "subscriptions.emptyVideos"),
                            detail: TVL10n.value(watchFilterActive
                                ? "channels.unwatchedEmptyHint"
                                : (directChannelURL == nil
                                    ? "subscriptions.chooseChannel" : "subscriptions.emptyVideos")
                            )
                        )
                    } else {
                        TVSharedVideoGrid(
                            snapshot: TVSharedVideoGridSnapshot(
                                videos: displayedVideos, scope: api.metadataCacheScope,
                                destination: "channels-" + (selectedChannelURL ?? "") +
                                    (showingShorts ? "-shorts" : "-videos") + "-" + videoSort,
                                focusPrefix: "",
                                accessibilityPrefix: "subscription-video-",
                                columns: columns.count, columnSpacing: 22,
                                rowSpacing: 28,
                                canLoadMore: canAutomaticallyLoad,
                                loadAhead: columns.count + 1,
                                lookupMissingMetadata: false,
                                isWatchLaterEntry: false,
                                playbackQueue: nil
                            ),
                            api: api, focus: $focusedVideo, menu: videoMenu,
                            headerReturnID: entryVideoID,
                            onReturnToList: restoreDestinationFocus,
                            onPrepareDirectPlayback: directChannelURL == nil ? nil : rememberDirectPlaybackFocus,
                            // Keep the normal return path, including a
                            // neighboring tile if playback completes a video.
                            onReturnedVideo: { restoreDestinationFocus($0.url) },
                            beforeWatchedProgress: prepareWatchedProgress,
                            onLeftEdge: { id in
                                guard directChannelURL == nil else { return }
                                returnToChannelRail(from: id)
                            },
                            onApproachEnd: { Task { await loadMore() } }
                        )
                        .equatable()
                    }
                    paginationFooter(isEmpty: displayedVideos.isEmpty)
                }
                .padding(.top, 38)
                .padding(.leading, directChannelURL == nil ? 0 : 72)
                .padding(.trailing, 44)
                .padding(.bottom, 110)
                .frame(width: layoutWidth, alignment: .leading)
                .scaleEffect(
                    TVHomeNavigationZoom.scale(
                        visibleWidth: viewport.size.width, layoutWidth: layoutWidth
                    ),
                    anchor: .topLeading
                )
                .frame(width: viewport.size.width, alignment: .topLeading)
            }
            // Let the native focus lift extend across the secondary rail gap.
            .scrollClipDisabled(directChannelURL == nil)
            .frame(width: viewport.size.width, height: viewport.size.height)
            .focusScope(channelContentFocusScope)
            .defaultFocus($focusedVideo, nativeVideoID,
                          priority: nativeVideoID == nil ? .automatic : .userInitiated)
            .task(id: focusRequest) {
                guard focusRequest >= 0, handledFocusRequest != focusRequest,
                      !Task.isCancelled else { return }
                if let target = preferredVideoID {
                    // Restore through the mounted native focus scope. Keep
                    // its default registered until the engine reports focus;
                    // a speculative FocusState write would consume the saved
                    // target before UIKit completes the handoff.
                    scroll.scrollTo(target)
                    resetFocus(in: channelContentFocusScope)
                    return
                }
                handledFocusRequest = focusRequest
                await Task.yield()
                guard !Task.isCancelled, focusedVideo == nil else { return }
                if directChannelURL != nil {
                    subscriptionButtonFocused = true
                } else if let selectedChannelURL {
                    focusedSubscription = selectedChannelURL
                } else {
                    loadingRailFocused = true
                }
            }
            .onChange(of: gridBackScrollRequest) { _, _ in
                guard let first = visibleVideos.first?.url else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    scroll.scrollTo(first, anchor: .top)
                    focusedVideo = first
                }
            }
            } // ScrollViewReader
        } // GeometryReader: retain a fixed 3-column grid width.
        .zIndex(1) // Content above the local rail, inside this page only.
        } // HStack: channel rail and video content.
        // The entire page is a native focus-entry region. A Right move
        // from the global rail should prefer the last saved video even
        // though the secondary navigation sits geometrically to its left.
        // A nil saved ID leaves first-entry rail focus unchanged.
        .defaultFocus(
            $focusedVideo, nativeVideoID,
            priority: nativeVideoID == nil ? .automatic : .userInitiated
        )
        .background(TTTheme.ink)
        // As in Settings, the global sidebar exclusively owns focus in
        // preview. Right/Select activates the page before any channel or
        // thumbnail can become a native directional destination.
        .disabled(focusRequest < 0)
        .rememberListHeaderFocus($listHeaderFocus,
            context: api.metadataCacheScope + "|channel|" + (selectedChannelURL ?? "") +
                (showingShorts ? "|shorts" : "|videos"),
            focusedID: focusedVideo,
            headerFocused: headerHasFocus,
            visibleIDs: displayedVideos.map(\.url))
        .modifier(TVHomeMenuPresentation(model: videoMenu))
        .onReceive(TVVideoMutationCenter.shared.$events) { reconcileMutations($0) }
        .onReceive(TVLocalProgress.shared.$positions) { positions in
            // The player can publish progress while covering this screen.
            // Reconcile on return rather than scanning the channel grid
            // during playback on the weakest Apple TV.
            guard watchFilterActive, !TVPlaybackVisibility.shared.isVisible else { return }
            reconcileRecordedProgress(positions)
        }
        .onAppear {
            reconcileMutations(TVVideoMutationCenter.shared.events)
            if watchFilterActive {
                reconcileRecordedProgress(TVLocalProgress.shared.positions)
                autoLoadIfEmpty()
            }
        }
        .onChange(of: contentPreferences.watchedThresholdPercent) { _, _ in
            guard watchFilterActive else { return }
            watchedFilter.restartPagination()
            reconcileRecordedProgress(TVLocalProgress.shared.positions, synchronizeAll: true)
            autoLoadIfEmpty()
        }
        .onChange(of: watchFilterActive && displayedVideos.isEmpty) { _, empty in
            if empty { autoLoadIfEmpty() }
        }
        .onChange(of: videoMenu.focusRestoreRequest) { _, _ in
            if let id = videoMenu.focusRestoreTarget {
                restoreVideoFocus(id)
            }
        }
        .task { await TVWatchLaterMembership.shared.ensureLoaded(api: api) }
        .task {
            async let playlists: Void = TVPlaylistMembership.shared.ensureLoaded(api: api)
            async let favorites: Void = TVFavoriteMembership.shared.ensureLoaded(api: api)
            _ = await (playlists, favorites)
        }
        .task {
            guard !initializedOnce else { return }
            initializedOnce = true
            if let directChannelURL {
                channelTitle = directChannelName ?? ""
                enterGridAfterLoad = true
                selectedChannelURL = directChannelURL
                // A pushed channel must load its videos on first appearance.
                // Relying on .task(id: selectedChannelURL) races with this
                // initial @State assignment and can leave the grid empty
                // until the Videos/Shorts tab changes.
                await loadChannel(directChannelURL)
                // Membership is independent of the video feed. Check it only
                // once, without making it a prerequisite for the first load.
                await refreshMembership()
            } else {
                await reload()
            }
        }
        .onExitCommand {
            if let first = TVVideoGridBackPolicy.firstTarget(
                focused: focusedVideo, first: visibleVideos.first?.url
            ) {
                // Only an explicit Back changes scroll/focus. A second Back
                // from tile zero returns to the channel rail (or pops a
                // directly opened channel back into the originating detail).
                detailReturnVideoID = first
                gridBackScrollRequest &+= 1
            } else if directChannelURL != nil {
                dismiss()
            } else if focusedSubscription != nil || loadingRailFocused {
                onRevealMenu()
            } else {
                returnToChannelRail()
            }
        }
        .task { await contentPreferences.ensureLoaded(api: api) }
        .task(id: selectedChannelURL) {
            // Direct links are loaded by the first-appearance task above,
            // avoiding a second request and the initial selection race.
            guard directChannelURL == nil,
                  let selectedChannelURL,
                  lastLoadedChannelURL != selectedChannelURL else { return }
            lastLoadedChannelURL = selectedChannelURL
            await loadChannel(selectedChannelURL)
        }
        .onChange(of: focusedSubscription) { previous, next in
            railBrowsingVertically = previous != nil && next != nil
            if next != nil { listHeaderFocus = TVListHeaderFocusMemory() }
        }
        .onChange(of: focusedVideo) { _, next in
            if next != nil {
                // Consume an entry request only when a video reports focus,
                // re-enabling the channel/header controls in the same update.
                // The rail default is gated by focus ownership above, but
                // the saved rail destination survives transient focus updates.
                if focusRequest >= 0 { handledFocusRequest = focusRequest }
                detailReturnVideoID = nil
            }
        }
        .onChange(of: selectedChannelURL) { _, _ in
            subscriptionErrorMessage = nil
            watchedFilter.resetForChannelChange()
        }
        .onChange(of: videoSort) { _, _ in
            if let selectedChannelURL, !showingShorts {
                Task { await loadChannel(selectedChannelURL) }
            }
        }
        .onChange(of: contentPreferences.settings?.hideShorts) { _, hidden in
            if hidden == true && showingShorts { showingShorts = false }
        }
        .onChange(of: showingShorts) { _, _ in
            guard let selectedChannelURL else { return }
            Task { await loadChannel(selectedChannelURL) }
        }
    }

    private func watchedFilterButton(channelURL: String) -> some View {
        TVWatchedFilterMenu(selection: watchDisplayMode) { mode in
            selectWatchedFilter(mode, for: channelURL)
        }
        .focused($focusedAction, equals: "watched")
        .accessibilityIdentifier("channel-hide-watched")
    }

    /// Keep a manual continuation both below visible results and when
    /// filtering removed every tile (there is no lazy-grid sentinel).
    @ViewBuilder
    private func paginationFooter(isEmpty: Bool) -> some View {
        if error == nil && !loadingVideos {
            if loadingMore || (watchFilterActive && firstPageProgressPending) {
                ProgressView("settings.remoteLoading")
            }
            if let pageError {
                Text(pageError).foregroundStyle(.orange)
            }
            if (nextPage != nil && (watchFilterActive || isEmpty)) || pageError != nil {
                Button {
                    guard !loadingMore else { return }
                    Task { await loadMore(manual: true) }
                } label: {
                    Text(TVL10n.value(pageError == nil
                        ? "subscriptions.feedLoadMore" : "common.retry"))
                }
                .buttonStyle(.bordered)
                .focused($focusedAction, equals: "load-more")
                .accessibilityIdentifier("channel-load-more")
            }
        }
    }

    /// This action stays focusable while a request is in flight, preventing
    /// tvOS from jumping to a different video or navigation rail.
    private func subscriptionButton(channelURL: String) -> some View {
        Button {
            guard !checkingMembership, !changingSubscription else { return }
            Task {
                if knownMemberships == nil {
                    await refreshMembership()
                } else {
                    await toggleSubscription(channelURL: channelURL)
                }
            }
        } label: {
            HStack(spacing: 9) {
                if checkingMembership || changingSubscription {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: currentSubscription != nil
                          ? "checkmark.circle.fill" : "plus.circle.fill")
                }
                Text(
                    changingSubscription ? TVL10n.value("channels.subscriptionSaving") :
                    checkingMembership ? TVL10n.value("channels.subscriptionChecking") :
                    knownMemberships == nil ? TVL10n.value("channels.subscriptionRetry") :
                    currentSubscription != nil ? TVL10n.value("channels.unsubscribe") :
                    TVL10n.value("channels.subscribe")
                )
                .lineLimit(1)
            }
            .frame(minHeight: 42)
        }
        .buttonStyle(.borderedProminent)
        .tint(currentSubscription == nil ? TTTheme.accent : TTTheme.surface)
        .focused($subscriptionButtonFocused)
        .accessibilityIdentifier("channel-subscription-toggle")
        .accessibilityHint(currentSubscription != nil
                           ? TVL10n.value("channels.unsubscribeHint")
                           : TVL10n.value("channels.subscribeHint"))
    }

    @MainActor
    private func refreshMembership() async {
        guard !checkingMembership, !changingSubscription else { return }
        let id = UUID()
        membershipRequestID = id
        checkingMembership = true
        subscriptionErrorMessage = nil
        defer { if membershipRequestID == id { checkingMembership = false } }
        #if DEBUG
        if api.origin.host == "preview.invalid" {
            knownMemberships = directChannelURL == nil ? subscriptions : []
            return
        }
        #endif
        do {
            let received = try await api.subscriptions()
            try Task.checkCancellation()
            guard membershipRequestID == id else { return }
            knownMemberships = received
            // In the normal channel browser, the sidebar is the live list
            // of memberships. Do not alter the currently opened channel.
            if directChannelURL == nil {
                subscriptions = received.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if membershipRequestID == id {
                subscriptionErrorMessage = subscriptionErrorText(error)
            }
        }
    }

    @MainActor
    private func toggleSubscription(channelURL: String) async {
        guard !changingSubscription, !checkingMembership,
              let knownMemberships else { return }
        changingSubscription = true
        subscriptionErrorMessage = nil
        // Prevent an older GET from restoring a stale membership after POST/DELETE.
        membershipRequestID = UUID()
        defer { changingSubscription = false }
        let existing = TVChannelSubscriptionMembership.entry(
            for: channelURL, in: knownMemberships
        )
        do {
            let updated: [TVSubscription]
            #if DEBUG
            if api.origin.host == "preview.invalid" {
                if let existing {
                    updated = TVChannelSubscriptionMembership.removing(
                        channelURL: existing.channelUrl, from: knownMemberships
                    )
                } else {
                    updated = TVChannelSubscriptionMembership.adding(
                        TVSubscription(channelUrl: channelURL,
                                       name: channelTitle,
                                       avatarUrl: channelAvatarURL,
                                       subscribedAt: nil),
                        to: knownMemberships
                    )
                }
            } else {
                if let existing {
                    try await api.unsubscribe(channelURL: existing.channelUrl)
                    updated = TVChannelSubscriptionMembership.removing(
                        channelURL: existing.channelUrl, from: knownMemberships
                    )
                } else {
                    let added = try await api.subscribe(
                        channelURL: channelURL,
                        name: channelTitle.isEmpty ? channelURL : channelTitle,
                        avatarURL: channelAvatarURL
                    )
                    updated = TVChannelSubscriptionMembership.adding(
                        added, to: knownMemberships
                    )
                }
            }
            #else
            if let existing {
                try await api.unsubscribe(channelURL: existing.channelUrl)
                updated = TVChannelSubscriptionMembership.removing(
                    channelURL: existing.channelUrl, from: knownMemberships
                )
            } else {
                let added = try await api.subscribe(
                    channelURL: channelURL,
                    name: channelTitle.isEmpty ? channelURL : channelTitle,
                    avatarURL: channelAvatarURL
                )
                updated = TVChannelSubscriptionMembership.adding(
                    added, to: knownMemberships
                )
            }
            #endif
            // Keep the channel currently on screen after unsubscribing;
            // removing it from the subscription rail must not pop this view.
            self.knownMemberships = updated
            if directChannelURL == nil {
                subscriptions = updated.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
            }
        } catch is CancellationError {
            return
        } catch {
            // On failure the button retains the server-confirmed old status.
            if selectedChannelURL == channelURL {
                subscriptionErrorMessage = subscriptionErrorText(error)
            }
        }
    }

    private func subscriptionErrorText(_ error: Error) -> String {
        if TVServerErrorMapping.httpStatus(error) == 401 {
            return TVL10n.value("channels.subscriptionRequiresLogin")
        }
        return error.localizedDescription
    }

    private var channelRail: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("subscriptions.title")
                .font(.system(size: 27, weight: .bold))
                .padding(.top, 43)
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            if loadingSubscriptions || subscriptions.isEmpty {
                Text(loadingSubscriptions
                     ? TVL10n.value("settings.remoteLoading")
                     : TVL10n.value("subscriptions.empty"))
                    .font(.callout)
                    .foregroundStyle(TTTheme.muted)
                    .padding(16)
                    .contentShape(Rectangle())
                    .focusable(true)
                    .focusEffectDisabled(true)
                    .focused($loadingRailFocused)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    ForEach(subscriptions) { channel in
                        Button {
                            enterChannel(channel.channelUrl)
                        } label: {
                            HStack(spacing: 12) {
                                TVThumbnail(
                                    url: api.relativeMediaURL(channel.avatarUrl),
                                    origin: api.origin
                                )
                                .frame(width: 43, height: 43)
                                .clipShape(Circle())
                                Text(channel.name)
                                    .font(.system(size: 18, weight: .medium))
                                    .lineLimit(2)
                                Spacer(minLength: 0)
                                if selectedChannelURL == channel.channelUrl {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.bold())
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                            .modifier(TVRailRowHighlight(
                                focused: TVRailVisualFocus.highlights(
                                    channel.channelUrl,
                                    focused: focusedSubscription,
                                    selected: selectedChannelURL ?? channel.channelUrl,
                                    browsingWithinRail: railBrowsingVertically
                                ),
                                selected: selectedChannelURL == channel.channelUrl
                            ))
                        }
                        .buttonStyle(TVRailButtonStyle())
                        .focusEffectDisabled(true)
                        .focused($focusedSubscription, equals: channel.channelUrl)
                        .onMoveCommand { direction in
                            if direction == .right {
                                railBrowsingVertically = false
                                enterChannel(channel.channelUrl)
                            } else if direction == .left {
                                railBrowsingVertically = false
                                onRevealMenu()
                            } else if direction == .up || direction == .down {
                                railBrowsingVertically = true
                            }
                        }
                        .accessibilityIdentifier("subscription-\(channel.channelUrl)")
                    }

                }
            }
        }
        .padding(.horizontal, 13)
        .padding(.bottom, 32)
        .frame(maxHeight: .infinity)
        // Match Library and Settings; the global icon rail stays gray.
        .background(TTTheme.ink)
    }

    @MainActor
    private func enterChannel(_ url: String) {
        if selectedChannelURL == url, !loadingVideos {
            if let target = preferredVideoID ?? savedRailVideoID ?? visibleVideos.first?.url {
                // Right/Select is intentional entry from this rail. Even if
                // UIKit has already reported an intermediate geometric tile,
                // use the saved destination for this command.
                focusedVideo = target
            } else {
                enterGridAfterLoad = true
            }
        } else {
            railReturnVideoID = nil
            detailReturnVideoID = nil
            enterGridAfterLoad = true
            let host = URLComponents(string: url)?.host?.lowercased() ?? ""
            if host != "youtube.com" && !host.hasSuffix(".youtube.com") {
                showingShorts = false
            }
            selectedChannelURL = url
        }
    }

    @MainActor
    private func selectWatchedFilter(_ mode: TVWatchedDisplayMode, for channelURL: String) {
        guard selectedChannelURL == channelURL, watchDisplayMode != mode else { return }
        let previous = visibleVideos.map(\.url)
        watchedFilter.select(mode, for: channelURL)
        if watchFilterActive, let updated = TVWatchedDisplayFilter.applyingProgress(
            videos, mode: watchDisplayMode, thresholdPercent: contentPreferences.watchedThresholdPercent,
            synchronizeAll: true, position: { TVLocalProgress.shared.position(for: $0.url) }
        ) {
            videos = updated
        }
        repairSavedFocus(previous: previous, remaining: visibleVideos.map(\.url))
        autoLoadIfEmpty()
    }

    @MainActor
    private func repairSavedFocus(previous: [String], remaining: [String]) {
        func replacement(_ id: String?) -> String? {
            guard let id else { return nil }
            if remaining.contains(id) { return id }
            return TVHomeReturnFocusPolicy.afterRemoving(id, previous: previous, remaining: remaining)
        }
        if let id = detailReturnVideoID, !remaining.contains(id) {
            detailReturnVideoID = replacement(id)
        }
        if let id = railReturnVideoID, !remaining.contains(id) {
            railReturnVideoID = replacement(id)
        }
    }

    @MainActor
    private func applyWatchedUpdates(_ updated: [VideoItem]) {
        let previous = visibleVideos.map(\.url)
        let remaining = visibleRows(updated).map(\.url)
        let origin = focusedVideo ?? (focusedSubscription == nil && !headerHasFocus
            ? detailReturnVideoID ?? videoMenu.activeMutationFocusID : nil)
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            videos = updated
            repairSavedFocus(previous: previous, remaining: remaining)
            if let origin, previous.contains(origin), !remaining.contains(origin),
               !TVPlaybackVisibility.shared.isVisible {
                if let target = TVHomeReturnFocusPolicy.afterRemoving(
                    origin, previous: previous, remaining: remaining
                ) {
                    restoreVideoFocus(target)
                } else {
                    focusedVideo = nil
                    focusedAction = "watched"
                }
            }
        }
        autoLoadIfEmpty()
    }

    @MainActor
    private func reconcileRecordedProgress(_ positions: [String: Int64], synchronizeAll: Bool = false) {
        guard watchFilterActive, !positions.isEmpty,
              let updated = TVWatchedDisplayFilter.applyingProgress(
            videos, mode: watchDisplayMode, thresholdPercent: contentPreferences.watchedThresholdPercent,
            synchronizeAll: synchronizeAll,
            position: { TVLocalProgress.position(for: $0.url, in: positions) }
        ) else { return }
        applyWatchedUpdates(updated)
    }

    @MainActor
    private func prepareWatchedProgress(_ video: VideoItem, _ position: Int64) {
        guard let index = videos.firstIndex(where: { $0.url == video.url }) else { return }
        // Shorts may acquire their real duration only when the menu opens.
        // Preserve that evidence even if the user enables the filter later.
        var row = videos[index]
        let neededDuration = (row.duration ?? 0) <= 0 && (video.duration ?? 0) > 0
        guard watchFilterActive || neededDuration else { return }
        if neededDuration { row.duration = video.duration }
        row = row.withProgress(position, thresholdPercent: contentPreferences.watchedThresholdPercent)
        if row != videos[index] {
            if watchFilterActive {
                var updated = videos
                updated[index] = row
                applyWatchedUpdates(updated)
            } else {
                videos[index] = row
            }
        }
    }

    @MainActor
    private func rememberDirectPlaybackFocus(_ id: String) {
        // Register the exact native return preference before the local push.
        // Do not change the currently focused tile or redirect focus on pop.
        detailReturnVideoID = id
    }

    @MainActor
    private func restoreDestinationFocus(_ id: String) {
        if watchFilterActive { reconcileRecordedProgress(TVLocalProgress.shared.positions) }
        guard watchFilterActive else {
            restoreVideoFocus(id)
            return
        }
        if visibleVideos.contains(where: { $0.url == id }) {
            restoreVideoFocus(id)
        } else if videos.contains(where: { $0.url == id }) {
            let remaining = visibleVideos.map(\.url)
            if let target = TVHomeReturnFocusPolicy.afterRemoving(
                id, previous: contentPreferences.displayed(videos).map(\.url), remaining: remaining
            ) {
                restoreVideoFocus(target)
            } else {
                focusedVideo = nil
                focusedAction = "watched"
            }
        }
    }

    @MainActor
    private func autoLoadIfEmpty() {
        guard watchFilterActive, focusRequest >= 0, !TVPlaybackVisibility.shared.isVisible,
              canAutomaticallyLoad, visibleVideos.isEmpty else { return }
        Task { await loadMore(onlyIfEmpty: true) }
    }

    @MainActor
    private func restoreVideoFocus(_ id: String) {
        guard error == nil, visibleVideos.contains(where: { $0.url == id }) else { return }
        // Keep both native return paths tied to the exact action origin.
        // No delayed reassignment after the user continues navigating.
        detailReturnVideoID = id
        railReturnVideoID = id
        focusedVideo = id
    }

    @MainActor
    private func returnToChannelRail(from sourceID: String? = nil) {
        // The grid's left-edge command supplies the actual source card.
        // FocusState may already be changing during that same native move.
        if let selected = sourceID ?? focusedVideo,
           visibleVideos.contains(where: { $0.url == selected }) {
            railReturnVideoID = selected
        }
        detailReturnVideoID = nil
        // The secondary rail has a native user-initiated default target;
        // no delayed focus correction is needed.
        focusedSubscription = selectedChannelURL
    }

    @MainActor
    private func reconcileMutations(_ events: [TVVideoMutationCenter.Event]) {
        let pending = events.filter {
            $0.id > mutationCursor.lastID && $0.accountScope == api.metadataCacheScope
        }
        mutationCursor.lastID = max(mutationCursor.lastID, events.last?.id ?? 0)
        guard !pending.isEmpty else { return }
        let blockedSelectedChannel = pending.contains { event in
            if case .channelBlocked = event.kind {
                return event.channelURL == selectedChannelURL
            }
            return false
        }
        guard blockedSelectedChannel || videos.contains(where: { video in
            pending.contains { $0.removes(video) }
        }) else { return }
        let previous = visibleVideos.map(\.url)
        let origin = focusedVideo ?? (focusedSubscription == nil && !headerHasFocus
            ? detailReturnVideoID ?? videoMenu.activeMutationFocusID : nil)
        if blockedSelectedChannel {
            videos.removeAll()
            // No filtered-empty continuation for a deliberately blocked channel.
            nextPage = nil
            loadedPageContext = nil
            channelRequestID = UUID()
            pageRequestID = UUID()
            firstPageProgressPending = false
            loadingVideos = false
            loadingMore = false
        } else {
            videos.removeAll { video in pending.contains { $0.removes(video) } }
        }
        let remaining = visibleVideos.map(\.url)
        if let target = railReturnVideoID, !remaining.contains(target) {
            railReturnVideoID = nil
        }
        if let target = detailReturnVideoID, !remaining.contains(target) {
            detailReturnVideoID = nil
        }
        // A blocking action can remove the source card altogether. Keep
        // focus at the adjacent surviving card (or Refresh if none remain).
        // Never pull a user back from a rail/header they already moved to.
        if let origin, previous.contains(origin), !remaining.contains(origin) {
            if let successor = TVHomeReturnFocusPolicy.afterRemoving(
                origin, previous: previous, remaining: remaining
            ) {
                restoreVideoFocus(successor)
            } else {
                focusedVideo = nil
                focusedAction = "refresh"
            }
        }
    }

    @MainActor
    private func reload() async {
        #if DEBUG
        if api.origin.host == "preview.invalid" {
            // Network-free Siri Remote focus regressions in CI.
            subscriptions = [
                TVSubscription(channelUrl: "https://preview.invalid/channel/a",
                               name: "Beispielkanal A", avatarUrl: "", subscribedAt: nil),
                TVSubscription(channelUrl: "https://preview.invalid/channel/b",
                               name: "Beispielkanal B", avatarUrl: "", subscribedAt: nil)
            ]
            knownMemberships = subscriptions
            selectedChannelURL = subscriptions.first?.channelUrl
            await Task.yield()
            if focusRequest >= 0 { focusedSubscription = selectedChannelURL }
            return
        }
        #endif
        loadingSubscriptions = true
        error = nil
        defer { loadingSubscriptions = false }
        do {
            let received = try await api.subscriptions()
            try Task.checkCancellation()
            subscriptions = received.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            knownMemberships = received
            if !subscriptions.contains(where: { $0.channelUrl == selectedChannelURL }) {
                selectedChannelURL = subscriptions.first?.channelUrl
            }
            await Task.yield()
            // In global-menu preview mode (focusRequest == -1) this screen
            // may load data but must never take focus from the main rail.
            if focusRequest >= 0, focusedVideo == nil,
               focusedAction == nil, focusedChannelTab == nil,
               !subscriptionButtonFocused {
                focusedSubscription = selectedChannelURL
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor
    private func withLocalWatchedProgress(_ rows: [VideoItem]) -> [VideoItem] {
        guard watchFilterActive, !TVLocalProgress.shared.positions.isEmpty else { return rows }
        return TVWatchedDisplayFilter.applyingProgress(
            rows, mode: watchDisplayMode, thresholdPercent: contentPreferences.watchedThresholdPercent,
            synchronizeAll: true, position: { TVLocalProgress.shared.position(for: $0.url) }
        ) ?? rows
    }

    private func continuation(_ candidate: String?, after cursor: String? = nil) -> String? {
        guard let candidate, !candidate.isEmpty, candidate != cursor else { return nil }
        return candidate
    }

    @MainActor
    private func installChannelPage(_ rows: [VideoItem], next: String?, context: PageContext) {
        displayedChannelURL = context.channelURL
        loadedPageContext = context
        videos = withLocalWatchedProgress(rows)
        nextPage = continuation(next)
        loadingVideos = false
        if enterGridAfterLoad {
            enterGridAfterLoad = false
            if let first = visibleVideos.first {
                focusedVideo = first.url
            } else {
                focusedAction = watchFilterActive ? "watched" : "refresh"
            }
        }
    }

    @MainActor
    private func mergeProgress(_ enriched: [VideoItem]) {
        let positions: [String: Int64] = Dictionary(enriched.compactMap { row in
            row.watchPositionMs.map { (row.url, $0) }
        }, uniquingKeysWith: { first, _ in first })
        guard !positions.isEmpty else { return }
        let threshold = contentPreferences.watchedThresholdPercent
        // A late first-page enrichment must not discard a newly appended
        // page, resurrect a removed card, or overwrite its newer metadata.
        let updated = videos.map { row in
            positions[row.url].map { row.withProgress($0, thresholdPercent: threshold) } ?? row
        }
        if updated != videos {
            if watchFilterActive { applyWatchedUpdates(updated) }
            else { videos = updated }
        }
    }

    @MainActor
    private func loadChannel(_ channelURL: String) async {
        let context = PageContext(channelURL: channelURL, shorts: showingShorts, sort: videoSort)
        let identifier = UUID()
        channelRequestID = identifier
        pageRequestID = UUID()
        loadingMore = false
        if watchFilterActive { watchedFilter.restartPagination() }
        loadedPageContext = nil
        firstPageProgressPending = false

        #if DEBUG
        if api.origin.host == "preview.invalid" {
            channelTitle = subscriptions.first(where: { $0.channelUrl == channelURL })?.name
                ?? (directChannelURL == channelURL ? directChannelName ?? "" : "")
            channelDescription = ""
            channelAvatarURL = ""
            channelBannerURL = ""
            let rows = (0..<9).map { index in
                var video = VideoItem(
                    id: "subscription-preview-\(index)",
                    title: "Abonniertes Video \(index + 1)",
                    url: "https://youtu.be/ui-preview-\(index)",
                    thumbnailUrl: nil, uploaderName: "Beispielkanal",
                    duration: 500, isLive: false
                )
                if index == 2 { video.watchPositionMs = 480_000 }
                if index == 4 { video.watchPositionMs = 120_000 }
                return video
            }
            // Keep the preview's established native focus behavior while
            // exercising the same filtered display and page context.
            displayedChannelURL = channelURL
            loadedPageContext = context
            videos = withLocalWatchedProgress(rows)
            nextPage = nil
            loadingVideos = false
            if enterGridAfterLoad {
                enterGridAfterLoad = false
                await Task.yield()
                if selectedChannelURL == channelURL { focusedVideo = visibleVideos.first?.url }
            }
            return
        }
        #endif

        loadingVideos = true
        nextPage = nil
        if displayedChannelURL != channelURL {
            // Different channel: discard old content. For a same-channel
            // sort/refresh keep the existing controls and grid mounted.
            videos = []
            channelTitle = subscriptions.first(where: { $0.channelUrl == channelURL })?.name
                ?? (directChannelURL == channelURL ? directChannelName ?? "" : "")
            channelDescription = ""
            channelAvatarURL = subscriptions.first(where: { $0.channelUrl == channelURL })?.avatarUrl ?? ""
            channelBannerURL = ""
            hasCourses = false
        }
        error = nil
        pageError = nil
        defer {
            if channelRequestID == identifier {
                loadingVideos = false
                firstPageProgressPending = false
                if !Task.isCancelled { autoLoadIfEmpty() }
            }
        }
        do {
            let response = try await api.channel(channelURL, shorts: context.shorts,
                                                 sort: context.sort)
            try Task.checkCancellation()
            guard channelRequestID == identifier, pageContext == context else { return }
            await TVChannelArtworkCache.shared.remember(response, for: channelURL, api: api)
            guard !Task.isCancelled, channelRequestID == identifier, pageContext == context else { return }
            channelTitle = response.name
            channelAvatarURL = response.avatarUrl ?? ""
            channelBannerURL = response.bannerUrl ?? ""
            channelDescription = response.description ?? ""
            hasCourses = response.hasCourses == true
            let channelVideos = response.videos.map { item in
                var result = item
                if result.uploaderUrl == nil { result.uploaderUrl = channelURL }
                return result
            }
            // Preserve the existing fast initial display with the filter off.
            // When on, use the very same progress batch BEFORE publishing
            // rows so completed videos do not flash into the results.
            let showImmediately = !watchFilterActive
            firstPageProgressPending = true
            if showImmediately {
                installChannelPage(channelVideos, next: response.nextpage, context: context)
            }
            let enriched = await api.withProgress(channelVideos)
            guard !Task.isCancelled, channelRequestID == identifier, pageContext == context else { return }
            if showImmediately {
                mergeProgress(withLocalWatchedProgress(enriched))
            } else {
                installChannelPage(enriched, next: response.nextpage, context: context)
            }
        } catch is CancellationError {
            return
        } catch {
            if channelRequestID == identifier && pageContext == context {
                self.error = error.localizedDescription
            }
        }
    }

    @MainActor
    private func loadMore(manual: Bool = false, onlyIfEmpty: Bool = false) async {
        guard !Task.isCancelled, !loadingMore, !loadingVideos, nextPage != nil,
              !watchFilterActive || (focusRequest >= 0 && !TVPlaybackVisibility.shared.isVisible),
              let context = pageContext, loadedPageContext == context, error == nil,
              manual || pageError == nil,
              !onlyIfEmpty || (watchFilterActive && visibleVideos.isEmpty),
              !watchFilterActive || (!firstPageProgressPending && (manual || watchedFilter.mayAutoLoad))
        else { return }

        if manual && watchFilterActive { watchedFilter.restartPagination() }
        let filterRevision = watchedFilter.revision
        let channelID = channelRequestID
        let identifier = UUID()
        pageRequestID = identifier
        pageError = nil
        loadingMore = true
        func stillCurrent() -> Bool {
            pageRequestID == identifier && channelRequestID == channelID &&
                pageContext == context && loadedPageContext == context
        }
        defer {
            if pageRequestID == identifier {
                loadingMore = false
                // A toggle during the request invalidates the old paging
                // streak. Only an actually empty new filter may restart it.
                if !Task.isCancelled, stillCurrent(), watchedFilter.revision != filterRevision {
                    autoLoadIfEmpty()
                }
            }
        }

        // A visible tail can remain identical when every card on the next
        // page is hidden. In that case onAppear will not fire again. Continue
        // serially until a visible result, error, end, or three empty pages.
        var attemptedCursors = Set<String>()
        while let cursor = nextPage, stillCurrent(), !Task.isCancelled {
            guard !watchFilterActive || attemptedCursors.insert(cursor).inserted else {
                nextPage = nil
                return
            }
            do {
                let response = try await api.channel(context.channelURL, nextpage: cursor,
                    shorts: context.shorts, sort: context.sort)
                try Task.checkCancellation()
                guard stillCurrent(), nextPage == cursor else { return }
                var seen = Set(videos.map(\.url))
                let fresh = response.videos.map { item in
                    var result = item
                    if result.uploaderUrl == nil { result.uploaderUrl = context.channelURL }
                    return result
                }.filter { seen.insert($0.url).inserted }
                let next = continuation(response.nextpage, after: cursor)
                let showImmediately = !watchFilterActive
                if showImmediately {
                    videos += fresh
                    nextPage = next
                }
                let enriched = await api.withProgress(fresh)
                guard !Task.isCancelled, stillCurrent() else { return }
                let resolved = withLocalWatchedProgress(enriched)
                if showImmediately {
                    mergeProgress(resolved)
                } else {
                    videos += resolved
                    nextPage = next
                }
                let visibleNew = watchFilterActive || focusedAction == "load-more" ? visibleRows(resolved) : []
                if focusedAction == "load-more" {
                    if let target = visibleNew.first {
                        restoreVideoFocus(target.url)
                    } else if nextPage == nil {
                        if let target = visibleVideos.last { restoreVideoFocus(target.url) }
                        else { focusedAction = watchFilterActive ? "watched" : "refresh" }
                    }
                }
                // No automatic additional work when the filter is off, or
                // after the active channel/filter changed during the fetch.
                guard watchFilterActive, watchedFilter.revision == filterRevision else { return }
                let visibleCount = visibleNew.count
                watchedFilter.receivedPage(visibleCount: visibleCount)
                guard visibleCount == 0, watchedFilter.mayAutoLoad, nextPage != nil,
                      focusRequest >= 0, !TVPlaybackVisibility.shared.isVisible else { return }
            } catch is CancellationError {
                return
            } catch {
                if stillCurrent(), !Task.isCancelled { pageError = error.localizedDescription }
                return
            }
        }
    }
}
