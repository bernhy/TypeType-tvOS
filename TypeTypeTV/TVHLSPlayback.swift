import SwiftUI
import AVKit
import Combine

/// Uses the same authenticated TypeType progress/history endpoints as SABR.
/// AVPlayerViewController continues to provide native tvOS playback controls
/// and automatic streaming-quality adaptation for HLS.
struct TVHLSPlaybackView: View {
    let api: TypeTypeAPI
    let video: VideoItem
    let url: URL
    var streamMetadata: StreamInfo? = nil
    var playlist: TVPlaylistPlayerContext? = nil
    var initialPositionMs: Int64? = nil
    var onPlaybackEvent: ((TVPlaybackEvent) -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    private enum ErrorAction: Hashable { case retry, back }
    @FocusState private var focusedErrorAction: ErrorAction?
    @StateObject private var playback = TVHLSPlaybackController()
    @State private var dismissedSponsorSegmentID: String?
    @State private var historyNotices = TVPlayerNoticeStack()
    @State private var browsingQueue = false
    @State private var pendingQueueIndex: Int?
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            // AVPlayerViewController is itself a UIKit focus environment.
            // A disabled overlay does not reliably remove its focus items.
            // Mount either the native player or the error controls, never both.
            if let error = playback.errorMessage {
                errorContent(error)
            } else {
                playerContent
            }
        }
        .animation(.easeOut(duration: 0.24), value: playback.hasStarted)
        .overlay(alignment: .topTrailing) {
            VStack(spacing: 12) {
                ForEach(historyNotices.items) { notice in
                    TVPlayerNoticeView(notice: notice)
                }
            }
            .padding(.top, 4)
            .padding(.trailing, 4)
        }
        .onChange(of: playback.historyRecordingDisabled) { _, disabled in
            guard disabled else { return }
            let id = historyNotices.push(TVL10n.value("player.historyRecordingDisabled"))
            let duration = TVPlayerNoticePolicy.configuredSeconds
            Task { @MainActor in
                do { try await Task.sleep(for: .seconds(duration)) }
                catch { return }
                historyNotices.dismiss(id)
            }
        }
        .task(id: url.absoluteString) {
            dismissedSponsorSegmentID = nil
            await playback.prepare(api: api, video: video, url: url,
                                   streamMetadata: streamMetadata, initialPositionMs: initialPositionMs)
        }
        .onChange(of: playback.sponsorCurrent?.id) { _, currentID in
            if dismissedSponsorSegmentID != currentID {
                dismissedSponsorSegmentID = nil
            }
        }
        .onChange(of: playback.playbackFinished) { _, finished in
            if finished { onPlaybackEvent?(.finished) }
        }
        .onChange(of: playback.playbackUnavailable) { _, unavailable in
            if unavailable { onPlaybackEvent?(.unavailable) }
        }
        .onChange(of: scenePhase) { _, next in
            if next != .active { playback.checkpoint(force: true) }
        }
        .sheet(isPresented: $browsingQueue, onDismiss: {
            if let target = pendingQueueIndex { playlist?.onSelect?(target) }
            pendingQueueIndex = nil
        }) {
            if let playlist, playlist.canBrowseQueue {
                GeometryReader { geometry in
                    TVPlayerQueueBrowser(api: api, playlist: playlist, currentVideo: video,
                        maxRowsHeight: max(150, geometry.size.height - 200),
                        onSelect: { target in
                            pendingQueueIndex = target
                            browsingQueue = false
                        },
                        onBack: { browsingQueue = false })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onDisappear { playback.stop() }
    }

    private var playerContent: some View {
        ZStack {
            SystemVideoPlayer(player: playback.player, playlist: playlist,
                onBrowseQueue: { browsingQueue = true })
            if !playback.hasStarted {
                TVPlaybackStartupPoster(api: api, video: video)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
                ProgressView("player.preparing")
                    .padding(28)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
                    .allowsHitTesting(false)
            }
            if let segment = playback.sponsorCurrent,
               dismissedSponsorSegmentID != segment.id {
                TVSponsorBlockNotice(
                    category: segment.category,
                    onSkip: {
                        dismissedSponsorSegmentID = segment.id
                        playback.skipSponsorSegment(segment)
                    },
                    onDismiss: { dismissedSponsorSegmentID = segment.id }
                )
                .id(segment.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: .topTrailing)
                .padding(.top, 4)
                .padding(.trailing, 4)
            }
        }
    }

    private func errorContent(_ error: String) -> some View {
        VStack(spacing: 18) {
            Text("player.unavailable").font(.title.bold())
            Text(error).font(.callout)
                .multilineTextAlignment(.center)
            if playback.recovering {
                ProgressView("player.preparing")
            }
            HStack(spacing: 28) {
                Button("common.retry") {
                    guard !playback.recovering else { return }
                    Task { await playback.restartAfterFailure(userInitiated: true) }
                }
                .buttonStyle(.borderedProminent)
                .focused($focusedErrorAction, equals: .retry)
                .accessibilityIdentifier("hls-error-retry")
                Button("common.back") {
                    playback.stop()
                    dismiss()
                }
                .buttonStyle(.bordered)
                .focused($focusedErrorAction, equals: .back)
                .accessibilityIdentifier("hls-error-back")
            }
            .focusSection()
        }
        .padding(40)
        .frame(maxWidth: 1400)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusSection()
        .defaultFocus($focusedErrorAction, .retry, priority: .userInitiated)
    }
}

@MainActor
final class TVHLSPlaybackController: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var errorMessage: String?
    @Published private(set) var hasStarted = false
    @Published private(set) var recovering = false
    @Published private(set) var playbackFinished = false
    @Published private(set) var playbackUnavailable = false
    @Published private(set) var historyRecordingDisabled = false
    @Published private(set) var sponsorCurrent: TVSponsorBlockActive?

    private var api: TypeTypeAPI?
    private var video: VideoItem?
    private let progressWriter = TVPlaybackProgressWriter()
    private var lastProgressSubmission: Task<Void, Never>?
    private let presenceOwner = UUID()
    private var presenceAnnounced = false
    private var periodicObserver: Any?
    private var sponsorObserver: Any?
    private var timeControlObservation: NSKeyValueObservation?
    private var itemFailureObservation: NSObjectProtocol?
    private var itemEndObservation: NSObjectProtocol?
    private var itemStallObservation: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var stallTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var historyEnabled = false
    private var historyRecorded = false
    private var lastPositionMs: Int64 = 0
    private var retryCount = 0
    private var lastRecoveryAttempt: Date?
    private var recoveryInFlight = false
    // Incrementing on teardown invalidates network replies that arrive after
    // a user leaves or a different HLS player item has been installed.
    private var playbackGeneration: UInt64 = 0
    private var isStopped = false
    private var initialSeekFinished = false
    private var remoteSeek: (id: UUID, targetMs: Int64)?
    private var sponsorSegments: [TVSponsorBlockSegment] = []
    private var sponsorSettings: TVServerSettings?
    private var sponsorStreamCategory: String?
    private var lastSponsorSeek = Date.distantPast

    func prepare(api: TypeTypeAPI, video: VideoItem, url: URL,
                 streamMetadata: StreamInfo? = nil, initialPositionMs: Int64? = nil) async {
        tearDown(save: true)
        self.api = api.boundToCurrentAccount()
        self.video = TVPlaybackMetadata(video: video).merging(stream: streamMetadata).video
        sponsorSegments = streamMetadata?.sponsorBlockSegments ?? []
        sponsorCurrent = nil
        sponsorStreamCategory = streamMetadata?.category
        lastSponsorSeek = .distantPast
        isStopped = false
        let generation = playbackGeneration
        historyRecorded = false
        historyRecordingDisabled = false
        retryCount = 0
        lastRecoveryAttempt = nil
        errorMessage = nil
        playbackFinished = false
        playbackUnavailable = false
        hasStarted = false

        // Live playback has no VOD resume, history or SponsorBlock work.
        // Do not make its first media request wait for account settings.
        if TVLiveStreamDisplayPolicy.isOngoing(video) {
            historyEnabled = false
            sponsorSettings = nil
            sponsorSegments = []
            sponsorCurrent = nil
            startItem(url: url, positionSeconds: 0)
            return
        }

        // If account preferences cannot be read, fail closed: never create
        // history entries while the server's privacy choice is unknown.
        let settings = try? await api.accountSettings()
        guard !Task.isCancelled, !isStopped,
              playbackGeneration == generation else { return }
        sponsorSettings = settings
        let allowed = !api.isGuestSession && settings != nil &&
            settings?.disableWatchHistory != true && !TVLiveStreamDisplayPolicy.isOngoing(video)
        historyEnabled = allowed
        historyRecordingDisabled = settings?.disableWatchHistory == true && !TVLiveStreamDisplayPolicy.isOngoing(video)
        await lastProgressSubmission?.value
        guard !Task.isCancelled, !isStopped,
              playbackGeneration == generation else { return }
        if initialPositionMs == nil { await progressWriter.flush() }
        await progressWriter.enable(allowed)
        guard !Task.isCancelled, !isStopped,
              playbackGeneration == generation else { return }
        // Shorts are replayed from the beginning, even without a known duration.
        let saved = !video.isShort && initialPositionMs == nil
            ? (try? await api.savedPosition(videoURL: video.url)) : nil
        guard !Task.isCancelled, !isStopped,
              playbackGeneration == generation else { return }
        let seconds = TVHLSResumePolicy.startSeconds(
            savedPositionMs: saved, durationSeconds: self.video?.duration,
            isLive: TVLiveStreamDisplayPolicy.isOngoing(video),
            thresholdPercent: TVWatchedThresholdPolicy.resolved(
                settings?.watchedThresholdPercent
            ), explicitPositionMs: initialPositionMs
        )
        startItem(url: url, positionSeconds: seconds)
    }

    private func startItem(url: URL, positionSeconds: Double) {
        remoteSeek = nil
        startupTask?.cancel()
        hasStarted = false
        let item = AVPlayerItem(url: url)
        if let video {
            let metadata: [(AVMetadataIdentifier, String)] = [
                (.commonIdentifierTitle, video.title),
                (.commonIdentifierArtist, video.uploaderName ?? "")
            ]
            item.externalMetadata = metadata.compactMap { identifier, value in
                guard !value.isEmpty else { return nil }
                let item = AVMutableMetadataItem()
                item.identifier = identifier
                item.value = value as NSString
                item.extendedLanguageTag = "und"
                return item
            }
        }
        player.replaceCurrentItem(with: item)
        #if DEBUG
        NSLog("TypeType HLS start live=%d retry=%d",
              video.map { TVLiveStreamDisplayPolicy.isOngoing($0) } == true ? 1 : 0, retryCount)
        #endif
        lastPositionMs = max(0, Int64(positionSeconds * 1_000))
        initialSeekFinished = positionSeconds == 0

        periodicObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 15, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkpoint()
            }
        }
        if sponsorSettings != nil && !sponsorSegments.isEmpty {
            sponsorObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.checkSponsorBlock() }
            }
        }
        timeControlObservation = player.observe(
            \.timeControlStatus, options: [.new]
        ) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped,
                      self.player.currentItem === item else { return }
                TVRemoteReceiver.shared.refreshPlayback(owner: self.presenceOwner)
                if status == .playing {
                    self.announcePresenceIfNeeded()
                    if !self.historyRecorded {
                        self.checkpoint(started: true, force: true)
                        self.historyRecorded = true
                    }
                } else if status == .paused {
                    self.checkpoint(force: true)
                }
            }
        }
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) {
            [weak self] item, _ in
            if item.status == .failed {
                // Diagnose failed native live playback without logging signed
                // manifest tokens, media URLs or upstream error bodies.
                #if DEBUG
                let ns = item.error as NSError?
                let event = item.errorLog()?.events.last
                NSLog("TypeType HLS failed domain=%@ code=%d status=%d",
                      ns?.domain ?? "unknown", ns?.code ?? 0, event?.errorStatusCode ?? 0)
                #endif
                let message = item.error?.localizedDescription ??
                    TVL10n.value("player.unavailable")
                Task { @MainActor [weak self] in
                    guard let self, !self.isStopped,
                          self.player.currentItem === item else { return }
                    self.handleItemFailure(message, item: item)
                }
            }
        }
        itemStallObservation = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled,
            object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped,
                      self.player.currentItem === item else { return }
                // The startup watchdog owns initial stalls, preventing
                // repeated notifications from extending its deadline.
                if self.hasStarted { self.scheduleStallRecovery(delay: 12) }
            }
        }
        itemEndObservation = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped,
                      self.player.currentItem === item else { return }
                self.checkpoint(force: true)
                self.playbackFinished = true
                TVRemoteReceiver.shared.refreshPlayback(owner: self.presenceOwner)
            }
        }
        itemFailureObservation = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item, queue: .main
        ) { [weak self] notification in
            let detail = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey]
                as? Error
            Task { @MainActor [weak self] in
                guard let self, !self.isStopped,
                      self.player.currentItem === item else { return }
                self.handleItemFailure(detail?.localizedDescription ??
                    TVL10n.value("player.unavailable"), item: item)
            }
        }

        if positionSeconds > 0 {
            let target = CMTime(seconds: positionSeconds, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) {
                [weak self] finished in
                Task { @MainActor [weak self] in
                    guard let self, !self.isStopped,
                          self.player.currentItem === item else { return }
                    if finished {
                        self.initialSeekFinished = true
                        self.player.play()
                    } else {
                        // A failed initial resume seek must not leave an
                        // indefinitely waiting player. Renew the stream.
                        self.handleItemFailure(TVL10n.value("player.seekFailed"), item: item)
                    }
                }
            }
        } else {
            player.play()
        }
        watchStartup(item)
        if let api {
            TVRemoteReceiver.shared.attachPlayback(owner: presenceOwner, api: api,
                command: { [weak self] in self?.receiveTypeTypeTransport($0) },
                snapshot: { [weak self] in self?.remotePlaybackSnapshot() })
        }
    }

    private func remotePlaybackSnapshot() -> TVRemotePlaybackSnapshot? {
        guard !isStopped, errorMessage == nil, !playbackFinished,
              let api, api.isCurrentAccount, let video else { return nil }
        let position = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds ?? 0
        return TVRemotePlaybackSnapshot(video: video,
            positionMs: position.isFinite && position >= 0 &&
                position < Double(Int64.max) / 1_000 ? Int64(position * 1_000) : lastPositionMs,
            durationMs: duration.isFinite && duration > 0 &&
                duration < Double(Int64.max) / 1_000 ? Int64(duration * 1_000) : 0,
            playing: player.timeControlStatus == .playing)
    }

    private func receiveTypeTypeTransport(_ action: TVRemoteTransportAction) {
        // AVKit owns this existing fallback route. Do not disrupt initial
        // resume, startup watchdog or live-stream seeking semantics.
        guard !isStopped, initialSeekFinished, hasStarted, errorMessage == nil,
              !playbackFinished, let api, api.isCurrentAccount,
              let video, let item = player.currentItem else { return }
        switch action {
        case .play: player.play()
        case .pause: player.pause()
        case .seek, .skip:
            let seconds = item.duration.seconds
            guard !TVLiveStreamDisplayPolicy.isOngoing(video), seconds.isFinite,
                  seconds > 0, seconds < Double(Int64.max) / 1_000 else { return }
            let current = player.currentTime().seconds
            let position = current.isFinite && current >= 0 &&
                current < Double(Int64.max) / 1_000 ? Int64(current * 1_000) : lastPositionMs
            guard let target = action.seekTarget(positionMs: position,
                pendingMs: remoteSeek?.targetMs, durationMs: Int64(seconds * 1_000)),
                remoteSeek?.targetMs != target else { return }
            let id = UUID()
            remoteSeek = (id, target)
            player.seek(to: CMTime(value: target, timescale: 1_000),
                        toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor [weak self] in
                    // A newer seek or a renewed item supersedes this one.
                    guard let self, !self.isStopped, self.remoteSeek?.id == id,
                          self.player.currentItem === item else { return }
                    self.remoteSeek = nil
                    if finished { self.checkpoint(force: true) }
                }
            }
        }
    }

    /// The initial waiting state is not guaranteed to emit a stall or error
    /// notification. Track actual advancement with a monotonic deadline,
    /// bound to the current item (including a renewed signed manifest).
    private func watchStartup(_ item: AVPlayerItem) {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(TVHLSStartupPolicy.timeoutSeconds))
        startupTask = Task { @MainActor [weak self] in
            var previous: Double?
            while !Task.isCancelled {
                guard let self, !self.isStopped,
                      self.player.currentItem === item else { return }
                let playing = self.player.timeControlStatus == .playing
                let current = self.player.currentTime().seconds
                switch TVHLSStartupPolicy.outcome(previous: previous, current: current,
                    playing: playing, deadlineReached: clock.now >= deadline) {
                case .ready:
                    self.hasStarted = true
                    #if DEBUG
                    NSLog("TypeType HLS started")
                    #endif
                    return
                case .timedOut:
                    #if DEBUG
                    let ns = item.error as NSError?
                    let event = item.errorLog()?.events.last
                    NSLog("TypeType HLS startup timeout item=%d player=%d domain=%@ code=%d status=%d",
                          item.status.rawValue, self.player.timeControlStatus.rawValue,
                          ns?.domain ?? "none", ns?.code ?? 0, event?.errorStatusCode ?? 0)
                    #endif
                    self.handleItemFailure(TVL10n.value("player.hlsStartupTimeout"), item: item)
                    return
                case .waiting:
                    previous = playing && current.isFinite ? current : nil
                }
                do { try await Task.sleep(for: .milliseconds(100)) }
                catch { return }
            }
        }
    }

    private func handleItemFailure(_ message: String, item: AVPlayerItem) {
        guard !isStopped, player.currentItem === item else { return }
        if !hasStarted {
            // Release the blocked AVPlayerItem and its observers, but keep
            // the video/API available for an explicit, fresh-manifest retry.
            tearDown(save: false)
            isStopped = false
            errorMessage = message
        } else {
            errorMessage = message
            scheduleStallRecovery(delay: 3)
        }
    }

    private func checkSponsorBlock() {
        guard !isStopped, initialSeekFinished, let settings = sponsorSettings else {
            sponsorCurrent = nil
            return
        }
        let seconds = player.currentTime().seconds
        let duration = video?.duration.map(Double.init) ?? 0
        let active = TVSponsorBlock.activeSegment(
            segments: sponsorSegments, settings: settings,
            position: seconds, duration: duration
        )
        if sponsorCurrent != active { sponsorCurrent = active }
        guard player.timeControlStatus == .playing,
              Date().timeIntervalSince(lastSponsorSeek) >= 2.5 else { return }
        let end = TVSponsorBlock.target(
            segments: sponsorSegments, settings: settings,
            position: seconds, duration: duration,
            streamCategory: sponsorStreamCategory
        )
        if settings.sponsorBlockMuteInsteadOfSkip == true {
            player.isMuted = end != nil
            return
        }
        if player.isMuted { player.isMuted = false }
        guard let end, end > seconds + 0.15 else { return }
        lastSponsorSeek = Date()
        player.seek(to: CMTime(seconds: end, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func skipSponsorSegment(_ segment: TVSponsorBlockActive) {
        guard !isStopped, initialSeekFinished, let settings = sponsorSettings,
              let current = TVSponsorBlock.activeSegment(
                  segments: sponsorSegments, settings: settings,
                  position: player.currentTime().seconds,
                  duration: video?.duration.map(Double.init) ?? 0
              ), current.id == segment.id else { return }
        sponsorCurrent = nil
        lastSponsorSeek = Date()
        player.seek(to: CMTime(seconds: segment.endTime, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func announcePresenceIfNeeded() {
        guard !presenceAnnounced, !isStopped, initialSeekFinished,
              let api, let video, let duration = video.duration,
              duration > 0 else { return }
        let seconds = player.currentTime().seconds
        let position = seconds.isFinite && seconds >= 0
            ? Int64(min(seconds * 1_000, Double(Int64.max) / 2)) : lastPositionMs
        TVPlaybackPresenceReporter.shared.start(
            owner: presenceOwner, api: api, video: video,
            positionMs: position, paused: false
        )
        presenceAnnounced = true
    }

    func checkpoint(started: Bool = false, force: Bool = false) {
        TVRemoteReceiver.shared.refreshPlayback(owner: presenceOwner)
        guard !isStopped, initialSeekFinished,
              let api, api.isCurrentAccount, let video,
              !TVLiveStreamDisplayPolicy.isOngoing(video) else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0,
              seconds < Double(Int64.max) / 1_000 else { return }
        let position = Int64(seconds * 1_000)
        lastPositionMs = position
        TVPlaybackPresenceReporter.shared.progress(
            owner: presenceOwner, video: video, positionMs: position,
            paused: player.timeControlStatus != .playing
        )
        guard historyEnabled else { return }
        TVLocalProgress.shared.record(video.url, positionMs: position)
        if force {
            TVTopShelfPublisher.shared.notePlayback(
                video, positionMs: position, api: api
            )
        }
        let predecessor = lastProgressSubmission
        let writer = progressWriter
        lastProgressSubmission = Task {
            await predecessor?.value
            await writer.checkpoint(
                api: api, video: video, positionMs: position,
                started: started, force: force
            )
        }
    }

    func stop() { tearDown(save: true) }

    private func scheduleStallRecovery(delay: UInt64) {
        guard !isStopped, retryCount < 3 else { return }
        stallTask?.cancel()
        let originalPosition = player.currentTime().seconds
        stallTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self, !self.isStopped else { return }
            let currentPosition = self.player.currentTime().seconds
            let moved = originalPosition.isFinite && currentPosition.isFinite &&
                currentPosition - originalPosition >= 0.5
            // AVPlayer may recover without our help; only replace a stream
            // that remains stalled, not one that is already playing again.
            guard TVHLSStallPolicy.shouldRecover(
                progressed: moved,
                status: self.player.timeControlStatus,
                hasFailure: self.errorMessage != nil
            ) else { return }
            // Do not cancel our own recovery when replacing the item.
            self.stallTask = nil
            await self.restartAfterFailure()
        }
    }

    private func tearDown(save: Bool) {
        remoteSeek = nil
        playbackGeneration &+= 1
        if save {
            checkpoint(force: true)
            TVPlaybackPresenceReporter.shared.stop(owner: presenceOwner)
            presenceAnnounced = false
        }
        TVRemoteReceiver.shared.detachPlayback(owner: presenceOwner)
        isStopped = true
        sponsorCurrent = nil
        stallTask?.cancel()
        stallTask = nil
        startupTask?.cancel()
        startupTask = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let itemStallObservation {
            NotificationCenter.default.removeObserver(itemStallObservation)
            self.itemStallObservation = nil
        }
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let periodicObserver {
            player.removeTimeObserver(periodicObserver)
            self.periodicObserver = nil
        }
        if let sponsorObserver {
            player.removeTimeObserver(sponsorObserver)
            self.sponsorObserver = nil
        }
        player.isMuted = false
        if let itemFailureObservation {
            NotificationCenter.default.removeObserver(itemFailureObservation)
            self.itemFailureObservation = nil
        }
        if let itemEndObservation {
            NotificationCenter.default.removeObserver(itemEndObservation)
            self.itemEndObservation = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func restartAfterFailure(userInitiated: Bool = false) async {
        guard !recoveryInFlight else { return }
        // Permit later, independent outages after a long healthy interval,
        // while bounding repeated reconnects during one sustained failure.
        let now = Date()
        if userInitiated || lastRecoveryAttempt.map({
            now.timeIntervalSince($0) > 120
        }) == true {
            retryCount = 0
        }
        guard !isStopped, retryCount < 3,
              let api, let video else { return }
        recoveryInFlight = true
        recovering = true
        defer {
            recoveryInFlight = false
            recovering = false
        }
        let generation = playbackGeneration
        retryCount += 1
        lastRecoveryAttempt = now
        checkpoint(force: true)
        let policy = TVStreamRecoveryPolicy()
        let started = Date()
        for attempt in 1...policy.maxAttempts {
            do {
                try Task.checkCancellation()
                // Request a fresh manifest after the old URL expired. Preserve
                // the last known playback position through a slow renewal.
                let stream = try await api.stream(for: video)
                guard let nextURL = api.hlsPlaybackURL(stream.hlsUrl) else {
                    throw TypeTypeError.unavailableFormat
                }
                guard !Task.isCancelled, !isStopped,
                      playbackGeneration == generation else { return }
                let isLive = TVLiveStreamDisplayPolicy.isOngoing(video)
                let seconds = isLive ? 0 : max(0, Double(lastPositionMs) / 1_000)
                sponsorSegments = isLive ? [] : (stream.sponsorBlockSegments ?? [])
                sponsorStreamCategory = stream.category
                tearDown(save: false)
                isStopped = false
                errorMessage = nil
                startItem(url: nextURL, positionSeconds: seconds)
                return
            } catch is CancellationError {
                return
            } catch TypeTypeError.videoUnavailable {
                guard !isStopped, playbackGeneration == generation else { return }
                errorMessage = TVL10n.value("player.videoUnavailable")
                playbackUnavailable = true
                return
            } catch {
                guard !isStopped, playbackGeneration == generation else { return }
                guard let delay = policy.delayNanoseconds(
                    error: error, attempt: attempt,
                    elapsedSeconds: Date().timeIntervalSince(started)
                ) else {
                    errorMessage = error.localizedDescription
                    return
                }
                do { try await Task.sleep(nanoseconds: delay) }
                catch { return }
            }
        }
    }
}

/// An initial item must advance its clock within a bounded startup window.
enum TVHLSStartupPolicy {
    static let timeoutSeconds = 25
    enum Outcome: Equatable { case waiting, ready, timedOut }

    static func outcome(previous: Double?, current: Double,
                        playing: Bool, deadlineReached: Bool) -> Outcome {
        if TVPlaybackStartupPosterPolicy.hlsAdvanced(previous: previous,
            current: current, playing: playing) { return .ready }
        return deadlineReached ? .timedOut : .waiting
    }
}

/// A player may pause intentionally after reporting a stalled item.
/// Never restart a paused, otherwise healthy stream simply because the
/// earlier stall timer fired late. Conversely, an apparently "playing"
/// AVPlayer whose timeline has not advanced must be recoverable.
enum TVHLSStallPolicy {
    static func shouldRecover(progressed: Bool,
                              status: AVPlayer.TimeControlStatus,
                              hasFailure: Bool) -> Bool {
        if progressed { return false }
        if status == .paused && !hasFailure { return false }
        return true
    }
}

enum TVHLSResumePolicy {
    static func startSeconds(
        savedPositionMs: Int64?, durationSeconds: Int?, isLive: Bool,
        thresholdPercent: Int = TVWatchedThresholdPolicy.defaultPercent,
        explicitPositionMs: Int64? = nil
    ) -> Double {
        guard !isLive else { return 0 }
        if let explicitPositionMs {
            let seconds = Double(max(0, explicitPositionMs)) / 1_000
            // A stale browser position must not seek past the known end.
            if let durationSeconds, durationSeconds > 0, seconds >= Double(durationSeconds) { return 0 }
            return seconds
        }
        guard let saved = savedPositionMs, saved > 0 else { return 0 }
        if let durationSeconds, TVWatchedThresholdPolicy.isComplete(
            durationSeconds: durationSeconds, positionMs: saved,
            thresholdPercent: thresholdPercent
        ) { return 0 }
        return Double(saved) / 1_000
    }
}
