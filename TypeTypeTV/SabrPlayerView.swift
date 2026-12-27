import Foundation
import SwiftUI
import UIKit
import ImageIO

/// Resolved only by the popup overlay, so reaction counts and guest mode
/// cannot shift a direct menu away from its actual icon.
private struct TVPlayerHUDActionAnchorKey: PreferenceKey {
    static var defaultValue: [TVPlayerHUDSelection: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [TVPlayerHUDSelection: Anchor<CGRect>],
                       nextValue: () -> [TVPlayerHUDSelection: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct SabrPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.scenePhase) private var scenePhase
    let api: TypeTypeAPI
    let video: VideoItem
    var playlist: TVPlaylistPlayerContext? = nil
    var onPlaybackEvent: ((TVPlaybackEvent) -> Void)? = nil
    var initialBootstrap: SabrBootstrap? = nil
    var initialPositionMs: Int64? = nil
    let onOpenChannel: (TVPlayerChannelRoute) -> Void
    @StateObject private var engine = SabrPlayerController()
    @ObservedObject private var contentPreferences = TVContentPreferences.shared
    @AppStorage("typetype.skipSeconds") private var skipSeconds = 10
    @AppStorage(TVPlayerNoticePolicy.settingsKey) private var noticeSeconds = TVPlayerNoticePolicy.defaultSeconds
    @AppStorage(TVPlayerHUDPreferences.durationKey) private var hudSeconds = TVPlayerHUDPreferences.defaultSeconds
    @AppStorage(TVPlayerHUDPreferences.diagnosticsKey) private var hudShowDiagnostics = TVPlayerHUDPreferences.defaultDiagnostics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hudVisibility = TVPlayerHUDVisibility()
    private var controlsVisible: Bool { hudVisibility.isVisible }

    private var hudAutoHideSchedule: TVPlayerHUDAutoHideSchedule {
        TVPlayerHUDAutoHideSchedule(revealIndex: revealIndex, selectedSeconds: hudSeconds,
            visible: controlsVisible, playing: engine.isPlaying,
            optionsVisible: hudPanel != nil,
            scrubbing: timelineTargetMs != nil, failed: engine.failure != nil)
    }
    @ObservedObject private var reactionMembership = TVFavoriteMembership.shared
    @State private var reactionSaving = false
    private var showsReactions: Bool { !api.isGuestSession }
    private var reactionsReady: Bool {
        reactionMembership.hasSnapshot(api: api)
    }
    @State private var revealIndex = 0
    @State private var hudPanel: TVSabrHUDPanel?
    @State private var hudMenuFocus = "watch-later"
    @State private var chapterBrowserChapters: [TVVideoChapter] = []
    @State private var highlightedChapterID: Int64 = 0
    @State private var chapterBrowserInitialID: Int64 = 0
    @State private var hudSelection: TVPlayerHUDSelection?
    @State private var timelineTargetMs: Int64?
    @State private var storyboardPages: [URL: UIImage] = [:]
    @State private var storyboardPageOrder: [URL] = []
    @State private var channelArtwork: TVChannelArtwork?
    @State private var showingStartupPoster = true
    @State private var retainsStartupPosterImage = true
    @State private var startupPosterProbe = 0
    @State private var extraEndScreenElements: [TVEndScreenElement] = []
    @State private var visibleEndScreens: [TVEndScreenElement] = []
    @State private var dismissedEndScreens = false
    @State private var chosenEndScreen: TVEndScreenElement?
    @State private var sponsorSkipCooldown: Date = .distantPast
    @State private var dismissedSponsorSegmentID: String?
    @State private var deArrowOSDKey: String?
    @State private var deArrowOSDTitle: String?

    private var displayVideo: VideoItem { engine.resolvedPlaybackMetadata?.video ?? video }

    private var resolvedChannelAvatarURL: String? {
        guard let url = engine.resolvedPlaybackMetadata?.avatarURL,
              api.relativeMediaURL(url) != nil else { return nil }
        return url
    }

    private var channelArtworkLookupURL: String? {
        // Bootstrap/full stream metadata usually supplies the avatar
        // directly, saving the separate channel API request.
        guard resolvedChannelAvatarURL == nil else { return nil }
        return TVVideoMetadata.channelURL(for: displayVideo, stream: nil)
    }

    /// DeArrow changes display text only. Stream identity, account history,
    /// playback presence and Now Playing metadata keep their original data.
    private var osdTitle: String {
        let activeKey = TVDeArrowPolicy.key(
            video: video, api: api, settings: contentPreferences.settings
        )
        return TVDeArrowPolicy.playerOSDTitle(
            original: displayVideo.title, replacement: deArrowOSDTitle,
            current: activeKey != nil && activeKey == deArrowOSDKey
        )
    }

    /// Initial playback only. Never reset the poster on seeking.
    /// The actual display layer and A/V clock are the readiness authority;
    /// decoded/buffered fragments alone are not enough.
    private func hideStartupPosterWhenReady() async {
        while !Task.isCancelled && showingStartupPoster {
            guard !Task.isCancelled else { return }
            if TVPlaybackStartupPosterPolicy.sabrReady(
                displayReady: engine.videoLayer.isReadyForDisplay,
                clockRunning: engine.isPlaying
            ) {
                // Only change opacity; do not insert/remove an overlay.
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) {
                    showingStartupPoster = false
                }
                // Keep UIImage until after the fade to avoid a black flash.
                // Afterwards only the fixed, transparent UIKit surface stays.
                if !reduceMotion {
                    do { try await Task.sleep(for: .milliseconds(280)) }
                    catch { return }
                }
                guard !Task.isCancelled, !showingStartupPoster else { return }
                retainsStartupPosterImage = false
                return
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
        }
    }

    private func updateEndScreens() {
        let all = engine.endScreenElements.isEmpty
            ? extraEndScreenElements : engine.endScreenElements
        let at = Int64(max(0, engine.playbackSeconds() * 1_000))
        let candidates = all.filter { $0.visible(at: at) }
        if candidates.isEmpty { dismissedEndScreens = false }
        let enabled = engine.sponsorSettings?.hideEndScreens != true &&
            hudPanel == nil && timelineTargetMs == nil &&
            engine.failure == nil && !dismissedEndScreens
        let next = enabled ? Array(candidates.prefix(8)) : []
        if next != visibleEndScreens {
            visibleEndScreens = next
            if !next.isEmpty { hideHUD() }
        }
    }

    private func activateEndScreen(_ element: TVEndScreenElement) {
        guard element.isUsable else { return }
        engine.stop()
        chosenEndScreen = element
    }

    private func currentSponsorSegment() -> TVSponsorBlockActive? {
        guard let settings = engine.sponsorSettings else { return nil }
        return TVSponsorBlock.activeSegment(
            segments: engine.sponsorSegments, settings: settings,
            position: engine.playbackSeconds(),
            duration: Double(engine.durationMs) / 1_000
        )
    }

    private func sponsorNoticeVisible(_ segment: TVSponsorBlockActive) -> Bool {
        hudPanel == nil && engine.failure == nil &&
            dismissedSponsorSegmentID != segment.id
    }

    private func dismissSponsorNotice() {
        guard let segment = currentSponsorSegment() else { return }
        dismissedSponsorSegmentID = segment.id
    }

    private func skipSponsorNotice() {
        guard let segment = currentSponsorSegment(),
              sponsorNoticeVisible(segment) else { return }
        dismissedSponsorSegmentID = segment.id
        sponsorSkipCooldown = Date()
        let remainingMs = max(0, (segment.endTime - engine.playbackSeconds()) * 1_000)
        guard remainingMs > 0 else { return }
        engine.seek(api: api, video: video, offsetMs: Int64(remainingMs))
    }


    private var hudFadeAnimation: Animation {
        .easeInOut(duration: reduceMotion ? 0.12 : 0.28)
    }

    private func reveal() {
        if !controlsVisible {
            withAnimation(hudFadeAnimation) { hudVisibility.show() }
        }
        revealIndex &+= 1
    }

    private func hideHUD(manual: Bool = false) {
        guard controlsVisible else { return }
        hudSelection = nil
        timelineTargetMs = nil
        let revision = hudVisibility.revision &+ 1
        withAnimation(hudFadeAnimation, completionCriteria: .removed) {
            hudVisibility.beginHide(manual: manual)
        } completion: {
            if hudVisibility.finishHide(revision: revision,
                                        now: ProcessInfo.processInfo.systemUptime) {
                exitPlayback()
            }
        }
    }

    private func exitPlayback() {
        engine.stop()
        dismiss()
    }

    private func handleBack() {
        // Dialogs and end screens retain their own Back semantics.
        if hudPanel != nil {
            backFromHUDPanel()
        } else if !visibleEndScreens.isEmpty {
            dismissedEndScreens = true
            visibleEndScreens = []
            reveal()
        } else if engine.failure != nil {
            exitPlayback()
        } else if hudVisibility.phase != .hidden {
            if hudVisibility.back(now: ProcessInfo.processInfo.systemUptime) == .hide {
                hideHUD(manual: true)
            }
        } else if let segment = currentSponsorSegment(), sponsorNoticeVisible(segment) {
            dismissSponsorNotice()
        } else if hudVisibility.back(now: ProcessInfo.processInfo.systemUptime) == .exit {
            exitPlayback()
        }
    }

    private func backFromHUDPanel() {
        guard let hudPanel else { return }
        self.hudPanel = hudPanel.backTarget
        if hudPanel.isChapterBrowser { chapterBrowserChapters = [] }
        if self.hudPanel == nil {
            let target = hudPanel.returnSelection
            hudSelection = availableHUDActions.contains(target) ? target : nil
            reveal()
        }
    }

    private var playableChapters: [TVVideoChapter] {
        // Keep chapter labels and tick drawing in the fade-out, but avoid
        // chapter work in the mounted, fully hidden HUD.
        guard hudVisibility.phase != .hidden else { return [] }
        return availableChapters
    }

    // Also callable on an explicit Up press while the HUD is hidden.
    private var availableChapters: [TVVideoChapter] {
        TVChapterTimeline.playable(engine.chapters, durationMs: engine.durationMs,
                                  live: engine.isLivePlayback)
    }

    private var playbackChapterPosition: Int64 {
        let seconds = engine.playbackSeconds()
        guard seconds.isFinite, seconds >= 0,
              seconds < Double(Int64.max) / 1_000 else { return 0 }
        return Int64(seconds * 1_000)
    }

    private var selectedChapterTitle: String? {
        guard let target = timelineTargetMs else { return nil }
        let chapters = playableChapters
        return TVChapterTimeline.index(in: chapters, at: target).map { chapters[$0].title }
    }

    private func openHUDPanel(_ panel: TVSabrHUDPanel) {
        if case .chapters(let fromMenu) = panel {
            openChapterBrowser(availableChapters, fromMenu: fromMenu)
        } else {
            guard !panel.isQueueBrowser || playlist?.canBrowseQueue == true else { return }
            hudPanel = panel
        }
    }

    private func openChapterBrowser(_ chapters: [TVVideoChapter], fromMenu: Bool) {
        guard let first = chapters.first else { return }
        // Keep the focus target and collection stable while playback
        // advances. Only the now-playing badge follows the actual clock.
        chapterBrowserChapters = chapters
        chapterBrowserInitialID = TVChapterTimeline.index(in: chapters,
            at: playbackChapterPosition).map { chapters[$0].id } ?? first.id
        highlightedChapterID = chapterBrowserInitialID
        hudPanel = .chapters(fromMenu: fromMenu)
    }

    private func openChaptersDirectly() {
        let chapters = availableChapters
        // No chapters: no popup, no focus change, and no reveal/timer reset.
        guard !chapters.isEmpty else { return }
        hudSelection = .chapters
        timelineTargetMs = nil
        reveal()
        openChapterBrowser(chapters, fromMenu: false)
    }

    private func confirmChapter(_ chapter: TVVideoChapter) {
        guard hudPanel?.isChapterBrowser == true, engine.failure == nil, !engine.isLivePlayback,
              engine.durationMs > 0, chapter.startMs < engine.durationMs else { return }
        hudPanel = nil
        chapterBrowserChapters = []
        hudSelection = nil
        timelineTargetMs = nil
        // The very same absolute seek as the timeline and remote transport.
        // Do not open a new video, change queue state or pause playback.
        engine.seek(api: api, video: video, toMs: chapter.startMs)
        reveal()
    }

    private func openChannelFromHUD(_ channel: TVPlayerChannelRoute) {
        guard hudPanel == .menu, engine.failure == nil else { return }
        hudPanel = nil
        TVSabrNowPlayingCenter.shared.deactivate(for: engine)
        // stop records progress, detaches remote playback and releases SABR.
        engine.stop()
        onOpenChannel(channel)
    }

    private var availableHUDActions: [TVPlayerHUDSelection] {
        let tracks = SabrPlayerOptionSection.allCases.filter { section in
            switch section {
            case .quality: return !engine.availableVideos.isEmpty
            case .audio: return !engine.availableAudios.isEmpty
            case .subtitles: return !engine.availableSubtitles.isEmpty
            }
        }
        return TVPlayerHUDSelection.actions(
            hasPrevious: playlist?.onPrevious != nil, hasNext: playlist?.onNext != nil,
            hasReactions: showsReactions, hasChapters: !playableChapters.isEmpty,
            hasQueue: playlist?.canBrowseQueue == true, tracks: tracks)
    }

    private func selectHUDAction(_ direction: TVRemoteSwipeDirection) {
        guard controlsVisible, hudPanel == nil, timelineTargetMs == nil,
              engine.failure == nil, visibleEndScreens.isEmpty else { return }
        hudSelection = TVPlayerHUDSelection.moved(from: hudSelection,
            swipe: direction, available: availableHUDActions)
        reveal()
    }

    private func confirmHUDAction() -> Bool {
        guard controlsVisible, let selection = hudSelection else { return false }
        // Inventory can change while the overlay is visible (bootstrap,
        // new tracks or a queue command). Never open a now-hidden action.
        guard availableHUDActions.contains(selection) else {
            hudSelection = nil
            return true
        }
        switch selection {
        case .menu:
            hudPanel = .menu
            reveal()
        case .chapters:
            openChaptersDirectly()
        case .queue:
            hudPanel = .queue(fromMenu: false)
            reveal()
        case .track(let section):
            hudPanel = .tracks(section, fromMenu: false)
            reveal()
        case .like, .dislike:
            guard showsReactions else { return false }
            reveal()
            guard !reactionSaving else { return true }
            reactionSaving = true
            Task { await changeReaction(dislike: selection == .dislike) }
        case .previous, .next:
            let action = selection == .previous ? playlist?.onPrevious : playlist?.onNext
            hudSelection = nil
            guard let action else { return false }
            action()
        }
        return true
    }

    @MainActor
    private func changeReaction(dislike: Bool) async {
        let scope = api.metadataCacheScope
        defer { reactionSaving = false }
        await reactionMembership.ensureLoaded(api: api)
        guard scope == api.metadataCacheScope, !api.isGuestSession else { return }
        do {
            let enabled = !(dislike ? reactionMembership.dislikes(video.url) :
                                        reactionMembership.contains(video.url))
            try await reactionMembership.setReaction(video: displayVideo, dislike: dislike,
                                                       enabled: enabled, api: api)
        } catch is CancellationError {
            // Account changed or another reaction is already being written.
        } catch {
            if scope == api.metadataCacheScope {
                engine.postPlayerNotice(error.localizedDescription)
            }
        }
    }

    private func skip(_ direction: Int) {
        hudSelection = nil
        let duration = max(5, min(20, skipSeconds))
        engine.seek(api: api, video: video, offsetMs: Int64(direction * duration * 1_000))
        reveal()
    }

    private func toggleTimeline() {
        hudSelection = nil
        guard !engine.isLivePlayback, engine.durationMs > 0 else {
            reveal()
            return
        }
        if timelineTargetMs != nil {
            timelineTargetMs = nil
        } else {
            let seconds = engine.playbackSeconds()
            let position = seconds.isFinite && seconds >= 0 &&
                seconds < Double(Int64.max) / 1_000 ? Int64(seconds * 1_000) : 0
            timelineTargetMs = SabrSeekTargetPolicy.target(anchorMs: 0,
                offsetMs: position, durationMs: engine.durationMs)
        }
        reveal()
    }

    private func moveTimelineOrSkip(_ direction: Int) {
        if let target = timelineTargetMs {
            timelineTargetMs = SabrSeekTargetPolicy.scrubStep(
                anchorMs: target, direction: direction, durationMs: engine.durationMs)
            reveal()
        } else {
            skip(direction)
        }
    }

    private func panTimeline(_ fraction: Double) {
        guard let target = timelineTargetMs, engine.durationMs > 0 else { return }
        let next = Double(target) / Double(max(1, engine.durationMs - 1_000)) + fraction
        timelineTargetMs = SabrSeekTargetPolicy.scrubFraction(next, durationMs: engine.durationMs)
        reveal()
    }

    private func confirmTimeline() {
        guard let target = timelineTargetMs else { return }
        timelineTargetMs = nil
        engine.seek(api: api, video: video, toMs: target)
        reveal()
    }

    private func timelineTime(_ ms: Int64) -> String {
        let seconds = max(0, ms / 1_000)
        if seconds >= 3_600 {
            return String(format: "%lld:%02lld:%02lld", seconds / 3_600,
                          (seconds / 60) % 60, seconds % 60)
        }
        return String(format: "%lld:%02lld", seconds / 60, seconds % 60)
    }

    private var videoLayerContent: some View {
        SabrVideoSurface(displayLayer: engine.videoLayer)
            .ignoresSafeArea()
            .overlay {
                TVPlaybackStartupPoster(
                    api: api, video: video,
                    transientImage: true,
                    retainsImage: retainsStartupPosterImage
                )
                    .opacity(showingStartupPoster ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    private var captionOverlayContent: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            if let caption = engine.caption(
                at: Int64(engine.playbackSeconds() * 1_000)
            ), !caption.isEmpty {
                Text(caption)
                    .font(.system(size: 36, weight: .medium))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.73),
                                in: RoundedRectangle(cornerRadius: 8))
                    .frame(maxWidth: 1300)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: .bottom)
                    .padding(.bottom, controlsVisible ? 195 : 16)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var remoteControlContent: some View {
        if hudPanel == nil && engine.failure == nil &&
           visibleEndScreens.isEmpty {
            SiriRemotePlayerInput(
                onTouch: reveal,
                onDirection: moveTimelineOrSkip,
                onTogglePlayback: {
                    if timelineTargetMs != nil { confirmTimeline() }
                    else {
                        hudSelection = nil
                        TVSabrNowPlayingCenter.shared.localToggle(for: engine)
                        reveal()
                    }
                },
                onSelect: {
                    // Fallback when the native remote capture retains focus.
                    if timelineTargetMs != nil {
                        confirmTimeline()
                    } else if confirmHUDAction() {
                        return
                    } else if let segment = currentSponsorSegment(),
                       sponsorNoticeVisible(segment) {
                        skipSponsorNotice()
                    } else {
                        TVSabrNowPlayingCenter.shared.localToggle(for: engine)
                        reveal()
                    }
                },
                onUp: openChaptersDirectly,
                onTimeline: toggleTimeline,
                onTimelinePan: panTimeline,
                onSwipe: selectHUDAction,
                onExit: handleBack
            )
            .accessibilityLabel("player.remoteAccessibility")
            .accessibilityHint("player.remoteAccessibilityHint")
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private var endScreenOverlayContent: some View {
        if !visibleEndScreens.isEmpty && engine.failure == nil {
            TVEndScreenOverlay(
                api: api, elements: visibleEndScreens,
                videoAspectRatio: engine.endScreenVideoAspectRatio,
                onSelect: activateEndScreen,
                onDismiss: {
                    dismissedEndScreens = true
                    visibleEndScreens = []
                    reveal()
                }
            )
        }
    }

    /// The HUD is not a focusable control: the native remote capture owns
    /// all seek commands. Keep category stripes visible on either side of
    /// the current position, including while selecting an absolute target.
    private var selectedStoryboardFrame: TVSeekStoryboard.Frame? {
        guard let target = timelineTargetMs, !engine.isLivePlayback else { return nil }
        return TVSeekStoryboard.frame(in: engine.seekStoryboards, at: target, origin: api.origin)
    }

    private func loadStoryboardPage(_ url: URL?) async {
        guard let url, storyboardPages[url] == nil else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.httpShouldHandleCookies = false
        request.setValue("image/jpeg,image/png,image/webp", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await TVNetwork.session(for: api.origin).data(for: request)
            guard !Task.isCancelled, let http = response as? HTTPURLResponse,
                  http.statusCode == 200, http.url?.scheme == api.origin.scheme,
                  http.url?.host == api.origin.host, http.url?.port == api.origin.port,
                  data.count <= 8 * 1_048_576,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int,
                  let h = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...4096).contains(w), (1...4096).contains(h),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  selectedStoryboardFrame?.url == url else { return }
            storyboardPages[url] = UIImage(cgImage: image)
            storyboardPageOrder.removeAll { $0 == url }
            storyboardPageOrder.append(url)
            while storyboardPageOrder.count > 3 {
                storyboardPages.removeValue(forKey: storyboardPageOrder.removeFirst())
            }
        } catch {
            // Missing/expired storyboards must never prevent seeking.
        }
    }

    @ViewBuilder
    private func storyboardPreview(_ frame: TVSeekStoryboard.Frame?,
                                   chapterTitle: String?, width: CGFloat, fraction: Double) -> some View {
        if let frame, let page = storyboardPages[frame.url]?.cgImage,
           frame.x + frame.width <= page.width, frame.y + frame.height <= page.height,
           let crop = page.cropping(to: CGRect(x: frame.x, y: frame.y,
                                              width: frame.width, height: frame.height)) {
            let previewWidth = min(224, width)
            let previewHeight = previewWidth * CGFloat(frame.height) / CGFloat(frame.width)
            let labelWidth = chapterTitle == nil ? previewWidth : min(360, width)
            let x = max(0, min(width - labelWidth, width * CGFloat(fraction) - labelWidth / 2))
            VStack(spacing: 5) {
                Image(uiImage: UIImage(cgImage: crop))
                    .resizable()
                    .frame(width: previewWidth, height: previewHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.7), lineWidth: 2))
                    .shadow(radius: 8)
                if let chapterTitle {
                    seekChapterLabel(chapterTitle)
                }
            }
                .frame(width: labelWidth)
                .fixedSize(horizontal: false, vertical: true)
                .offset(x: x, y: -previewHeight - 105)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if let chapterTitle {
            let labelWidth = min(360, width)
            let x = max(0, min(width - labelWidth, width * CGFloat(fraction) - labelWidth / 2))
            seekChapterLabel(chapterTitle)
                .frame(width: labelWidth)
                .offset(x: x, y: -105)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func seekChapterLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 7))
    }

    private var sponsorTimeline: some View {
        let duration = Double(engine.durationMs) / 1_000
        let position = timelineTargetMs.map { Double($0) / 1_000 }
            ?? engine.playbackSeconds()
        let fraction = duration > 0 && position.isFinite
            ? min(1, max(0, position / duration)) : 0
        let markers = engine.sponsorSettings.map {
            TVSponsorBlock.timelineMarkers(segments: engine.sponsorSegments,
                settings: $0, duration: duration)
        } ?? []
        let buffered = engine.isLivePlayback ? [] : engine.bufferedTimelineRanges.compactMap {
            $0.fraction(durationMs: engine.durationMs)
        }
        let scrubbing = timelineTargetMs != nil
        let live = engine.isLivePlayback
        let pixel = pixelLength
        let browsing = hudPanel?.isChapterBrowser == true
        let chapters = browsing ? chapterBrowserChapters : playableChapters
        let highlight = browsing ? TVChapterTimeline.focusedRange(in: chapters,
            id: highlightedChapterID, durationMs: engine.durationMs) : nil
        let chapterTitle = selectedChapterTitle
        return GeometryReader { geometry in
            let width = geometry.size.width
            Canvas { context, size in
                let w = size.width, h = size.height
                guard w > 0, h > 0 else { return }
                let progressWidth = w * CGFloat(fraction)
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.28)))
                context.fill(Path(CGRect(x: 0, y: 0, width: progressWidth, height: h)),
                    with: .color(scrubbing ? TTTheme.accent : .white.opacity(live ? 1 : 0.76)))
                let bufferedRects = buffered.map {
                    CGRect(x: w * CGFloat($0.lowerBound), y: 0,
                        width: w * CGFloat($0.upperBound - $0.lowerBound), height: h)
                }
                // A brighter shade indicates locally cached audio AND video,
                // both behind and ahead of the playhead. Keep gaps visible.
                for rect in bufferedRects {
                    context.fill(Path(rect), with: .color(.white.opacity(0.36)))
                }
                for marker in markers {
                    let rgb = marker.rgb
                    let red = Double((rgb >> 16) & 255) / 255
                    let green = Double((rgb >> 8) & 255) / 255
                    let blue = Double(rgb & 255) / 255
                    let stripeWidth = min(w, max(3, w * CGFloat(marker.end - marker.start)))
                    let origin = min(max(0, w - stripeWidth), w * CGFloat(marker.start))
                    let rect = CGRect(x: origin, y: 0, width: stripeWidth, height: h)
                    context.fill(Path(rect), with: .color(Color(red: red, green: green, blue: blue)))
                    // Tint the category itself rather than replacing it with
                    // gray. Near-white categories need a slightly darker tint.
                    let tint: Color = red > 0.9 && green > 0.9 && blue > 0.9
                        ? .black.opacity(0.20) : .white.opacity(0.25)
                    for bufferRect in bufferedRects {
                        let overlap = rect.intersection(bufferRect)
                        if !overlap.isNull && !overlap.isEmpty {
                            context.fill(Path(overlap), with: .color(tint))
                        }
                    }
                }
                // High-contrast playhead over all buffer and category colors.
                let headWidth = min(5, w)
                let head = Path(roundedRect: CGRect(
                    x: max(0, min(w - headWidth, progressWidth - headWidth / 2)),
                    y: 0, width: headWidth, height: h), cornerRadius: headWidth / 2)
                context.fill(head, with: .color(.white))
                context.stroke(head, with: .color(.black.opacity(0.65)), lineWidth: 0.8)
            }
            .clipShape(Capsule())
            .overlay(alignment: .topLeading) {
                if !chapters.isEmpty, duration > 0 {
                    Canvas { context, size in
                        func offset(_ ms: Int64) -> CGFloat {
                            size.width * CGFloat(Double(ms) / 1_000 / duration)
                        }
                        // Separate marker lane keeps the playhead and SponsorBlock colors visible.
                        let tickWidth: CGFloat = 1.5
                        if let highlight {
                            let left = offset(highlight.lowerBound)
                            let right = offset(highlight.upperBound)
                            // Leave two pixels beyond each tick edge, preserving short chapters.
                            let span = right - left
                            let inset = min(tickWidth / 2 + 2 * pixel, max(0, (span - pixel) / 2))
                            let bar = CGRect(x: left + inset, y: 2, width: span - 2 * inset, height: 4)
                            context.fill(Path(bar.insetBy(dx: 0, dy: -1)), with: .color(.black.opacity(0.6)))
                            context.fill(Path(bar), with: .color(.white))
                        }
                        var marks = Path()
                        var lastX: CGFloat = -10
                        for chapter in chapters where chapter.startMs > 0 {
                            let x = offset(chapter.startMs)
                            // Very short adjacent chapters may share one
                            // visual tick; their actual seek targets stay exact.
                            guard x - lastX >= 3 else { continue }
                            marks.move(to: CGPoint(x: x, y: 1))
                            marks.addLine(to: CGPoint(x: x, y: size.height - 1))
                            lastX = x
                        }
                        context.stroke(marks, with: .color(.white.opacity(0.65)), lineWidth: tickWidth)
                    }
                    .frame(height: 8)
                    .offset(y: -9)
                }
            }
            .overlay(alignment: .topLeading) {
                if scrubbing {
                    storyboardPreview(selectedStoryboardFrame, chapterTitle: chapterTitle,
                                      width: width, fraction: fraction)
                }
            }
        }
        .task(id: selectedStoryboardFrame?.url) {
            await loadStoryboardPage(selectedStoryboardFrame?.url)
        }
        .frame(height: timelineTargetMs != nil ? 12 : 8)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func hudAction(_ action: TVPlayerHUDSelection) -> some View {
        let selected = hudSelection == action
        let reacted = reactionsReady && (action == .like ?
            reactionMembership.contains(video.url) : action == .dislike &&
            reactionMembership.dislikes(video.url))
        let symbol: String
        let label: String
        switch action {
        case .menu:
            symbol = "line.3.horizontal"
            label = TVL10n.value("player.hudMenu")
        case .chapters:
            symbol = "list.bullet.rectangle"
            label = TVL10n.value("player.chapters")
        case .queue:
            symbol = "list.bullet"
            label = TVL10n.value("player.currentQueue")
        case .track(let section):
            symbol = section.symbol
            label = TVL10n.value(section.titleKey)
        case .like:
            symbol = reacted ? "hand.thumbsup.fill" : "hand.thumbsup"
            label = TVL10n.value("action.like")
        case .dislike:
            symbol = reacted ? "hand.thumbsdown.fill" : "hand.thumbsdown"
            label = TVL10n.value("action.dislike")
        case .previous:
            symbol = "backward.end.fill"
            label = TVL10n.value("playlist.previous")
        case .next:
            symbol = "forward.end.fill"
            label = TVL10n.value("playlist.next")
        }
        return Group {
            if action == .like || action == .dislike {
                let dislike = action == .dislike
                let estimated = dislike && VideoAddress.youtubeID(video.url) != nil
                let counts = engine.reactionCounts
                HStack(spacing: 7) {
                    Image(systemName: symbol)
                        .font(.system(size: 22, weight: .medium))
                        .frame(minWidth: 28, minHeight: 28)
                    if let count = counts.label(dislike: dislike, estimated: estimated, compact: true) {
                        Text(count)
                            .font(.system(size: 18, weight: .medium))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(label))
                .accessibilityValue(Text(counts.label(dislike: dislike, estimated: estimated) ?? ""))
            } else if action.iconOnly {
                Image(systemName: symbol)
                    .font(.system(size: 22, weight: .medium))
                    .frame(minWidth: 28, minHeight: 28)
                    .accessibilityLabel(Text(label))
            } else {
                Label(label, systemImage: symbol)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .foregroundStyle(selected ? Color.black : (reacted ? TTTheme.accent : Color.white))
        .background(selected ? Color.white : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .scaleEffect(selected ? 1.06 : 1)
        .anchorPreference(key: TVPlayerHUDActionAnchorKey.self, value: .bounds) {
            if controlsVisible, case .track = action { return [action: $0] }
            return [:]
        }
    }

    private var badgeVideo: VideoItem {
        var result = displayVideo
        if !engine.isLivePlayback && engine.durationMs >= 1_000 {
            result.duration = Int(engine.durationMs / 1_000)
        }
        return result
    }

    private var hudActionRow: some View {
        HStack(spacing: 20) {
            let actions = availableHUDActions
            ForEach(actions.filter { $0 != .previous && $0 != .next }, id: \.self) { action in
                hudAction(action)
            }
            Spacer(minLength: 0)
            if let playlist {
                Text(playlist.progressLabel)
                    .font(.system(size: 20, weight: .medium))
                ForEach(actions.filter { $0 == .previous || $0 == .next }, id: \.self) { action in
                    hudAction(action)
                }
            }
            if hudVisibility.phase != .hidden {
                TVPlayerStatusBadges(
                    video: badgeVideo, scope: api.metadataCacheScope,
                    showLibrary: showsReactions && api.isCurrentAccount,
                    thresholdPercent: contentPreferences.watchedThresholdPercent,
                    deArrowTitle: osdTitle != displayVideo.title
                )
            }
        }
        .font(.system(size: 20))
        .foregroundStyle(.white.opacity(0.9))
        // The single native remote capture owns click and swipe
        // input. Highlight only the selected logical HUD action.
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var playbackHUDContent: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 9) {
                    Text(osdTitle).font(.title.bold()).lineLimit(2)
                    if let channel = displayVideo.uploaderName, !channel.isEmpty {
                        HStack(spacing: 10) {
                            TVChannelAvatar(
                                api: api, imageURL: resolvedChannelAvatarURL ?? channelArtwork?.avatarURL,
                                size: 34
                            )
                            Text(channel)
                        }
                        .font(.callout).foregroundStyle(.white.opacity(0.8))
                    }
                    if let metadata = TVVideoMetadata.subtitle(for: displayVideo) {
                        Text(metadata)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                Spacer()
            }
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(spacing: 20) {
                    VStack(alignment: .trailing, spacing: 6) {
                        let clockSeconds = hudShowDiagnostics ? engine.playbackSeconds() : 0
                        if hudShowDiagnostics {
                            if !engine.selectionDescription.isEmpty {
                                Text(engine.selectionDescription)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.8))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            let snapshot = engine.rendererHUDSnapshot(playbackSeconds: clockSeconds)
                            HStack(spacing: 18) {
                                Spacer(minLength: 0)
                                Text(TVL10n.formatted("player.rendererAhead",
                                    snapshot.audioAheadMs.map { String($0) } ?? "–",
                                    snapshot.videoAheadMs.map { String($0) } ?? "–"))
                                Text(TVL10n.formatted("player.avLate",
                                    snapshot.lateAudioBatches, snapshot.lateVideoFrames))
                            }
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.8))
                            .monospacedDigit()
                            .lineLimit(1)
                        }
                        HStack(spacing: 18) {
                            Text(engine.state).font(.callout).lineLimit(1)
                                .layoutPriority(1)
                            let chapters = playableChapters
                            if let index = TVChapterTimeline.index(in: chapters, at: playbackChapterPosition) {
                                Text(TVL10n.formatted("player.chapterStatus", index + 1,
                                    chapters.count, chapters[index].title))
                                    .font(.system(size: 20, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.82))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(-1)
                            }
                            Spacer(minLength: 0)
                            if hudShowDiagnostics && engine.diskCacheBytes > 0 {
                                Text(TVL10n.formatted("player.cache", engine.diskCacheBytes / 1_048_576))
                                    .font(.caption).foregroundStyle(.white.opacity(0.8))
                                let aheadSeconds = max(0, Double(engine.cachedThroughMs) / 1_000
                                                       - clockSeconds)
                                Text(TVL10n.formatted("player.ahead", Int(aheadSeconds)))
                                    .font(.caption).foregroundStyle(.white.opacity(0.8))
                                let audioAhead = max(0, Double(engine.cachedAudioThroughMs) / 1_000
                                                     - clockSeconds)
                                let videoRetained = max(0, Double(engine.retainedVideoThroughMs) / 1_000
                                                        - clockSeconds)
                                Text(TVL10n.formatted("player.cacheAV", Int(audioAhead), Int(videoRetained)))
                                    .font(.caption).foregroundStyle(.white.opacity(0.8))
                            }
                        }
                    }
                    HStack(spacing: 20) {
                        Text(timelineTargetMs.map(timelineTime) ?? engine.timeLabel())
                            .monospacedDigit()
                            .frame(width: engine.durationMs >= 3_600_000 ? 140 : 105)
                        sponsorTimeline
                        Text(engine.isLivePlayback ? TVL10n.value("video.liveBadge") : engine.totalTimeLabel())
                            .monospacedDigit()
                            .frame(width: engine.durationMs >= 3_600_000 ? 140 : 105)
                    }
                }
            }
        }
        // Physical-screen insets, independent of navigation container.
        // Match the narrow horizontal margins of queue playback and the
        // safer vertical margins of single-video playback.
        .padding(.horizontal, 80)
        .padding(.top, 68)
        .padding(.bottom, 84)
        // Use the existing bottom inset as an overlay. This does not
        // participate in layout and leaves the timeline at exactly its
        // established physical-screen position.
        .overlay(alignment: .bottom) {
            hudActionRow
                .padding(.horizontal, 80)
                .padding(.bottom, 24)
        }
        .background(
            LinearGradient(
                colors: [.black.opacity(0.8), .clear, .clear, .black.opacity(0.9)],
                startPoint: .top, endPoint: .bottom
            )
        )
        .ignoresSafeArea()
    }

    @ViewBuilder
    private var playbackOverlayContent: some View {
        if let failure = engine.failure {
            SabrPlaybackErrorDialog(
                unavailable: engine.playbackUnavailable,
                failure: failure,
                youtubeURL: engine.blockedVideoProblem?.youtubeWatchURL(for: video.url),
                connectionURL: engine.blockedVideoProblem?.permitsYoutubeConnection == true
                    ? api.origin.appendingPathComponent("youtube-session") : nil,
                onStartOver: engine.canStartOverAfterFailure ? {
                    retainsStartupPosterImage = true
                    showingStartupPoster = true
                    startupPosterProbe &+= 1
                    engine.start(api: api, video: video, positionMs: 0)
                    reveal()
                } : nil,
                onRetry: {
                    retainsStartupPosterImage = true
                    showingStartupPoster = true
                    startupPosterProbe &+= 1
                    engine.start(api: api, video: video)
                    reveal()
                },
                onBack: {
                    engine.stop()
                    dismiss()
                }
            )
        } else {
            // Keep the entire HUD in the same position in the ZStack.
            // Removing a conditional child can put its outgoing transition
            // behind the opaque video surface before the fade is drawn.
            // Animate the mounted view's opacity instead; hideHUD's existing
            // animation completion is also the Back exit authority.
            playbackHUDContent
                .opacity(hudVisibility.opacity)
                .zIndex(1)
                .allowsHitTesting(false)
                .accessibilityHidden(!controlsVisible)
        }
    }

    private var playerLayerContent: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // Keep this SwiftUI subtree mounted for the entire playback.
            // The earlier conditional thumbnail insertion/removal changed the
            // video view hierarchy and caused a black flash during fast seeks
            // on a physical Apple TV. Updating only opacity avoids remounts.
            videoLayerContent
            captionOverlayContent
            remoteControlContent
            endScreenOverlayContent
            playbackOverlayContent
        }
    }

    private var playerMetadataContent: some View {
        playerLayerContent
        .task(id: video.url) {
            extraEndScreenElements = []
            guard !TVLiveStreamDisplayPolicy.isOngoing(video) else { return }
            let cached = await TVStreamMetadataCache.shared.cachedDetails(
                for: video, api: api
            )
            if !Task.isCancelled {
                extraEndScreenElements = cached?.endScreenElements ?? []
            }
            // Only fetch uncached metadata near playback completion, never
            // during startup of an active SABR session.
            while !Task.isCancelled {
                if !engine.endScreenElements.isEmpty ||
                   !extraEndScreenElements.isEmpty ||
                   engine.sponsorSettings?.hideEndScreens == true { return }
                if engine.durationMs > 0 {
                    let remainingMs = Double(engine.durationMs) -
                        engine.playbackSeconds() * 1_000
                    if remainingMs <= 60_000 { break }
                }
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
            }
            guard !Task.isCancelled, engine.endScreenElements.isEmpty,
                  engine.sponsorSettings?.hideEndScreens != true else { return }
            let metadata = await TVStreamMetadataCache.shared.details(
                for: video, api: api
            )
            if !Task.isCancelled {
                extraEndScreenElements = metadata?.endScreenElements ?? []
            }
        }
        .task(id: startupPosterProbe) {
            await hideStartupPosterWhenReady()
        }
        .task(id: TVDeArrowPolicy.key(
            video: video, api: api, settings: contentPreferences.settings
        ) ?? "dearrow-off|" + api.metadataCacheScope + "|" + video.url) {
            // Resolve on the OSD's own, cancellable lifecycle. Shared metadata
            // is normally cached from a video card or its detail page; on a
            // cold direct launch, at most one existing bounded DeArrow lookup
            // is started in parallel without delaying SABR playback.
            let settings = contentPreferences.settings
            guard let key = TVDeArrowPolicy.key(
                video: video, api: api, settings: settings
            ) else {
                deArrowOSDKey = nil
                deArrowOSDTitle = nil
                return
            }
            deArrowOSDKey = key
            deArrowOSDTitle = TVDeArrowCache.shared.cached(
                for: video, api: api, settings: settings
            )?.title
            guard !TVDeArrowCache.shared.hasResult(
                for: video, api: api, settings: settings
            ) else { return }
            let resolved = await TVDeArrowCache.shared.resolve(
                for: video, api: api, settings: settings
            )
            guard !Task.isCancelled, TVDeArrowPolicy.key(
                video: video, api: api,
                settings: contentPreferences.settings
            ) == key else { return }
            deArrowOSDTitle = resolved?.title
        }
        .task(id: channelArtworkLookupURL) {
            channelArtwork = nil
            guard let url = channelArtworkLookupURL else {
                return
            }
            // Do not compete with the initial SABR network window.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            let artwork = await TVChannelArtworkCache.shared.artwork(for: url, api: api)
            if !Task.isCancelled { channelArtwork = artwork }
        }
    }

    private func playbackOptions(section: SabrPlayerOptionSection, fromMenu: Bool,
                                 width: CGFloat, maxRowsHeight: CGFloat) -> some View {
        SabrPlayerOptions(
            engine: engine,
            onQuality: { itag in
                engine.selectQuality(api: api, video: video, itag: itag)
                backFromHUDPanel()
            },
            onAudio: { track in
                engine.selectAudio(api: api, video: video,
                                   itag: track.itag, trackId: track.audioTrackId)
                backFromHUDPanel()
            },
            onSubtitle: { track in
                engine.selectSubtitle(track, origin: api.origin)
                backFromHUDPanel()
            },
            onClose: backFromHUDPanel,
            section: section, fromMenu: fromMenu, popupWidth: width,
            popupRowsMaxHeight: maxRowsHeight
        )
    }

    @ViewBuilder
    private func hudPanelContent(_ panel: TVSabrHUDPanel,
                                 anchors: [TVPlayerHUDSelection: Anchor<CGRect>],
                                 geometry: GeometryProxy) -> some View {
        switch panel {
        case .menu, .duration, .skip, .noticeDuration, .helpOSD, .helpControls, .helpDeArrow, .helpSponsorBlock:
            let originalTitle = displayVideo.title
            let displayedTitle = osdTitle
            let sponsorCategories = engine.sponsorSettings.map {
                TVSponsorBlock.timelineCategories(segments: engine.sponsorSegments,
                    settings: $0, duration: Double(engine.durationMs) / 1_000)
            } ?? []
            TVSabrHUDMenu(api: api, video: displayVideo, panel: panel,
                chapterCount: playableChapters.count,
                queueProgress: playlist.flatMap { $0.canBrowseQueue ? $0.progressLabel : nil },
                originalTitle: originalTitle,
                deArrowTitle: displayedTitle == originalTitle ? nil : displayedTitle,
                sponsorCategories: sponsorCategories,
                hudSeconds: $hudSeconds, skipSeconds: $skipSeconds,
                noticeSeconds: $noticeSeconds,
                showDiagnostics: $hudShowDiagnostics, mainFocus: $hudMenuFocus,
                maxRowsHeight: max(100, geometry.size.height - 174 - 68 - 140),
                onPanel: openHUDPanel,
                onBack: backFromHUDPanel,
                onNotice: { engine.postPlayerNotice($0) },
                onOpenChannel: openChannelFromHUD)
            .transition(TVStableMotion.hudMenuTransition(reduceMotion: reduceMotion))
            .padding(.leading, 80)
            .padding(.bottom, 174)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        case .tracks(let section, let fromMenu):
            let size = geometry.size
            let rect = anchors[.track(section)].map { geometry[$0] } ??
                CGRect(x: 80, y: size.height - 64, width: 48, height: 36)
            let width = max(1, min(fromMenu ? 720 : 660, size.width - 160))
            let x = fromMenu ? 80 : max(80, min(rect.minX, size.width - width - 80))
            let bottom = fromMenu ? 174 : max(0, size.height - rect.minY + 8)
            playbackOptions(section: section, fromMenu: fromMenu, width: width,
                            maxRowsHeight: max(100, size.height - bottom - 68 - 140))
                .transition(TVStableMotion.hudMenuTransition(reduceMotion: reduceMotion))
                .padding(.leading, x)
                .padding(.bottom, bottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        case .chapters:
            // Only the open rail follows playback's chapter
            // boundary, even when the buffered engine is idle.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                TVSabrChapterBrowser(chapters: chapterBrowserChapters,
                    initialID: chapterBrowserInitialID, highlightedID: $highlightedChapterID,
                    activeID: TVChapterTimeline.index(in: chapterBrowserChapters,
                        at: playbackChapterPosition).map { chapterBrowserChapters[$0].id },
                    origin: api.origin, storyboards: engine.seekStoryboards,
                    seekPages: storyboardPages, onSelect: confirmChapter,
                    onBack: backFromHUDPanel)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .transition(TVStableMotion.hudMenuTransition(reduceMotion: reduceMotion))
            .padding(.bottom, 174)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        case .queue:
            if let playlist, playlist.canBrowseQueue {
                TVPlayerQueueBrowser(api: api, playlist: playlist, currentVideo: displayVideo,
                    maxRowsHeight: max(150, geometry.size.height - 174 - 68 - 140),
                    onSelect: { target in
                        guard hudPanel?.isQueueBrowser == true else { return }
                        hudPanel = nil
                        hudSelection = nil
                        timelineTargetMs = nil
                        if target == playlist.index { reveal() }
                        else { playlist.onSelect?(target) }
                    },
                    onBack: backFromHUDPanel)
                .transition(TVStableMotion.hudMenuTransition(reduceMotion: reduceMotion))
                .padding(.leading, 80)
                .padding(.bottom, 174)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        case .playlist:
            TVPlaylistPickerView(api: api, video: displayVideo,
                onSaved: { message in
                    engine.postPlayerNotice(message)
                    if self.hudPanel == .playlist { backFromHUDPanel() }
                },
                onCancel: backFromHUDPanel)
            .onExitCommand(perform: backFromHUDPanel)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .description:
            TVSabrHUDDescription(api: api, video: displayVideo, onClose: backFromHUDPanel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var playerOverlaysContent: some View {
        playerMetadataContent
        .overlay(alignment: .topTrailing) {
            VStack(alignment: .trailing, spacing: 12) {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    let segment = currentSponsorSegment()
                    let visibleID = segment.flatMap {
                        sponsorNoticeVisible($0) ? $0.id : nil
                    }
                    Group {
                        if let segment, visibleID != nil {
                            TVSponsorBlockNotice(
                                category: segment.category,
                                onSkip: skipSponsorNotice,
                                onDismiss: dismissSponsorNotice
                            )
                            .id(segment.id)
                            .transition(TVStableMotion.noticeTransition(
                                reduceMotion: reduceMotion))
                        }
                    }
                    .animation(TVStableMotion.noticeAnimation(reduceMotion: reduceMotion),
                               value: visibleID)
                }
                // Newest notices come first. Each owns an independent timer,
                // so expiring one only moves the remaining notices upward.
                ForEach(engine.playerNotices.items) { notice in
                    TVPlayerNoticeView(notice: notice)
                        .transition(TVStableMotion.noticeTransition(
                            reduceMotion: reduceMotion))
                }
            }
            .frame(maxWidth: 660, alignment: .trailing)
            .padding(.top, 4)
            .padding(.trailing, 4)
            .animation(TVStableMotion.noticeAnimation(reduceMotion: reduceMotion),
                       value: engine.playerNotices.items.map(\.id))
        }
        .overlayPreferenceValue(TVPlayerHUDActionAnchorKey.self) { anchors in
            if let hudPanel, engine.failure == nil {
                GeometryReader { geometry in
                    hudPanelContent(hudPanel, anchors: anchors, geometry: geometry)
                        .onPlayPauseCommand {
                            TVSabrNowPlayingCenter.shared.localToggle(for: engine)
                        }
                }
            }
        }
        .animation(TVStableMotion.noticeAnimation(reduceMotion: reduceMotion),
                   value: hudPanel)
        .fullScreenCover(item: $chosenEndScreen, onDismiss: {
            dismiss()
        }) { element in
            TVEndScreenDestination(api: api, element: element)
        }
    }

    private var playerRunningContent: some View {
        playerOverlaysContent
        .onChange(of: hudShowDiagnostics, initial: true) { _, enabled in
            engine.collectRendererHUDDiagnostics = enabled
        }
        .task {
            engine.collectRendererHUDDiagnostics = hudShowDiagnostics
            engine.start(api: api, video: video, positionMs: initialPositionMs,
                         initialBootstrap: initialBootstrap)
            TVSabrNowPlayingCenter.shared.activate(for: engine, video: video)
            reveal()
        }
        .task {
            // A periodic snapshot keeps AirPods/Control Center's timeline
            // in sync, including after a seek or stream quality restart.
            while !Task.isCancelled {
                TVSabrNowPlayingCenter.shared.refresh(for: engine)
                do { try await Task.sleep(nanoseconds: 5_000_000_000) }
                catch { return }
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 350_000_000) }
                catch { return }
                updateEndScreens()
                guard engine.failure == nil, let settings = engine.sponsorSettings else {
                    engine.setSponsorMuted(false)
                    continue
                }
                let current = engine.playbackSeconds()
                if let hidden = dismissedSponsorSegmentID,
                   currentSponsorSegment()?.id != hidden {
                    dismissedSponsorSegmentID = nil
                }
                let end = TVSponsorBlock.target(
                    segments: engine.sponsorSegments, settings: settings,
                    position: current, duration: Double(engine.durationMs) / 1_000,
                    streamCategory: engine.sponsorStreamCategory
                )
                if settings.sponsorBlockMuteInsteadOfSkip == true {
                    engine.setSponsorMuted(end != nil)
                    continue
                }
                engine.setSponsorMuted(false)
                guard engine.isPlaying, Date().timeIntervalSince(sponsorSkipCooldown) >= 2.5,
                      let end, end > current + 0.15 else { continue }
                sponsorSkipCooldown = Date()
                engine.seek(api: api, video: video,
                            offsetMs: Int64((end - current) * 1_000))
            }
        }
        .task(id: engine.isPlaying) {
            // Reuse the snapshots shared by browsing and the OSD menus.
            // A cold Top Shelf or remote start may need their initial load,
            // but never put library requests on the media startup path.
            guard engine.isPlaying, showsReactions, api.isCurrentAccount else { return }
            async let reactions: Void = reactionMembership.ensureLoaded(api: api)
            async let saved: Void = TVWatchLaterMembership.shared.ensureLoaded(api: api)
            async let playlists: Void = TVPlaylistMembership.shared.ensureLoaded(api: api)
            _ = await (reactions, saved, playlists)
        }
        .task(id: hudAutoHideSchedule) {
            let schedule = hudAutoHideSchedule
            guard schedule.eligible else { return }
            do { try await Task.sleep(for: .seconds(schedule.seconds)) }
            catch { return }
            guard !Task.isCancelled, hudAutoHideSchedule == schedule else { return }
            hideHUD()
        }
    }

    private var playerObservedContent: some View {
        playerRunningContent
        .onReceive(NotificationCenter.default.publisher(
            for: UIAccessibility.closedCaptioningStatusDidChangeNotification
        )) { _ in
            engine.systemCaptionsChanged(enabled: UIAccessibility.isClosedCaptioningEnabled)
        }
        .onChange(of: engine.isPlaying) {
            engine.refreshRemotePlayback()
            TVSabrNowPlayingCenter.shared.refresh(for: engine)
            if !engine.isPlaying { reveal() }
        }
        .onChange(of: engine.durationMs) { _, _ in
            engine.refreshRemotePlayback()
            TVSabrNowPlayingCenter.shared.refresh(for: engine)
        }
        .onChange(of: engine.failure) { _, failure in
            engine.refreshRemotePlayback()
            TVSabrNowPlayingCenter.shared.refresh(for: engine)
            // An error always takes precedence over the quality/options
            // overlay, so its Retry and Back buttons become the only active
            // controls and receive the Siri Remote focus.
            if failure != nil {
                hudSelection = nil
                hudPanel = nil
                chapterBrowserChapters = []
                timelineTargetMs = nil
            }
        }
        .onChange(of: engine.playbackUnavailable) { _, unavailable in
            if unavailable { onPlaybackEvent?(.unavailable) }
        }
        .onChange(of: engine.playbackFinished) { _, finished in
            if finished {
                TVSabrNowPlayingCenter.shared.deactivate(for: engine)
                onPlaybackEvent?(.finished)
            }
        }
        .onChange(of: scenePhase) { _, next in
            if next != .active { engine.recordProgress(force: true) }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if Task.isCancelled { break }
                engine.recordProgress()
            }
        }
    }

    var body: some View {
        playerObservedContent
        .onExitCommand { handleBack() }
        .onDisappear {
            TVSabrNowPlayingCenter.shared.deactivate(for: engine)
            engine.stop()
        }
    }
}
