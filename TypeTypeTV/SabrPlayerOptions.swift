import SwiftUI

/// Shared focus-driven track popup for the OSD icons and hamburger menu.
/// The remote capture layer is hidden while this popup is presented.
struct SabrPlayerOptions: View {
    @ObservedObject var engine: SabrPlayerController
    let onQuality: (Int?) -> Void
    let onAudio: (SabrBootstrap.Audio) -> Void
    let onSubtitle: (SabrBootstrap.Subtitle?) -> Void
    let onClose: () -> Void

    let section: SabrPlayerOptionSection
    let fromMenu: Bool
    let popupWidth: CGFloat
    let popupRowsMaxHeight: CGFloat

    @State private var qualityCodec: SabrVideoCodecFamily?
    @FocusState private var focusedQualityRow: String?
    @State private var scrollTarget: String?

    private var initialRow: String {
        switch section {
        case .quality:
            // Highlight the chosen codec instead of always highlighting Auto.
            if let itag = engine.fixedVideoItag,
               let video = engine.availableVideos.first(where: { $0.itag == itag }),
               let codec = SabrVideoCodecFamily(codec: video.codec) {
                return "quality.codec.\(codec.rawValue)"
            }
            return "quality.auto"
        case .audio:
            let index = engine.availableAudios.firstIndex {
                SabrPlayerOptionSelection.audioMatches(
                    currentItag: engine.currentAudioItag,
                    currentTrackID: engine.currentAudioTrackId,
                    requestedItag: $0.itag, requestedTrackID: $0.audioTrackId)
            }
            return engine.availableAudios.isEmpty ? "close" : "audio.\(index ?? 0)"
        case .subtitles:
            if let url = engine.selectedSubtitleURL,
               engine.availableSubtitles.contains(where: { $0.url == url }) {
                return "subtitle.\(url)"
            }
            return "subtitle.off"
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(LocalizedStringKey(section.titleKey))
                .font(.title3.bold())
            Spacer()
            Button {
                if fromMenu, qualityCodec != nil {
                    showCodecList()
                } else {
                    onClose()
                }
            } label: {
                Text(fromMenu ? LocalizedStringKey("common.back") : LocalizedStringKey("player.optionsClose"))
            }
            .buttonStyle(.bordered)
            .focused($focusedQualityRow, equals: "close")
            .font(.caption)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header.padding(.bottom, 8)
            TVSabrPopupRows(maxHeight: popupRowsMaxHeight, scrollTarget: scrollTarget) {
                optionRows
            }
            .id(qualityCodec)
        }
        .padding(28)
        .frame(width: popupWidth)
        .tvGlassPopup()
        .focusSection()
        .defaultFocus($focusedQualityRow, initialRow, priority: .userInitiated)
        .onAppear {
            scrollTarget = initialRow
            focusedQualityRow = initialRow
        }
        .onExitCommand {
            if section == .quality, qualityCodec != nil {
                showCodecList()
            } else {
                onClose()
            }
        }
    }

    @ViewBuilder
    private var optionRows: some View {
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
                .id("quality.back")
                Text(qualityCodec.title + " · " +
                     TVL10n.value("player.optionsVideoResolution"))
                    .font(.headline)
                    .padding(.top, 8)
                ForEach(SabrVideoQualityGroups.variants(
                    codec: qualityCodec, from: engine.availableVideos,
                    selectedItag: engine.fixedVideoItag ?? engine.currentVideoItag
                ), id: \.itag) { track in
                    optionRow(
                        "\(track.height ?? 0)p" + (engine.fpsLabel(for: track).map { " · " + $0 } ?? "") +
                            SabrVideoQualityGroups.vp9Suffix(track) + SabrStreamSizeLabel.suffix(track.contentLength),
                        checked: SabrPlayerOptionSelection.qualityMatches(
                            current: engine.fixedVideoItag, requested: track.itag)
                    ) { onQuality(track.itag) }
                    .focused($focusedQualityRow, equals: "quality.video.\(track.itag)")
                    .id("quality.video.\(track.itag)")
                }
            } else {
                Text("player.optionsVideoCodec")
                    .font(.headline)
                optionRow(
                    engine.automaticQualityLabel,
                    checked: SabrPlayerOptionSelection.qualityMatches(
                        current: engine.fixedVideoItag, requested: nil)
                ) { onQuality(nil) }
                .focused($focusedQualityRow, equals: "quality.auto")
                .id("quality.auto")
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
                    .id("quality.codec.\(codec.rawValue)")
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
                .focused($focusedQualityRow, equals: "audio.\(item.offset)")
                .id("audio.\(item.offset)")
            }
        } else {
            optionRow(
                TVL10n.value("player.optionsOff"),
                checked: engine.selectedSubtitleURL == nil
            ) { onSubtitle(nil) }
            .focused($focusedQualityRow, equals: "subtitle.off")
            .id("subtitle.off")
            ForEach(engine.availableSubtitles, id: \.url) { track in
                optionRow(
                    track.label + (track.isAutoGenerated == true ?
                        " (" + TVL10n.value("player.optionsGenerated") + ")" : ""),
                    checked: engine.selectedSubtitleURL == track.url
                ) { onSubtitle(track) }
                .focused($focusedQualityRow, equals: "subtitle.\(track.url)")
                .id("subtitle.\(track.url)")
            }
            if let failure = engine.subtitleError {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
    }

    private func openCodec(_ codec: SabrVideoCodecFamily) {
        qualityCodec = codec
        focusedQualityRow = nil
        let choices = SabrVideoQualityGroups.variants(
            codec: codec, from: engine.availableVideos,
            selectedItag: engine.fixedVideoItag ?? engine.currentVideoItag
        )
        Task { @MainActor in
            await Task.yield()
            if qualityCodec == codec {
                let choice = choices.first(where: { $0.itag == engine.fixedVideoItag }) ?? choices.first
                let target = choice.map { "quality.video.\($0.itag)" } ?? "quality.back"
                scrollTarget = target
                focusedQualityRow = target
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
                scrollTarget = "quality.codec.\(old.rawValue)"
                focusedQualityRow = scrollTarget
            }
        }
    }

    private func optionRow(_ label: String, checked: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(label)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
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

    // Keep distinct VP9 color variants visible at the same resolution and rate.
    // A bare VP9 codec does not imply HDR or a particular bit depth.
    static func vp9Suffix(_ track: SabrBootstrap.Video) -> String {
        guard SabrVideoCodecFamily(codec: track.codec) == .vp9 else { return "" }
        let fields = track.codec.split(separator: ".")
        if fields.count > 6 {
            if fields[6] == "16" { return " · HDR PQ" }
            if fields[6] == "18" { return " · HDR HLG" }
        }
        if track.resolution?.uppercased().contains("HDR") == true { return " · HDR" }
        if fields.count > 3 && fields[3] == "10" { return " · 10-bit" }
        return ""
    }

    static func variants(codec: SabrVideoCodecFamily,
                         from tracks: [SabrBootstrap.Video],
                         selectedItag: Int?) -> [SabrBootstrap.Video] {
        let eligible = tracks.filter { SabrVideoCodecFamily(codec: $0.codec) == codec }
        let sorted = eligible.sorted {
            if $0.height != $1.height { return ($0.height ?? 0) > ($1.height ?? 0) }
            if $0.advertisedFPS != $1.advertisedFPS { return ($0.advertisedFPS ?? 0) > ($1.advertisedFPS ?? 0) }
            return ($0.bitrate ?? 0) > ($1.bitrate ?? 0)
        }
        var byResolution: [String: SabrBootstrap.Video] = [:]
        var order: [String] = []
        for track in sorted {
            let key = "\(track.height ?? 0):\(track.advertisedFPS ?? 0)" + vp9Suffix(track)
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

/// Keep short menus compact and long menus natively scrollable. The
/// requested row's identity belongs to SwiftUI's scroll layout, rather than
/// an imperative scrollTo call racing a panel's change in content height.
private struct TVSabrPopupRows<Content: View>: View {
    let maxHeight: CGFloat
    let scrollTarget: String?
    let content: Content
    @State private var contentHeight: CGFloat = 0
    @State private var position: ScrollPosition

    init(maxHeight: CGFloat, scrollTarget: String?, @ViewBuilder content: () -> Content) {
        self.maxHeight = maxHeight
        self.scrollTarget = scrollTarget
        self.content = content()
        _position = State(initialValue: Self.initialPosition(scrollTarget))
    }

    private static func initialPosition(_ target: String?) -> ScrollPosition {
        // The Close/Back controls live in the header, outside the scroll view.
        guard let target, target != "back", target != "close" else {
            return ScrollPosition(idType: String.self)
        }
        return ScrollPosition(id: target, anchor: .center)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) { content }
                .scrollTargetLayout()
                .frame(maxWidth: .infinity, alignment: .leading)
                // Leave room for tvOS's focused button lift.
                .padding(8)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    contentHeight = $0
                }
        }
        .scrollPosition($position, anchor: .center)
        .scrollIndicators(.visible)
        .frame(height: min(maxHeight, contentHeight > 0 ? contentHeight : maxHeight))
        .onChange(of: scrollTarget) { _, target in
            position = Self.initialPosition(target)
        }
    }
}

/// Localized press/swipe guide for the player help.
enum TVRemoteControlGuide {
    struct Row {
        let action: String
        let effect: String
        init(_ action: String, _ effect: String) {
            self.action = action
            self.effect = effect
        }
    }
    static let rows: [Row] = [
        .init("settings.remote.pressUp", "settings.remote.effectChapters"),
        .init("settings.remote.pressDown", "settings.remote.effectSeek"),
        .init("settings.remote.pressHorizontal", "settings.remote.effectSkip"),
        .init("settings.remote.swipeUp", "settings.remote.effectActions"),
        .init("settings.remote.swipeHorizontal", "settings.remote.effectSelectAction"),
        .init("settings.remote.swipeDown", "settings.remote.effectLeaveActions"),
        .init("settings.remote.ok", "settings.remote.effectConfirm"),
        .init("settings.remote.playPause", "settings.remote.effectPlayback")
    ]
}

/// The HUD remains a passive remote-controlled surface. Only the open
/// popup owns native focus and observes account membership.
struct TVSabrHUDMenu: View {
    let api: TypeTypeAPI
    let video: VideoItem
    let panel: TVSabrHUDPanel
    let chapterCount: Int
    let queueProgress: String?
    let originalTitle: String
    let deArrowTitle: String?
    let sponsorCategories: [String]
    @Binding var hudSeconds: Int
    @Binding var skipSeconds: Int
    @Binding var noticeSeconds: Int
    @Binding var showDiagnostics: Bool
    @Binding var mainFocus: String
    let maxRowsHeight: CGFloat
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
        case .noticeDuration: return "settings.playerNoticeDuration"
        case .helpOSD: return "player.helpOSD"
        case .helpControls: return "player.helpControls"
        case .helpDeArrow: return "player.helpDeArrow"
        case .helpSponsorBlock: return "player.helpSponsorBlock"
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
            TVSabrPopupRows(maxHeight: maxRowsHeight, scrollTarget: preferredFocus) {
                switch panel {
                case .duration, .skip, .noticeDuration:
                    secondsRows
                case .helpOSD, .helpControls, .helpDeArrow, .helpSponsorBlock:
                    helpRows
                default:
                    menuRows
                }
            }
            // Do not carry the content height or scroll offset of a short
            // help/settings panel into the long hamburger menu on Back.
            .id(panel)
        }
        .padding(28)
        .frame(width: panel.isHelp ? 920 : 720)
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
        case .noticeDuration: return "seconds.\(TVPlayerNoticePolicy.seconds(noticeSeconds))"
        case .helpOSD: return "help.badge.watchLater"
        case .helpControls: return "help.control.settings.remote.pressUp"
        case .helpDeArrow: return "help.dearrow"
        case .helpSponsorBlock: return sponsorCategories.first.map { "help.sponsor." + $0 } ?? "back"
        default:
            if mainFocus == "watch-later" {
                if api.isGuestSession { return "description" }
                if watchLater.menuStatus(for: video.url, api: api) == .loading { return "playlist" }
            }
            if mainFocus == "chapters" && chapterCount == 0 { return "track.quality" }
            if mainFocus == "queue" && queueProgress == nil { return "track.quality" }
            if mainFocus == "help-dearrow" && deArrowTitle == nil { return "help-osd" }
            if mainFocus == "help-sponsorblock" && sponsorCategories.isEmpty { return "help-osd" }
            return mainFocus
        }
    }

    private var secondsRows: some View {
        let choices: [Int]
        let selected: Int
        switch panel {
        case .duration:
            choices = TVPlayerHUDPreferences.choices
            selected = TVPlayerHUDPreferences.seconds(hudSeconds)
        case .noticeDuration:
            selected = TVPlayerNoticePolicy.seconds(noticeSeconds)
            choices = TVPlayerNoticePolicy.availableChoices(for: noticeSeconds)
        default:
            choices = TVPlayerHUDPreferences.skipChoices
            selected = choices.contains(skipSeconds) ? skipSeconds : 10
        }
        return ForEach(choices, id: \.self) { seconds in
            row(TVL10n.formatted("common.seconds", seconds),
                symbol: selected == seconds ? "checkmark.circle.fill" : "circle",
                id: "seconds.\(seconds)") {
                switch panel {
                case .duration:
                    if hudSeconds != seconds { hudSeconds = seconds }
                case .noticeDuration:
                    if noticeSeconds != seconds { noticeSeconds = seconds }
                default:
                    if skipSeconds != seconds { skipSeconds = seconds }
                }
                onPanel(.menu)
            }
        }
    }

    @ViewBuilder
    private var menuRows: some View {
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
        Divider().padding(.vertical, 3)
        row(TVL10n.value("player.chapters"), symbol: "list.bullet.rectangle",
            id: "chapters", enabled: chapterCount > 0,
            value: chapterCount > 0 ? String(chapterCount) : nil) {
            mainFocus = "chapters"
            onPanel(.chapters(fromMenu: true))
        }
        .opacity(chapterCount > 0 ? 1 : 0.45)
        row(TVL10n.value("player.currentQueue"), symbol: "list.bullet",
            id: "queue", enabled: queueProgress != nil, value: queueProgress) {
            mainFocus = "queue"
            onPanel(.queue(fromMenu: true))
        }
        .opacity(queueProgress == nil ? 0.45 : 1)
        ForEach(SabrPlayerOptionSection.allCases, id: \.self) { section in
            let id = "track.\(section.rawValue)"
            row(TVL10n.value(section.titleKey), symbol: section.symbol, id: id) {
                mainFocus = id
                onPanel(.tracks(section, fromMenu: true))
            }
        }
        Divider().padding(.vertical, 3)
        Text("player.helpGroup").font(.caption.weight(.semibold))
            .foregroundStyle(TTTheme.muted)
            .padding(.leading, 8)
        row(TVL10n.value("player.helpOSD"), symbol: "questionmark.circle", id: "help-osd") {
            mainFocus = "help-osd"
            onPanel(.helpOSD)
        }
        row(TVL10n.value("player.helpControls"), symbol: "remote", id: "help-controls") {
            mainFocus = "help-controls"
            onPanel(.helpControls)
        }
        row(TVL10n.value("player.helpDeArrow"), symbol: "text.bubble", id: "help-dearrow",
            enabled: deArrowTitle != nil) {
            mainFocus = "help-dearrow"
            onPanel(.helpDeArrow)
        }
        .opacity(deArrowTitle == nil ? 0.45 : 1)
        row(TVL10n.value("player.helpSponsorBlock"), symbol: "paintpalette", id: "help-sponsorblock",
            enabled: !sponsorCategories.isEmpty) {
            mainFocus = "help-sponsorblock"
            onPanel(.helpSponsorBlock)
        }
        .opacity(sponsorCategories.isEmpty ? 0.45 : 1)
        Divider().padding(.vertical, 3)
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
        row(TVL10n.value("settings.playerNoticeDuration"), symbol: "bell", id: "notice-duration",
            value: TVL10n.formatted("common.seconds", TVPlayerNoticePolicy.seconds(noticeSeconds))) {
            mainFocus = "notice-duration"
            onPanel(.noticeDuration)
        }
        row(TVL10n.value("settings.hudDiagnostics"), symbol: "waveform.path.ecg",
            id: "debug", value: TVL10n.value(showDiagnostics ? "player.hudOn" : "player.optionsOff")) {
            mainFocus = "debug"
            showDiagnostics.toggle()
        }
    }

    @ViewBuilder
    private var helpRows: some View {
        switch panel {
        case .helpOSD:
            ForEach(TVVideoBadge.allCases, id: \.self) { badge in
                helpRow(id: "help.badge." + badge.rawValue) {
                    badge.icon.frame(width: 42, alignment: .center)
                    Text(LocalizedStringKey(badge.helpLabelKey)).font(.callout)
                    Spacer(minLength: 10)
                    Text(LocalizedStringKey(badge.helpAppearanceKey))
                        .font(.caption).foregroundStyle(TTTheme.muted)
                        .multilineTextAlignment(.trailing)
                }
            }
        case .helpControls:
            ForEach(TVRemoteControlGuide.rows, id: \.action) { entry in
                helpRow(id: "help.control." + entry.action) {
                    Text(LocalizedStringKey(entry.action))
                        .font(.caption.weight(.semibold))
                        .frame(width: 280, alignment: .leading)
                    Text(LocalizedStringKey(entry.effect))
                        .font(.callout)
                    Spacer(minLength: 0)
                }
            }
            helpRow(id: "help.control.touch") {
                Text("settings.remote.touchHelp").font(.caption)
            }
        case .helpDeArrow:
            helpRow(id: "help.dearrow") {
                TVVideoBadge.deArrowTitle.icon
                Text("player.helpDeArrowMeaning").font(.callout)
            }
            if let deArrowTitle {
                helpRow(id: "help.dearrow.replacement") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("player.helpOriginalTitle").font(.caption).foregroundStyle(TTTheme.muted)
                        Text(originalTitle).font(.callout)
                        Text("player.helpReplacementTitle").font(.caption).foregroundStyle(TTTheme.muted)
                        Text(deArrowTitle).font(.callout)
                    }
                }
            }
        case .helpSponsorBlock:
            ForEach(sponsorCategories, id: \.self) { category in
                helpRow(id: "help.sponsor." + category) {
                    let rgb = TVSponsorBlock.timelineColor(category)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(red: Double((rgb >> 16) & 255) / 255,
                                    green: Double((rgb >> 8) & 255) / 255,
                                    blue: Double(rgb & 255) / 255))
                        .frame(width: 42, height: 22)
                    Text(LocalizedStringKey(TVSponsorBlock.titleKey(category))).font(.callout)
                    Spacer(minLength: 0)
                }
            }
        default: EmptyView()
        }
    }

    private func helpRow<Content: View>(id: String,
                                       @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 18, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(focusedRow == id ? Color.white.opacity(0.13) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .focusable()
            .focusEffectDisabled()
            .focused($focusedRow, equals: id)
            .id(id)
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
        .id(id)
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
