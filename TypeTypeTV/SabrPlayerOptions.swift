import SwiftUI

/// tvOS focus-driven options, opened with Up/Down on the Siri Remote.
/// The remote capture layer is hidden while this sheet is presented.
struct SabrPlayerOptions: View {
    @ObservedObject var engine: SabrPlayerController
    let onQuality: (Int?) -> Void
    let onAudio: (SabrBootstrap.Audio) -> Void
    let onSubtitle: (SabrBootstrap.Subtitle?) -> Void
    let onClose: () -> Void

    private enum Section: Hashable {
        case quality, audio, subtitles
    }
    @State private var section: Section = .quality
    @State private var qualityCodec: SabrVideoCodecFamily?
    @FocusState private var focusedSection: Section?
    @FocusState private var focusedQualityRow: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 18) {
                Text("player.optionsTitle").font(.title2.bold())
                Spacer()
                Button("player.optionsClose", action: onClose)
                    .buttonStyle(.bordered)
            }
            HStack(spacing: 14) {
                Button("player.optionsQuality") { section = .quality }
                    .buttonStyle(.bordered)
                    .tint(section == .quality ? TTTheme.accent : TTTheme.muted)
                    .focused($focusedSection, equals: .quality)
                Button("player.optionsAudio") { section = .audio }
                    .buttonStyle(.bordered)
                    .tint(section == .audio ? TTTheme.accent : TTTheme.muted)
                    .focused($focusedSection, equals: .audio)
                Button("player.optionsSubtitles") { section = .subtitles }
                    .buttonStyle(.bordered)
                    .tint(section == .subtitles ? TTTheme.accent : TTTheme.muted)
                    .focused($focusedSection, equals: .subtitles)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if section == .quality {
                        if let notice = engine.qualityFallbackNotice {
                            Text(notice)
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let qualityCodec {
                            Button {
                                showCodecList()
                            } label: {
                                Label("player.optionsBackToCodecs", systemImage: "chevron.left")
                            }
                            .buttonStyle(.bordered)
                            .focused($focusedQualityRow, equals: "quality.back")
                            Text(qualityCodec.title + " · " +
                                 TVL10n.value("player.optionsVideoResolution"))
                                .font(.headline)
                                .padding(.top, 8)
                            ForEach(SabrVideoQualityGroups.variants(
                                codec: qualityCodec, from: engine.availableVideos,
                                selectedItag: engine.fixedVideoItag
                            ), id: \.itag) { track in
                                optionRow(
                                    "\(track.height ?? 0)p · \(track.fps ?? 0) fps" +
                                        SabrStreamSizeLabel.suffix(track.contentLength),
                                    checked: SabrPlayerOptionSelection.qualityMatches(
                                        current: engine.fixedVideoItag, requested: track.itag)
                                ) { onQuality(track.itag) }
                                .focused($focusedQualityRow, equals: "quality.video.\(track.itag)")
                            }
                        } else {
                            Text("player.optionsVideoCodec")
                                .font(.headline)
                            optionRow(
                                TVL10n.value("player.optionsAuto"),
                                checked: SabrPlayerOptionSelection.qualityMatches(
                                    current: engine.fixedVideoItag, requested: nil)
                            ) { onQuality(nil) }
                            .focused($focusedQualityRow, equals: "quality.auto")
                            ForEach(SabrVideoQualityGroups.codecs(
                                from: engine.availableVideos
                            )) { codec in
                                optionRow(
                                    codec.title,
                                    checked: engine.fixedVideoItag.flatMap { id in
                                        engine.availableVideos.first { $0.itag == id }
                                            .flatMap { SabrVideoCodecFamily(codec: $0.codec) }
                                    } == codec
                                ) { openCodec(codec) }
                                .focused($focusedQualityRow, equals: "quality.codec.\(codec.rawValue)")
                            }
                        }
                    } else if section == .audio {
                        ForEach(
                            Array(engine.availableAudios.enumerated()),
                            id: \.offset
                        ) { item in
                            let track = item.element
                            optionRow(
                                SabrAudioOptionLabel.text(for: track),
                                checked: SabrPlayerOptionSelection.audioMatches(
                                    currentItag: engine.currentAudioItag,
                                    currentTrackID: engine.currentAudioTrackId,
                                    requestedItag: track.itag, requestedTrackID: track.audioTrackId)
                            ) { onAudio(track) }
                        }
                    } else {
                        optionRow(
                            TVL10n.value("player.optionsOff"),
                            checked: engine.selectedSubtitleURL == nil
                        ) { onSubtitle(nil) }
                        ForEach(engine.availableSubtitles, id: \.url) { track in
                            optionRow(
                                track.label + (track.isAutoGenerated == true ?
                                    " (" + TVL10n.value("player.optionsGenerated") + ")" : ""),
                                checked: engine.selectedSubtitleURL == track.url
                            ) { onSubtitle(track) }
                        }
                        if let failure = engine.subtitleError {
                            Text(failure)
                                .font(.callout)
                                .foregroundStyle(.red)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(36)
        .frame(width: 790, height: 780)
        .background {
            RoundedRectangle(cornerRadius: 24).fill(Color.black.opacity(0.18))
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
        .onAppear {
            focusedQualityRow = "quality.auto"
        }
        .onExitCommand {
            if section == .quality, qualityCodec != nil {
                showCodecList()
            } else {
                onClose()
            }
        }
    }

    private func openCodec(_ codec: SabrVideoCodecFamily) {
        qualityCodec = codec
        focusedQualityRow = nil
        let choices = SabrVideoQualityGroups.variants(
            codec: codec, from: engine.availableVideos,
            selectedItag: engine.fixedVideoItag
        )
        Task { @MainActor in
            await Task.yield()
            if qualityCodec == codec {
                focusedQualityRow = choices.first.map { "quality.video.\($0.itag)" }
            }
        }
    }

    private func showCodecList() {
        guard let old = qualityCodec else { return }
        qualityCodec = nil
        focusedQualityRow = nil
        Task { @MainActor in
            await Task.yield()
            if qualityCodec == nil, section == .quality {
                focusedQualityRow = "quality.codec.\(old.rawValue)"
            }
        }
    }

    private func optionRow(_ label: String, checked: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(label).lineLimit(1)
                Spacer()
                if checked { Image(systemName: "checkmark.circle.fill") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .tint(checked ? TTTheme.accent : TTTheme.muted)
    }
}

    
/// The checkmark and controller use the same choice identity. In particular,
/// automatic quality is a mode (nil), and audio itags alone do not identify
/// languages. Only an actual change may initiate media or caption work.
enum SabrPlayerOptionSelection {
    static func qualityMatches(current: Int?, requested: Int?) -> Bool {
        current == requested
    }

    static func audioMatches(currentItag: Int?, currentTrackID: String?,
                             requestedItag: Int, requestedTrackID: String?) -> Bool {
        currentItag == requestedItag && currentTrackID == requestedTrackID
    }

    static func shouldLoadSubtitle(current: String?, requested: String?,
                                   failed: Bool, restore: Bool = false) -> Bool {
        current != requested || (requested != nil && (failed || restore))
    }
}

/// The quality menu has only two levels: codec, then resolution.
/// Multiple representations of the same codec, height and frame rate are
/// deliberately folded into one choice; the ranked stream is preferred,
/// unless the user previously selected a different representation.
enum SabrVideoCodecFamily: String, CaseIterable, Identifiable {
    case av1, hevc, vp9, h264

    var id: String { rawValue }
    var title: String {
        switch self {
        case .av1: return "AV1"
        case .hevc: return "H.265 / HEVC"
        case .vp9: return "VP9"
        case .h264: return "H.264 / AVC"
        }
    }

    init?(codec: String) {
        let value = codec.lowercased()
        if value.hasPrefix("av01") { self = .av1 }
        else if value.hasPrefix("hvc") || value.hasPrefix("hev") { self = .hevc }
        else if value.hasPrefix("vp09") || value.hasPrefix("vp9") { self = .vp9 }
        else if value.hasPrefix("avc1") || value.hasPrefix("avc3") { self = .h264 }
        else { return nil }
    }
}

enum SabrVideoQualityGroups {
    static func codecs(from tracks: [SabrBootstrap.Video]) -> [SabrVideoCodecFamily] {
        let available = Set(tracks.compactMap { SabrVideoCodecFamily(codec: $0.codec) })
        return SabrVideoCodecFamily.allCases.filter { available.contains($0) }
    }

    static func variants(codec: SabrVideoCodecFamily,
                         from tracks: [SabrBootstrap.Video],
                         selectedItag: Int?) -> [SabrBootstrap.Video] {
        let eligible = tracks.filter { SabrVideoCodecFamily(codec: $0.codec) == codec }
        let sorted = eligible.sorted {
            if $0.height != $1.height { return ($0.height ?? 0) > ($1.height ?? 0) }
            if $0.fps != $1.fps { return ($0.fps ?? 0) > ($1.fps ?? 0) }
            return ($0.bitrate ?? 0) > ($1.bitrate ?? 0)
        }
        var byResolution: [String: SabrBootstrap.Video] = [:]
        var order: [String] = []
        for track in sorted {
            let key = "\(track.height ?? 0):\(track.fps ?? 0)"
            if byResolution[key] == nil {
                byResolution[key] = track
                order.append(key)
            } else if track.itag == selectedItag {
                byResolution[key] = track
            }
        }
        return order.compactMap { byResolution[$0] }
    }
}


/// Audio metadata arriving via TypeType's SABR bootstrap can be raw bits/s
/// even on server 1.19.1 (authenticated extraction path), while other
/// endpoints return kbit/s. Normalize for presentation only: do not alter
/// selection, media requests, buffering or the native audio pipeline.
enum SabrAudioOptionLabel {
    static func bitrateKbps(_ raw: Int?) -> Int? {
        guard let raw, (1...2_048).contains(raw) else { return nil }
        return raw
    }

    static func text(for track: SabrBootstrap.Audio) -> String {
        let name = track.audioTrackName ?? track.audioLocale ??
            "AAC · itag \(track.itag)"
        let bitrate = bitrateKbps(track.bitrate).map { " · \($0) kbit/s" } ?? ""
        return name + bitrate + SabrStreamSizeLabel.suffix(track.contentLength)
    }
}

/// Size of the selected individual video/audio representation, not an
/// estimated download or a combined multiplexed file. Absent values stay hidden.
enum SabrStreamSizeLabel {
    static func suffix(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "" }
        return " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// The HUD remains a passive remote-controlled surface. Only the open
/// popup owns native focus and observes account membership.
struct TVSabrHUDMenu: View {
    let api: TypeTypeAPI
    let video: VideoItem
    let panel: TVSabrHUDPanel
    let chapterCount: Int
    @Binding var hudSeconds: Int
    @Binding var skipSeconds: Int
    @Binding var showDiagnostics: Bool
    @Binding var mainFocus: String
    let onPanel: (TVSabrHUDPanel) -> Void
    let onBack: () -> Void
    let onNotice: (String) -> Void
    let onOpenChannel: (TVPlayerChannelRoute) -> Void

    @ObservedObject private var watchLater = TVWatchLaterMembership.shared
    @FocusState private var focusedRow: String?
    @State private var watchLaterPending = false
    @State private var channelRequested = false

    private var title: LocalizedStringKey {
        switch panel {
        case .duration: return "settings.hudDuration"
        case .skip: return "settings.skipLength"
        default: return "player.hudMenu"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text(title).font(.title3.bold())
                Spacer()
                Button(action: onBack) {
                    Text(panel == .menu ? LocalizedStringKey("common.close") : LocalizedStringKey("common.back"))
                }
                    .buttonStyle(.bordered)
                    .font(.caption)
                    .focused($focusedRow, equals: "back")
            }
            .padding(.bottom, 8)
            switch panel {
            case .duration, .skip:
                secondsRows
            default:
                menuRows
            }
        }
        .padding(28)
        .frame(width: 720)
        .tvGlassPopup()
        .focusSection()
        .defaultFocus($focusedRow, preferredFocus, priority: .userInitiated)
        .onAppear { focusedRow = preferredFocus }
        .onChange(of: panel) { _, _ in focusedRow = preferredFocus }
        .onExitCommand(perform: onBack)
        .task {
            guard !api.isGuestSession else { return }
            await watchLater.ensureLoaded(api: api)
        }
        .task(id: channelRequested) {
            guard channelRequested else { return }
            await resolveChannel()
        }
        .accessibilityIdentifier("player-hud-menu-panel")
    }

    private var preferredFocus: String {
        switch panel {
        case .duration: return "seconds.\(TVPlayerHUDPreferences.seconds(hudSeconds))"
        case .skip:
            return "seconds.\(TVPlayerHUDPreferences.skipChoices.contains(skipSeconds) ? skipSeconds : 10)"
        default:
            return mainFocus == "chapters" && chapterCount == 0 ? "duration" : mainFocus
        }
    }

    private var secondsRows: some View {
        let duration = panel == .duration
        let choices = duration ? TVPlayerHUDPreferences.choices : TVPlayerHUDPreferences.skipChoices
        let selected = duration ? TVPlayerHUDPreferences.seconds(hudSeconds) : skipSeconds
        return ForEach(choices, id: \.self) { seconds in
            row(TVL10n.formatted("common.seconds", seconds),
                symbol: selected == seconds ? "checkmark.circle.fill" : "circle",
                id: "seconds.\(seconds)") {
                if duration {
                    if hudSeconds != seconds { hudSeconds = seconds }
                } else if skipSeconds != seconds {
                    skipSeconds = seconds
                }
                onPanel(.menu)
            }
        }
    }

    @ViewBuilder
    private var menuRows: some View {
        if chapterCount > 0 {
            row(TVL10n.value("player.chapters"), symbol: "list.bullet.rectangle",
                id: "chapters", value: String(chapterCount)) {
                mainFocus = "chapters"
                onPanel(.chapters)
            }
        }
        row(TVL10n.value("settings.hudDuration"), symbol: "timer", id: "duration",
            value: TVL10n.formatted("common.seconds", TVPlayerHUDPreferences.seconds(hudSeconds))) {
            mainFocus = "duration"
            onPanel(.duration)
        }
        row(TVL10n.value("settings.skipLength"), symbol: "goforward", id: "skip",
            value: TVL10n.formatted("common.seconds", skipSeconds)) {
            mainFocus = "skip"
            onPanel(.skip)
        }
        row(TVL10n.value("settings.hudDiagnostics"), symbol: "waveform.path.ecg",
            id: "debug", value: TVL10n.value(showDiagnostics ? "player.hudOn" : "player.optionsOff")) {
            showDiagnostics.toggle()
        }
        Divider().padding(.vertical, 3)
        if !api.isGuestSession {
            watchLaterRow
            row(TVL10n.value("action.addPlaylist"), symbol: "text.badge.plus", id: "playlist") {
                mainFocus = "playlist"
                onPanel(.playlist)
            }
        }
        row(TVL10n.value("player.hudDescription"), symbol: "text.alignleft", id: "description") {
            mainFocus = "description"
            onPanel(.description)
        }
        row(TVL10n.value("player.hudChannel"), symbol: "person.crop.rectangle", id: "channel",
            enabled: !channelRequested, value: channelRequested ? "…" : nil) {
            channelRequested = true
        }
    }

    private var watchLaterRow: some View {
        let status = watchLater.menuStatus(for: video.url, api: api)
        let saved = status == .saved
        let title: String
        switch status {
        case .saved: title = TVL10n.value("action.removeWatchLater")
        case .notSaved: title = TVL10n.value("action.watchLater")
        case .loading: title = TVL10n.value("action.watchLaterLoading")
        case .failed: title = TVL10n.value("action.watchLaterRetry")
        }
        return row(title, symbol: saved ? "bookmark.slash" : "bookmark",
                   id: "watch-later", enabled: status != .loading) {
            guard !watchLaterPending else { return }
            if status == .failed {
                Task { await watchLater.retryLoading(api: api) }
            } else {
                Task { await changeWatchLater(enabled: !saved) }
            }
        }
    }

    private func row(_ title: String, symbol: String, id: String,
                     enabled: Bool = true, value: String? = nil,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 34)
                Text(title).lineLimit(1).minimumScaleFactor(0.75)
                Spacer(minLength: 10)
                if let value {
                    Text(value).monospacedDigit().font(.callout)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .font(.callout)
        .disabled(!enabled || channelRequested)
        .focused($focusedRow, equals: id)
        .accessibilityIdentifier("player-hud-" + id)
    }

    @MainActor
    private func changeWatchLater(enabled: Bool) async {
        guard !watchLaterPending else { return }
        watchLaterPending = true
        defer { watchLaterPending = false }
        let scope = api.metadataCacheScope
        do {
            try await watchLater.setSaved(video, enabled: enabled, api: api)
            guard scope == api.metadataCacheScope else { return }
            TVVideoMutationCenter.shared.record(
                api: api, video: video, kind: .watchLater(added: enabled)
            )
            onNotice(TVL10n.value(enabled ? "action.savedWatchLater" : "action.removedWatchLater"))
        } catch is CancellationError {
            // Account changed or a matching write is already running.
        } catch {
            if scope == api.metadataCacheScope { onNotice(error.localizedDescription) }
        }
    }

    @MainActor
    private func resolveChannel() async {
        defer { channelRequested = false }
        let scope = api.metadataCacheScope
        // Most tiles already contain a safe channel URL. Only an explicit
        // selection lacking it needs the coalesced stream metadata lookup.
        let stream: StreamInfo?
        if TVVideoMetadata.channelURL(for: video, stream: nil) != nil {
            stream = nil
        } else {
            stream = await TVStreamMetadataCache.shared.details(for: video, api: api)
        }
        guard !Task.isCancelled, scope == api.metadataCacheScope else { return }
        guard let channel = TVPlayerChannelRoute.resolved(video: video, stream: stream) else {
            onNotice(TVL10n.value("action.channelUnavailable"))
            focusedRow = "channel"
            return
        }
        onOpenChannel(channel)
    }
}

/// A dedicated in-player overlay, not a sheet/full-screen presentation:
/// the running decoder, A/V clock and seek buffer remain mounted.
struct TVSabrHUDDescription: View {
    let api: TypeTypeAPI
    let video: VideoItem
    let onClose: () -> Void
    @State private var loading = true
    @State private var text: String?
    @State private var unavailable = false
    @FocusState private var closeFocused: Bool

    var body: some View {
        Group {
            if let text {
                TVFullDescriptionPanel(description: text, onClose: onClose)
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    HStack {
                        Text("video.descriptionHeading").font(.title2.bold())
                        Spacer()
                        Button("common.close", action: onClose)
                            .buttonStyle(.bordered)
                            .focused($closeFocused)
                    }
                    if loading {
                        ProgressView()
                    } else {
                        Text(TVL10n.value(unavailable ? "player.hudDescriptionUnavailable" : "player.hudDescriptionEmpty"))
                            .foregroundStyle(TTTheme.muted)
                    }
                }
                .padding(34)
                .frame(width: 900)
                .tvGlassPopup(transparent: true)
                .defaultFocus($closeFocused, true)
                .onAppear { closeFocused = true }
            }
        }
        .onExitCommand(perform: onClose)
        .task(id: video.url) {
            let stream = await TVStreamMetadataCache.shared.details(for: video, api: api)
            guard !Task.isCancelled else { return }
            let description = stream?.description?.trimmingCharacters(in: .whitespacesAndNewlines)
            text = description.flatMap { $0.isEmpty ? nil : $0 }
            unavailable = stream == nil
            loading = false
        }
    }
}
