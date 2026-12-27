import SwiftUI

enum TVChannelSearchAddress {
    static func url(channelURL: String, term: String) throws -> String {
        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, var parts = URLComponents(string: channelURL),
              let host = parts.host?.lowercased(),
              host == "youtube.com" || host.hasSuffix(".youtube.com") else {
            throw TypeTypeError.invalidServerAddress
        }
        var segments = parts.path.split(separator: "/").map(String.init)
        if let last = segments.last, ["videos","shorts","streams","search","featured",
                                      "playlists","community","about","podcasts","releases"].contains(last) {
            segments.removeLast()
        }
        guard !segments.isEmpty else { throw TypeTypeError.invalidServerAddress }
        parts.path = "/" + (segments + ["search"]).joined(separator: "/")
        parts.setTypeTypeQueryItems([URLQueryItem(name: "query", value: clean)])
        parts.fragment = nil
        guard let url = parts.url else { throw TypeTypeError.invalidServerAddress }
        return url.absoluteString
    }
}

/// A dedicated channel-local destination. No request until Search is pressed.
struct TVChannelSearchView: View {
    let api: TypeTypeAPI
    let channelURL: String
    let channelName: String
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var preferences = TVContentPreferences.shared
    @StateObject private var menu = TVHomeMenuCoordinator()
    @State private var term = ""
    @State private var submitted = ""
    @State private var videos: [VideoItem] = []
    @State private var cursor: String?
    @State private var totalCount: Int?
    @State private var detailReturnVideoID: String?
    @State private var loading = false
    @State private var error: String?
    @State private var request = UUID()
    @State private var fetch: Task<Void, Never>?
    @State private var mutationCursor = TVVideoMutationCursor()
    @FocusState private var fieldFocused: Bool
    @FocusState private var focusedVideo: String?
    @FocusState private var focusedRefresh: Bool
    @FocusState private var focusedPlayAll: Bool
    @FocusState private var focusedBack: Bool
    @FocusState private var focusedSubmit: Bool
    @State private var listHeaderFocus = TVListHeaderFocusMemory()
    private var headerReturnVideoID: String? { listHeaderFocus.target(in: visible.map(\.url)) }
    private var preferredVideoID: String? {
        let headerFocused = focusedBack || fieldFocused || focusedSubmit || focusedRefresh || focusedPlayAll
        let saved = headerReturnVideoID ?? detailReturnVideoID ??
            (focusedVideo == nil && !headerFocused ? listHeaderFocus.lastCardID : nil)
        guard let saved, visible.contains(where: { $0.url == saved }) else { return nil }
        return saved
    }

    private var visible: [VideoItem] { preferences.displayed(videos) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 25) {
                HStack {
                    Button("common.back") { dismiss() }.buttonStyle(.bordered)
                        .focused($focusedBack)
                    Text(channelName).font(.title.bold()).lineLimit(1)
                    Spacer()
                }
                HStack {
                    TextField("channels.search", text: $term)
                        .focused($fieldFocused)
                        .autocorrectionDisabled()
                        .onSubmit { search() }
                    Button("nav.search") { search() }
                        .buttonStyle(.borderedProminent)
                        .focused($focusedSubmit)
                        .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    NavigationLink {
                        TVPlaylistPlaybackView(api: api, videos: visible)
                    } label: {
                        Label("playlist.playAll", systemImage: "play.fill")
                    }
                    .buttonStyle(.bordered)
                    .focused($focusedPlayAll)
                    .disabled(visible.isEmpty)
                    .accessibilityIdentifier("channel-search-play-all")
                    Button {
                        guard !loading, !submitted.isEmpty else { return }
                        load(page: nil, retainResults: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("common.refresh")
                    .accessibilityIdentifier("channel-search-refresh")
                    .focused($focusedRefresh)
                    .disabled(loading || submitted.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusSection()
                if loading { ProgressView("settings.remoteLoading") }
                if let error { Text(error).foregroundStyle(.orange) }
                if !submitted.isEmpty && (!loading || !visible.isEmpty) && error == nil {
                    TVSearchResultSummary(query: submitted, serverTotal: totalCount, loaded: visible.count)
                        .accessibilityIdentifier("channel-search-status")
                }
                if !submitted.isEmpty && !loading && visible.isEmpty && error == nil {
                    Text("channels.searchEmpty").foregroundStyle(TTTheme.muted)
                }
                if !visible.isEmpty {
                    TVSharedVideoGrid(snapshot: TVSharedVideoGridSnapshot(
                        videos: visible, scope: api.metadataCacheScope,
                        destination: "channel-search-" + channelURL + "-" + submitted,
                        focusPrefix: "", accessibilityPrefix: "channel-search-result-",
                        columns: 4, columnSpacing: 26, rowSpacing: 30,
                        canLoadMore: cursor != nil && !loading && error == nil,
                        loadAhead: 8, lookupMissingMetadata: false,
                        isWatchLaterEntry: false, playbackQueue: nil, highlightQuery: submitted),
                        api: api, focus: $focusedVideo, menu: menu,
                        headerReturnID: preferredVideoID,
                        onReturnToList: restoreVideoFocus,
                        onPrepareDirectPlayback: rememberPlaybackFocus,
                        onLeftEdge: { _ in },
                        onApproachEnd: { append() })
                        .equatable()
                }
                if cursor != nil && !loading {
                    Button("search.loadMore") { append() }.buttonStyle(.bordered)
                }
            }
            .padding(42)
        }
        .defaultFocus($fieldFocused, preferredVideoID == nil)
        .defaultFocus($focusedVideo, preferredVideoID,
            priority: preferredVideoID == nil ? .automatic : .userInitiated)
        .modifier(TVScopedDirectPlayback<TVChannelSearchView>(api: api))
        .rememberListHeaderFocus($listHeaderFocus,
            context: api.metadataCacheScope + "|channel-search|" + channelURL + "|" + submitted,
            focusedID: focusedVideo,
            headerFocused: focusedBack || fieldFocused || focusedSubmit || focusedRefresh || focusedPlayAll,
            visibleIDs: visible.map(\.url))
        .modifier(TVHomeMenuPresentation(model: menu))
        .onReceive(TVVideoMutationCenter.shared.$events) { events in
            let pending = events.filter { $0.id > mutationCursor.lastID && $0.accountScope == api.metadataCacheScope }
            mutationCursor.lastID = max(mutationCursor.lastID, events.last?.id ?? 0)
            if videos.contains(where: { row in pending.contains { $0.removes(row) } }) {
                videos.removeAll { row in pending.contains { $0.removes(row) } }
            }
        }
        .onChange(of: menu.focusRestoreRequest) { _, _ in
            if let id = menu.focusRestoreTarget, visible.contains(where: { $0.url == id }) {
                focusedVideo = id
            }
        }
        .task {
            #if DEBUG
            if api.origin.host == "preview.invalid", submitted.isEmpty {
                term = "Video"
                submitted = term
                videos = (0..<8).map { index in
                    VideoItem(id: "channel-search-preview-\(index)",
                        title: "Video \(index + 1)",
                        url: "https://youtu.be/search-preview-\(index)",
                        thumbnailUrl: nil, uploaderName: "Beispielkanal",
                        duration: 500, isLive: false)
                }
                detailReturnVideoID = videos.first?.url
                focusedVideo = detailReturnVideoID
            }
            #endif
            await preferences.ensureLoaded(api: api)
            async let likes: Void = TVFavoriteMembership.shared.ensureLoaded(api: api)
            async let playlists: Void = TVPlaylistMembership.shared.ensureLoaded(api: api)
            async let saved: Void = TVWatchLaterMembership.shared.ensureLoaded(api: api)
            _ = await (likes, playlists, saved)
        }
        .onDisappear {
            fetch?.cancel()
            fetch = nil
            loading = false
        }
    }

    @MainActor
    private func rememberPlaybackFocus(_ id: String) {
        // The native focus engine already owns this tile. Register its
        // return preference while the search screen is still mounted.
        // Do not write FocusState or the navigation binding during the pop.
        detailReturnVideoID = id
        if listHeaderFocus.returnID != nil { listHeaderFocus = TVListHeaderFocusMemory() }
    }

    @MainActor
    private func restoreVideoFocus(_ id: String) {
        guard visible.contains(where: { $0.url == id }) else { return }
        detailReturnVideoID = id
        focusedVideo = id
    }

    private func search() {
        let clean = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        fetch?.cancel()
        submitted = clean
        videos = []
        cursor = nil
        totalCount = nil
        detailReturnVideoID = nil
        load(page: nil)
    }

    private func append() {
        guard !loading, let cursor else { return }
        load(page: cursor)
    }

    private func load(page: String?, retainResults: Bool = false) {
        let id = UUID()
        let scope = api.metadataCacheScope
        let query = submitted
        request = id
        loading = true
        error = nil
        fetch = Task { @MainActor in
            defer { if request == id { loading = false; fetch = nil } }
            do {
                let response = try await api.searchChannel(channelURL, term: query, nextpage: page)
                let enriched = await api.withProgress(response.videos)
                guard !Task.isCancelled, request == id, api.metadataCacheScope == scope else { return }
                videos = TVHistoryDeduplicator.unique(page == nil ? enriched : videos + enriched)
                cursor = response.nextpage == page ? nil : response.nextpage
                if page == nil { totalCount = response.totalCount }
                else if let count = response.totalCount { totalCount = count }
                if page == nil, !retainResults, let first = visible.first { focusedVideo = first.url }
            } catch {
                if !Task.isCancelled && request == id { self.error = error.localizedDescription }
            }
        }
    }
}
