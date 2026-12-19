import SwiftUI

struct VideoDetailView: View {
    let api: TypeTypeAPI
    let video: VideoItem
    var playbackQueue: [VideoItem]? = nil
    var onReturnToList: (() -> Void)? = nil
    var onReturnedVideo: ((VideoItem) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var heroVisible = false
    @State private var favorite = false
    @State private var disliked = false
    @State private var watchLater = false
    @State private var activityLoaded = false
    @State private var activitySaving = false
    @State private var activityError: String?
    @State private var streamMetadata: StreamInfo?
    @State private var channelArtwork: TVChannelArtwork?
    @ObservedObject private var contentPreferences = TVContentPreferences.shared
    @State private var savedPositionMs: Int64?
    @State private var progressSaving = false
    @State private var progressError: String?
    @ObservedObject private var localProgress = TVLocalProgress.shared

    // Read-only native focus identity for visual feedback. tvOS determines
    // the next target using actual layout, not a per-button direction graph.
    enum DetailFocus: Hashable {
        case play, back, favorite, dislike, watchLater, channel
        case markWatched, playlist, descriptionEntry, descriptionBody, commentsTab
    }

    private enum DetailPane {
        case description, comments
    }

    @State private var selectedPane: DetailPane = .description
    @FocusState private var focusedDetail: DetailFocus?
    @State private var fullDescriptionPresented = false
    @State private var playbackOpened = false
    @State private var playPauseRequested = false
    @State private var deArrowKey: String?
    @State private var deArrowDisplay: TVDeArrowDisplay?

    private var youtube: Bool { VideoAddress.youtubeID(video.url) != nil }
    private var isOngoingLive: Bool {
        TVLiveStreamDisplayPolicy.isOngoing(video)
    }
    private var showsMarkWatched: Bool {
        !isOngoingLive &&
        ((detailedVideo.duration ?? 0) > 0 || detailedVideo.isShort)
    }

    private var channelName: String? {
        let fromVideo = video.uploaderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fromStream = streamMetadata?.uploaderName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return [fromVideo, fromStream].compactMap { $0 }.first { !$0.isEmpty }
    }

    private var channelURL: String? {
        TVVideoMetadata.channelURL(for: video, stream: streamMetadata)
    }

    private var descriptionText: String? {
        #if DEBUG
        if api.origin.host == "preview.invalid" {
            return Array(repeating:
                "Eine ausführliche Testbeschreibung für die Siri Remote. " +
                "Dieser Text bleibt ein einziger Block und kann in beide Richtungen gescrollt werden.",
                count: 38).joined(separator: "\n\n")
        }
        #endif
        return streamMetadata?.description
    }
    private var detailedVideo: VideoItem {
        TVVideoMetadata.merged(video, stream: streamMetadata)
    }
    private var selectedDeArrow: TVDeArrowDisplay? {
        let key = TVDeArrowPolicy.key(
            video: video, api: api, settings: contentPreferences.settings
        )
        guard key != nil, key == deArrowKey else { return nil }
        return deArrowDisplay
    }
    private var playbackPosition: Int64 {
        let saved = max(0, localProgress.position(for: video.url) ??
            savedPositionMs ?? video.watchPositionMs ?? 0)
        // A stale server progress record can exceed the video's duration
        // (e.g. the screenshot showed 10:20 / 3:33). Never present an
        // impossible position even if its completed flag is correct.
        guard let duration = detailedVideo.duration, duration > 0 else { return saved }
        guard duration <= Int64.max / 1_000 else { return saved }
        return min(saved, Int64(duration) * 1_000)
    }
    private var watchedFraction: Double {
        guard let duration = detailedVideo.duration, duration > 0 else { return 0 }
        return max(0, min(1, Double(playbackPosition) / (Double(duration) * 1_000)))
    }
    private var isMarkedWatched: Bool {
        TVWatchedState.isWatched(
            detailedVideo,
            positionMs: localProgress.position(for: video.url) ??
                savedPositionMs ?? video.watchPositionMs,
            thresholdPercent: contentPreferences.watchedThresholdPercent
        )
    }


    var body: some View {
        ScrollView {
            // The hero sizes itself to the complete title and action rows.
            // A fixed GeometryReader height used to clip buttons on long
            // titles while the progress section overlapped them.
            VStack(alignment: .leading, spacing: 22) {
                    Text(TVL10n.value(TVLiveStreamDisplayPolicy.isUpcoming(detailedVideo)
                        ? "video.upcomingBadge" : (isOngoingLive ? "video.liveBadge" : "video.badge")))
                        .font(.subheadline.bold()).tracking(2.5)
                        .foregroundStyle(TTTheme.accent)
                    Text(selectedDeArrow?.title ?? video.title)
                        .font(.system(size: 53, weight: .bold))
                        .frame(maxWidth: 830, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let channel = channelName {
                        if let channelURL {
                            NavigationLink {
                                TVSubscriptionsView(
                                    api: api,
                                    directChannelURL: channelURL,
                                    directChannelName: channel
                                )
                            } label: {
                                HStack(spacing: 10) {
                                    TVChannelAvatar(
                                        api: api, imageURL: channelArtwork?.avatarURL,
                                        size: 38
                                    )
                                    Text(channel)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.bold())
                                }
                            }
                            .buttonStyle(.bordered)
                            .tint(TTTheme.muted)
                            .accessibilityIdentifier("video-open-channel")
                            .focused($focusedDetail, equals: .channel)
                        } else {
                            HStack(spacing: 10) {
                                TVChannelAvatar(
                                    api: api, imageURL: channelArtwork?.avatarURL,
                                    size: 38
                                )
                                Text(channel)
                            }
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    if let metadata = TVVideoMetadata.subtitle(for: detailedVideo) {
                        Text(metadata)
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.84))
                    }
                    HStack(spacing: 22) {
                        if TVLiveStreamDisplayPolicy.isUpcoming(detailedVideo) {
                            Label("video.upcomingBadge", systemImage: "calendar")
                                .foregroundStyle(TTTheme.accent)
                        } else if isOngoingLive {
                            Label("video.liveStream", systemImage: "dot.radiowaves.left.and.right")
                                .foregroundStyle(TTTheme.accent)
                        } else {
                            if TVLiveStreamDisplayPolicy.isRecording(detailedVideo) {
                                Label("video.recordingBadge", systemImage: "record.circle")
                            }
                            if let seconds = detailedVideo.duration, seconds > 0 {
                                Label(TTTheme.time(seconds), systemImage: "clock")
                            }
                        }
                        if detailedVideo.isShort && !isOngoingLive {
                            Label("video.shortsBadge", systemImage: "play.rectangle.fill")
                        }
                        Text(youtube && !isOngoingLive
                            ? "YouTube · SABR"
                            : TVL10n.value("video.providerNative"))
                    }
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.72))
                    HStack(alignment: .top, spacing: 36) {
                        VStack(alignment: .leading, spacing: 18) {
                            // Independent rows preserve the original button sizing.
                            // Native tvOS focus navigation remains unchanged.
                                HStack(spacing: 18) {
                                    NavigationLink {
                                        TVDirectPlaybackDestination(
                                            api: api, video: detailedVideo,
                                            playbackQueue: playbackQueue
                                        )
                                        .onAppear { playbackOpened = true }
                                    } label: {
                                        Label {
                                            if isOngoingLive {
                                                Text("video.viewLive")
                                            } else {
                                                Text("video.play")
                                            }
                                        } icon: {
                                            Image(systemName: "play.fill")
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(TTTheme.accent)
                                    .focused($focusedDetail, equals: .play)
                                    .accessibilityIdentifier("video-play")

                                    Button { returnToList() } label: {
                                        Label("common.back", systemImage: "chevron.left")
                                    }
                                    .buttonStyle(.bordered)
                                    .focused($focusedDetail, equals: .back)
                                    .accessibilityIdentifier("video-detail-back")

                                    Button {
                                        Task { await changeFavorite() }
                                    } label: {
                                        Label(TVL10n.value("action.like"),
                                              systemImage: favorite ? "hand.thumbsup.fill" : "hand.thumbsup")
                                            .symbolEffect(.bounce, value: favorite && !reduceMotion)
                                    }
                                    .accessibilityAddTraits(favorite ? .isSelected : [])
                                    .buttonStyle(.bordered)
                                    .tint(favorite ? TTTheme.accent : TTTheme.muted)
                                    // Keep a focused action eligible while its
                                    // write is in flight. Disabling it transfers
                                    // native focus to the nearest second-row
                                    // button (often "Mark watched").
                                    .disabled(!activityLoaded)
                                    .focused($focusedDetail, equals: .favorite)
                                    .accessibilityIdentifier("video-detail-favorite")

                                    if !api.isGuestSession {
                                        Button {
                                            Task { await changeDislike() }
                                        } label: {
                                            Label("action.dislike", systemImage: disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(disliked ? TTTheme.accent : TTTheme.muted)
                                        .accessibilityAddTraits(disliked ? .isSelected : [])
                                        .disabled(!activityLoaded)
                                        .focused($focusedDetail, equals: .dislike)
                                        .accessibilityIdentifier("video-detail-dislike")
                                    }

                                    Button {
                                        Task { await changeWatchLater() }
                                    } label: {
                                        Label(TVL10n.value("library.watchLater"),
                                              systemImage: watchLater ? "bookmark.fill" : "bookmark")
                                            .symbolEffect(.bounce, value: watchLater && !reduceMotion)
                                    }
                                    .accessibilityAddTraits(watchLater ? .isSelected : [])
                                    .buttonStyle(.bordered)
                                    .tint(watchLater ? TTTheme.accent : TTTheme.muted)
                                    .disabled(!activityLoaded)
                                    .focused($focusedDetail, equals: .watchLater)
                                    .accessibilityIdentifier("video-detail-watch-later")
                                }

                                // Keep "Mark watched" directly below Play,
                                // first and leftmost in the second action row.
                                HStack(spacing: 18) {
                                    if showsMarkWatched {
                                        Button {
                                            Task { await changeWatched() }
                                        } label: {
                                            Label(isMarkedWatched
                                                  ? "action.markUnwatched" : "action.markWatched",
                                                  systemImage: isMarkedWatched
                                                      ? "arrow.uturn.backward.circle" : "checkmark.circle")
                                        }
                                        .buttonStyle(.bordered)
                                        // The async save guard remains in
                                        // changeWatched(); don't disable the
                                        // focused control while writing.
                                        .focused($focusedDetail, equals: .markWatched)
                                        .accessibilityIdentifier("video-mark-watched")
                                    }
                                    Button {
                                        TVPlaylistPopupPresenter.shared.present(
                                            api: api, video: detailedVideo
                                        )
                                    } label: {
                                        Label("action.addPlaylist",
                                              systemImage: "list.bullet.rectangle")
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(Color(red: 0.26, green: 0.56, blue: 1))
                                    .focused($focusedDetail, equals: .playlist)
                                    .accessibilityIdentifier("video-add-playlist")
                                }
                            if let progressError {
                                Text(progressError)
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                            }
                            if let activityError {
                                Text(activityError)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                            }
                            if !activityLoaded {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if !isOngoingLive, let duration = detailedVideo.duration,
                           duration > 0 {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("video.progressHeading")
                                    .font(.callout.bold())
                                ProgressView(value: watchedFraction)
                                    .tint(TTTheme.accent)
                                Text("\(TTTheme.time(Int(playbackPosition / 1_000))) / \(TTTheme.time(duration)) · \(Int(watchedFraction * 100))%")
                                    .font(.callout.monospacedDigit())
                                    .foregroundStyle(TTTheme.muted)
                            }
                            .frame(width: 350, alignment: .leading)
                            .padding(.top, 13)
                            .accessibilityIdentifier("video-progress-side")
                        }
                    }
                    .focusSection()
            }
            .padding(.horizontal, 90)
            .padding(.top, 105)
            .padding(.bottom, 58)
            .frame(maxWidth: .infinity, minHeight: 690, alignment: .topLeading)
            .background {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        TVThumbnail(
                            url: selectedDeArrow?.thumbnailURL ??
                                api.relativeMediaURL(video.thumbnailUrl),
                            origin: api.origin,
                            fallbackPrimary: selectedDeArrow?.thumbnailURL == nil ? nil :
                                api.relativeMediaURL(video.thumbnailUrl),
                            maximumPixelDimension: 2_048,
                            videoURL: video.url, quality: .hero
                        )
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .scaleEffect(heroVisible || reduceMotion ? 1 : 0.94)
                            .opacity(heroVisible || reduceMotion ? 1 : 0)
                            .clipped()
                        LinearGradient(
                            stops: [
                                .init(color: TTTheme.ink, location: 0),
                                .init(color: TTTheme.ink.opacity(0.94), location: 0.36),
                                .init(color: TTTheme.ink.opacity(0.22), location: 1)
                            ], startPoint: .leading, endPoint: .trailing
                        )
                        LinearGradient(colors: [.clear, TTTheme.ink],
                                       startPoint: .center, endPoint: .bottom)
                    }
                    .clipped()
                }
            }

            VStack(alignment: .leading, spacing: 26) {
            if let metadata = streamMetadata,
               (metadata.likeCount ?? -1) >= 0 || (metadata.dislikeCount ?? -1) >= 0 {
                HStack(spacing: 24) {
                    if let likes = metadata.likeCount, likes >= 0 {
                        Label("\(likes.formatted()) \(TVL10n.value("video.likes"))", systemImage: "hand.thumbsup")
                    }
                    if let dislikes = metadata.dislikeCount, dislikes >= 0 {
                        Label(
                            "\(dislikes.formatted()) \(TVL10n.value(VideoAddress.youtubeID(video.url) != nil ? "video.estimatedDislikes" : "video.dislikes"))",
                            systemImage: "hand.thumbsdown"
                        )
                    }
                }
                .font(.callout)
            }
            // A single detail area switches between the original remote-
            // scrollable description and read-only server comments.
            // Keep the existing description entry/focus identifiers:
            // device and UI tests depend on this focus chain.
            if descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ||
               contentPreferences.settings?.hideComments != true {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 18) {
                        if descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                            Button {
                                selectedPane = .description
                            } label: {
                                HStack(spacing: 12) {
                                    Text("video.descriptionHeading")
                                        .font(.title2.bold())
                                    Image(systemName: "chevron.down")
                                        .font(.callout.bold())
                                }
                                .foregroundStyle(focusedDetail == .descriptionEntry ||
                                                 selectedPane == .description
                                                 ? .white : TTTheme.muted)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(selectedPane == .description ||
                                            focusedDetail == .descriptionEntry
                                            ? Color.white.opacity(0.12) : .clear,
                                            in: RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.plain)
                            .focused($focusedDetail, equals: .descriptionEntry)
                            .accessibilityIdentifier("video-description-entry")
                            .accessibilityAddTraits(
                                selectedPane == .description ? .isSelected : []
                            )
                        }
                        if contentPreferences.settings?.hideComments != true {
                            Button {
                                selectedPane = .comments
                            } label: {
                                HStack(spacing: 12) {
                                    Text("video.commentsTab")
                                        .font(.title2.bold())
                                    Image(systemName: "text.bubble")
                                }
                                .foregroundStyle(selectedPane == .comments
                                                 ? .white : TTTheme.muted)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(selectedPane == .comments
                                            ? Color.white.opacity(0.12) : .clear,
                                            in: RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.plain)
                            .focused($focusedDetail, equals: .commentsTab)
                            .accessibilityAddTraits(
                                selectedPane == .comments ? .isSelected : []
                            )
                            .accessibilityIdentifier("video-comments-tab")
                        }
                    }
                    .focusSection()

                    if selectedPane == .comments &&
                       contentPreferences.settings?.hideComments != true {
                        TVCommentsPanel(api: api, videoURL: video.url)
                            .focusSection()
                    } else if let description = descriptionText,
                              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            fullDescriptionPresented = true
                        } label: {
                            VStack(alignment: .leading, spacing: 15) {
                                Text(String(description.prefix(430)) +
                                     (description.count > 430 ? "…" : ""))
                                    .font(.body)
                                    .foregroundStyle(TTTheme.muted)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(7)
                                Label("video.descriptionOpenFull",
                                      systemImage: "arrow.up.left.and.arrow.down.right")
                                    .font(.callout.bold())
                                    .foregroundStyle(TTTheme.accent)
                            }
                            .padding(25)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(TTTheme.surface,
                                        in: RoundedRectangle(cornerRadius: 12))
                            .modifier(TVCardFocusHalo(
                                focused: focusedDetail == .descriptionBody))
                        }
                        .buttonStyle(TVRailButtonStyle())
                        .focusEffectDisabled(true)
                        .focused($focusedDetail, equals: .descriptionBody)
                        .accessibilityIdentifier("video-description-focus")
                        .focusSection()
                    }
                }
            }
            if contentPreferences.settings?.hideRelatedVideos != true,
               let related = streamMetadata?.relatedStreams, !related.isEmpty {
                TVRelatedVideosSection(
                    api: api, videos: contentPreferences.displayed(related)
                )
            }
        }
        .padding(.horizontal, 90)
        .padding(.bottom, 110)
        }
        .background(TTTheme.ink)
        // Initial preference only, never an override of remote movement.
        .defaultFocus($focusedDetail, .play, priority: .automatic)
        .task(id: video.url) {
            if !heroVisible {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.38)) {
                    heroVisible = true
                }
            }
            async let activity: Void = loadActivity()
            async let enrichment: Void = loadMetadata()
            _ = await (activity, enrichment)
            await contentPreferences.ensureLoaded(api: api)
        }
        .task(id: TVDeArrowPolicy.key(
            video: video, api: api, settings: contentPreferences.settings
        ) ?? "dearrow-off-" + video.url) {
            guard let key = TVDeArrowPolicy.key(
                video: video, api: api, settings: contentPreferences.settings
            ) else {
                deArrowKey = nil
                deArrowDisplay = nil
                return
            }
            deArrowKey = key
            deArrowDisplay = nil
            let currentSettings = contentPreferences.settings
            let resolved = await TVDeArrowCache.shared.resolve(
                for: video, api: api, settings: currentSettings
            )
            if !Task.isCancelled { deArrowDisplay = resolved }
        }
        .task(id: channelURL) {
            channelArtwork = nil
            guard let channelURL else { return }
            let artwork = await TVChannelArtworkCache.shared.artwork(
                for: channelURL, api: api
            )
            if !Task.isCancelled { channelArtwork = artwork }
        }
        .onChange(of: contentPreferences.settings?.hideComments) { _, hidden in
            if hidden == true && selectedPane == .comments {
                selectedPane = .description
            }
        }
        .sheet(isPresented: $fullDescriptionPresented) {
            TVFullDescriptionPanel(description: descriptionText ?? "")
        }
        .navigationDestination(isPresented: $playPauseRequested) {
            TVDirectPlaybackDestination(
                api: api, video: detailedVideo, playbackQueue: playbackQueue
            )
            .onAppear { playbackOpened = true }
        }
        .onPlayPauseCommand {
            // The detail's whole focus region, not just its Play button.
            // A modal description or playlist picker must keep input.
            guard !fullDescriptionPresented,
                  TVPlaylistPopupPresenter.shared.request == nil,
                  !TVPlaybackVisibility.shared.isVisible,
                  !playPauseRequested else { return }
            playPauseRequested = true
        }
        .onExitCommand {
            if fullDescriptionPresented {
                fullDescriptionPresented = false
            } else {
                returnToList()
            }
        }
    }

    @MainActor
    private func returnToList() {
        // Publish the original tile's return preference before navigation
        // pops, while the native focus engine is still on this detail page.
        // Visiting details without playback must not reorder history.
        if playbackOpened { onReturnedVideo?(detailedVideo) }
        onReturnToList?()
        dismiss()
    }

    @MainActor
    private func loadMetadata() async {
        async let metadata = TVStreamMetadataCache.shared.details(for: video, api: api)
        async let progress = api.withProgress([video])
        streamMetadata = await metadata
        let rows = await progress
        if !Task.isCancelled { savedPositionMs = rows.first?.watchPositionMs }
    }

    @MainActor
    private func changeWatched() async {
        guard !progressSaving else { return }
        progressSaving = true
        progressError = nil
        defer { progressSaving = false }
        let next = !isMarkedWatched
        do {
            var target = detailedVideo
            // /history omits Shorts metadata and may have no duration.
            // Resolve a real duration, never invent one just to mark watched.
            if (target.duration ?? 0) <= 0, target.isShort {
                let details = await TVStreamMetadataCache.shared.details(for: video, api: api)
                guard !Task.isCancelled else { return }
                if let details { streamMetadata = details }
                target = TVVideoMetadata.merged(video, stream: details)
            }
            guard let duration = target.duration, duration > 0 else {
                throw TypeTypeError.missingVideoDuration
            }
            try await api.setWatched(next, video: target)
            let position = next ? Int64(duration) * 1_000 : 0
            savedPositionMs = position
            TVLocalProgress.shared.record(video.url, positionMs: position)
            TVTopShelfPublisher.shared.notePlayback(
                target, positionMs: position, api: api
            )
            playbackOpened = true
        } catch {
            progressError = error.localizedDescription
        }
    }

    @MainActor
    private func loadActivity() async {
        activityLoaded = false
        activityError = nil
        do {
            async let reactions: Void = TVFavoriteMembership.shared.ensureLoaded(api: api)
            async let savedLoad: Void = TVWatchLaterMembership.shared.ensureLoaded(api: api)
            _ = await (reactions, savedLoad)
            guard !Task.isCancelled else { return }
            let membership = TVFavoriteMembership.shared
            favorite = membership.contains(video.url)
            disliked = membership.dislikes(video.url)
            let saved = TVWatchLaterMembership.shared.menuStatus(for: video.url, api: api)
            guard membership.hasSnapshot(api: api), saved == .saved || saved == .notSaved else {
                throw TypeTypeError.unexpectedResponse
            }
            watchLater = saved == .saved
            activityLoaded = true
        } catch is CancellationError {
            return
        } catch {
            activityLoaded = false
            activityError = error.localizedDescription
        }
    }

    @MainActor
    private func changeFavorite() async {
        guard activityLoaded && !activitySaving else { return }
        let old = favorite
        favorite = !old
        activitySaving = true
        activityError = nil
        defer { activitySaving = false }
        do {
            try await TVFavoriteMembership.shared.setReaction(video: video, dislike: false,
                                                               enabled: favorite, api: api)
            favorite = TVFavoriteMembership.shared.contains(video.url)
            disliked = TVFavoriteMembership.shared.dislikes(video.url)
        } catch {
            favorite = old
            activityError = error.localizedDescription
        }
    }

    @MainActor
    private func changeDislike() async {
        guard activityLoaded, !activitySaving, !api.isGuestSession else { return }
        activitySaving = true
        activityError = nil
        defer { activitySaving = false }
        do {
            try await TVFavoriteMembership.shared.setReaction(video: video, dislike: true,
                                                               enabled: !disliked, api: api)
            favorite = TVFavoriteMembership.shared.contains(video.url)
            disliked = TVFavoriteMembership.shared.dislikes(video.url)
        } catch { activityError = error.localizedDescription }
    }

    @MainActor
    private func changeWatchLater() async {
        guard activityLoaded && !activitySaving else { return }
        let old = watchLater
        watchLater = !old
        activitySaving = true
        activityError = nil
        defer { activitySaving = false }
        do {
            try await TVWatchLaterMembership.shared.setSaved(video, enabled: watchLater, api: api)
            TVVideoMutationCenter.shared.record(
                api: api, video: video, kind: .watchLater(added: watchLater)
            )
        } catch {
            watchLater = old
            activityError = error.localizedDescription
        }
    }
}

