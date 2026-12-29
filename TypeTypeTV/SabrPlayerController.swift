import Foundation
import SwiftUI
import UIKit
import AVFoundation
import CoreMedia
#if DEBUG
import CoreVideo
#endif

/// A resumed stream can have a nonzero playhead before the initial SABR
/// response tells us its duration. Clamp the HUD value explicitly; SwiftUI
/// otherwise reports out-of-bounds ProgressView warnings every second.
enum SabrProgressDisplay {
    static func total(durationMs: Int64) -> Double {
        max(1, Double(max(0, durationMs)) / 1_000)
    }

    static func value(_ seconds: Double, durationMs: Int64) -> Double {
        guard seconds.isFinite else { return 0 }
        return min(total(durationMs: durationMs), max(0, seconds))
    }
}

/// Count compressed buffers belonging to the media interval covered by
/// BOTH tracks. Preserve per-track decode order (including B-frames).
/// The software VP9 path can additionally release one AAC buffer that
/// straddles the boundary; its original timestamps still govern presentation.
enum SabrSampleWindow {
    // At most one existing AAC batch may cross the common end. Reject
    // unexpectedly long/discontinuous batches rather than advancing the
    // audio renderer arbitrarily far beyond validated video coverage.
    private static let maximumCrossingAudioBatchSpanMs = 1_000.0

    static func prefixCount(_ samples: [CMSampleBuffer],
                            endingBeforeMs edge: Int64,
                            allowCrossingAudioBatch: Bool = false) -> Int {
        guard edge > 0 else { return 0 }
        var count = 0
        for sample in samples {
            // AVC B-frames arrive in decode order, not PTS order. Prefer
            // monotonic DTS when present; checking PTS can strand earlier
            // B-frames behind a future P-frame at a segment boundary.
            let sampleCount = CMSampleBufferGetNumSamples(sample)
            guard sampleCount > 0 else { break }
            var tail = CMSampleTimingInfo()
            guard CMSampleBufferGetSampleTimingInfo(
                sample, at: sampleCount - 1, timingInfoOut: &tail
            ) == noErr else { break }
            let dts = CMTimeGetSeconds(tail.decodeTimeStamp)
            let pts = CMTimeGetSeconds(tail.presentationTimeStamp)
            let time = dts.isFinite ? dts : pts
            guard time.isFinite else { break }
            if time * 1_000 < Double(edge) {
                count += 1
                continue
            }
            // Native video and hardware audio keep the strict tail-based
            // boundary. A complete AAC batch (~372ms for 16 x 1024 samples
            // at 44.1kHz) can otherwise end up withheld before a VP9 video
            // segment boundary, even when the audio renderer is empty.
            // Admit only the first crossing batch, never a batch beginning
            // at/after the edge. Do not copy, split or retime the packet data.
            if allowCrossingAudioBatch, sampleCount > 1 {
                var head = CMSampleTimingInfo()
                if CMSampleBufferGetSampleTimingInfo(
                    sample, at: 0, timingInfoOut: &head
                ) == noErr {
                    let headDTS = CMTimeGetSeconds(head.decodeTimeStamp)
                    let headPTS = CMTimeGetSeconds(head.presentationTimeStamp)
                    let firstMs = (headDTS.isFinite ? headDTS : headPTS) * 1_000
                    let durationMs = CMTimeGetSeconds(tail.duration) * 1_000
                    let spanMs = time * 1_000 + durationMs - firstMs
                    if firstMs.isFinite, firstMs < Double(edge),
                       durationMs.isFinite, durationMs > 0,
                       spanMs > 0, spanMs <= maximumCrossingAudioBatchSpanMs {
                        count += 1
                    }
                }
            }
            break
        }
        return count
    }
}

/// An isolated fMP4 fragment can be demuxed with timestamps relative to its
/// own beginning, even when the server delivered an absolute timeline window.
/// Anchor each track's presentation timestamps to the server segment start,
/// preserving sample durations, decode ordering and A/V offsets within a track.
/// Without this, each fragment can replay at time zero and the renderers
/// display frames as fast as they are enqueued.
enum SabrSampleTimeline {
    static func aligned(_ samples: [CMSampleBuffer],
                        segmentStartMs: Int64) throws -> [CMSampleBuffer] {
        guard !samples.isEmpty else { return samples }
        var earliest: CMTime?
        for sample in samples {
            for i in 0..<CMSampleBufferGetNumSamples(sample) {
                var timing = CMSampleTimingInfo()
                guard CMSampleBufferGetSampleTimingInfo(
                    sample, at: i, timingInfoOut: &timing
                ) == noErr,
                CMTimeGetSeconds(timing.presentationTimeStamp).isFinite else {
                    throw SabrFailure.invalidResponse("SABR sample has invalid presentation time")
                }
                if earliest == nil ||
                    CMTimeCompare(timing.presentationTimeStamp, earliest!) < 0 {
                    earliest = timing.presentationTimeStamp
                }
            }
        }
        guard let earliest else { return samples }
        let desired = CMTime(value: max(0, segmentStartMs), timescale: 1_000)
        let offset = CMTimeSubtract(desired, earliest)
        if CMTimeCompare(offset, .zero) == 0 { return samples }

        return try samples.map { sample in
            let count = CMSampleBufferGetNumSamples(sample)
            var timings: [CMSampleTimingInfo] = []
            timings.reserveCapacity(count)
            for i in 0..<count {
                var item = CMSampleTimingInfo()
                guard CMSampleBufferGetSampleTimingInfo(
                    sample, at: i, timingInfoOut: &item
                ) == noErr else {
                    throw SabrFailure.invalidResponse("SABR sample timing unavailable")
                }
                item.presentationTimeStamp = CMTimeAdd(item.presentationTimeStamp, offset)
                if CMTimeGetSeconds(item.decodeTimeStamp).isFinite {
                    item.decodeTimeStamp = CMTimeAdd(item.decodeTimeStamp, offset)
                }
                timings.append(item)
            }
            var copy: CMSampleBuffer?
            let code = timings.withUnsafeBufferPointer {
                CMSampleBufferCreateCopyWithNewTiming(
                    allocator: kCFAllocatorDefault, sampleBuffer: sample,
                    sampleTimingEntryCount: count,
                    sampleTimingArray: $0.baseAddress, sampleBufferOut: &copy
                )
            }
            guard code == noErr, let copy else {
                throw SabrFailure.invalidResponse("SABR timestamp alignment failed (CM \(code))")
            }
            return copy
        }
    }
}

/// Diagnostics only: compare raw fMP4 presentation times with the
/// server-provided fragment metadata before applying the tvOS timestamp
/// alignment. We cannot assume a metadata gap means missing decoded frames.
enum SabrSampleTimingProbe {
    /// The native compressed sample clock begins at the first actual PTS,
    /// which can differ slightly from the server's rounded segmentStartMs.
    static func actualStartMs(_ samples: [CMSampleBuffer]) -> Int64? {
        var firstSeconds = Double.infinity
        for sample in samples {
            for index in 0..<CMSampleBufferGetNumSamples(sample) {
                var timing = CMSampleTimingInfo()
                guard CMSampleBufferGetSampleTimingInfo(
                    sample, at: index, timingInfoOut: &timing
                ) == noErr else { continue }
                let pts = CMTimeGetSeconds(timing.presentationTimeStamp)
                guard pts.isFinite, pts >= 0, pts <= 7 * 24 * 60 * 60 else { continue }
                firstSeconds = min(firstSeconds, pts)
            }
        }
        guard firstSeconds.isFinite else { return nil }
        return Int64((firstSeconds * 1_000).rounded())
    }

    /// Actual presentation end, including the duration of the final frame.
    /// Unlike the SABR header, this is measured from decoded fMP4 sample
    /// timing, without assuming the advertised fragment duration is correct.
    static func actualEndMs(_ samples: [CMSampleBuffer]) -> Int64? {
        var endSeconds = -Double.infinity
        for sample in samples {
            for index in 0..<CMSampleBufferGetNumSamples(sample) {
                var timing = CMSampleTimingInfo()
                guard CMSampleBufferGetSampleTimingInfo(
                    sample, at: index, timingInfoOut: &timing
                ) == noErr else { continue }
                let pts = CMTimeGetSeconds(timing.presentationTimeStamp)
                let duration = CMTimeGetSeconds(timing.duration)
                guard pts.isFinite, pts >= 0, pts <= 7 * 24 * 60 * 60,
                      duration.isFinite, duration > 0, duration <= 5 else { continue }
                endSeconds = max(endSeconds, pts + duration)
            }
        }
        guard endSeconds.isFinite else { return nil }
        return Int64(ceil(endSeconds * 1_000))
    }

    /// Use sample evidence to correct a fragment's *coverage*, without
    /// extending it beyond a bounded duration or inventing compressed frames.
    static func measuredFragment(_ segment: SabrFragment, startMs: Int64,
                                 actualEndMs: Int64?) -> SabrFragment {
        guard startMs >= 0, segment.durationMs > 0,
              startMs <= Int64.max - segment.durationMs else { return segment }
        let nominalEnd = startMs + segment.durationMs
        let extra = max(30_000, min(120_000, min(segment.durationMs, 60_000) * 2))
        let cap = startMs <= Int64.max - extra ? startMs + extra : Int64.max
        let measuredEnd = actualEndMs.flatMap { $0 >= startMs && $0 <= cap ? $0 : nil }
        let end = max(nominalEnd, measuredEnd ?? nominalEnd)
        return SabrFragment(url: segment.url, startMs: startMs,
                            durationMs: end - startMs)
    }

    #if DEBUG
    static func logEvidence(track: String, itag: Int, sequence: Int?,
                            metadataStartMs: Int64, metadataDurationMs: Int64,
                            nativeStartMs: Int64?, resolvedStartMs: Int64,
                            priorSampleEndMs: Int64?, actualEndMs: Int64?,
                            corrected: Bool) {
        guard metadataStartMs >= 0, metadataDurationMs > 0,
              metadataStartMs <= Int64.max - metadataDurationMs else { return }
        let metadataEnd = metadataStartMs + metadataDurationMs
        let durationDifference = actualEndMs.map { $0 - metadataEnd } ?? 0
        let sampleGap = priorSampleEndMs.map { resolvedStartMs - $0 } ?? 0
        guard corrected || abs(durationDifference) > 250 || abs(sampleGap) > 250 else { return }
        NSLog("TypeType SABR TIMELINE track=%@ itag=%d seq=%d metadataStartMs=%lld metadataEndMs=%lld nativeDecodeMs=%lld resolvedStartMs=%lld priorSampleEndMs=%lld actualSampleEndMs=%lld sampleGapMs=%lld corrected=%d",
              track, itag, sequence ?? -1, metadataStartMs, metadataEnd,
              nativeStartMs ?? -1, resolvedStartMs, priorSampleEndMs ?? -1,
              actualEndMs ?? -1, sampleGap, corrected ? 1 : 0)
    }
    #endif
}

/// An existing SABR session and its original selected formats. Reusing a
/// healthy session for user seeks avoids a new YouTube player identity,
/// attestation handshake and unnecessary TypeType session bootstrap.
private struct SabrSeekReuse {
    let service: SabrService
    let sessionId: String
    let selection: SabrSelection
}

private struct SabrAudioHandover {
    let previousSession: String
    let generation: Int64
    let videoReuse: SabrVideoReuseSource?
}

/// Prepared while samples from the old session remain queued. When enough
/// verified A/V media is cached, a new producer can append windows to the
/// existing mailbox. Otherwise the original full recovery still uses it.
private struct SabrPrewarmedRecoverySession {
    let reply: SabrSessionReply
    let startPositionMs: Int64
    /// True only after both actual fMP4 tracks and a reliable video RAP
    /// have been checked. A metadata-only session is fallback-only.
    let verifiedForSplice: Bool
}

// Direct compressed fMP4 samples are synchronised by CoreMedia.
@MainActor
final class SabrPlayerController: ObservableObject {
    @Published var state = TVL10n.value("player.starting")
    @Published var failure: String?
    @Published private(set) var blockedVideoProblem: TVStreamProblem?
    @Published private(set) var canStartOverAfterFailure = false
    @Published private(set) var playbackUnavailable = false
    @Published private(set) var playbackFinished = false
    @Published var selectionDescription = ""
    @Published private(set) var resolvedPlaybackMetadata: TVPlaybackMetadata?
    @Published private(set) var reactionCounts = TVVideoReactionCounts()
    private var reactionCountsKey: String?
    @Published var isPlaying = false
    @Published var durationMs: Int64 = 0
    @Published private(set) var liveWindow: SabrLiveWindow?
    var isLivePlayback: Bool { currentVideo.map(TVLiveStreamDisplayPolicy.isOngoing) ?? false }
    @Published var positionMs: Int64 = 0
    @Published var cachedThroughMs: Int64 = 0
    @Published private(set) var bufferedTimelineRanges: [SabrTimelineBufferRange] = []

    /// Display only; never feed timeline coverage to Go or into seek logic.
    /// Publishing only on change avoids a new view invalidation per poll.
    private func updateBufferedTimeline(_ ranges: [SabrTimelineBufferRange]) {
        let next = isLivePlayback ? [] : ranges
        if bufferedTimelineRanges != next { bufferedTimelineRanges = next }
    }
    @Published private(set) var cachedAudioThroughMs: Int64 = 0
    @Published private(set) var retainedVideoThroughMs: Int64 = 0
    @Published var diskCacheBytes = 0
    @Published private(set) var availableVideos: [SabrBootstrap.Video] = []
    @Published private(set) var availableAudios: [SabrBootstrap.Audio] = []
    @Published private(set) var currentVideoItag: Int?
    @Published private(set) var currentAudioItag: Int?
    @Published private(set) var currentAudioTrackId: String?
    @Published private(set) var fixedVideoItag: Int?
    @Published private(set) var qualityFallbackNotice: String?
    @Published private(set) var playerNotices = TVPlayerNoticeStack()
    @Published private(set) var availableSubtitles: [SabrBootstrap.Subtitle] = []
    @Published private(set) var seekStoryboards: [TVSeekStoryboard] = []
    @Published private(set) var chapters: [TVVideoChapter] = []
    @Published private(set) var selectedSubtitleURL: String?
    @Published private(set) var subtitleCues: [SabrCaptionCue] = []
    @Published private(set) var subtitleError: String?
    @Published private(set) var sponsorSegments: [TVSponsorBlockSegment] = []
    @Published private(set) var sponsorSettings: TVServerSettings?
    @Published private(set) var sponsorStreamCategory: String?
    @Published private(set) var endScreenElements: [TVEndScreenElement] = []
    @Published private(set) var endScreenVideoAspectRatio: CGFloat = 16.0 / 9.0

    let videoLayer = AVSampleBufferDisplayLayer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var running: Task<Void, Never>?
    // Collapse a quick burst of Siri Remote presses into one server seek.
    // The UI's configured skip distance is still applied per press.
    private var pendingSeekTask: Task<Void, Never>?
    private var pendingSeekTargetMs: Int64?
    // Incremented on every stop/start so late replies from previous playback
    // cannot overwrite the active video's state.
    private var playbackEpoch: UInt64 = 0
    private var sessionId = ""
    private var generation: Int64 = 0
    private var selection: SabrSelection?
    private var usesSoftwareVP9 = false
    private var softwareVP9Surfaces: SabrVP9SurfacePool?
    private var vp9Load = SabrVP9LoadMonitor()
    private var sourceRates: [Int: Double] = [:]
    private var automaticHeightLimit: Int?
    private var performanceFallbackFrom: String?

    func fpsLabel(for video: SabrBootstrap.Video) -> String? {
        SabrFrameRate.label(sourceRates[video.itag] ?? video.advertisedFPS.map { Double($0) })
    }

    var automaticQualityLabel: String {
        let title = TVL10n.value("player.optionsAuto")
        guard fixedVideoItag == nil, let selection else { return title }
        let video = selection.video
        let rate = fpsLabel(for: video).map { " · " + $0 } ?? ""
        return title + " · " + formatLabel(video) + rate
    }

    private func updateSelectionDescription(_ choice: SabrSelection) {
        let text = choice.description(measuredFPS: sourceRates[choice.video.itag]) +
            (usesSoftwareVP9 ? " · libvpx" : "")
        if selectionDescription != text { selectionDescription = text }
    }
    private var playbackPositionMs: Int64 = 0
    private var isInitialized = false
    private var hasQueuedFirstAudio = false
    private var hasQueuedFirstVideo = false
    private var bufferingClockPaused = false
    private var bufferingNeedsAudio = false
    private var bufferingNeedsVideo = false
    private var queuedAudioEndMs: Int64 = 0
    private var queuedVideoEndMs: Int64 = 0
    // No @Published updates or extra polling on either feed path.
    private var lateAudioBatches = 0
    private var lateVideoFrames = 0
    var collectRendererHUDDiagnostics = false {
        didSet {
            if oldValue != collectRendererHUDDiagnostics {
                lateAudioBatches = 0
                lateVideoFrames = 0
            }
        }
    }

    func rendererHUDSnapshot(playbackSeconds: Double) -> SabrRendererHUDSnapshot {
        SabrRendererHUDSnapshot(
            clockSeconds: isInitialized ? playbackSeconds : nil,
            audioEndMs: hasQueuedFirstAudio ? queuedAudioEndMs : nil,
            videoEndMs: hasQueuedFirstVideo ? queuedVideoEndMs : nil,
            lateAudioBatches: lateAudioBatches,
            lateVideoFrames: lateVideoFrames
        )
    }

    #if DEBUG
    // One-shot evidence for the first *submitted* sample beyond each
    // server-session boundary; do not confuse cached windows with renderers.
    private var spliceAwaitingAudioAfterMs: Int64?
    private var spliceAwaitingVideoAfterMs: Int64?
    private var startupMetrics = SabrStartupMetrics()
    private var startupStartedUptime: TimeInterval = 0
    private var startupMode = "start"
    private var startupDisplayProbeTask: Task<Void, Never>?
    private var codecDisplayProbeTask: Task<Void, Never>?
    private var rendererProbeTask: Task<Void, Never>?
    private var audioDiagnostics = SabrAudioFeedDiagnostics()
    private var audioFlushObserver: SabrAudioFlushObserver?
    private var videoSamplesDelivered = 0
    private var lateVideoFramesInInterval = 0
    private var maxVideoReadyWaitMs = 0
    private var videoReadyWaits = 0
    #endif
    private var playbackService: SabrService?
    private var segmentCache: SabrFragmentCache?
    private var windowProducerTask: Task<Void, Never>?
    private var activeMailbox: SabrWindowMailbox?
    private var earlyRecoveryTask: Task<Void, Never>?
    private var earlyRecoveryPrepared: SabrPrewarmedRecoverySession?
    private var earlyRecoveryService: SabrService?
    // Keep old sessions alive until their FIFO mailbox windows are consumed.
    private var retiredSabrSessions: [String] = []
    private let progressWriter = TVPlaybackProgressWriter()
    // Main-actor handoff guarantees the stop checkpoint reaches the actor
    // before a fast seek/quality restart changes the history permission.
    private var lastProgressSubmission: Task<Void, Never>?
    private let presenceOwner = UUID()
    private var presenceReported = false
    private var currentAPI: TypeTypeAPI?
    private var currentVideo: VideoItem?
    private var currentBootstrap: SabrBootstrap?
    private var hasRecordedHistory = false
    private var historyEnabled = false
    private var prefersPause = false
    private var requestedVideoItag: Int?
    private var failedManualFormat: String?
    private var requestedAudioItag: Int?
    private var requestedAudioTrackId: String?
    private var sponsorLookupTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var subtitleInventoryTask: Task<Void, Never>?
    private var audioSwitchTask: Task<Void, Never>?
    private var pendingAudioSwitch: UUID?
    private var pendingAudioChoice: (itag: Int, trackID: String?)?
    private var subtitlePreferenceChanged = false
    private var pendingSystemCaptions = false
    private var lastSystemCaptionURL: String?

    init() {
        videoLayer.videoGravity = .resizeAspect
        // Explicitly select the tvOS media playback audio route.
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        // Use the display layer's own renderer in the shared synchronizer
        // so both compressed-media tracks follow the same A/V clock.
        synchronizer.addRenderer(videoLayer.sampleBufferRenderer)
        synchronizer.addRenderer(audioRenderer)
        // A/V startup is gated by the actual first samples below.
        // Avoid a second implicit rate gate on tvOS after a seek.
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        #if DEBUG
        if SabrConsoleDiagnostics.verbose {
            audioFlushObserver = SabrAudioFlushObserver(renderer: audioRenderer)
        }
        #endif
    }

    #if DEBUG
    /// Records time from the start/seek action to media readiness; these are
    /// not timestamps of audible sound or the first actually displayed frame.
    private func noteStartup(_ stage: SabrStartupMetrics.Stage) {
        let elapsed = max(0, Int(
            (ProcessInfo.processInfo.systemUptime - startupStartedUptime) * 1_000
        ))
        startupMetrics.record(stage, elapsedMs: elapsed)
    }

    private func logStartup(_ status: String) {
        func elapsed(_ stage: SabrStartupMetrics.Stage) -> Int {
            startupMetrics.elapsedMs(for: stage) ?? -1
        }
        NSLog("TypeType SABR STARTUP mode=%@ status=%@ bootstrapMs=%d sessionMs=%d audioQueuedMs=%d videoQueuedMs=%d clockMs=%d displayReadyMs=%d",
              startupMode, status, elapsed(.bootstrap), elapsed(.session),
              elapsed(.audioQueued), elapsed(.videoQueued),
              elapsed(.clockStarted), elapsed(.displayReady))
    }

    /// Bounded observations for the two experimental codecs. Inspect the
    /// renderer's pixel buffer, not the audio clock or queued sample count.
    private func startCodecDisplayProbe() {
        codecDisplayProbeTask?.cancel()
        codecDisplayProbeTask = nil
        guard let video = selection?.video,
              SabrCodecDiagnostics.targets(video.codec) else { return }
        let epoch = playbackEpoch
        let itag = video.itag
        let codec = video.codec
        let started = ProcessInfo.processInfo.systemUptime
        codecDisplayProbeTask = Task { [weak self] in
            // Cumulative observations at about 1, 3 and 7 seconds.
            // No per-frame work, and no retained pixel buffer.
            for delay in [1, 2, 4] {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                guard let self, !Task.isCancelled,
                      self.playbackEpoch == epoch,
                      self.selection?.video.itag == itag,
                      self.isInitialized else { return }
                let renderer = self.videoLayer.sampleBufferRenderer
                let pixels = renderer.displayedPixelBuffer().map {
                    "\(CVPixelBufferGetWidth($0))x\(CVPixelBufferGetHeight($0))"
                } ?? "none"
                let renderError = renderer.error.map {
                    SabrCodecDiagnostics.originalError($0)
                } ?? "none"
                NSLog("TypeType CODEC DISPLAY codec=%@ itag=%d elapsedMs=%ld displayReady=%d pixelBuffer=%@ rendererStatus=%ld rate=%.2f error=%@",
                      codec, itag,
                      Int((ProcessInfo.processInfo.systemUptime - started) * 1_000),
                      self.videoLayer.isReadyForDisplay ? 1 : 0, pixels,
                      renderer.status.rawValue, Double(self.synchronizer.rate),
                      renderError)
            }
        }
    }

    private func startStartupDisplayProbe() {
        guard SabrConsoleDiagnostics.verbose else {
            return
        }
        startupDisplayProbeTask?.cancel()
        let epoch = playbackEpoch
        startupDisplayProbeTask = Task { [weak self] in
            // Readiness is a proxy, not a first-frame-presented callback.
            // The 50 ms polling is Debug-only and ends after ten seconds.
            for _ in 0..<200 {
                guard let self, !Task.isCancelled, self.playbackEpoch == epoch else { return }
                if self.videoLayer.isReadyForDisplay {
                    self.noteStartup(.displayReady)
                    self.logStartup("display-ready")
                    return
                }
                do { try await Task.sleep(nanoseconds: 50_000_000) }
                catch { return }
            }
            guard let self, !Task.isCancelled, self.playbackEpoch == epoch else { return }
            self.logStartup("display-timeout")
        }
    }
    #endif

    /// Each message has its own expiry. New messages appear at the top and
    /// push older ones downward; deleting one never affects its neighbors.
    func postPlayerNotice(_ text: String) {
        let id = playerNotices.push(text)
        let duration = TVPlayerNoticePolicy.configuredSeconds
        Task { [weak self] in
            do { try await Task.sleep(for: .seconds(duration)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.playerNotices.dismiss(id)
        }
    }

    private func formatLabel(_ video: SabrBootstrap.Video) -> String {
        let codec = SabrVideoCodecFamily(codec: video.codec)?.title ?? video.codec
        return "\(codec) \(video.height ?? 0)p"
    }

    /// nil means resume from the account's recorded position; explicit values
    /// (including zero) are used for seeking and quality/audio changes.
    func start(api: TypeTypeAPI, video: VideoItem, positionMs: Int64? = nil,
               initialBootstrap: SabrBootstrap? = nil) {
        prepareStart(api: api, video: video, positionMs: positionMs, reusing: nil,
                     initialBootstrap: initialBootstrap)
    }

    private func prepareStart(api: TypeTypeAPI, video: VideoItem,
                              positionMs: Int64?, reusing: SabrSeekReuse?,
                              initialBootstrap: SabrBootstrap? = nil) {
        let countsKey = api.accountIdentityScope + "|" + video.url
        let sameVideo = reactionCountsKey == countsKey
        if !sameVideo { sourceRates.removeAll() }
        if reactionCountsKey != countsKey {
            pendingSystemCaptions = false
            lastSystemCaptionURL = nil
            reactionCounts = TVVideoReactionCounts()
            reactionCountsKey = countsKey
        }
        let retainedLimit = sameVideo && positionMs != nil ? automaticHeightLimit : nil
        stop(preservingSessionId: reusing?.sessionId, preservingChapters: sameVideo)
        automaticHeightLimit = retainedLimit
        liveWindow = nil
        durationMs = 0
        #if DEBUG
        startupStartedUptime = ProcessInfo.processInfo.systemUptime
        startupMetrics = SabrStartupMetrics()
        startupMode = reusing != nil ? "seek-reuse" :
            (positionMs == nil ? "start-or-resume" :
             positionMs == 0 ? "restart-at-zero" : "seek-new-session")
        #endif
        currentAPI = api.boundToCurrentAccount()
        if !sameVideo { resolvedPlaybackMetadata = nil }
        currentVideo = resolvedPlaybackMetadata?.video ?? video
        historyEnabled = false
        prefersPause = false
        playbackPositionMs = positionMs ?? 0
        // After a seek, do not leave the sample renderer clock parked at
        // the previous playback position while decoder preroll is queued.
        synchronizer.setRate(
            0, time: CMTime(value: playbackPositionMs, timescale: 1_000)
        )
        failure = nil
        blockedVideoProblem = nil
        canStartOverAfterFailure = false
        playbackUnavailable = false
        playbackFinished = false
        state = TVL10n.value("player.connecting")
        let settings = SabrBufferSettings.preferences(live: TVLiveStreamDisplayPolicy.isOngoing(video))
        segmentCache = SabrFragmentCache(maxMiB: settings.cacheMiB,
                                         backBufferMs: settings.backMilliseconds)
        let epoch = playbackEpoch
        running = Task {
            await run(api: api, video: video, explicitPositionMs: positionMs,
                      buffer: settings, epoch: epoch, reusing: reusing,
                      initialBootstrap: initialBootstrap)
        }
        if let scoped = currentAPI {
            TVRemoteReceiver.shared.attachPlayback(owner: presenceOwner, api: scoped,
                command: { [weak self] in self?.receiveTypeTypeTransport($0) },
                snapshot: { [weak self] in self?.remotePlaybackSnapshot() })
        }
    }

    func stop(preservingSessionId: String? = nil, preservingChapters: Bool = false) {
        playbackEpoch &+= 1
        cancelAudioSwitch()
        abandonEarlyRecovery()
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        pendingSeekTargetMs = nil
        if isInitialized { recordProgress(force: true) }
        TVRemoteReceiver.shared.detachPlayback(owner: presenceOwner)
        TVPlaybackPresenceReporter.shared.stop(owner: presenceOwner)
        presenceReported = false
        currentAPI = nil
        currentVideo = nil
        currentBootstrap = nil
        usesSoftwareVP9 = false
        softwareVP9Surfaces = nil
        automaticHeightLimit = nil
        performanceFallbackFrom = nil
        selection = nil
        selectionDescription = ""
        qualityFallbackNotice = nil
        failedManualFormat = nil
        hasRecordedHistory = false
        running?.cancel()
        running = nil
        subtitleTask?.cancel()
        subtitleTask = nil
        subtitleInventoryTask?.cancel()
        subtitleInventoryTask = nil
        availableSubtitles = []
        seekStoryboards = []
        if !preservingChapters, !chapters.isEmpty { chapters = [] }
        sponsorLookupTask?.cancel()
        sponsorLookupTask = nil
        subtitleCues = []
        sponsorSegments = []
        endScreenElements = []
        sponsorSettings = nil
        sponsorStreamCategory = nil
        audioRenderer.isMuted = false
        let previousService = playbackService
        playbackService = nil
        releaseRetiredSabrSessions(using: previousService)
        let previousSession = sessionId
        if let previousService, !previousSession.isEmpty,
           previousSession != preservingSessionId {
            Task { try? await previousService.release(sessionId: previousSession) }
        }
        windowProducerTask?.cancel()
        windowProducerTask = nil
        if let activeMailbox { Task { await activeMailbox.finish(error: CancellationError()) } }
        activeMailbox = nil
        let previousCache = segmentCache
        segmentCache = nil
        if let previousCache { Task { await previousCache.clear() } }
        cachedThroughMs = 0
        cachedAudioThroughMs = 0
        retainedVideoThroughMs = 0
        diskCacheBytes = 0
        updateBufferedTimeline([])
        #if DEBUG
        rendererProbeTask?.cancel()
        rendererProbeTask = nil
        startupDisplayProbeTask?.cancel()
        startupDisplayProbeTask = nil
        codecDisplayProbeTask?.cancel()
        codecDisplayProbeTask = nil
        #endif
        synchronizer.setRate(0, time: synchronizer.currentTime())
        videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        #if DEBUG
        logAudioFlush(reason: "stop-or-restart")
        #endif
        audioRenderer.flush()
        isInitialized = false
        hasQueuedFirstAudio = false
        hasQueuedFirstVideo = false
        resetBufferClock()
        isPlaying = false
        sessionId = ""
    }

    func caption(at timeMs: Int64) -> String? {
        SabrCaptionCue.showing(subtitleCues, at: timeMs)
    }

    func selectSubtitle(_ track: SabrBootstrap.Subtitle?, origin: URL,
                        restore: Bool = false) {
        // Preserve an explicit Off preference even if auto subtitles have
        // not been discovered yet. Do not cancel or clear a working caption
        // track just because its checked row was selected again.
        subtitlePreferenceChanged = true
        pendingSystemCaptions = false
        if let track { lastSystemCaptionURL = track.url }
        guard SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: selectedSubtitleURL, requested: track?.url,
            failed: subtitleError != nil, restore: restore
        ) else { return }
        subtitleTask?.cancel()
        subtitleCues = []
        subtitleError = nil
        selectedSubtitleURL = track?.url
        guard let track else { return }
        let account = currentAPI
        subtitleTask = Task { [weak self] in
            do {
                let loaded = try await SabrCaptionLoader.load(
                    track, origin: origin,
                    authorizationToken: account?.isCurrentAccount == true
                        ? account?.authorizationToken : nil
                )
                guard !Task.isCancelled, account?.isCurrentAccount != false,
                      self?.selectedSubtitleURL == track.url else { return }
                #if DEBUG
                NSLog("TypeType SABR CAPTIONS loaded cues=%d auto=%d",
                      loaded.count, track.isAutoGenerated == true ? 1 : 0)
                #endif
                self?.subtitleCues = loaded
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self?.selectedSubtitleURL == track.url else { return }
                #if DEBUG
                NSLog("TypeType SABR CAPTIONS failed kind=%@",
                      SabrRecoverySplicePolicy.errorKind(error))
                #endif
                self?.subtitleError = error.localizedDescription
            }
        }
    }

    /// Follow explicit changes to tvOS Closed Captions + SDH without
    /// persisting them to the TypeType account or restarting the stream.
    func systemCaptionsChanged(enabled: Bool) {
        guard let api = currentAPI, api.isCurrentAccount, currentVideo != nil else { return }
        if !enabled {
            selectSubtitle(nil, origin: api.origin)
            return
        }
        guard selectedSubtitleURL == nil else { return }
        guard !availableSubtitles.isEmpty else {
            pendingSystemCaptions = true
            return
        }
        let language = sponsorSettings?.defaultSubtitleLanguage?.isEmpty == false
            ? (sponsorSettings?.defaultSubtitleLanguage ?? TVLanguages.activeLanguage)
            : TVLanguages.activeLanguage
        let track = availableSubtitles.first { $0.url == lastSystemCaptionURL }
            ?? SabrPlaybackPreferences.preferredSubtitle(availableSubtitles, language: language)
            ?? availableSubtitles.first
        if let track { selectSubtitle(track, origin: api.origin) }
    }

    private func applySubtitleInventory(_ tracks: [SabrBootstrap.Subtitle],
                                        videoID: String, origin: URL,
                                        settings: TVServerSettings?) {
        availableSubtitles = SabrCaptionTrackRouting.serverTracks(
            tracks, videoID: videoID, origin: origin
        )
        #if DEBUG
        NSLog("TypeType SABR CAPTIONS inventory count=%d automatic=%d",
              availableSubtitles.count,
              availableSubtitles.filter { $0.isAutoGenerated == true }.count)
        #endif
        if pendingSystemCaptions && selectedSubtitleURL == nil {
            if !availableSubtitles.isEmpty { systemCaptionsChanged(enabled: true) }
            return
        }
        if let current = selectedSubtitleURL {
            if let match = availableSubtitles.first(where: { $0.url == current }) {
                // After a real playback restart, stop() has cleared the
                // cues. This is restoration, not a second user selection.
                if subtitleCues.isEmpty {
                    selectSubtitle(match, origin: origin, restore: true)
                }
            } else if !availableSubtitles.isEmpty {
                selectSubtitle(nil, origin: origin)
            }
        } else if !subtitlePreferenceChanged, settings?.subtitlesEnabled == true {
            let language = settings?.defaultSubtitleLanguage?.isEmpty == false
                ? (settings?.defaultSubtitleLanguage ?? TVLanguages.activeLanguage)
                : TVLanguages.activeLanguage
            if let match = SabrPlaybackPreferences.preferredSubtitle(
                availableSubtitles, language: language
            ) {
                selectSubtitle(match, origin: origin)
            }
        }
    }

    func selectQuality(api: TypeTypeAPI, video: VideoItem, itag: Int?) {
        // nil means the checked automatic mode, not a new quality request.
        // Return before changing preferences, media generation or caches.
        guard !SabrPlayerOptionSelection.qualityMatches(
            current: fixedVideoItag, requested: itag
        ) else { return }
        automaticHeightLimit = nil
        requestedVideoItag = itag
        let wasPaused = prefersPause
        let position = max(0, Int64(playbackSeconds() * 1_000))
        start(api: api, video: video, positionMs: position,
              initialBootstrap: reusableBootstrap(api: api, video: video))
        prefersPause = wasPaused
        fixedVideoItag = itag
    }

    private func cancelAudioSwitch() {
        audioSwitchTask?.cancel()
        audioSwitchTask = nil
        pendingAudioSwitch = nil
        pendingAudioChoice = nil
    }

    func selectAudio(api: TypeTypeAPI, video: VideoItem,
                     itag: Int, trackId: String?) {
        // An identical checked track or one already being prepared must
        // not cancel an in-flight handover or start another SABR session.
        guard !SabrPlayerOptionSelection.audioMatches(
            currentItag: currentAudioItag, currentTrackID: currentAudioTrackId,
            requestedItag: itag, requestedTrackID: trackId
        ) else { return }
        if let pendingAudioChoice,
           SabrPlayerOptionSelection.audioMatches(
            currentItag: pendingAudioChoice.itag, currentTrackID: pendingAudioChoice.trackID,
            requestedItag: itag, requestedTrackID: trackId
           ) { return }
        if !isInitialized, running != nil, failure == nil,
           SabrPlayerOptionSelection.audioMatches(
            currentItag: requestedAudioItag, currentTrackID: requestedAudioTrackId,
            requestedItag: itag, requestedTrackID: trackId
           ) { return }
        cancelAudioSwitch()
        guard !isLivePlayback, isInitialized,
              let old = selection, let service = playbackService, let cache = segmentCache,
              let account = currentAPI, account.isCurrentAccount,
              account.accountIdentityScope == api.accountIdentityScope,
              currentVideo?.url == video.url, !sessionId.isEmpty,
              let id = VideoAddress.youtubeID(video.url),
              let audio = availableAudios.first(where: {
                  $0.itag == itag && $0.audioTrackId == trackId
              }) else {
            requestedAudioItag = itag
            requestedAudioTrackId = trackId
            let wasPaused = prefersPause
            let position = max(0, Int64(playbackSeconds() * 1_000))
            start(api: api, video: video, positionMs: position,
                  initialBootstrap: reusableBootstrap(api: api, video: video))
            prefersPause = wasPaused
            return
        }
        let epoch = playbackEpoch
        let requestID = UUID()
        pendingAudioSwitch = requestID
        pendingAudioChoice = (itag, trackId)
        let oldSession = sessionId, oldGeneration = generation
        let choice = SabrSelection(video: old.video, audio: audio)
        let buffer = SabrBufferSettings.preferences()
        let start = SabrSeekPreroll.requestStart(
            targetMs: max(0, Int64(playbackSeconds() * 1_000)), explicit: true)
        #if DEBUG
        NSLog("TypeType SABR AUDIO-SWITCH preparing oldItag=%d newItag=%d",
              old.audio.itag, audio.itag)
        #endif
        audioSwitchTask = Task { [weak self] in
            var staged: SabrSessionReply?
            var committed = false
            defer {
                if !committed, let staged, staged.sessionId != oldSession {
                    Task.detached(priority: .utility) {
                        await cache.discardStaging(sessionId: staged.sessionId)
                        try? await service.release(sessionId: staged.sessionId)
                    }
                }
                if let self, self.pendingAudioSwitch == requestID {
                    self.pendingAudioSwitch = nil
                    self.pendingAudioChoice = nil
                    self.audioSwitchTask = nil
                }
            }
            guard let self else { return }
            do {
                // Starting a separate Go session leaves the old one alive.
                let reply = try await service.start(
                    videoId: id, selection: choice, positionMs: start)
                staged = reply
                guard !reply.sessionId.isEmpty, reply.sessionId != oldSession,
                      !Task.isCancelled, self.playbackEpoch == epoch,
                      self.pendingAudioSwitch == requestID, account.isCurrentAccount
                else { return }
                await cache.beginStaging(sessionId: reply.sessionId)
                var coverage = SabrPlaybackCoverage(audioItag: audio.itag,
                    videoItag: old.video.itag, positionMs: start, stage: "audio-switch")
                let began = ProcessInfo.processInfo.systemUptime
                var candidate: SabrVideoReuseSource?
                var source: SabrVideoReuseSource?
                var reuseRejected = false
                var preparedInit: (audio: String, video: String)?
                // Leave the current playback untouched while the new
                // language buffers. Bound preparation and keep old on error.
                for _ in 0..<8 {
                    try Task.checkCancellation()
                    guard self.playbackEpoch == epoch, self.pendingAudioSwitch == requestID,
                          account.isCurrentAccount, self.sessionId == oldSession,
                          self.generation == oldGeneration else { return }
                    guard ProcessInfo.processInfo.systemUptime - began < 30 else {
                        throw SabrFailure.stalled("audio switch preparation timed out")
                    }
                    let requested = try await service.window(
                        sessionId: reply.sessionId, selection: choice,
                        generation: reply.generation, positionMs: coverage.safeEndMs,
                        buffer: buffer, requestedBufferGoalMs: 20_000)
                    guard let a = requested.audio, let v = requested.video else {
                        throw SabrFailure.invalidResponse("audio switch window missing tracks")
                    }
                    if preparedInit?.audio != a.initUrl || preparedInit?.video != v.initUrl {
                        _ = try await service.initializationData(audioURL: a.initUrl, videoURL: v.initUrl,
                            sessionId: reply.sessionId, selection: choice,
                            generation: reply.generation, cache: cache)
                        preparedInit = (a.initUrl, v.initUrl)
                        let possible = SabrVideoReuseSource(sourceSession: oldSession,
                            sourceGeneration: oldGeneration, targetSession: reply.sessionId,
                            targetGeneration: reply.generation, itag: old.video.itag)
                        candidate = await cache.verifiedVideoReuse(possible)
                        source = nil
                    }
                    let refs = a.segments.map {
                        SabrMediaReference(url: $0.url, itag: audio.itag,
                            startMs: $0.startMs, durationMs: $0.durationMs)
                    } + v.segments.map {
                        SabrMediaReference(url: $0.url, itag: old.video.itag,
                            startMs: $0.startMs, durationMs: $0.durationMs)
                    }
                    if source == nil, !reuseRejected, let candidate {
                        for part in refs where part.itag == old.video.itag {
                            guard await cache.hasVideoProbe(part, source: candidate) else { continue }
                            // The probe is a real GET, not a local cache alias.
                            let fresh = try await service.fragmentData(part.url,
                                sessionId: reply.sessionId, itag: part.itag,
                                generation: reply.generation)
                            let identical = await cache.videoProbeMatches(part,
                                source: candidate, fresh: fresh)
                            _ = try await cache.data(for: part.url) { fresh }
                            if identical { source = candidate } else { reuseRejected = true }
                            #if DEBUG
                            NSLog("TypeType SABR AUDIO-SWITCH video-probe identical=%d",
                                  identical ? 1 : 0)
                            #endif
                            break
                        }
                    }
                    try await cache.preloadFully(refs, service: service, sessionId: reply.sessionId,
                        generation: reply.generation, stagingVideoReuse: source)
                    let window = SabrWindow(sessionId: reply.sessionId, generation: reply.generation,
                        ready: requested.ready, retryAfterMs: requested.retryAfterMs,
                        status: requested.status, durationMs: requested.durationMs,
                        endOfStream: requested.endOfStream, startTimeMs: requested.startTimeMs,
                        audio: a, video: v, terminalError: requested.terminalError,
                        recoveryAction: requested.recoveryAction, retryVideoItags: requested.retryVideoItags,
                        live: requested.live)
                    await cache.recordReplayWindow(window)
                    for part in SabrSequenceOrder.ordered(a.segments) { try coverage.acceptAudio(part) }
                    for part in SabrSequenceOrder.ordered(v.segments) { try coverage.acceptVideo(part) }
                    let target = max(0, Int64(self.playbackSeconds() * 1_000))
                    guard let replay = await cache.replay(sessionId: reply.sessionId,
                        generation: reply.generation, audioItag: audio.itag,
                        videoItag: old.video.itag, targetMs: target),
                        replay.throughMs >= target + 2_000 else { continue }
                    guard !Task.isCancelled, self.playbackEpoch == epoch,
                          self.pendingAudioSwitch == requestID,
                          account.isCurrentAccount, self.sessionId == oldSession,
                          self.generation == oldGeneration else { return }
                    self.audioSwitchTask = nil
                    self.pendingAudioSwitch = nil
                    self.pendingAudioChoice = nil
                    self.requestedAudioItag = itag
                    self.requestedAudioTrackId = trackId
                    committed = true
                    #if DEBUG
                    NSLog("TypeType SABR AUDIO-SWITCH ready targetMs=%lld cachedThroughMs=%lld videoReuse=%d",
                          target, replay.throughMs, source == nil ? 0 : 1)
                    #endif
                    self.prepareFastSeek(api: api, video: video, targetMs: target,
                        reusing: SabrSeekReuse(service: service, sessionId: reply.sessionId,
                            selection: choice),
                        audioHandover: SabrAudioHandover(previousSession: oldSession,
                            generation: reply.generation, videoReuse: source))
                    return
                }
                throw SabrFailure.stalled("audio switch preparation did not cover current playhead")
            } catch {
                guard !Task.isCancelled, self.playbackEpoch == epoch,
                      self.pendingAudioSwitch == requestID else { return }
                #if DEBUG
                NSLog("TypeType SABR AUDIO-SWITCH kept-old-track kind=%@",
                      SabrRecoverySplicePolicy.errorKind(error))
                #endif
                self.postPlayerNotice(TVL10n.value("player.optionsAudio") + ": " +
                    error.localizedDescription)
            }
        }
    }

    /// Reuse confirmed VOD formats for a track switch or cold user seek.
    /// A fresh Play/Retry, account change, and live broadcast use fresh data.
    private func reusableBootstrap(api: TypeTypeAPI, video: VideoItem) -> SabrBootstrap? {
        guard let currentAPI, currentAPI.isCurrentAccount,
              currentAPI.accountIdentityScope == api.accountIdentityScope,
              currentVideo?.url == video.url,
              !TVLiveStreamDisplayPolicy.isOngoing(video) else { return nil }
        return currentBootstrap
    }

    func seek(api: TypeTypeAPI, video: VideoItem, offsetMs: Int64) {
        let seconds = CMTimeGetSeconds(synchronizer.currentTime())
        let liveAnchor = isInitialized && seconds.isFinite && seconds >= 0 &&
            seconds < Double(Int64.max) / 1_000
            ? Int64(seconds * 1_000) : playbackPositionMs
        let anchor = pendingSeekTargetMs ?? liveAnchor
        let target: Int64
        if isLivePlayback {
            guard let window = liveWindow, window.valid else { return }
            target = window.clamped(SabrSeekTargetPolicy.target(
                anchorMs: anchor, offsetMs: offsetMs, durationMs: window.seekableEndMs))
        } else {
            target = SabrSeekTargetPolicy.target(
                anchorMs: anchor, offsetMs: offsetMs, durationMs: durationMs)
        }
        // A further press at a clamped boundary must not postpone the
        // existing seek or create another server generation.
        guard target != anchor else { return }
        pendingSeekTargetMs = target
        pendingSeekTask?.cancel()
        // Coalesce fast consecutive remote presses before calling the stateful
        // SABR /seek endpoint. This avoids overlapping generation changes.
        pendingSeekTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 120_000_000) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pendingSeekTask = nil
            self.pendingSeekTargetMs = nil
            self.performSeek(api: api, video: video, anchor: anchor, target: target)
        }
    }

    var canSystemSeek: Bool {
        isInitialized && !isLivePlayback && durationMs > 0 &&
            failure == nil && !playbackFinished &&
            currentAPI?.isCurrentAccount == true
    }

    func systemSeek(offsetMs: Int64) {
        guard canSystemSeek, let api = currentAPI, let video = currentVideo else { return }
        seek(api: api, video: video, offsetMs: offsetMs)
    }

    func systemSeek(toMs: Int64) {
        guard canSystemSeek else { return }
        receiveTypeTypeTransport(.seek(toMs))
    }

    private func receiveTypeTypeTransport(_ action: TVRemoteTransportAction) {
        guard let api = currentAPI, api.isCurrentAccount, let video = currentVideo,
              failure == nil, !playbackFinished else { return }
        switch action {
        case .play, .pause:
            _ = setPaused(action == .pause)
            TVSabrNowPlayingCenter.shared.refresh(for: self)
        case .seek, .skip:
            // Use the same fast VOD seek and existing coalescing for
            // absolute slider moves and consecutive relative skips.
            guard !isLivePlayback, durationMs > 0 else { return }
            let seconds = playbackSeconds()
            let position = seconds.isFinite && seconds >= 0 &&
                seconds < Double(Int64.max) / 1_000 ? Int64(seconds * 1_000) : playbackPositionMs
            guard let target = action.seekTarget(positionMs: position,
                pendingMs: pendingSeekTargetMs, durationMs: durationMs),
                pendingSeekTargetMs != target else { return }
            pendingSeekTask?.cancel()
            pendingSeekTargetMs = target
            let epoch = playbackEpoch
            pendingSeekTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 120_000_000) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                self.pendingSeekTask = nil
                self.pendingSeekTargetMs = nil
                guard self.playbackEpoch == epoch, api.isCurrentAccount else { return }
                self.seek(api: api, video: video, toMs: target)
                self.refreshRemotePlayback()
            }
        }
    }

    private func remotePlaybackSnapshot() -> TVRemotePlaybackSnapshot? {
        guard let api = currentAPI, api.isCurrentAccount, let video = currentVideo,
              failure == nil, !playbackFinished else { return nil }
        let seconds = playbackSeconds()
        let position = seconds.isFinite && seconds >= 0 &&
            seconds < Double(Int64.max) / 1_000 ? Int64(seconds * 1_000) : playbackPositionMs
        return TVRemotePlaybackSnapshot(video: video,
            positionMs: position, durationMs: durationMs, playing: isPlaying)
    }

    /// Metadata is delivered once with bootstrap, then supplemented by
    /// the pre-existing subtitle/chapter/reaction metadata request.
    private func updatePlaybackMetadata(_ metadata: TVPlaybackMetadata) {
        guard let video = currentVideo, video.url == metadata.video.url else { return }
        guard metadata != resolvedPlaybackMetadata,
              metadata.video != video || metadata.avatarURL != nil ||
              resolvedPlaybackMetadata != nil else { return }
        currentVideo = metadata.video
        resolvedPlaybackMetadata = metadata
        TVSabrNowPlayingCenter.shared.refresh(for: self)
        refreshRemotePlayback()
    }

    func refreshRemotePlayback() {
        TVRemoteReceiver.shared.refreshPlayback(owner: presenceOwner)
    }

    /// Absolute VOD seek from a confirmed timeline selection.
    func seek(api: TypeTypeAPI, video: VideoItem, toMs: Int64) {
        guard !isLivePlayback, durationMs > 0 else { return }
        let seconds = playbackSeconds()
        let anchor = seconds.isFinite && seconds >= 0 &&
            seconds < Double(Int64.max) / 1_000
            ? Int64(seconds * 1_000) : playbackPositionMs
        let target = SabrSeekTargetPolicy.target(anchorMs: 0,
            offsetMs: toMs, durationMs: durationMs)
        pendingSeekTask?.cancel()
        pendingSeekTask = nil
        pendingSeekTargetMs = nil
        guard target != anchor else { return }
        performSeek(api: api, video: video, anchor: anchor, target: target)
    }

    private func performSeek(api: TypeTypeAPI, video: VideoItem,
                             anchor: Int64, target: Int64) {
        let wasPaused = prefersPause
        let reuse: SabrSeekReuse?
        if !isLivePlayback, currentAPI?.isCurrentAccount == true,
           currentAPI?.accountIdentityScope == api.accountIdentityScope,
           currentVideo?.url == video.url,
           !sessionId.isEmpty, let service = playbackService,
           let selection {
            reuse = SabrSeekReuse(
                service: service, sessionId: sessionId, selection: selection
            )
        } else {
            reuse = nil
        }
        #if DEBUG
        NSLog("TypeType SABR SEEK mode=%@ fromMs=%lld toMs=%lld",
              reuse == nil ? "cold" : "fast", anchor, target)
        #endif
        if let reuse {
            prepareFastSeek(api: api, video: video,
                            targetMs: target, reusing: reuse)
        } else {
            prepareStart(api: api, video: video,
                         positionMs: target, reusing: nil,
                         initialBootstrap: reusableBootstrap(api: api, video: video))
        }
        prefersPause = wasPaused
    }

    /// Fast seek on the SAME video/itag. Keep the existing display layer,
    /// audio renderer, synchronizer, channel metadata and codec selection.
    /// Reset old samples/generation, but do not re-bootstrap or reselect.
    private func prepareFastSeek(api: TypeTypeAPI, video: VideoItem,
                                 targetMs: Int64, reusing: SabrSeekReuse,
                                 audioHandover: SabrAudioHandover? = nil) {
        cancelAudioSwitch()
        playbackEpoch &+= 1
        abandonEarlyRecovery()
        releaseRetiredSabrSessions(using: playbackService)
        if isInitialized { recordProgress(force: true) }
        TVPlaybackPresenceReporter.shared.stop(owner: presenceOwner)
        presenceReported = false
        running?.cancel()
        running = nil
        windowProducerTask?.cancel()
        windowProducerTask = nil
        if let mailbox = activeMailbox {
            Task { await mailbox.finish(error: CancellationError()) }
        }
        activeMailbox = nil
        // Keep the existing generation's compressed cache until we know
        // whether this is a local seek or a new server generation.
        let buffer = SabrBufferSettings.preferences(live: TVLiveStreamDisplayPolicy.isOngoing(video))
        if segmentCache == nil {
            segmentCache = SabrFragmentCache(maxMiB: buffer.cacheMiB,
                                             backBufferMs: buffer.backMilliseconds)
        }
        playbackPositionMs = targetMs
        positionMs = targetMs
        failure = nil
        blockedVideoProblem = nil
        canStartOverAfterFailure = false
        playbackUnavailable = false
        playbackFinished = false
        // Hold the last frame as a still while the new generation arrives.
        // Old compressed samples are flushed; they must not play after seeking.
        synchronizer.setRate(0,
            time: CMTime(value: targetMs, timescale: 1_000))
        videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: false,
                                              completionHandler: nil)
        #if DEBUG
        logAudioFlush(reason: "fast-seek-or-handover")
        #endif
        audioRenderer.flush()
        isInitialized = false
        hasQueuedFirstAudio = false
        hasQueuedFirstVideo = false
        resetBufferClock()
        isPlaying = false
        state = TVL10n.value("player.connecting")
        currentAPI = api.boundToCurrentAccount()
        currentVideo = resolvedPlaybackMetadata?.video ?? video
        playbackService = reusing.service
        sessionId = reusing.sessionId
        selection = reusing.selection
        if let audioHandover {
            // The staged language/track has different cached provenance,
            // even when its audio itag matches the previously selected one.
            updateBufferedTimeline([])
            generation = audioHandover.generation
            currentAudioItag = reusing.selection.audio.itag
            currentAudioTrackId = reusing.selection.audio.audioTrackId
            updateSelectionDescription(reusing.selection)
        }
        #if DEBUG
        rendererProbeTask?.cancel()
        rendererProbeTask = nil
        startupDisplayProbeTask?.cancel()
        startupDisplayProbeTask = nil
        codecDisplayProbeTask?.cancel()
        codecDisplayProbeTask = nil
        startupMetrics = SabrStartupMetrics()
        startupStartedUptime = ProcessInfo.processInfo.systemUptime
        startupMode = audioHandover == nil ? "fast-seek" : "audio-handover"
        #endif
        let epoch = playbackEpoch
        let cache = segmentCache
        running = Task { [weak self] in
            if let audioHandover {
                await cache?.activateStaging(sessionId: reusing.sessionId,
                                             reuse: audioHandover.videoReuse)
                let old = audioHandover.previousSession
                Task.detached(priority: .utility) {
                    try? await reusing.service.release(sessionId: old)
                }
            }
            guard !Task.isCancelled, self?.playbackEpoch == epoch else { return }
            await self?.runFastSeek(api: api, video: video, targetMs: targetMs,
                                    buffer: buffer, epoch: epoch,
                                    reusing: reusing)
        }
    }

    private func runFastSeek(api: TypeTypeAPI, video: VideoItem,
                             targetMs: Int64, buffer: SabrBufferSettings,
                             epoch: UInt64, reusing: SabrSeekReuse) async {
        guard playbackEpoch == epoch, !Task.isCancelled else { return }
        guard let id = VideoAddress.youtubeID(video.url) else { return }
        let transportMs = SabrSeekPreroll.requestStart(
            targetMs: targetMs, explicit: targetMs > 0
        )
        do {
            if let cache = segmentCache,
               let replay = await cache.replay(
                   sessionId: reusing.sessionId, generation: generation,
                   audioItag: reusing.selection.audio.itag,
                   videoItag: reusing.selection.video.itag, targetMs: targetMs
               ) {
                guard playbackEpoch == epoch, !Task.isCancelled else { return }
                let snapshot = await cache.prefetchSnapshot(
                    audioItag: reusing.selection.audio.itag,
                    videoItag: reusing.selection.video.itag, positionMs: targetMs)
                guard playbackEpoch == epoch, !Task.isCancelled else { return }
                cachedThroughMs = replay.throughMs
                cachedAudioThroughMs = snapshot.audioThroughMs
                retainedVideoThroughMs = snapshot.retainedVideoThroughMs
                diskCacheBytes = snapshot.bytesInUse
                updateBufferedTimeline(snapshot.timelineRanges)
                #if DEBUG
                NSLog("TypeType SABR SEEK mode=local targetMs=%lld retainedThroughMs=%lld windows=%d",
                      targetMs, replay.throughMs, replay.windows.count)
                #endif
                try await consume(
                    service: reusing.service, videoId: id,
                    choice: reusing.selection, positionMs: replay.startMs,
                    presentationStartMs: targetMs, buffer: buffer, replay: replay
                )
                return
            }
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            // A same-format Go seek retains the server session's media
            // store even when its generation increases. Keep the disk bytes
            // until the successful reply establishes the new provenance.
            let previousGeneration = generation
            let reply = try await retryTransient {
                try await reusing.service.seek(
                    sessionId: reusing.sessionId, selection: reusing.selection,
                    positionMs: transportMs
                )
            }
            // A superseded seek may complete after a newer request. Never
            // release the same reused ID behind the newer generation's back.
            guard playbackEpoch == epoch, !Task.isCancelled else {
                if reply.sessionId != reusing.sessionId {
                    let abandoned = reply.sessionId
                    Task.detached(priority: .utility) {
                        try? await reusing.service.release(sessionId: abandoned)
                    }
                }
                return
            }
            guard !reply.sessionId.isEmpty else {
                throw SabrFailure.invalidResponse("fast seek sessionId")
            }
            if reply.sessionId != reusing.sessionId {
                let stale = reusing.sessionId
                Task.detached(priority: .utility) {
                    try? await reusing.service.release(sessionId: stale)
                }
            }
            if let cache = segmentCache, reply.sessionId == reusing.sessionId,
               reply.generation >= previousGeneration {
                await cache.rebindGeneration(sessionId: reply.sessionId,
                    from: previousGeneration, to: reply.generation)
                let snapshot = await cache.prefetchSnapshot(
                    audioItag: reusing.selection.audio.itag,
                    videoItag: reusing.selection.video.itag, positionMs: targetMs)
                guard playbackEpoch == epoch, !Task.isCancelled else { return }
                cachedThroughMs = snapshot.throughMs
                cachedAudioThroughMs = snapshot.audioThroughMs
                retainedVideoThroughMs = snapshot.retainedVideoThroughMs
                diskCacheBytes = snapshot.bytesInUse
                updateBufferedTimeline(snapshot.timelineRanges)
                #if DEBUG
                NSLog("TypeType SABR SEEK retained-generation bytes=%d throughMs=%lld",
                      snapshot.bytesInUse, snapshot.throughMs)
                #endif
            } else {
                let previousCache = segmentCache
                segmentCache = SabrFragmentCache(maxMiB: buffer.cacheMiB,
                                                 backBufferMs: buffer.backMilliseconds)
                cachedThroughMs = targetMs
                cachedAudioThroughMs = targetMs
                retainedVideoThroughMs = targetMs
                diskCacheBytes = 0
                updateBufferedTimeline([])
                if let previousCache { await previousCache.clear() }
                guard playbackEpoch == epoch, !Task.isCancelled else { return }
            }
            sessionId = reply.sessionId
            generation = reply.generation
            #if DEBUG
            noteStartup(.session)
            #endif
            try await consume(
                service: reusing.service, videoId: id,
                choice: reusing.selection, positionMs: transportMs,
                presentationStartMs: targetMs, buffer: buffer
            )
        } catch is CancellationError {
            return
        } catch {
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            #if DEBUG
            NSLog("TypeType SABR FAST-SEEK fallback targetMs=%lld", targetMs)
            #endif
            // Session expiry/attestation remains handled by the known cold
            // path. Preserve the ORIGINAL target; never fall back to preroll.
            let wasPaused = prefersPause
            prepareStart(api: api, video: video,
                         positionMs: targetMs, reusing: nil)
            prefersPause = wasPaused
        }
    }

    func setSponsorMuted(_ muted: Bool) {
        if audioRenderer.isMuted != muted {
            #if DEBUG
            if SabrConsoleDiagnostics.verbose {
                NSLog("TypeType SABR AUDIO-MUTE muted=%d clockMs=%.1f epoch=%llu",
                      muted ? 1 : 0, playbackSeconds() * 1_000, playbackEpoch)
            }
            #endif
            audioRenderer.isMuted = muted
        }
    }

    func playbackSeconds() -> Double {
        let seconds = CMTimeGetSeconds(synchronizer.currentTime())
        return isInitialized && seconds.isFinite ? max(0, seconds) : Double(playbackPositionMs) / 1_000
    }

    func totalTimeLabel() -> String {
        TTTheme.time(Int(clamping: max(0, durationMs / 1_000)))
    }

    func timeLabel() -> String {
        let seconds = CMTimeGetSeconds(synchronizer.currentTime())
        let current = isInitialized && seconds.isFinite
            ? Int64(max(0, seconds)) : max(0, playbackPositionMs / 1_000)
        return TTTheme.time(Int(clamping: current))
    }

    /// An external Play/Pause command is an *absolute intent*, not a
    /// blind toggle. In particular, buffering leaves isPlaying=false while
    /// the user's desired state can still be "play".
    @discardableResult
    func setPaused(_ paused: Bool) -> Bool {
        guard currentVideo != nil, failure == nil, !playbackFinished else { return false }
        if prefersPause == paused { return true }
        prefersPause = paused
        vp9Load = SabrVP9LoadMonitor()

        if bufferingClockPaused {
            // Keep the synchronizer paused until both media tracks are ready.
            state = TVL10n.value(paused ? "player.paused" : "player.buffering")
        } else if isInitialized {
            synchronizer.setRate(paused ? 0 : 1, time: synchronizer.currentTime())
            isPlaying = !paused
            state = TVL10n.value(paused ? "player.paused" : "player.playing")
        } else if paused {
            // Honor an AirPods pause sent during SABR startup. The initial
            // media clock uses prefersPause when both renderers are ready.
            state = TVL10n.value("player.paused")
        }
        if isInitialized { recordProgress(force: true) }
        return true
    }

    func togglePause() {
        // Preserve user intent even while startup/seek awaits first media.
        _ = setPaused(!prefersPause)
    }

    var userRequestedPause: Bool { prefersPause }

    private func resetBufferClock() {
        vp9Load = SabrVP9LoadMonitor()
        bufferingClockPaused = false
        bufferingNeedsAudio = false
        bufferingNeedsVideo = false
        queuedAudioEndMs = 0
        queuedVideoEndMs = 0
        lateAudioBatches = 0
        lateVideoFrames = 0
        #if DEBUG
        spliceAwaitingAudioAfterMs = nil
        spliceAwaitingVideoAfterMs = nil
        audioDiagnostics = SabrAudioFeedDiagnostics()
        videoSamplesDelivered = 0
        lateVideoFramesInInterval = 0
        maxVideoReadyWaitMs = 0
        videoReadyWaits = 0
        #endif
    }

    #if DEBUG
    private func logAudioFlush(reason: String) {
        guard SabrConsoleDiagnostics.verbose else { return }
        NSLog("TypeType SABR AUDIO-FLUSH reason=%@ clockMs=%.1f audioQueuedMs=%lld rate=%.2f epoch=%llu",
              reason, playbackSeconds() * 1_000, queuedAudioEndMs,
              Double(synchronizer.rate), playbackEpoch)
    }

    private func logPrefixPhase(_ phase: String) {
        guard SabrConsoleDiagnostics.verbose else { return }
        let clockMs = playbackSeconds() * 1_000
        NSLog("TypeType SABR PREFIX-BOUNDARY phase=%@ prefix=%d videoPrefix=%d clockMs=%.1f audioAheadMs=%.1f videoAheadMs=%.1f epoch=%llu",
              phase, audioDiagnostics.prefix, audioDiagnostics.videoPrefix, clockMs,
              Double(queuedAudioEndMs) - clockMs, Double(queuedVideoEndMs) - clockMs, playbackEpoch)
    }

    /// Print measured renderer queue headroom *during* playback. Previous
    /// logs identified missing segment numbers but could not detect 100-500ms
    /// frame starvation with perfectly continuous fMP4 timestamps.
    private func startRendererProbe() {
        guard SabrConsoleDiagnostics.verbose else { return }
        rendererProbeTask?.cancel()
        rendererProbeTask = Task { [weak self] in
            var lastSummary = ProcessInfo.processInfo.systemUptime
            var lastCritical = -Double.infinity
            var lastAudioCritical = -Double.infinity
            var lastPoll = lastSummary
            var minAudioAhead = Int64.max
            var minVideoAhead = Int64.max
            var maxPollDelayMs = 0.0
            while !Task.isCancelled {
                // A two-second snapshot can miss a 100-300ms glitch. Only
                // sample more frequently in Debug; report on actual
                // near-underflow and throttle repeated warnings.
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                let uptime = ProcessInfo.processInfo.systemUptime
                let pollDelay = max(0, (uptime - lastPoll) * 1_000 - 100)
                lastPoll = uptime
                guard self.isInitialized, !self.prefersPause,
                      self.synchronizer.rate > 0, !self.bufferingClockPaused else { continue }
                let seconds = self.playbackSeconds()
                guard seconds.isFinite, seconds >= 0,
                      seconds < Double(Int64.max) / 1_000 else { continue }
                let clockMs = Int64(seconds * 1_000)
                let audioAhead = self.queuedAudioEndMs - clockMs
                let videoAhead = self.queuedVideoEndMs - clockMs
                minAudioAhead = min(minAudioAhead, audioAhead)
                minVideoAhead = min(minVideoAhead, videoAhead)
                maxPollDelayMs = max(maxPollDelayMs, pollDelay)
                if audioAhead <= SabrRendererHeadroom.criticalMilliseconds,
                   uptime - lastAudioCritical >= 0.5 {
                    NSLog("TypeType SABR AUDIO-LOW-HEADROOM clockMs=%lld audioAheadMs=%lld videoAheadMs=%lld cacheAheadMs=%lld audioReady=%d prefix=%d videoPrefix=%d audioDone=%d videoDone=%d pollDelayMs=%.1f",
                          clockMs, audioAhead, videoAhead, self.cachedThroughMs - clockMs,
                          self.audioRenderer.isReadyForMoreMediaData ? 1 : 0,
                          self.audioDiagnostics.prefix, self.audioDiagnostics.videoPrefix,
                          self.audioDiagnostics.audioFinished ? 1 : 0,
                          self.audioDiagnostics.videoFinished ? 1 : 0, pollDelay)
                    lastAudioCritical = uptime
                }
                if SabrRendererHeadroom.shouldReport(
                    audioAheadMs: audioAhead, videoAheadMs: videoAhead,
                    running: self.synchronizer.rate > 0,
                    buffering: self.bufferingClockPaused
                ), uptime - lastCritical >= 1.5 {
                    let diskAheadMs = max(0, self.cachedThroughMs - clockMs)
                    NSLog("TypeType SABR RENDER-UNDERFLOW clockMs=%lld audioAheadMs=%lld videoAheadMs=%lld cacheAheadMs=%lld audioReady=%d videoReady=%d rate=%.2f",
                          clockMs, audioAhead, videoAhead, diskAheadMs,
                          self.audioRenderer.isReadyForMoreMediaData ? 1 : 0,
                          self.videoLayer.sampleBufferRenderer.isReadyForMoreMediaData ? 1 : 0,
                          Double(self.synchronizer.rate))
                    lastCritical = uptime
                }
                guard uptime - lastSummary >= 2 else { continue }
                lastSummary = uptime
                NSLog("TypeType SABR RENDER clockMs=%lld audioAheadMs=%lld videoAheadMs=%lld audioQueuedMs=%lld videoQueuedMs=%lld delivered=%d lateVideo=%d videoWaitMaxMs=%d videoWaitCount=%d buffering=%d rate=%.2f",
                      clockMs, audioAhead, videoAhead, self.queuedAudioEndMs,
                      self.queuedVideoEndMs, self.videoSamplesDelivered,
                      self.lateVideoFramesInInterval, self.maxVideoReadyWaitMs, self.videoReadyWaits,
                      self.bufferingClockPaused ? 1 : 0,
                      Double(self.synchronizer.rate))
                let audio = self.audioDiagnostics.takeInterval()
                NSLog("TypeType SABR AUDIO-SUMMARY clockMs=%lld prefix=%d videoPrefix=%d audioDone=%d videoDone=%d cacheAheadMs=%lld minAudioAheadMs=%lld minVideoAheadMs=%lld minSubmitLeadMs=%.1f clockValidBatches=%d batches=%d packets=%d waitMaxMs=%.1f lowLead=%d late=%d gaps=%d maxGapMs=%.3f overlaps=%d maxOverlapMs=%.3f readyFalse=%d pollDelayMaxMs=%.1f audioStatus=%d muted=%d",
                      clockMs, self.audioDiagnostics.prefix, self.audioDiagnostics.videoPrefix,
                      self.audioDiagnostics.audioFinished ? 1 : 0, self.audioDiagnostics.videoFinished ? 1 : 0,
                      self.cachedThroughMs - clockMs, minAudioAhead, minVideoAhead,
                      audio.minLeadMs ?? -1, audio.clockValidBatches, audio.batches, audio.packets, audio.maxWaitMs,
                      audio.lowLeadBatches, audio.lateBatches, audio.timestampGaps, audio.maxGapMs,
                      audio.timestampOverlaps, audio.maxOverlapMs, audio.notReady,
                      maxPollDelayMs, self.audioRenderer.status.rawValue, self.audioRenderer.isMuted ? 1 : 0)
                minAudioAhead = Int64.max
                minVideoAhead = Int64.max
                maxPollDelayMs = 0
                self.videoSamplesDelivered = 0
                self.lateVideoFramesInInterval = 0
                self.maxVideoReadyWaitMs = 0
                self.videoReadyWaits = 0
            }
        }
    }

    #endif

    /// Called while the decoder waits for a new, already downloaded media
    /// window. Do not allow audio to keep advancing beyond the shortest
    /// submitted track while video is starved.
    private func pauseForEmptyBufferIfNeeded() {
        guard isInitialized, !prefersPause, !bufferingClockPaused else { return }
        let now = max(0, Int64(playbackSeconds() * 1_000))
        if usesSoftwareVP9 {
            guard queuedAudioEndMs <= now + 120 || queuedVideoEndMs <= now + 120 else { return }
            bufferingNeedsAudio = queuedAudioEndMs <= now + 120
            bufferingNeedsVideo = queuedVideoEndMs <= now + 120
        } else {
            guard SabrRendererCoverage.shouldPause(
                clockMs: now, audioEndMs: queuedAudioEndMs,
                videoEndMs: queuedVideoEndMs
            ) else { return }
            bufferingNeedsAudio = queuedAudioEndMs <= now + 450
            bufferingNeedsVideo = queuedVideoEndMs <= now + 450
        }
        bufferingClockPaused = true
        vp9Load = SabrVP9LoadMonitor()
        #if DEBUG
        NSLog("TypeType SABR BUFFER paused at %lldms audioQueued=%lldms videoQueued=%lldms",
              now, queuedAudioEndMs, queuedVideoEndMs)
        #endif
        synchronizer.setRate(0, time: synchronizer.currentTime())
        isPlaying = false
        state = TVL10n.value("player.buffering")
    }

    private func noteQueuedMedia(_ track: MP4TrackKind,
                                 sample: CMSampleBuffer) {
        if let actualEndMs = SabrSampleTimingProbe.actualEndMs([sample]) {
            noteQueuedTime(track, seconds: Double(actualEndMs) / 1_000)
            return
        }
        let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
        let duration = CMTimeGetSeconds(CMSampleBufferGetDuration(sample))
        noteQueuedTime(track, seconds: pts, duration: duration)
    }

    private func noteQueuedTime(_ track: MP4TrackKind,
                                seconds pts: Double, duration: Double = 0) {
        guard pts.isFinite && pts >= 0 else { return }
        let endMs = Int64((pts + (duration.isFinite && duration > 0 ? duration : 0)) * 1_000)
        switch track {
        case .audio: queuedAudioEndMs = max(queuedAudioEndMs, endMs)
        case .video: queuedVideoEndMs = max(queuedVideoEndMs, endMs)
        }
        guard bufferingClockPaused else { return }
        let clock = CMTimeGetSeconds(synchronizer.currentTime())
        guard clock.isFinite, pts >= clock - 0.05 else { return }
        switch track {
        case .audio: bufferingNeedsAudio = false
        case .video: bufferingNeedsVideo = false
        }
        guard !bufferingNeedsAudio && !bufferingNeedsVideo else { return }
        bufferingClockPaused = false
        #if DEBUG
        NSLog("TypeType SABR BUFFER resumed audioQueued=%lldms videoQueued=%lldms",
              queuedAudioEndMs, queuedVideoEndMs)
        #endif
        if !prefersPause {
            synchronizer.setRate(1, time: synchronizer.currentTime())
            isPlaying = true
            state = TVL10n.value("player.playing")
        }
    }

    func recordProgress(started: Bool = false, force: Bool = false) {
        refreshRemotePlayback()
        guard isInitialized,
              let api = currentAPI, api.isCurrentAccount,
              let video = currentVideo else { return }
        let seconds = playbackSeconds()
        guard seconds.isFinite, seconds >= 0,
              seconds < Double(Int64.max) / 1_000 else { return }
        let position = Int64(seconds * 1_000)
        TVPlaybackPresenceReporter.shared.progress(
            owner: presenceOwner, video: video, positionMs: position,
            paused: !isPlaying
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

    /// Retry only genuinely transient bootstrap/session errors. Server
    /// authorization denials and malformed media remain terminal.
    private func retryTransient<T>(
        _ action: () async throws -> T
    ) async throws -> T {
        let policy = SabrRecoveryPolicy()
        let started = Date()
        for attempt in 1...policy.maxAttempts {
            try Task.checkCancellation()
            do {
                return try await action()
            } catch {
                guard policy.canRetry(
                    error, completedAttempts: attempt,
                    elapsedSeconds: Date().timeIntervalSince(started)
                ) else { throw error }
                try await waitForRetry(error, attempt: attempt, policy: policy,
                                       fallbackState: "player.connecting")
            }
        }
        throw SabrFailure.stalled("stream retry budget exhausted")
    }

    /// Keep the established playback position and retry budget. No new polling
    /// task, no quality fallback and no interruption of a healthy renderer.
    private func waitForRetry(_ error: Error, attempt: Int, policy: SabrRecoveryPolicy,
                              fallbackState: String) async throws {
        if case SabrFailure.providerAccessBlocked(true, _) = error {
            state = TVL10n.value("player.youtubeRecovering")
        } else {
            state = TVL10n.value(fallbackState) + " (\(attempt))"
        }
        try await Task.sleep(nanoseconds: policy.delayNanoseconds(for: error, attempt: attempt))
        try Task.checkCancellation()
    }

    private func loadResumePosition(api: TypeTypeAPI, videoURL: String,
                                    needed: Bool) async -> Int64? {
        guard needed, !api.isGuestSession else { return nil }
        return try? await api.savedPosition(videoURL: videoURL)
    }

    private func loadBootstrap(service: SabrService, api: TypeTypeAPI,
                               videoURL: String,
                               initialBootstrap: SabrBootstrap?,
                               qualityHint: Int?, startPositionMs: Int64?) async throws -> SabrBootstrap {
        if let initialBootstrap { return initialBootstrap }
        // A cheap capability query once per bootstrap, not per packet or focus.
        // AVC is usable on Apple TV normally; don't exclude it just because
        // a higher-resolution codec is preferred.
        let withoutAVC = !HardwareCodec.supported("avc1",
            allowSoftware: SabrDecoderMode.current.allowSystemSoftware)
        return try await retryTransient {
            do {
                return try await service.bootstrap(videoURL: videoURL, qualityHint: qualityHint,
                                                   startPositionMs: startPositionMs,
                                                   withoutAVC: withoutAVC)
            } catch SabrFailure.server(let code, _) where
                SabrGuestAuthPolicy.shouldAttemptGuest(
                    responseCode: code,
                    existingToken: TypeTypeCredentials.shared.token(for: api.origin)
                ) {
                try Task.checkCancellation()
                try await service.guestLogin()
                return try await service.bootstrap(videoURL: videoURL, qualityHint: qualityHint,
                                                   startPositionMs: startPositionMs,
                                                   withoutAVC: withoutAVC)
            }
        }
    }

    private func run(api: TypeTypeAPI, video: VideoItem,
                     explicitPositionMs: Int64?, buffer: SabrBufferSettings,
                     epoch: UInt64, reusing: SabrSeekReuse?,
                     initialBootstrap: SabrBootstrap? = nil) async {
        guard playbackEpoch == epoch, !Task.isCancelled else { return }
        let live = TVLiveStreamDisplayPolicy.isOngoing(video)
        let service = reusing?.service ?? SabrService(
            api: currentAPI ?? api, live: live, bindAccount: true
        )
        playbackService = service
        // Retain ownership while the bootstrap resolves; stop() must still
        // be able to release the reused session if the user leaves meanwhile.
        if let reusing { sessionId = reusing.sessionId }
        do {
            guard let id = VideoAddress.youtubeID(video.url) else {
                throw SabrFailure.unsupported(TVL10n.value("player.notYoutube"))
            }
            let scoped = currentAPI ?? api.boundToCurrentAccount()
            guard scoped.isCurrentAccount else { return }
            let requiresCurrentAccount = !scoped.isGuestSession
            // The Go bootstrap prepares the default session. Overlap it with
            // independent account I/O, only after confirmed playback intent.
            // Match prewarming to the local choice without waiting for account I/O.
            let resolution = SabrPlaybackPreferences.currentResolution
            let maximum = SabrPlaybackPreferences.resolutionLimit(
                resolution, displayHeight: TVHardwareDiagnostics.maximumDisplayHeight)
            let useAccount = resolution == SabrPlaybackPreferences.account
            let cachedQuality = useAccount
                ? TVContentPreferences.shared.cachedSettings(api: scoped) : nil
            let automaticMaximum = SabrPlaybackPreferences.automaticLimit(
                deviceMax: maximum, model: TVHardwareDiagnostics.shared.deviceIdentifier,
                loadLimit: automaticHeightLimit)
            let qualityHint: Int?
            if useAccount {
                // On a cold account cache, prepare at most the display
                // limit while settings load concurrently. Final selection
                // still uses the actual account preference.
                qualityHint = cachedQuality.map {
                    SabrPlaybackPreferences.defaultHeight($0.defaultQuality, deviceMax: automaticMaximum)
                } ?? automaticMaximum
            } else {
                qualityHint = automaticMaximum
            }
            async let bootstrapResult: SabrBootstrap = loadBootstrap(
                service: service, api: api, videoURL: video.url,
                initialBootstrap: initialBootstrap, qualityHint: qualityHint,
                startPositionMs: explicitPositionMs ?? (video.isShort ? 0 : nil)
            )
            async let settingsResult: TVServerSettings? = try? scoped.accountSettings()
            await lastProgressSubmission?.value
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            let needsResume = !live && explicitPositionMs == nil && !video.isShort
            // Only a resume read needs older writes to reach the database.
            // Explicit starts/seeks retain FIFO writes without waiting on HTTP.
            if needsResume && !scoped.isGuestSession {
                await progressWriter.flush()
            }
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            async let positionResult: Int64? = loadResumePosition(
                api: scoped, videoURL: video.url, needed: needsResume
            )
            // Fail closed on missing account settings, as before.
            let settings = await settingsResult
            guard playbackEpoch == epoch, !Task.isCancelled,
                  !requiresCurrentAccount || scoped.isCurrentAccount else { return }
            let historyAllowed = !scoped.isGuestSession && settings != nil &&
                settings?.disableWatchHistory != true && !TVLiveStreamDisplayPolicy.isOngoing(video)
            historyEnabled = historyAllowed
            sponsorSettings = settings
            if settings?.disableWatchHistory == true && explicitPositionMs == nil &&
               reusing == nil && !TVLiveStreamDisplayPolicy.isOngoing(video) {
                postPlayerNotice(TVL10n.value("player.historyRecordingDisabled"))
            }
            await progressWriter.enable(historyAllowed)
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            // Saved positions remain readable even when new history is disabled.
            let recordedPosition = await positionResult
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            var positionMs = TVShortsPolicy.startPositionMs(
                video: video, explicitPositionMs: explicitPositionMs,
                savedPositionMs: recordedPosition
            )
            // Completed playback restarts at 0:00 using the same account
            // rule as Home and watched badges. Shorts still start at zero.
            if explicitPositionMs == nil,
               TVWatchedState.isWatched(
                   video, positionMs: positionMs,
                   thresholdPercent: TVWatchedThresholdPolicy.resolved(
                       settings?.watchedThresholdPercent
                   )
               ) {
                positionMs = 0
            }
            playbackPositionMs = positionMs
            // Also cover an automatic history resume, whose target is only
            // known after the saved-position API response.
            synchronizer.setRate(
                0, time: CMTime(value: positionMs, timescale: 1_000)
            )
            try Task.checkCancellation()
            let bootstrap = try await bootstrapResult
            guard playbackEpoch == epoch, !Task.isCancelled,
                  !requiresCurrentAccount || scoped.isCurrentAccount else { return }
            currentBootstrap = bootstrap
            updatePlaybackMetadata((resolvedPlaybackMetadata ??
                TVPlaybackMetadata(video: currentVideo ?? video)).merging(bootstrap: bootstrap))
            #if DEBUG
            noteStartup(.bootstrap)
            #endif
            sponsorSegments = live ? [] : bootstrap.sponsorBlockSegments ?? []
            endScreenElements = bootstrap.endScreenElements ?? []
            sponsorStreamCategory = bootstrap.category
            if !live, sponsorSegments.isEmpty, bootstrap.sponsorBlockAvailable != true,
               let settings, settings.sponsorBlockMode != "disabled" {
                // The Go bootstrap deliberately omits SponsorBlock. Fetch
                // the dedicated server endpoint asynchronously, not directly
                // from SponsorBlock, and never delay playback.
                sponsorLookupTask = Task { [weak self] in
                    guard let reply = try? await scoped.sponsorBlockSegments(videoID: id),
                          reply.available, !Task.isCancelled,
                          self?.playbackEpoch == epoch else { return }
                    self?.sponsorSegments = reply.segments
                }
            }
            let decoderMode = SabrDecoderMode.current
            let allowSoftware = decoderMode.allowSystemSoftware

            let options = HardwareCodec.candidates(
                from: bootstrap, maxHeight: maximum,
                allowSoftware: allowSoftware, allowIntegratedVP9: decoderMode.allowIntegratedVP9
            )
            #if DEBUG
            // The selection menu only shows server-advertised SABR tracks
            // supported by VideoToolbox. These counts explain absent codecs
            // without exposing the video ID, media URLs or auth credentials.
            func codecCounts(_ tracks: [SabrBootstrap.Video]) -> String {
                let grouped = Dictionary(grouping: tracks) {
                    $0.codec.lowercased().split(separator: ".").first.map(String.init) ?? "unknown"
                }
                return grouped.keys.sorted().map {
                    "\($0)=\(grouped[$0]?.count ?? 0)"
                }.joined(separator: ",")
            }
            let offered = bootstrap.videoOnlyStreams ?? []
            let sabrOffered = offered.filter { $0.deliveryMethod == "sabr" }
            NSLog("TypeType SABR CODECS server=%@ sabr=%@ playable=%@ maxHeight=%d mode=%@",
                  codecCounts(offered), codecCounts(sabrOffered),
                  codecCounts(options.map(\.video)),
                  maximum, decoderMode.rawValue)
            #endif
            availableVideos = options.map(\.video)
            availableAudios = HardwareCodec.audioCandidates(from: bootstrap)
            applySubtitleInventory(bootstrap.subtitles ?? [], videoID: id,
                                   origin: api.origin, settings: settings)
            let needsFullMetadata = !isLivePlayback || availableSubtitles.isEmpty
            // Use the pre-existing metadata fetch; if a live stream already
            // has subtitles, inspect the cache only (no new HTTP request).
            subtitleInventoryTask = Task { [weak self] in
                let stream = needsFullMetadata
                    ? await TVStreamMetadataCache.shared.details(for: video, api: scoped)
                    : await TVStreamMetadataCache.shared.cachedDetails(for: video, api: scoped)
                guard let stream,
                      !Task.isCancelled, scoped.isCurrentAccount,
                      let self, self.playbackEpoch == epoch, self.currentVideo?.url == video.url,
                      self.currentAPI?.accountIdentityScope == scoped.accountIdentityScope
                else { return }
                self.seekStoryboards = stream.previewFrames ?? []
                let chapters = self.isLivePlayback ? [] :
                    TVChapterTimeline.normalized(stream.streamSegments ?? [])
                if self.chapters != chapters { self.chapters = chapters }
                let counts = TVVideoReactionCounts(stream: stream)
                if self.reactionCounts != counts { self.reactionCounts = counts }
                self.updatePlaybackMetadata((self.resolvedPlaybackMetadata ??
                    TVPlaybackMetadata(video: self.currentVideo ?? video)).merging(stream: stream))
                // Reuse the same cached metadata for the restored v1.24
                // YouTube end screens instead of another full-page GET.
                if let elements = stream.endScreenElements, !elements.isEmpty {
                    self.endScreenElements = elements
                }
                if self.availableSubtitles.isEmpty {
                    self.applySubtitleInventory(stream.subtitles ?? [],
                        videoID: id, origin: api.origin, settings: settings)
                }
            }
            // Keep the full manual menu available after an adaptive downgrade.
            let startQuality = SabrPlaybackPreferences.startQuality(
                account: (settings ?? cachedQuality)?.defaultQuality, useAccount: useAccount)
            let automaticOrder = SabrPlaybackPreferences.orderedAutomaticVideos(
                options, defaultQuality: startQuality, deviceMax: automaticMaximum
            )
            #if DEBUG
            let preferred = SabrPlaybackPreferences.defaultHeight(startQuality, deviceMax: automaticMaximum)
            let sourceName = useAccount ? "account" : (resolution == SabrPlaybackPreferences.display ? "display" : "device")
            let accountSetting = (settings ?? cachedQuality)?.defaultQuality?.lowercased() ?? "unset"
            let knownQuality = ["unset", "auto", "4k", "uhd", "2160p", "1440p", "1080p", "720p",
                                "480p", "360p", "240p", "144p"].contains(accountSetting)
            NSLog("TypeType SABR AUTO source=%@ account=%@ deviceMax=%d loadMax=%d preferred=%d firstItag=%d firstHeight=%d",
                  sourceName, knownQuality ? accountSetting : "other",
                  maximum, automaticHeightLimit ?? 0,
                  preferred, automaticOrder.first?.video.itag ?? -1, automaticOrder.first?.video.height ?? 0)
            #endif
            let orderedOptions: [SabrSelection]
            if let requested = requestedVideoItag,
               let selected = options.first(where: { $0.video.itag == requested }) {
                orderedOptions = SabrPlaybackPreferences.orderedForManualVideo(
                    selected, automaticOrder: automaticOrder
                )
            } else if let reusing,
                      let selected = options.first(where: {
                          $0.video.itag == reusing.selection.video.itag
                      }) {
                orderedOptions = [selected] +
                    automaticOrder.filter {
                        $0.video.itag != reusing.selection.video.itag
                    }
                requestedVideoItag = nil
                fixedVideoItag = nil
            } else {
                orderedOptions = automaticOrder
                requestedVideoItag = nil
                fixedVideoItag = nil
            }
            guard !orderedOptions.isEmpty else {
                throw SabrFailure.unsupported(TVL10n.value("player.noHardwareFormat"))
            }
            // Keep manual-format fallback active across candidates;
            // otherwise a viable candidate can be skipped after failure.
            let manualFallbackActive = requestedVideoItag != nil &&
                orderedOptions.first?.video.itag == requestedVideoItag
            var playbackStart = positionMs
            for (index, option) in orderedOptions.enumerated() {
                try Task.checkCancellation()
                let audio = availableAudios.first {
                    $0.itag == requestedAudioItag &&
                    $0.audioTrackId == requestedAudioTrackId
                } ?? availableAudios.first {
                    $0.itag == reusing?.selection.audio.itag &&
                    $0.audioTrackId == reusing?.selection.audio.audioTrackId
                } ?? SabrPlaybackPreferences.preferredAudio(
                    availableAudios,
                    language: settings?.defaultAudioLanguage,
                    preferOriginal: settings?.preferOriginalLanguage == true
                ) ?? option.audio
                let choice = SabrSelection(video: option.video, audio: audio)
                let hardwareReported = HardwareCodec.supported(choice.video.codec)
                usesSoftwareVP9 = !hardwareReported && decoderMode.allowIntegratedVP9 &&
                    SabrVP9SoftwarePolicy.available && SabrVP9SoftwarePolicy.supports(choice.video)
                #if DEBUG
                NSLog("TypeType SABR SELECT itag=%d codec=%@ resolution=%dp fps=%@ hwProbe=%d mode=%@ manual=%d",
                      choice.video.itag, choice.video.codec, choice.video.height ?? 0,
                      fpsLabel(for: choice.video) ?? "unknown", hardwareReported ? 1 : 0,
                      decoderMode.rawValue, requestedVideoItag == choice.video.itag ? 1 : 0)
                #endif
                guard hardwareReported || usesSoftwareVP9 || allowSoftware else {
                    throw SabrFailure.unsupported("Selected SABR stream has no permitted decoder")
                }
                if !usesSoftwareVP9 || selection?.video.itag != choice.video.itag {
                    softwareVP9Surfaces = nil
                }
                selection = choice
                if let width = choice.video.width, let height = choice.video.height,
                   width > 0, height > 0 {
                    endScreenVideoAspectRatio = CGFloat(width) / CGFloat(height)
                }
                currentVideoItag = choice.video.itag
                currentAudioItag = choice.audio.itag
                currentAudioTrackId = choice.audio.audioTrackId
                updateSelectionDescription(choice)
                guard SabrNativePlaybackPolicy.supports(
                    videoCodec: choice.video.codec,
                    audioCodec: choice.audio.codec,
                    audioMIME: choice.audio.mimeType
                ) else {
                    throw SabrFailure.unsupported("Native compressed codec not supported")
                }
                #if DEBUG
                NSLog("TypeType SABR PIPELINE native=%d codec=%@ decoder=%@",
                      usesSoftwareVP9 ? 0 : 1, choice.video.codec, usesSoftwareVP9 ? "libvpx" : "native")
                #endif
                state = TVL10n.value("player.session")
                // Request earlier compressed media for decoder/keyframe
                // preroll while keeping the presentation clock at the exact
                // requested position. Do not emit audio before that position.
                let transportStart = SabrSeekPreroll.requestStart(
                    targetMs: playbackStart,
                    explicit: playbackStart > 0
                )
                #if DEBUG
                if transportStart != playbackStart {
                    NSLog("TypeType SABR SEEK-PREROLL transportMs=%lld targetMs=%lld",
                          transportStart, playbackStart)
                }
                #endif
                do {
                    let reuseSession = reusing.flatMap { prior in
                        SabrSessionReusePolicy.matches(
                            priorVideoItag: prior.selection.video.itag,
                            priorAudioItag: prior.selection.audio.itag,
                            priorAudioTrackId: prior.selection.audio.audioTrackId,
                            selectedVideoItag: choice.video.itag,
                            selectedAudioItag: choice.audio.itag,
                            selectedAudioTrackId: choice.audio.audioTrackId
                        ) ? prior : nil
                    }
                    let session = try await retryTransient {
                        if let reuseSession {
                            return try await service.seek(
                                sessionId: reuseSession.sessionId,
                                selection: choice, positionMs: transportStart
                            )
                        }
                        return try await service.start(
                            videoId: id, selection: choice, positionMs: transportStart
                        )
                    }
                    if let reusing,
                       reusing.sessionId != session.sessionId {
                        Task { try? await service.release(sessionId: reusing.sessionId) }
                    }
                    #if DEBUG
                    if reuseSession != nil {
                        NSLog("TypeType SABR SEEK session-reused=%d generation=%lld",
                              session.sessionId == reusing?.sessionId ? 1 : 0,
                              session.generation)
                    }
                    #endif
                    guard !session.sessionId.isEmpty else {
                        throw SabrFailure.invalidResponse("sessionId")
                    }
                    // A user may leave while the POST is in flight. If its
                    // response arrives *after* stop(), the stop path could
                    // not have known this new token; release it explicitly.
                    if Task.isCancelled || playbackEpoch != epoch {
                        let abandoned = session.sessionId
                        Task.detached(priority: .utility) {
                            try? await service.release(sessionId: abandoned)
                        }
                        throw CancellationError()
                    }
                    sessionId = session.sessionId
                    generation = session.generation
                    #if DEBUG
                    noteStartup(.session)
                    #endif
                    let actualStart: Int64
                    let actualPresentation: Int64
                    if live {
                        guard let start = session.startTimeMs, start >= 0 else {
                            throw SabrFailure.invalidResponse("live session has no source start time")
                        }
                        actualStart = start
                        actualPresentation = playbackStart == 0 ? start : max(start, playbackStart)
                        if let window = session.live, window.valid {
                            liveWindow = window
                            durationMs = window.seekableEndMs
                        }
                        playbackPositionMs = actualPresentation
                        positionMs = actualPresentation
                        synchronizer.setRate(0, time: CMTime(value: actualPresentation, timescale: 1_000))
                        #if DEBUG
                        NSLog("TypeType LIVE SABR startMs=%lld targetMs=%lld height=%d",
                              start, actualPresentation, choice.video.height ?? 0)
                        #endif
                    } else {
                        actualStart = transportStart
                        actualPresentation = playbackStart
                    }
                    try await consume(
                        service: service, videoId: id, choice: choice,
                        positionMs: actualStart, presentationStartMs: actualPresentation,
                        buffer: buffer
                    )
                    return
                } catch {
                    // Cancellation/teardown is never a format failure.
                    guard playbackEpoch == epoch, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    let codecFallback: Bool
                    if manualFallbackActive {
                        codecFallback = SabrManualQualityFallbackPolicy.shouldTryNext(
                            error: error, initialized: isInitialized,
                            currentIndex: index, candidateCount: orderedOptions.count
                        )
                    } else if case SabrFailure.unsupported = error {
                        codecFallback = !isInitialized && index < orderedOptions.count - 1
                    } else {
                        codecFallback = SabrResumeTrackFallbackPolicy.shouldTryNext(
                            error: error, positionMs: playbackStart,
                            initialized: isInitialized, currentIndex: index,
                            candidateCount: orderedOptions.count,
                            manuallySelected: false
                        )
                    }
                    if !codecFallback {
                        if manualFallbackActive && !isInitialized {
                            let label = failedManualFormat ?? formatLabel(choice.video)
                            if index == orderedOptions.count - 1 {
                                postPlayerNotice(String(
                                    format: TVL10n.value("player.formatExhausted"), label
                                ))
                            } else {
                                let reason = TVL10n.value(
                                    SabrManualQualityFallbackPolicy.reasonKey(for: error)
                                )
                                postPlayerNotice(String(
                                    format: TVL10n.value("player.formatStopped"),
                                    formatLabel(choice.video), reason
                                ))
                            }
                        }
                        #if DEBUG
                        NSLog("TypeType SABR QUALITY stop itag=%d index=%d total=%d initialized=%d manual=%d reason=%@ detail=%@",
                              choice.video.itag, index + 1, orderedOptions.count,
                              isInitialized ? 1 : 0, manualFallbackActive ? 1 : 0,
                              SabrManualQualityFallbackPolicy.reasonKey(for: error),
                              SabrManualQualityFallbackPolicy.diagnosticCode(for: error))
                        #endif
                        throw error
                    }
                    if manualFallbackActive {
                        let current = formatLabel(choice.video)
                        let next = formatLabel(orderedOptions[index + 1].video)
                        if failedManualFormat == nil {
                            failedManualFormat = current
                        }
                        let reason = TVL10n.value(
                            SabrManualQualityFallbackPolicy.reasonKey(for: error)
                        )
                        postPlayerNotice(String(
                            format: TVL10n.value("player.formatTryNext"),
                            current, reason, next
                        ))
                        #if DEBUG
                        NSLog("TypeType SABR QUALITY manual-fallback failedItag=%d failedCodec=%@ failedHeight=%d nextItag=%d reason=%@ detail=%@",
                              choice.video.itag, choice.video.codec,
                              choice.video.height ?? 0, orderedOptions[index + 1].video.itag,
                              SabrManualQualityFallbackPolicy.reasonKey(for: error),
                              SabrManualQualityFallbackPolicy.diagnosticCode(for: error))
                        #endif
                        // Only the chosen track was manual; alternatives
                        // remain in this run's bounded manual fallback chain.
                        requestedVideoItag = nil
                    }
                    if !manualFallbackActive {
                        // Automatic bitrate/codec/height changes must not be
                        // silent, especially after a cold-resume attestation
                        // failure. Reuse the existing newest-first, timed
                        // Liquid Glass notice stack, including rapid retries.
                        let oldFormat = formatLabel(choice.video)
                        let newFormat = formatLabel(orderedOptions[index + 1].video)
                        let reason = TVL10n.value(
                            SabrManualQualityFallbackPolicy.reasonKey(for: error)
                        )
                        postPlayerNotice(String(
                            format: TVL10n.value("player.automaticQualitySwitch"),
                            oldFormat, newFormat, reason
                        ))
                        #if DEBUG
                        NSLog("TypeType SABR QUALITY automatic-fallback oldItag=%d newItag=%d oldHeight=%d newHeight=%d reason=%@",
                              choice.video.itag, orderedOptions[index + 1].video.itag,
                              choice.video.height ?? 0,
                              orderedOptions[index + 1].video.height ?? 0,
                              SabrManualQualityFallbackPolicy.diagnosticCode(for: error))
                        #endif
                    }
                    if case SabrFailure.expired = error {
                        #if DEBUG
                        NSLog("TypeType SABR RESUME alternate-track firstItag=%d nextItag=%d positionMs=%lld reason=expired",
                              choice.video.itag, orderedOptions[index + 1].video.itag,
                              playbackStart)
                        #endif
                    }
                    if isInitialized {
                        recordProgress(force: true)
                        let lastSubmitted = max(0, self.positionMs - 1_000)
                        playbackStart = min(
                            max(0, Int64(playbackSeconds() * 1_000)),
                            lastSubmitted
                        )
                    }
                    // A codec may be reported hardware-capable even though
                    // the precise profile/level cannot create a decoder.
                    // Try the next candidate only before playback starts.
                    let oldSession = sessionId
                    sessionId = ""
                    generation = 0
                    if !oldSession.isEmpty {
                        Task { try? await service.release(sessionId: oldSession) }
                    }
                    windowProducerTask?.cancel()
                    windowProducerTask = nil
                    if let activeMailbox {
                        await activeMailbox.finish(error: CancellationError())
                    }
                    activeMailbox = nil
                    await videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
                    #if DEBUG
                    logAudioFlush(reason: "alternate-format")
                    #endif
                    audioRenderer.flush()
                    synchronizer.setRate(
                        0, time: CMTime(value: playbackStart, timescale: 1_000)
                    )
                    playbackPositionMs = playbackStart
                    isInitialized = false
                    hasQueuedFirstAudio = false
                    hasQueuedFirstVideo = false
                    resetBufferClock()
                    isPlaying = false
                    if fixedVideoItag != nil { fixedVideoItag = nil }
                    cachedThroughMs = playbackStart
                    cachedAudioThroughMs = playbackStart
                    retainedVideoThroughMs = playbackStart
                    diskCacheBytes = 0
                    updateBufferedTimeline([])
                    if let oldCache = segmentCache { await oldCache.clear() }
                    segmentCache = SabrFragmentCache(maxMiB: buffer.cacheMiB,
                                                     backBufferMs: buffer.backMilliseconds)
                }
            }
        } catch is CancellationError {
            return
        } catch SabrFailure.unavailable {
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            failure = TVL10n.value("player.videoUnavailable")
            playbackUnavailable = true
            isPlaying = false
            state = TVL10n.value("player.failed")
        } catch {
            guard playbackEpoch == epoch, !Task.isCancelled else { return }
            if case let SabrFailure.blocked(_, _, problem) = error {
                blockedVideoProblem = problem
                playbackUnavailable = problem.isPermanentlyUnavailable
            }
            if case SabrFailure.providerAccessBlocked = error {
                canStartOverAfterFailure = false
            } else if case SabrFailure.resumeRefused = error {
                canStartOverAfterFailure = playbackPositionMs > 0
            } else {
                // A genuine network/session failure may still be resolved
                // by a user-requested restart. Never reset progress automatically.
                canStartOverAfterFailure = playbackPositionMs > 0 && blockedVideoProblem == nil
            }
            failure = error.localizedDescription
            isPlaying = false
            state = TVL10n.value("player.failed")
        }
    }

    private func releaseRetiredSabrSessions(using service: SabrService?) {
        let retired = retiredSabrSessions
        retiredSabrSessions.removeAll()
        guard let service else { return }
        for oldSession in retired {
            Task { try? await service.release(sessionId: oldSession) }
        }
    }

    /// The replacement may need several fresh-session/attestation retries
    /// while playback continues from old compressed A/V. Re-evaluate the
    /// ACTUAL shared disk-cache coverage every 200ms, not a stale snapshot
    /// from the failure. Preserve eighteen seconds for the original fallback,
    /// and cap any single wait at 120 seconds. No change to native renderers.
    private func awaitEarlySessionForSplice(cache: SabrFragmentCache,
                                             choice: SabrSelection) async throws
        -> SabrPrewarmedRecoverySession? {
        // Software references belong to this playback generation only.
        // Metadata prewarm remains useful for a normal decoder restart.
        guard !usesSoftwareVP9 else { return nil }
        let began = ProcessInfo.processInfo.systemUptime
        #if DEBUG
        var lastReportedBucket: Int64 = -1
        #endif
        while true {
            try Task.checkCancellation()
            if let prepared = earlyRecoveryPrepared {
                guard prepared.verifiedForSplice else {
                    #if DEBUG
                    NSLog("TypeType SABR EARLY splice-deferred reason=unverified-media")
                    #endif
                    return nil
                }
                earlyRecoveryPrepared = nil
                earlyRecoveryTask?.cancel()
                earlyRecoveryTask = nil
                earlyRecoveryService = nil
                return prepared
            }
            let seconds = playbackSeconds()
            guard seconds.isFinite, seconds >= 0,
                  seconds < Double(Int64.max) / 1_000 else {
                #if DEBUG
                NSLog("TypeType SABR EARLY wait-exit reason=invalid-clock")
                #endif
                return nil
            }
            let playheadMs = Int64(seconds * 1_000)
            let cacheEndMs = await cache.cachedThroughMs(
                audioItag: choice.audio.itag, videoItag: choice.video.itag,
                positionMs: playheadMs
            )
            let cacheAheadMs = max(0, cacheEndMs - playheadMs)
            let elapsedMs = max(0, Int64(
                (ProcessInfo.processInfo.systemUptime - began) * 1_000
            ))
            guard SabrEarlySpliceWaitPolicy.mayContinue(
                elapsedMs: elapsedMs, currentCacheAheadMs: cacheAheadMs
            ) else {
                #if DEBUG
                let reason = elapsedMs >= SabrEarlySpliceWaitPolicy.maximumWaitMs
                    ? "max-wait" : "cache-reserve"
                NSLog("TypeType SABR EARLY wait-exit reason=%@ elapsedMs=%lld cacheAheadMs=%lld reserveMs=%lld",
                      reason, elapsedMs, cacheAheadMs,
                      SabrEarlySpliceWaitPolicy.minimumCacheReserveMs)
                #endif
                return nil
            }
            #if DEBUG
            // Low-frequency diagnostic: useful for distinguishing attestation
            // retries from actual server/network inactivity.
            let bucket = elapsedMs / 5_000
            if bucket != lastReportedBucket {
                lastReportedBucket = bucket
                NSLog("TypeType SABR EARLY wait-active elapsedMs=%lld cacheAheadMs=%lld",
                      elapsedMs, cacheAheadMs)
            }
            #endif
            try await Task.sleep(nanoseconds: UInt64(
                SabrEarlySpliceWaitPolicy.pollMs
            ) * 1_000_000)
        }
    }

    /// Repeated server restarts must not terminate the already-running
    /// decoder mailbox after the first producer-only session swap. Continue
    /// replacing ONLY the network producer while at least 8 seconds of verified
    /// contiguous audio/video cache remain; otherwise let the ordinary
    /// bounded full recovery handle the underrun.
    private func runSplicedProducer(
        service: SabrService, videoId: String, choice: SabrSelection,
        buffer: SabrBufferSettings, cache: SabrFragmentCache,
        mailbox: SabrWindowMailbox,
        initial: SabrPrewarmedRecoverySession
    ) async {
        let epoch = playbackEpoch
        var current = initial
        var sessions = 1

        while !Task.isCancelled, playbackEpoch == epoch {
            do {
                try await downloadWindows(
                    service: service, videoId: videoId,
                    sessionId: current.reply.sessionId,
                    generation: current.reply.generation,
                    choice: choice, start: current.startPositionMs,
                    buffer: buffer, cache: cache, mailbox: mailbox,
                    continuingPlayback: true
                )
                await mailbox.finish()
                return
            } catch {
                guard !Task.isCancelled, playbackEpoch == epoch else {
                    await mailbox.finish(error: CancellationError())
                    return
                }
                let clock = playbackSeconds()
                let validClock = clock.isFinite && clock >= 0 &&
                    clock < Double(Int64.max) / 1_000
                let playheadMs = validClock ? Int64(clock * 1_000) : 0
                let cacheEndMs = validClock
                    ? await cache.cachedThroughMs(
                        audioItag: choice.audio.itag,
                        videoItag: choice.video.itag,
                        positionMs: playheadMs
                    ) : 0
                let safeToRetry = validClock &&
                    SabrRecoverySplicePolicy.canReSplice(
                        error: error, initialized: isInitialized,
                        playheadMs: playheadMs, cachedThroughMs: cacheEndMs,
                        sessionsSoFar: sessions
                    )
                let anchor = safeToRetry
                    ? SabrEarlySessionPrewarmPolicy.startPosition(
                        playheadMs: playheadMs,
                        audioQueuedEndMs: queuedAudioEndMs,
                        videoQueuedEndMs: queuedVideoEndMs,
                        cachedThroughMs: cacheEndMs
                    ) : nil
                #if DEBUG
                NSLog("TypeType SABR EARLY splice-failure kind=%@ http=%d sessionCount=%d playbackMs=%lld cacheAheadMs=%lld retry=%d",
                      SabrRecoverySplicePolicy.errorKind(error),
                      SabrRecoverySplicePolicy.httpStatus(error),
                      sessions, playheadMs,
                      max(0, cacheEndMs - playheadMs),
                      anchor == nil ? 0 : 1)
                #endif
                guard let anchor else {
                    await mailbox.finish(error: error)
                    return
                }
                beginEarlyRecovery(
                    service: service, videoId: videoId,
                    selection: choice, buffer: buffer, startMs: anchor,
                    forwardBoundaryMs: cacheEndMs
                )
                guard let next = try? await awaitEarlySessionForSplice(
                    cache: cache, choice: choice
                ) else {
                    #if DEBUG
                    NSLog("TypeType SABR EARLY re-splice-not-ready sessionCount=%d",
                          sessions)
                    #endif
                    await mailbox.finish(error: error)
                    return
                }
                guard !Task.isCancelled, playbackEpoch == epoch,
                      sessionId == current.reply.sessionId,
                      next.reply.sessionId != current.reply.sessionId else {
                    let abandoned = next.reply.sessionId
                    Task.detached(priority: .utility) {
                        try? await service.release(sessionId: abandoned)
                    }
                    await mailbox.finish(error: CancellationError())
                    return
                }
                await cache.registerVerifiedSplice(from: current.reply.sessionId,
                    generation: current.reply.generation, to: next.reply.sessionId,
                    generation: next.reply.generation)
                guard !Task.isCancelled, playbackEpoch == epoch else {
                    Task.detached(priority: .utility) { try? await service.release(sessionId: next.reply.sessionId) }
                    return
                }
                retiredSabrSessions.append(current.reply.sessionId)
                sessionId = next.reply.sessionId
                generation = next.reply.generation
                sessions += 1
                #if DEBUG
                NSLog("TypeType SABR EARLY re-splice-producer sessionCount=%d startMs=%lld",
                      sessions, next.startPositionMs)
                #endif
                current = next
            }
        }
        await mailbox.finish(error: CancellationError())
    }

    /// Cancel speculative session work and release its token on Stop,
    /// seek, or successful end of stream.
    private func abandonEarlyRecovery() {
        earlyRecoveryTask?.cancel()
        earlyRecoveryTask = nil
        let staged = earlyRecoveryPrepared
        let service = earlyRecoveryService
        earlyRecoveryPrepared = nil
        earlyRecoveryService = nil
        if let staged, let service {
            Task { try? await service.release(sessionId: staged.reply.sessionId) }
        }
    }

    /// Prewarm the *future* media beyond the old session's verified A/V
    /// disk boundary, never just the two-second overlap. A replacement
    /// is decoder-splice-safe only if at least 4s of new, contiguous native
    /// AAC/video samples are cached and a reliably flagged RAP from the GOP
    /// crossing that boundary is available for decoder preroll. Such a RAP
    /// legitimately precedes the frontier by several seconds. Preflight
    /// never enqueues samples or changes the clock.
    private func verifyPrewarmedSplice(
        service: SabrService, reply: SabrSessionReply,
        selection: SabrSelection, window: SabrWindow, boundaryMs: Int64
    ) async throws -> Bool {
        guard let audio = window.audio, let video = window.video,
              let audioParts = SabrSplicePreflightPolicy.forwardSegments(
                audio.segments, boundaryMs: boundaryMs
              ),
              let videoParts = SabrSplicePreflightPolicy.forwardSegments(
                video.segments, boundaryMs: boundaryMs
              ),
              let cache = segmentCache else {
            #if DEBUG
            NSLog("TypeType SABR EARLY preflight result=0 reason=no-forward-av boundaryMs=%lld",
                  boundaryMs)
            #endif
            return false
        }

        let sid = reply.sessionId
        let gen = reply.generation
        let initializations = try await service.initializationData(
            audioURL: audio.initUrl, videoURL: video.initUrl,
            sessionId: sid, selection: selection, generation: gen, cache: cache
        )
        guard let audioInit = initializations.audio,
              let videoInit = initializations.video else {
            throw SabrFailure.invalidResponse("missing initialization")
        }
        var audioFirstMs: Int64?
        var audioEndMs: Int64?
        var videoRAPMs: Int64?
        var videoEndMs: Int64?
        var staged: [SabrMediaReference] = []

        for part in audioParts {
            try Task.checkCancellation()
            let bytes = try await cache.data(for: part.url) {
                try await service.fragmentData(
                    part.url, sessionId: sid,
                    itag: selection.audio.itag, generation: gen
                )
            }
            let samples = try await SabrDirectMP4Reader.compressedSamples(
                initialization: audioInit, fragment: bytes,
                mediaType: .audio, presentationStartMs: boundaryMs
            )
            guard let start = SabrSampleTimingProbe.actualStartMs(samples),
                  let end = SabrSampleTimingProbe.actualEndMs(samples),
                  end > start else {
                #if DEBUG
                NSLog("TypeType SABR EARLY preflight result=0 reason=empty-new-audio boundaryMs=%lld",
                      boundaryMs)
                #endif
                return false
            }
            if let prior = audioEndMs,
               !SabrSplicePreflightPolicy.continues(
                previousEndMs: prior, nextStartMs: start
               ) {
                #if DEBUG
                NSLog("TypeType SABR EARLY preflight result=0 reason=audio-gap gapMs=%lld",
                      start - prior)
                #endif
                return false
            }
            if audioFirstMs == nil { audioFirstMs = start }
            audioEndMs = end
            staged.append(SabrMediaReference(
                url: part.url, itag: selection.audio.itag,
                startMs: part.startMs, durationMs: part.durationMs
            ))
        }

        for (index, part) in videoParts.enumerated() {
            try Task.checkCancellation()
            let bytes = try await cache.data(for: part.url) {
                try await service.fragmentData(
                    part.url, sessionId: sid,
                    itag: selection.video.itag, generation: gen
                )
            }
            let samples: [CMSampleBuffer]
            if index == 0 {
                // SABR metadata rounds native PTS by ~20-40ms. Probe
                // slightly beyond the rounded boundary; the actual RAP may
                // precede it by a full GOP and remains valid decoder preroll.
                // Existing GOP frames are deduplicated at the handoff.
                let batch = try await SabrDirectMP4Reader.compressedSeekVideo(
                    initialization: videoInit, fragment: bytes,
                    presentationStartMs: boundaryMs + 200
                )
                videoRAPMs = batch.selectedRAPMs
                samples = batch.buffers
            } else {
                samples = try await SabrDirectMP4Reader.compressedSamples(
                    initialization: videoInit, fragment: bytes,
                    mediaType: .video
                )
            }
            guard let start = SabrSampleTimingProbe.actualStartMs(samples),
                  let end = SabrSampleTimingProbe.actualEndMs(samples),
                  end > start else {
                #if DEBUG
                NSLog("TypeType SABR EARLY preflight result=0 reason=empty-new-video boundaryMs=%lld",
                      boundaryMs)
                #endif
                return false
            }
            if let prior = videoEndMs,
               !SabrSplicePreflightPolicy.continues(
                previousEndMs: prior, nextStartMs: start
               ) {
                #if DEBUG
                NSLog("TypeType SABR EARLY preflight result=0 reason=video-gap gapMs=%lld",
                      start - prior)
                #endif
                return false
            }
            videoEndMs = end
            staged.append(SabrMediaReference(
                url: part.url, itag: selection.video.itag,
                startMs: part.startMs, durationMs: part.durationMs
            ))
        }

        let valid = SabrSplicePreflightPolicy.acceptsForwardBoundary(
            boundaryMs: boundaryMs, audioFirstMs: audioFirstMs,
            audioEndMs: audioEndMs, videoRAPMs: videoRAPMs,
            videoEndMs: videoEndMs
        )
        #if DEBUG
        NSLog("TypeType SABR EARLY preflight result=%d boundaryMs=%lld audioFirstMs=%lld audioEndMs=%lld videoRapMs=%lld videoEndMs=%lld newAudioMs=%lld newVideoMs=%lld",
              valid ? 1 : 0, boundaryMs, audioFirstMs ?? -1,
              audioEndMs ?? -1, videoRAPMs ?? -1, videoEndMs ?? -1,
              max(0, (audioEndMs ?? 0) - boundaryMs),
              max(0, (videoEndMs ?? 0) - boundaryMs))
        #endif
        if valid {
            for reference in staged { await cache.recordCachedMedia(reference) }
        }
        return valid
    }

    /// Prepare a fresh SABR session concurrently with playback. A readiness
    /// window request warms its first tracks on the server, but does not
    /// submit them to the old renderer or alter its timeline.
    private func beginEarlyRecovery(service: SabrService, videoId: String,
                                    selection: SabrSelection,
                                    buffer: SabrBufferSettings,
                                    startMs: Int64,
                                    forwardBoundaryMs: Int64? = nil) {
        guard earlyRecoveryTask == nil else { return }
        let forwardBoundaryMs = usesSoftwareVP9 ? nil : forwardBoundaryMs
        let epoch = playbackEpoch
        earlyRecoveryService = service
        earlyRecoveryTask = Task { [weak self] in
            guard let self else { return }
            let policy = SabrRecoveryPolicy()
            let began = Date()
            for attempt in 1...policy.maxAttempts {
                guard !Task.isCancelled, self.playbackEpoch == epoch else { return }
                var createdSessionID: String?
                do {
                    let reply = try await service.start(
                        videoId: videoId, selection: selection,
                        positionMs: startMs
                    )
                    guard !reply.sessionId.isEmpty else {
                        throw SabrFailure.invalidResponse("sessionId")
                    }
                    createdSessionID = reply.sessionId
                    let warmupPosition = SabrSplicePreflightPolicy.warmupPosition(
                        startMs: startMs, boundaryMs: forwardBoundaryMs
                    )
                    var verified = false
                    // A ready Go window can contain just one second ahead.
                    // Keep the new session alive and poll the real splice
                    // boundary until both tracks have a validated prefix.
                    for poll in 1...SabrSplicePreflightPolicy.maximumWarmupPolls {
                        try Task.checkCancellation()
                        guard self.playbackEpoch == epoch else { throw CancellationError() }
                        let window = try await service.window(
                            sessionId: reply.sessionId, selection: selection,
                            generation: reply.generation, positionMs: warmupPosition,
                            buffer: buffer,
                            requestedBufferGoalMs: min(20_000, buffer.forwardMilliseconds)
                        )
                        guard let boundary = forwardBoundaryMs else { break }
                        verified = try await self.verifyPrewarmedSplice(
                            service: service, reply: reply,
                            selection: selection, window: window, boundaryMs: boundary
                        )
                        if verified { break }
                        if window.endOfStream == true { break }
                        if poll == SabrSplicePreflightPolicy.maximumWarmupPolls { break }
                        if poll == 1 || poll.isMultiple(of: 5) {
                            #if DEBUG
                            NSLog("TypeType SABR EARLY preflight-pending poll=%d boundaryMs=%lld",
                                  poll, boundary)
                            #endif
                        }
                        try await Task.sleep(nanoseconds: SabrSplicePreflightPolicy.warmupPollNanoseconds)
                    }
                    if forwardBoundaryMs != nil, !verified {
                        // Do not publish a metadata-only session as finished:
                        // the awaiting producer would stop and drain the cache.
                        throw SabrFailure.stalled("SABR splice media not ready")
                    }
                    guard !Task.isCancelled, self.playbackEpoch == epoch else {
                        let abandoned = reply.sessionId
                        // The parent was cancelled by Stop/Seek. Release
                        // from an independent task, not its cancelled context.
                        Task.detached(priority: .utility) {
                            try? await service.release(sessionId: abandoned)
                        }
                        return
                    }
                    self.earlyRecoveryPrepared = SabrPrewarmedRecoverySession(
                        reply: reply, startPositionMs: warmupPosition,
                        verifiedForSplice: verified
                    )
                    #if DEBUG
                    NSLog("TypeType SABR EARLY session-ready attempt=%d targetMs=%lld spliceVerified=%d",
                          attempt, warmupPosition, verified ? 1 : 0)
                    #endif
                    return
                } catch {
                    if let createdSessionID {
                        Task.detached(priority: .utility) {
                            try? await service.release(sessionId: createdSessionID)
                        }
                    }
                    guard !Task.isCancelled, self.playbackEpoch == epoch,
                          policy.canRetry(
                            error, completedAttempts: attempt,
                            elapsedSeconds: Date().timeIntervalSince(began)
                          ) else {
                        #if DEBUG
                        NSLog("TypeType SABR EARLY session-unavailable attempt=%d", attempt)
                        #endif
                        return
                    }
                    #if DEBUG
                    NSLog("TypeType SABR EARLY session-retry attempt=%d", attempt)
                    #endif
                    do {
                        try await Task.sleep(
                            nanoseconds: policy.delayNanoseconds(
                                for: error, attempt: attempt
                            )
                        )
                    } catch { return }
                }
            }
        }
    }

    /// Give an in-flight prewarm at most 1.2s at the handover boundary.
    /// If it is not ready, fall back to the existing fresh-session recovery.
    private func takeEarlyRecovery() async throws -> SabrPrewarmedRecoverySession? {
        if earlyRecoveryTask != nil, earlyRecoveryPrepared == nil {
            for _ in 0..<8 {
                try Task.checkCancellation()
                if earlyRecoveryPrepared != nil { break }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        let prepared = earlyRecoveryPrepared
        earlyRecoveryPrepared = nil
        earlyRecoveryTask?.cancel()
        earlyRecoveryTask = nil
        earlyRecoveryService = nil
        return prepared
    }

    /// The network stage runs independently of sample-buffer decoder pressure.
    /// Producer sends complete metadata windows through a bounded mailbox and
    /// downloads the compressed bytes to the disk cache before advancing.
    private func consume(service: SabrService, videoId: String,
                         choice: SabrSelection, positionMs start: Int64,
                         presentationStartMs target: Int64,
                         buffer: SabrBufferSettings,
                         replay: SabrCachedReplay? = nil) async throws {
        let consumeEpoch = playbackEpoch
        var pendingReplay = replay
        var restartPosition = max(0, start)
        var presentationStart = max(restartPosition, target)
        let policy = SabrRecoveryPolicy()
        var recoveryBudget = SabrRecoveryBudget()
        while true {
            try Task.checkCancellation()
            let mailbox = SabrWindowMailbox(capacity: SabrLookaheadPolicy.mailboxCapacity(buffer))
            activeMailbox = mailbox
            guard let cache = segmentCache else { throw SabrFailure.stopped }
            let currentSession = sessionId
            let currentGeneration = generation
            let producerStart = restartPosition
            let startupPresentation: Int64? = isLivePlayback ? nil : presentationStart
            let cachedReplay = pendingReplay
            pendingReplay = nil
            let producer = Task { [weak self] in
                guard let self else {
                    await mailbox.finish(error: CancellationError())
                    return
                }
                do {
                    try await self.downloadWindows(
                        service: service, videoId: videoId,
                        sessionId: currentSession,
                        generation: currentGeneration, choice: choice,
                        start: producerStart, startupPresentationMs: startupPresentation,
                        buffer: buffer, cache: cache, mailbox: mailbox,
                        replay: cachedReplay
                    )
                    await mailbox.finish()
                } catch {
                    guard !Task.isCancelled, self.playbackEpoch == consumeEpoch else {
                        await mailbox.finish(error: CancellationError())
                        return
                    }
                    #if DEBUG
                    // This error can occur minutes before the renderer drains
                    // its already-queued data and discovers the closed mailbox.
                    // Log now, without the URL, session ID or bearer token.
                    let reason: String
                    if let failure = error as? SabrFailure {
                        switch failure {
                        case .invalidResponse: reason = "invalidResponse"
                        case .stalled: reason = "stalled"
                        case .expired: reason = "expired"
                        case .server: reason = "http"
                        case .throttled: reason = "throttled"
                        case .blocked: reason = "blocked"
                        case .resumeRefused: reason = "resume-refused"
                        case .providerAccessBlocked: reason = "provider-access-blocked"
                        case .unsupported: reason = "unsupported"
                        case .unavailable: reason = "unavailable"
                        case .stopped: reason = "stopped"
                        }
                    } else {
                        reason = error is CancellationError ? "cancelled" : "other"
                    }
                    NSLog("TypeType SABR PRODUCER failed reason=%@ playbackMs=%lld cachedMs=%lld",
                          reason, max(0, Int64(self.playbackSeconds() * 1_000)),
                          self.cachedThroughMs)
                    #endif
                    let clock = self.playbackSeconds()
                    let validClock = clock.isFinite && clock >= 0 &&
                        clock < Double(Int64.max) / 1_000
                    let playheadMs = validClock ? Int64(clock * 1_000) : 0
                    // Inspect the actual contiguous disk coverage for BOTH
                    // selected tracks. The decoder's queued sample frontier
                    // can be much shorter than the compressed-media cache.
                    let cacheEndMs = validClock
                        ? await cache.cachedThroughMs(
                            audioItag: choice.audio.itag,
                            videoItag: choice.video.itag,
                            positionMs: playheadMs
                        ) : 0
                    guard !Task.isCancelled, self.playbackEpoch == consumeEpoch else {
                        await mailbox.finish(error: CancellationError())
                        return
                    }
                    #if DEBUG
                    let rendererEndMs = min(self.queuedAudioEndMs,
                                            self.queuedVideoEndMs)
                    #endif
                    let recoverable = SabrEarlySessionPrewarmPolicy.shouldPrepare(
                        for: error
                    )
                    let anchor = validClock
                        ? SabrEarlySessionPrewarmPolicy.startPosition(
                            playheadMs: playheadMs,
                            audioQueuedEndMs: self.queuedAudioEndMs,
                            videoQueuedEndMs: self.queuedVideoEndMs,
                            cachedThroughMs: cacheEndMs
                        ) : nil
                    #if DEBUG
                    let httpCode: Int
                    if let failure = error as? SabrFailure {
                        switch failure {
                        case .server(let code, _), .throttled(let code, _, _):
                            httpCode = code
                        default: httpCode = 0
                        }
                    } else {
                        httpCode = 0
                    }
                    // Always record the trigger decision, including skips.
                    // No session identifiers, auth, or media URLs are logged.
                    NSLog("TypeType SABR EARLY decision recoverable=%d initialized=%d http=%d cacheAheadMs=%lld rendererAheadMs=%lld eligible=%d",
                          recoverable ? 1 : 0, self.isInitialized ? 1 : 0,
                          httpCode, max(0, cacheEndMs - playheadMs),
                          max(0, rendererEndMs - playheadMs),
                          anchor == nil ? 0 : 1)
                    #endif
                    let hasLocalPlayback = self.isInitialized || cachedReplay != nil
                    if !Task.isCancelled, hasLocalPlayback, validClock,
                       recoverable, let anchor {
                        #if DEBUG
                        NSLog("TypeType SABR EARLY producer-lost startMs=%lld",
                              anchor)
                        #endif
                        self.beginEarlyRecovery(
                            service: service, videoId: videoId,
                            selection: choice, buffer: buffer, startMs: anchor,
                            forwardBoundaryMs: cacheEndMs
                        )
                        // Continue the existing decoder mailbox instead of
                        // waiting for its last cached window to drain. No
                        // renderer flush, clock reset or cache clear occurs.
                        if SabrRecoverySplicePolicy.shouldSwitch(
                            error: error, initialized: hasLocalPlayback,
                            playheadMs: playheadMs, cachedThroughMs: cacheEndMs
                        ), let prepared = try? await self.awaitEarlySessionForSplice(
                            cache: cache, choice: choice
                        ) {
                            guard !Task.isCancelled,
                                  self.playbackEpoch == consumeEpoch,
                                  self.sessionId == currentSession,
                                  prepared.reply.sessionId != currentSession else {
                                let abandoned = prepared.reply.sessionId
                                Task.detached(priority: .utility) {
                                    try? await service.release(sessionId: abandoned)
                                }
                                await mailbox.finish(error: error)
                                return
                            }
                            await cache.registerVerifiedSplice(from: currentSession,
                                generation: currentGeneration, to: prepared.reply.sessionId,
                                generation: prepared.reply.generation)
                            guard !Task.isCancelled, self.playbackEpoch == consumeEpoch else {
                                Task.detached(priority: .utility) { try? await service.release(sessionId: prepared.reply.sessionId) }
                                return
                            }
                            self.retiredSabrSessions.append(currentSession)
                            self.sessionId = prepared.reply.sessionId
                            self.generation = prepared.reply.generation
                            #if DEBUG
                            NSLog("TypeType SABR EARLY splice-producer startMs=%lld cacheAheadMs=%lld rendererAheadMs=%lld",
                                  prepared.startPositionMs,
                                  max(0, cacheEndMs - playheadMs),
                                  max(0, rendererEndMs - playheadMs))
                            #endif
                            await self.runSplicedProducer(
                                service: service, videoId: videoId,
                                choice: choice, buffer: buffer,
                                cache: cache, mailbox: mailbox,
                                initial: prepared
                            )
                            return
                        }
                    }
                    await mailbox.finish(error: error)
                }
            }
            windowProducerTask = producer
            do {
                try await playCachedWindows(mailbox: mailbox, service: service,
                                            choice: choice, start: restartPosition,
                                            presentationStartMs: presentationStart,
                                            cache: cache)
                producer.cancel()
                guard !Task.isCancelled, playbackEpoch == consumeEpoch else {
                    throw CancellationError()
                }
                windowProducerTask = nil
                activeMailbox = nil
                releaseRetiredSabrSessions(using: service)
                abandonEarlyRecovery()
                return
            } catch {
                // A superseded decoder must never clear the new producer,
                // mailbox, session or recovery task after a seek/track switch.
                guard !Task.isCancelled, playbackEpoch == consumeEpoch else {
                    producer.cancel()
                    await mailbox.finish(error: CancellationError())
                    throw CancellationError()
                }
                #if DEBUG
                let failedAtMs = max(0, Int64(playbackSeconds() * 1_000))
                NSLog("TypeType SABR RECOVERY decoder-exit kind=%@ http=%d clockMs=%lld audioAheadMs=%lld videoAheadMs=%lld diskAheadMs=%lld",
                      SabrRecoverySplicePolicy.errorKind(error),
                      SabrRecoverySplicePolicy.httpStatus(error),
                      failedAtMs, queuedAudioEndMs - failedAtMs,
                      queuedVideoEndMs - failedAtMs,
                      cachedThroughMs - failedAtMs)
                #endif
                producer.cancel()
                await mailbox.finish(error: CancellationError())
                guard !Task.isCancelled, playbackEpoch == consumeEpoch else {
                    throw CancellationError()
                }
                windowProducerTask = nil
                activeMailbox = nil
                releaseRetiredSabrSessions(using: service)
                let lastPositionMs = max(0, Int64(playbackSeconds() * 1_000))
                let playbackAdvancedMs = max(0, lastPositionMs - producerStart)
                let recovery = recoveryBudget.evaluate(
                    error, playbackAdvancedMs: playbackAdvancedMs,
                    policy: policy
                )
                let allowed = recovery.allowed
                let recoveryAttempt = recovery.attempt
                if requestedVideoItag == nil &&
                    SabrResumeTrackFallbackPolicy.shouldEscalateToAlternateTrack(
                        error: error, positionMs: producerStart,
                        initialized: isInitialized, attempt: recoveryAttempt
                    ) {
                    #if DEBUG
                    NSLog("TypeType SABR RECOVERY cold-resume sessions-exhausted attempts=%d positionMs=%lld",
                          recoveryAttempt, producerStart)
                    #endif
                    throw error
                }
                // Never log the sessionId, bearer or media URL.
                #if DEBUG
                NSLog("TypeType SABR RECOVERY attempt=%d retry=%d playbackMs=%lld contiguousMs=%lld",
                      recoveryAttempt, allowed ? 1 : 0, lastPositionMs, positionMs)
                #endif
                guard allowed else {
                    abandonEarlyRecovery()
                    throw error
                }
                // The clock may have advanced past the last actual rendered
                // segment during a network stall. Rewind a little and clamp
                // to the last submitted audio/video coverage.
                let clockMs = max(0, Int64(playbackSeconds() * 1_000))
                let confirmedMs = max(restartPosition, positionMs - 1_000)
                restartPosition = min(clockMs, confirmedMs)
                if isLivePlayback, let window = liveWindow, window.valid {
                    restartPosition = window.clamped(restartPosition)
                }
                // A failed window during seek preroll has not shown the
                // requested picture yet. Preserve the target on retry;
                // otherwise the transport look-behind becomes playback time.
                presentationStart = SabrSeekTargetPolicy.recoveryPresentation(
                    desiredMs: presentationStart,
                    transportMs: restartPosition,
                    initialized: isInitialized
                )
                // Reuse a prepared Go session when available. Starting a
                // new session already performs the server's own renewal.
                let prepared = try await takeEarlyRecovery()
                try Task.checkCancellation()
                recordProgress(force: true)
                synchronizer.setRate(
                    0, time: CMTime(value: restartPosition, timescale: 1_000)
                )
                isPlaying = false
                // A decoder/timebase restart can happen even after the
                // TypeType server has already reconnected. Do not tell the
                // user the network is still disconnected.
                state = TVL10n.value("player.recoveringPlayback") + " (\(recoveryAttempt))"
                if prepared == nil {
                    try await waitForRetry(error, attempt: recoveryAttempt, policy: policy,
                                           fallbackState: "player.recoveringPlayback")
                }
                try Task.checkCancellation()
                let oldSession = sessionId
                let renewed: SabrSessionReply
                if let prepared {
                    // The speculative start was anchored near the previous
                    // renderer frontier. The consumer's exact recovery target
                    // can differ; seek only the NEW session to that target.
                    do {
                        renewed = try await service.seek(
                            sessionId: prepared.reply.sessionId,
                            selection: choice, positionMs: restartPosition
                        )
                        if renewed.sessionId != prepared.reply.sessionId {
                            let unused = prepared.reply.sessionId
                            Task { try? await service.release(sessionId: unused) }
                        }
                        #if DEBUG
                        NSLog("TypeType SABR EARLY handover prewarmed=1 offsetMs=%lld",
                              restartPosition - prepared.startPositionMs)
                        #endif
                    } catch {
                        let unused = prepared.reply.sessionId
                        Task { try? await service.release(sessionId: unused) }
                        #if DEBUG
                        NSLog("TypeType SABR EARLY handover prewarmed=0 reason=seek-failed")
                        #endif
                        renewed = try await retryTransient {
                            try await service.start(
                                videoId: videoId, selection: choice,
                                positionMs: restartPosition
                            )
                        }
                    }
                } else {
                    renewed = try await retryTransient {
                        try await service.start(
                            videoId: videoId, selection: choice,
                            positionMs: restartPosition
                        )
                    }
                }
                if Task.isCancelled {
                    let abandoned = renewed.sessionId
                    Task.detached(priority: .utility) {
                        try? await service.release(sessionId: abandoned)
                    }
                    throw CancellationError()
                }
                // New session tokens are never printed. Confirm whether
                // a retry actually creates a different session, and whether
                // it is already ready when the server returns.
                #if DEBUG
                NSLog("TypeType SABR RECOVERY session-start fresh=%d ready=%d state=%@ generation=%lld",
                      oldSession != renewed.sessionId ? 1 : 0,
                      renewed.ready == true ? 1 : 0,
                      SabrServerRecoveryDiagnostics.state(renewed.status),
                      renewed.generation)
                #endif
                sessionId = renewed.sessionId
                generation = renewed.generation
                if isLivePlayback, let actual = renewed.startTimeMs, actual >= 0 {
                    restartPosition = actual
                    presentationStart = max(restartPosition, presentationStart)
                    if let window = renewed.live, window.valid { liveWindow = window }
                    synchronizer.setRate(0, time: CMTime(value: presentationStart, timescale: 1_000))
                }
                if oldSession != renewed.sessionId {
                    Task { try? await service.release(sessionId: oldSession) }
                }
                // Keep the last decoded picture visible while a stalled
                // upstream SABR session is renewed. Clearing it here produced
                // an entirely black screen at ~00:50 even though the UI was
                // still retrying. The old samples are discarded; only the
                // displayed still frame is retained until fresh video arrives.
                await videoLayer.sampleBufferRenderer.flush(removingDisplayedImage: false)
                guard !Task.isCancelled, playbackEpoch == consumeEpoch else {
                    throw CancellationError()
                }
                #if DEBUG
                logAudioFlush(reason: "session-recovery")
                #endif
                audioRenderer.flush()
                playbackPositionMs = restartPosition
                isInitialized = false
                hasQueuedFirstAudio = false
                hasQueuedFirstVideo = false
                resetBufferClock()
                cachedThroughMs = restartPosition
                cachedAudioThroughMs = restartPosition
                retainedVideoThroughMs = restartPosition
                diskCacheBytes = 0
                updateBufferedTimeline([])
                await cache.clear()
                guard !Task.isCancelled, playbackEpoch == consumeEpoch else {
                    throw CancellationError()
                }
                segmentCache = SabrFragmentCache(maxMiB: buffer.cacheMiB,
                                                 backBufferMs: buffer.backMilliseconds)
                state = TVL10n.value("player.session")
            }
        }
    }

    /// Discover Go windows in contiguous metadata order. The actual
    /// playback clock governs the independent local disk lookahead.
    private func downloadWindows(service: SabrService, videoId: String,
                                 sessionId: String, generation: Int64,
                                 choice: SabrSelection,
                                 start: Int64, startupPresentationMs: Int64? = nil,
                                 buffer: SabrBufferSettings, cache: SabrFragmentCache,
                                 mailbox: SabrWindowMailbox,
                                 replay: SabrCachedReplay? = nil,
                                 continuingPlayback: Bool = false) async throws {
        var coverage = SabrPlaybackCoverage(audioItag: choice.audio.itag,
                                            videoItag: choice.video.itag,
                                            positionMs: start,
                                            stage: "producer")
        var previousEnd = start
        var first = true
        var stalled = 0
        var lastAudioSequence: Int?
        var lastVideoSequence: Int?
        var preparedAudioInit: String?
        var preparedVideoInit: String?
        let producerEpoch = playbackEpoch
        // This task is independent of window/fragment requests and mailbox
        // backpressure. It also detects a completed fast server restart,
        // even if /health never became unavailable between requests.
        let watchdog = Task { [weak self] in
            var liveness = SabrSessionLivenessPolicy()
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) }
                catch { return }
                guard let self, self.playbackEpoch == producerEpoch,
                      self.sessionId == sessionId, self.generation == generation else { return }
                guard self.isInitialized || replay != nil else { continue }
                let result = await service.sessionProbe(sessionId: sessionId, generation: generation)
                guard !Task.isCancelled, self.playbackEpoch == producerEpoch,
                      self.sessionId == sessionId, self.generation == generation else { return }
                guard liveness.observe(result) else { continue }
                #if DEBUG
                NSLog("TypeType SABR WATCHDOG outage reason=%@",
                      result == .missing ? "session-missing" : "transport")
                #endif
                // Prepare the replacement now, not when the cache drains.
                // Pending old requests are canceled without touching the
                // native decoder or its disk-backed FIFO.
                service.invalidateMediaRequests(sessionId: sessionId)
                let seconds = self.playbackSeconds()
                guard seconds.isFinite, seconds >= 0,
                      seconds < Double(Int64.max) / 1_000 else { return }
                let position = Int64(seconds * 1_000)
                let through = await cache.cachedThroughMs(audioItag: choice.audio.itag,
                    videoItag: choice.video.itag, positionMs: position)
                guard !Task.isCancelled, self.playbackEpoch == producerEpoch,
                      self.sessionId == sessionId, self.generation == generation else { return }
                if let anchor = SabrEarlySessionPrewarmPolicy.startPosition(
                    playheadMs: position, audioQueuedEndMs: self.queuedAudioEndMs,
                    videoQueuedEndMs: self.queuedVideoEndMs, cachedThroughMs: through) {
                    self.beginEarlyRecovery(service: service, videoId: videoId,
                        selection: choice, buffer: buffer, startMs: anchor,
                        forwardBoundaryMs: through)
                }
                return
            }
        }
        defer { watchdog.cancel() }
        let target = SabrLookaheadPolicy.targetMilliseconds(
            buffer, videoBitrate: choice.video.bitrate,
            audioBitrateKbps: choice.audio.bitrate
        )
        let normalWindowGoal = SabrLookaheadPolicy.windowMilliseconds(normalGoalMs: target)
        let firstGoal = startupPresentationMs.map {
            SabrLookaheadPolicy.startupMilliseconds(
                normalGoalMs: normalWindowGoal, transportStartMs: start, presentationStartMs: $0
            )
        } ?? normalWindowGoal
        let capacityBytes = buffer.cacheMiB * 1_048_576
        if let replay {
            // Seed the sequential discovery frontier and the decoder's FIFO
            // from retained descriptors before any new server request.
            for window in replay.windows {
                try Task.checkCancellation()
                guard let audio = window.audio, let video = window.video else {
                    throw SabrFailure.invalidResponse("cached SABR window missing tracks")
                }
                for part in SabrSequenceOrder.ordered(audio.segments) { try coverage.acceptAudio(part) }
                for part in SabrSequenceOrder.ordered(video.segments) { try coverage.acceptVideo(part) }
                if let maximum = audio.segments.compactMap({ SabrSequenceOrder.sequence($0.url) }).max() {
                    lastAudioSequence = max(maximum, lastAudioSequence ?? 0)
                }
                if let maximum = video.segments.compactMap({ SabrSequenceOrder.sequence($0.url) }).max() {
                    lastVideoSequence = max(maximum, lastVideoSequence ?? 0)
                }
                preparedAudioInit = audio.initUrl
                preparedVideoInit = video.initUrl
                try await mailbox.offer(window)
                if window.endOfStream == true { return }
            }
            previousEnd = coverage.safeEndMs
            first = false
        }
        #if DEBUG
        NSLog("TypeType SABR BUFFER localGoalMs=%lld windowGoalMs=%lld firstGoalMs=%lld cacheMiB=%d mailboxCapacity=%d",
              target, normalWindowGoal, firstGoal, buffer.cacheMiB, mailbox.capacity)
        #endif
        while !Task.isCancelled {
            let seconds = playbackSeconds()
            // A splice starts at the OLD cache's forward boundary, not at
            // the presentation clock. Budget both sessions against the same
            // real playhead, including eviction and the published A/V range.
            let playhead = SabrLookaheadPolicy.budgetPlayhead(
                playbackSeconds: seconds, transportStartMs: start,
                continuingPlayback: continuingPlayback
            )
            let snapshot = await cache.prefetchSnapshot(
                audioItag: choice.audio.itag, videoItag: choice.video.itag,
                positionMs: playhead
            )
            try Task.checkCancellation()
            try service.checkSessionLiveness(sessionId)
            let retainedEnd = snapshot.throughMs
            cachedThroughMs = retainedEnd
            cachedAudioThroughMs = snapshot.audioThroughMs
            retainedVideoThroughMs = snapshot.retainedVideoThroughMs
            diskCacheBytes = snapshot.bytesInUse
            updateBufferedTimeline(snapshot.timelineRanges)
            if !first && !SabrLookaheadPolicy.shouldRequestMore(
                cachedThroughMs: min(retainedEnd, coverage.safeEndMs),
                playheadMs: playhead, targetMs: target,
                forwardBytes: snapshot.forwardBytes, capacityBytes: capacityBytes
            ) {
                // The independent session watchdog remains active even
                // while the compressed-media lookahead is full.
                try await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            // The server treats bufferedRanges as permission to SEEK over
            // entire cached intervals. Its 12-segment window limit means that
            // reporting the multi-minute disk cache can skip over a window
            // the consumer has not yet decoded and cause a gap ~20s in.
            // Walk media metadata sequentially, independent of the live
            // presentation clock. Compressed bytes remain cached by URL.
            let requestPosition = SabrSequentialWindowPolicy.requestPosition(
                first: first, startMs: start,
                continuousEndMs: coverage.safeEndMs
            )
            #if DEBUG
            NSLog("TypeType SABR PRODUCER window-request requestMs=%lld playbackMs=%lld cachedMs=%lld targetMs=%lld",
                  requestPosition, playhead, retainedEnd, target)
            #endif
            #if DEBUG
            let windowRequestStarted = Date()
            #endif
            // Go returns whole fragments only up to the requested goal.
            // Keep the first VOD window small so initial audio demux cannot
            // hold up the first video frame. Subsequent windows fill normally.
            let nominalGoal = first ? firstGoal : normalWindowGoal
            let windowGoal = continuingPlayback
                ? SabrLookaheadPolicy.spliceWindowMilliseconds(
                    nominalGoalMs: nominalGoal, playheadMs: playhead,
                    requestPositionMs: requestPosition, targetMs: target
                ) : nominalGoal
            let original = try await service.window(
                sessionId: sessionId, selection: choice, generation: generation,
                positionMs: requestPosition,
                ranges: SabrSequentialWindowPolicy.advertisedRanges,
                buffer: buffer, requestedBufferGoalMs: Int(windowGoal)
            )
            #if DEBUG
            let windowElapsedMs = Int(Date().timeIntervalSince(windowRequestStarted) * 1_000)
            #endif
            #if DEBUG
            if windowElapsedMs > 2_000 {
                NSLog("TypeType SABR PRODUCER slow-window requestMs=%lld elapsedMs=%d",
                      requestPosition, windowElapsedMs)
            }
            #endif
            try Task.checkCancellation()
            guard let originalAudio = original.audio, let originalVideo = original.video else {
                throw SabrFailure.invalidResponse("SABR window has no audio/video pair")
            }
            let audio = SabrTrack(
                mime: originalAudio.mime, initUrl: originalAudio.initUrl,
                segments: SabrMissingSegmentRepair.augmented(
                    originalAudio.segments, after: lastAudioSequence
                )
            )
            let video = SabrTrack(
                mime: originalVideo.mime, initUrl: originalVideo.initUrl,
                segments: SabrMissingSegmentRepair.augmented(
                    originalVideo.segments, after: lastVideoSequence
                )
            )
            // Keep explicit session provenance in queued windows. The decoder
            // must nevertheless know which generation authorized each
            // queued window after a producer-only session switch.
            let requested = SabrWindow(
                sessionId: sessionId, generation: generation,
                ready: original.ready, retryAfterMs: original.retryAfterMs,
                status: original.status, durationMs: original.durationMs,
                endOfStream: original.endOfStream, startTimeMs: original.startTimeMs,
                audio: audio, video: video, terminalError: original.terminalError,
                recoveryAction: original.recoveryAction,
                retryVideoItags: original.retryVideoItags, live: original.live
            )
            for (track, originalParts, repairedParts) in [
                ("audio", originalAudio.segments, audio.segments),
                ("video", originalVideo.segments, video.segments)
            ] {
                if repairedParts.count > originalParts.count {
                    let missing = Set(repairedParts.map(\.url))
                        .subtracting(originalParts.map(\.url))
                    for url in missing {
                        #if DEBUG
                        NSLog("TypeType SABR REPAIR stage=producer track=%@ seq=%d reason=missing-window-descriptor",
                              track, SabrSequenceOrder.sequence(url) ?? -1)
                        #endif
                    }
                }
            }
            #if DEBUG
            let audioFirst = audio.segments.first?.startMs ?? -1
            let audioLast = audio.segments.last.map { $0.startMs + $0.durationMs } ?? -1
            let videoFirst = video.segments.first?.startMs ?? -1
            let videoLast = video.segments.last.map { $0.startMs + $0.durationMs } ?? -1
            print("TypeType SABR WINDOW requestMs=\(requestPosition) a=\(audio.segments.count)[\(audioFirst)..\(audioLast)] v=\(video.segments.count)[\(videoFirst)..\(videoLast)] cachedMs=\(retainedEnd) playbackMs=\(playhead)")
            #endif

            // First window is delivered immediately for quick start. For
            // subsequent windows, deliver complete downloaded prefixes without
            // waiting for a later segment stalled upstream.
            let isFirstWindow = first
            if first {
                try await mailbox.offer(requested)
                first = false
            }
            // A disk-backed window must also have its initialization data
            // locally available before publishing later completed prefixes.
            // On the first window the decoder can share these in-flight GETs.
            if preparedAudioInit != audio.initUrl || preparedVideoInit != video.initUrl {
                _ = try await service.initializationData(
                    audioURL: preparedAudioInit != audio.initUrl ? audio.initUrl : nil,
                    videoURL: preparedVideoInit != video.initUrl ? video.initUrl : nil,
                    sessionId: sessionId, selection: choice, generation: generation,
                    cache: cache
                )
                preparedAudioInit = audio.initUrl
                preparedVideoInit = video.initUrl
            }
            let refs = audio.segments.map {
                SabrMediaReference(url: $0.url, itag: choice.audio.itag,
                                   startMs: $0.startMs, durationMs: $0.durationMs)
            } + video.segments.map {
                SabrMediaReference(url: $0.url, itag: choice.video.itag,
                                   startMs: $0.startMs, durationMs: $0.durationMs)
            }
            #if DEBUG
            let prefetchStarted = Date()
            #endif
            // /window can report a ready window containing progressive
            // fragments that still return HTTP 202 on GET. The ordinary
            // window prefetch loop is already finished at this point. Nudge
            // the server's targeted-demand builder every 5 seconds while
            // the actual audio/video fragment downloads are outstanding.
            // Cancellation prevents any heartbeat from outliving a window.
            let mediaPrefetch = Task { @MainActor in
                // Retain the retry count in Release: failure logs still report it.
                var attempts = 0
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    attempts += 1
                    #if DEBUG
                    NSLog("TypeType SABR MEDIA re-prefetch attempt=%d requestMs=%lld elapsedMs=%d",
                          attempts, requestPosition,
                          Int(Date().timeIntervalSince(prefetchStarted) * 1_000))
                    #endif
                    do {
                        try await service.refreshMediaPrefetch(
                            sessionId: sessionId, selection: choice,
                            generation: generation, positionMs: requestPosition,
                            buffer: buffer, requestedBufferGoalMs: Int(windowGoal)
                        )
                    } catch is CancellationError {
                        return
                    } catch {
                        // The segment GET loop remains authoritative for
                        // failures; an optional nudge must not interrupt
                        // otherwise valid compressed-media downloads.
                        #if DEBUG
                        NSLog("TypeType SABR MEDIA re-prefetch failed attempt=%d kind=%@",
                              attempts, String(describing: type(of: error)))
                        #endif
                    }
                }
            }
            var delivery = SabrPrefetchDelivery(
                audio: audio.segments, video: video.segments
            )
            let onBatch: @MainActor ([SabrMediaReference]) async throws -> Void = { batch in
                try Task.checkCancellation()
                try service.checkSessionLiveness(sessionId)
                guard !isFirstWindow else { return }
                let next = delivery.completed(batch)
                guard !next.audio.isEmpty || !next.video.isEmpty else { return }
                let partial = SabrWindow(
                    sessionId: requested.sessionId,
                    generation: requested.generation,
                    ready: requested.ready,
                    retryAfterMs: requested.retryAfterMs,
                    status: requested.status,
                    durationMs: requested.durationMs,
                    endOfStream: false,
                    startTimeMs: requested.startTimeMs,
                    audio: SabrTrack(
                        mime: audio.mime, initUrl: audio.initUrl,
                        segments: next.audio
                    ),
                    video: SabrTrack(
                        mime: video.mime, initUrl: video.initUrl,
                        segments: next.video
                    ),
                    terminalError: requested.terminalError,
                    recoveryAction: requested.recoveryAction,
                    retryVideoItags: requested.retryVideoItags, live: requested.live
                )
                #if DEBUG
                NSLog("TypeType SABR PRODUCER progressive-delivery requestMs=%lld audio=%d video=%d",
                      requestPosition, next.audio.count, next.video.count)
                #endif
                // Keep every committed prefix seekable even if a later GET
                // fails or a remote seek cancels this window's producer.
                if !self.isLivePlayback { await cache.recordReplayWindow(partial) }
                try await mailbox.offer(partial)
            }
            do {
                try await cache.preloadFully(
                    refs, service: service, sessionId: sessionId,
                    generation: generation, onBatch: onBatch
                )
            } catch {
                mediaPrefetch.cancel()
                throw error
            }
            mediaPrefetch.cancel()
            #if DEBUG
            let prefetchMs = Int(Date().timeIntervalSince(prefetchStarted) * 1_000)
            #endif
            #if DEBUG
            if prefetchMs > 2_000 {
                NSLog("TypeType SABR PRODUCER slow-prefetch requestMs=%lld audioSegments=%d videoSegments=%d elapsedMs=%d",
                      requestPosition, audio.segments.count, video.segments.count, prefetchMs)
            }
            #endif
            try Task.checkCancellation()
            try service.checkSessionLiveness(sessionId)
            for part in SabrSequenceOrder.ordered(audio.segments) {
                try coverage.acceptAudio(part)
            }
            for part in SabrSequenceOrder.ordered(video.segments) {
                try coverage.acceptVideo(part)
            }
            if let maximum = audio.segments.compactMap({ SabrSequenceOrder.sequence($0.url) }).max() {
                lastAudioSequence = max(maximum, lastAudioSequence ?? 0)
            }
            if let maximum = video.segments.compactMap({ SabrSequenceOrder.sequence($0.url) }).max() {
                lastVideoSequence = max(maximum, lastVideoSequence ?? 0)
            }
            let downloadedEnd = coverage.safeEndMs
            if !isLivePlayback { await cache.recordReplayWindow(requested) }
            let updated = await cache.prefetchSnapshot(
                audioItag: choice.audio.itag, videoItag: choice.video.itag,
                positionMs: playhead
            )
            try Task.checkCancellation()
            cachedThroughMs = updated.throughMs
            cachedAudioThroughMs = updated.audioThroughMs
            retainedVideoThroughMs = updated.retainedVideoThroughMs
            diskCacheBytes = updated.bytesInUse
            updateBufferedTimeline(updated.timelineRanges)

            // The server can finish with an empty or overlapping final window.
            // Always deliver EOS to the decoder instead of treating it as a
            // stalled prefetch, even when no timestamps advance.
            if requested.endOfStream == true {
                if !isFirstWindow { try await mailbox.offer(requested) }
                return
            }
            if downloadedEnd > previousEnd {
                previousEnd = downloadedEnd
                stalled = 0
            } else {
                stalled += 1
                guard stalled <= 8 else {
                    throw SabrFailure.invalidResponse("SABR window stopped advancing")
                }
                try await Task.sleep(nanoseconds: 350_000_000)
                continue
            }
            // All downloaded members were delivered incrementally above.
        }
    }

    /// The server can occasionally deliver a truncated/invalid compressed
    /// fMP4 fragment. Re-fetch just this fragment once rather than treating
    /// corrupt media bytes as an unsupported hardware codec. All requests
    /// still pass SabrService's same-origin/session/generation checks.
    private func loadDecodedFragment<T>(
        cache: SabrFragmentCache, service: SabrService, url: String,
        sessionId: String, itag: Int, generation: Int64,
        decode: (Data) async throws -> T
    ) async throws -> (bytes: Data, value: T) {
        let first = try await cache.data(for: url) {
            try await service.fragmentData(
                url, sessionId: sessionId, itag: itag, generation: generation
            )
        }
        try Task.checkCancellation()
        do {
            let decoded = try await decode(first)
            try Task.checkCancellation()
            return (first, decoded)
        } catch is SabrMalformedCompressedMedia {
            let seq = SabrSequenceOrder.sequence(url) ?? -1
            #if DEBUG
            NSLog("TypeType SABR MEDIA repair trackItag=%d seq=%d step=redownload",
                  itag, seq)
            #endif
            await cache.discard(url)
            try Task.checkCancellation()
            if segmentCache === cache { updateBufferedTimeline([]) }
            let second = try await cache.data(for: url) {
                try await service.fragmentData(
                    url, sessionId: sessionId, itag: itag, generation: generation
                )
            }
            do {
                let value = try await decode(second)
                try Task.checkCancellation()
                #if DEBUG
                NSLog("TypeType SABR MEDIA repair trackItag=%d seq=%d outcome=verified",
                      itag, seq)
                #endif
                return (second, value)
            } catch is SabrMalformedCompressedMedia {
                await cache.discard(url)
                if !Task.isCancelled, segmentCache === cache { updateBufferedTimeline([]) }
                #if DEBUG
                NSLog("TypeType SABR MEDIA repair trackItag=%d seq=%d outcome=failed",
                      itag, seq)
                #endif
                // Use the existing bounded fresh-session recovery. Never
                // loop indefinitely on identical broken bytes.
                throw SabrFailure.stalled("SABR media fragment invalid after redownload")
            }
        }
    }

    /// Audio and video are rendered in media-time order from the queued window.
    /// This path never calls /position, /prefetch or /segments and therefore
    /// cannot hold up the next server window while the renderer is busy.
    private func playCachedWindows(mailbox: SabrWindowMailbox, service: SabrService,
                                   choice: SabrSelection, start: Int64,
                                   presentationStartMs: Int64,
                                   cache: SabrFragmentCache) async throws {
        let softwareVP9 = usesSoftwareVP9
        let softwareDecoder: SabrVP9SoftwareDecoder?
        if softwareVP9 {
            let surfaces = softwareVP9Surfaces ?? SabrVP9SurfacePool()
            softwareVP9Surfaces = surfaces
            softwareDecoder = SabrVP9SoftwareDecoder(
                threads: SabrVP9SoftwarePolicy.threads(for: choice.video), surfaces: surfaces)
        } else {
            softwareDecoder = nil
        }
        let endMs: Int64?
        if let softwareDecoder, !isLivePlayback {
            let prepared = SabrPreparedPrefixQueue<CMSampleBuffer>()
            typealias ParserResult = Result<Int64?, Error>
            endMs = try await withThrowingTaskGroup(of: ParserResult?.self) { group in
                group.addTask {
                    do {
                        let end = try await self.prepareCachedWindows(
                            mailbox: mailbox, service: service, choice: choice,
                            start: start, presentationStartMs: presentationStartMs,
                            cache: cache, softwareDecoder: softwareDecoder, prepared: prepared)
                        await prepared.close()
                        return .some(.success(end))
                    } catch {
                        // A parser/network error may occur in lookahead,
                        // seconds before output reaches it. Drain already
                        // validated prefixes before the original recovery.
                        let cancelled = Task.isCancelled || error is CancellationError
                        await prepared.close(discard: cancelled)
                        if cancelled { throw error }
                        return .some(.failure(error))
                    }
                }
                group.addTask {
                    try await self.feedPreparedPrefixes(
                        prepared, track: .audio, startMs: presentationStartMs,
                        softwareDecoder: softwareDecoder)
                    return nil
                }
                group.addTask {
                    try await self.feedPreparedPrefixes(
                        prepared, track: .video, startMs: presentationStartMs,
                        softwareDecoder: softwareDecoder)
                    return nil
                }
                var parserResult: ParserResult?
                do {
                    while let result = try await group.next() {
                        if let result { parserResult = result }
                    }
                } catch {
                    // A renderer/decoder failure, seek or stop cancels every
                    // participant and wakes suspended queue operations.
                    group.cancelAll()
                    throw error
                }
                try Task.checkCancellation()
                guard let parserResult else {
                    throw SabrFailure.stalled("prepared prefix parser ended without result")
                }
                return try parserResult.get()
            }
        } else {
            endMs = try await prepareCachedWindows(
                mailbox: mailbox, service: service, choice: choice,
                start: start, presentationStartMs: presentationStartMs,
                cache: cache, softwareDecoder: softwareDecoder, prepared: nil)
        }
        try Task.checkCancellation()
        if let endMs {
            try await finishDirectPlayback(endMs: endMs, start: start)
        }
    }

    /// Demux and validate the same common A/V frontier as before. The first
    /// playable prefix still starts both renderers synchronously; subsequent
    /// VOD software prefixes go to the bounded, independent feeders.
    private func prepareCachedWindows(
        mailbox: SabrWindowMailbox, service: SabrService,
        choice: SabrSelection, start: Int64, presentationStartMs: Int64,
        cache: SabrFragmentCache, softwareDecoder: SabrVP9SoftwareDecoder?,
        prepared: SabrPreparedPrefixQueue<CMSampleBuffer>?
    ) async throws -> Int64? {
        let softwareVP9 = softwareDecoder != nil
        var audioInit = Data()
        var videoInit = Data()
        var audioInitLocation = ""
        var videoInitLocation = ""
        var seen = Set<String>()
        var currentWindowSession: String?
        var spliceAudioBeforeMs: Int64?
        var spliceVideoBeforeMs: Int64?
        // Audio (often ~10 s per fragment) and video (often ~5 s) do
        // not share fragment indices. Keep an independent queue per track;
        // only submit samples through the last contiguous COMMON timeline.
        var pendingAudio: [CMSampleBuffer] = []
        var pendingVideo: [CMSampleBuffer] = []
        var audioTimeline = SabrNativeTimelineResolver()
        var previousAACSequence: Int?
        var videoTimeline = SabrNativeTimelineResolver()
        var previousVideoSequence: Int?
        // A gap in *both* decoded tracks at nearly the same media time
        // suggests missing/corrupt source samples, not an audio-only trim.
        #if DEBUG
        var recentAudioGap: SabrMediaGap?
        #endif
        var coverage = SabrPlaybackCoverage(audioItag: choice.audio.itag,
                                            videoItag: choice.video.itag,
                                            positionMs: start, stage: "decoder")
        while let response = try await mailbox.next(onWait: { [weak self] in
            await self?.pauseForMissingPreparedMedia(prepared)
        }) {
            try Task.checkCancellation()
            if isLivePlayback, let window = response.live, window.valid {
                liveWindow = window
                durationMs = window.seekableEndMs
            } else if !isLivePlayback, let ms = response.durationMs { durationMs = ms }
            // Producer may switch sessions while old windows are still in
            // the FIFO mailbox. Keep each window's own media credentials.
            guard let responseSession = response.sessionId else {
                throw SabrFailure.invalidResponse("queued window lacks session provenance")
            }
            guard let responseGeneration = response.generation else {
                throw SabrFailure.invalidResponse("queued window lacks generation provenance")
            }
            if let previousSession = currentWindowSession,
               previousSession != responseSession {
                spliceAudioBeforeMs = SabrRecoverySplicePolicy.clipBeforeMs(
                    queuedEndMs: queuedAudioEndMs,
                    parsedEndMs: audioTimeline.lastActualEndMs,
                    presentationStartMs: presentationStartMs
                )
                spliceVideoBeforeMs = SabrRecoverySplicePolicy.clipBeforeMs(
                    queuedEndMs: queuedVideoEndMs,
                    parsedEndMs: videoTimeline.lastActualEndMs,
                    presentationStartMs: presentationStartMs
                )
                #if DEBUG
                let spliceClockMs = max(0, Int64(playbackSeconds() * 1_000))
                spliceAwaitingAudioAfterMs = spliceAudioBeforeMs
                spliceAwaitingVideoAfterMs = spliceVideoBeforeMs
                NSLog("TypeType SABR EARLY splice-decoder audioCutMs=%lld videoCutMs=%lld clockMs=%lld audioHeadroomMs=%lld videoHeadroomMs=%lld",
                      spliceAudioBeforeMs ?? 0, spliceVideoBeforeMs ?? 0,
                      spliceClockMs, queuedAudioEndMs - spliceClockMs,
                      queuedVideoEndMs - spliceClockMs)
                #endif
                if let index = retiredSabrSessions.firstIndex(of: previousSession) {
                    retiredSabrSessions.remove(at: index)
                    Task { try? await service.release(sessionId: previousSession) }
                }
            }
            currentWindowSession = responseSession
            guard let audio = response.audio, let video = response.video else {
                throw SabrFailure.invalidResponse("SABR audio/video missing")
            }
            if audioInitLocation != audio.initUrl || videoInitLocation != video.initUrl {
                let initializations = try await service.initializationData(
                    audioURL: audioInitLocation != audio.initUrl ? audio.initUrl : nil,
                    videoURL: videoInitLocation != video.initUrl ? video.initUrl : nil,
                    sessionId: responseSession, selection: choice,
                    generation: responseGeneration, cache: cache
                )
                try Task.checkCancellation()
                if let data = initializations.audio {
                    audioInit = data
                    audioInitLocation = audio.initUrl
                    audioTimeline = SabrNativeTimelineResolver()
                    previousAACSequence = nil
                }
                if let data = initializations.video {
                    videoInit = data
                    videoInitLocation = video.initUrl
                    videoTimeline = SabrNativeTimelineResolver()
                    previousVideoSequence = nil
                }
            }

            // Merge segments by media time, NEVER by array index. Index pairing
            // incorrectly associates an audio fragment spanning 10 seconds
            // with a 5-second video fragment. When the next audio fragment
            // arrives, that can make video starve while audio runs ahead even
            // though the network cache holds minutes of media.
            for segment in SabrSequenceOrder.ordered(audio.segments) {
                try Task.checkCancellation()
                let key = "a:\(segment.url)"
                guard !seen.contains(key) else { continue }
                let sid = responseSession, gen = responseGeneration
                #if DEBUG
                let readStarted = SabrConsoleDiagnostics.verbose ? ProcessInfo.processInfo.systemUptime : 0
                #endif
                let (bytes, rawSamples) = try await loadDecodedFragment(
                    cache: cache, service: service, url: segment.url,
                    sessionId: sid, itag: choice.audio.itag, generation: gen
                ) { bytes in
                    try await SabrDirectMP4Reader.compressedSamples(
                        initialization: audioInit, fragment: bytes,
                        mediaType: .audio,
                        presentationStartMs: spliceAudioBeforeMs ??
                            (presentationStartMs > start ? presentationStartMs : nil)
                    )
                }
                #if DEBUG
                let readMs = SabrConsoleDiagnostics.verbose ? Int((ProcessInfo.processInfo.systemUptime - readStarted) * 1_000) : 0
                #endif
                let sequence = Int(URL(string: segment.url)?.lastPathComponent ?? "")
                #if DEBUG
                if SabrConsoleDiagnostics.verbose, readMs >= 40 {
                    let now = Int64(max(0, playbackSeconds() * 1_000))
                    NSLog("TypeType SABR DEMUX track=audio seq=%d elapsedMs=%d samples=%d clockMs=%lld audioAheadMs=%lld videoAheadMs=%lld",
                          sequence ?? -1, readMs, rawSamples.count, now,
                          queuedAudioEndMs - now, queuedVideoEndMs - now)
                }
                #endif
                let nativeStart = SabrMP4NativeTiming.decodeStartMs(
                    initialization: audioInit, fragment: bytes
                )
                let previousSampleEnd = audioTimeline.lastActualEndMs
                guard let mediaStartMs = SabrRecoveredFragmentAnchor.startMs(
                    metadataStartMs: segment.startMs,
                    isRecovered: segment.durationMs == 1,
                    nativeDecodeStartMs: nativeStart,
                    priorSampleEndMs: previousSampleEnd
                ) else {
                    #if DEBUG
                    NSLog("TypeType SABR REPAIR stage=decoder track=audio seq=%d outcome=noncontiguous nativeMs=%lld previousEndMs=%lld",
                          sequence ?? -1, nativeStart ?? -1, previousSampleEnd ?? -1)
                    #endif
                    throw SabrFailure.invalidResponse(
                        "SABR recovered media has noncontiguous native timestamps"
                    )
                }
                let resolved = audioTimeline.resolve(
                    sequence: sequence, metadataStartMs: mediaStartMs,
                    decodeStartMs: nativeStart
                )
                // The direct parser already reports the true tfdt/trun time.
                // Re-snapping every AAC fragment to rounded server metadata
                // can introduce a repeatable 20-50ms discontinuity.
                let nativeSampleStartMs = SabrSampleTimingProbe.actualStartMs(rawSamples)
                let keepNative = SabrDirectTimestampPolicy.preserveNative(
                    nativeStartMs: nativeSampleStartMs,
                    expectedStartMs: resolved.startMs,
                    previousActualEndMs: previousSampleEnd,
                    previousSequence: previousAACSequence, sequence: sequence,
                    seekTargetMs: presentationStartMs > start ? presentationStartMs : nil
                )
                let samples = keepNative ? rawSamples : try SabrSampleTimeline.aligned(
                    rawSamples, segmentStartMs: resolved.startMs
                )
                #if DEBUG
                if let nativeSampleStartMs,
                   abs(Double(nativeSampleStartMs) - Double(resolved.startMs)) > 10 {
                    NSLog("TypeType SABR DIRECT-TIME track=audio seq=%d nativeStartMs=%lld expectedStartMs=%lld previousEndMs=%lld preserved=%d",
                          sequence ?? -1, nativeSampleStartMs, resolved.startMs,
                          previousSampleEnd ?? -1, keepNative ? 1 : 0)
                }
                #endif
                if samples.isEmpty {
                    // In a decoder preroll this entire audio fragment may
                    // end before the real seek target. Its metadata remains
                    // relevant to window continuity, but it must stay silent.
                    guard presentationStartMs > start || spliceAudioBeforeMs != nil else {
                        throw SabrFailure.unsupported("SABR audio segment contains no compressed samples")
                    }
                    try coverage.acceptAudio(segment)
                    previousAACSequence = sequence
                    seen.insert(key)
                    continue
                }
                let actualEnd = SabrSampleTimingProbe.actualEndMs(samples)
                #if DEBUG
                if SabrConsoleDiagnostics.verbose {
                    let actualSampleStart = SabrSampleTimingProbe.actualStartMs(samples)
                    if let previousSampleEnd, let sampleStartMs = actualSampleStart {
                        let delta = Double(sampleStartMs) - Double(previousSampleEnd)
                        if abs(delta) > 4 {
                            NSLog("TypeType SABR AUDIO-BOUNDARY seq=%d previousEndMs=%lld actualStartMs=%lld deltaMs=%lld nativePreserved=%d rendererAudioAheadMs=%lld",
                                  sequence ?? -1, previousSampleEnd, sampleStartMs,
                                  Int64(delta.rounded()), keepNative ? 1 : 0,
                                  queuedAudioEndMs - Int64(max(0, playbackSeconds() * 1_000)))
                        }
                    }
                    let integrity = SabrSampleIntegrity.inspect(samples)
                    NSLog("TypeType SABR AUDIO-FRAGMENT seq=%d nativeStartMs=%lld resolvedStartMs=%lld actualStartMs=%lld actualEndMs=%lld packets=%d batches=%d nativePreserved=%d",
                          sequence ?? -1, nativeSampleStartMs ?? -1, resolved.startMs,
                          actualSampleStart ?? -1, actualEnd ?? -1,
                          integrity.totalSamples, samples.count, keepNative ? 1 : 0)
                    SabrSampleIntegrity.logAnomalies(
                        integrity, track: "audio", sequence: sequence,
                        fragmentBytes: bytes.count, thresholdMs: 4
                    )
                    recentAudioGap = (integrity.largestGap?.lengthMs ?? 0) >= 80
                        ? integrity.largestGap : nil
                }
                #endif
                audioTimeline.recordActualEndMs(actualEnd)
                if segment.durationMs == 1 {
                    #if DEBUG
                    NSLog("TypeType SABR REPAIR stage=decoder track=audio seq=%d outcome=sample-verified nativeMs=%lld actualEndMs=%lld",
                          sequence ?? -1, nativeStart ?? -1, actualEnd ?? -1)
                    #endif
                }
                #if DEBUG
                SabrSampleTimingProbe.logEvidence(
                    track: "audio", itag: choice.audio.itag, sequence: sequence,
                    metadataStartMs: segment.startMs, metadataDurationMs: segment.durationMs,
                    nativeStartMs: nativeStart, resolvedStartMs: resolved.startMs,
                    priorSampleEndMs: previousSampleEnd, actualEndMs: actualEnd,
                    corrected: resolved.corrected
                )
                #endif
                pendingAudio.append(contentsOf: samples)
                previousAACSequence = sequence
                try coverage.acceptAudio(SabrSampleTimingProbe.measuredFragment(
                    segment, startMs: resolved.startMs, actualEndMs: actualEnd
                ))
                seen.insert(key)
            }
            for segment in SabrSequenceOrder.ordered(video.segments) {
                try Task.checkCancellation()
                let key = "v:\(segment.url)"
                guard !seen.contains(key) else { continue }
                if let cutoff = spliceVideoBeforeMs,
                   segment.durationMs > 0, segment.startMs >= 0,
                   segment.startMs <= Int64.max - segment.durationMs,
                   cutoff <= Int64.max - 40,
                   segment.startMs + segment.durationMs <= cutoff + 40 {
                    // Native PTS is commonly 20ms ahead of rounded SABR
                    // metadata. This GOP is ALREADY in the old native
                    // renderer: do not submit hidden duplicate H.264 frames
                    // or replay a stale keyframe in the same CoreMedia clock.
                    #if DEBUG
                    NSLog("TypeType SABR EARLY skip-old-video-gop seq=%d metadataEndMs=%lld oldQueuedEndMs=%lld",
                          SabrSequenceOrder.sequence(segment.url) ?? -1,
                          segment.startMs + segment.durationMs, cutoff)
                    #endif
                    seen.insert(key)
                    continue
                }
                let sid = responseSession, gen = responseGeneration
                #if DEBUG
                let readStarted = SabrConsoleDiagnostics.verbose ? ProcessInfo.processInfo.systemUptime : 0
                #endif
                let (bytes, videoBatch) = try await loadDecodedFragment(
                    cache: cache, service: service, url: segment.url,
                    sessionId: sid, itag: choice.video.itag, generation: gen
                ) { bytes in
                    try await SabrDirectMP4Reader.compressedSeekVideo(
                        initialization: videoInit, fragment: bytes,
                        presentationStartMs: spliceVideoBeforeMs ??
                            (presentationStartMs > start ? presentationStartMs : nil),
                        softwareVP9: softwareVP9
                    )
                }
                try Task.checkCancellation()
                // Publish a single stable source rate per representation, even
                // for native fMP4. It describes the stream, not the display.
                if sourceRates[choice.video.itag] == nil, let rate = videoBatch.sourceFPS,
                   SabrFrameRate.label(rate) != nil {
                    sourceRates[choice.video.itag] = rate
                    updateSelectionDescription(choice)
                    #if DEBUG
                    NSLog("TypeType SABR SOURCE-FPS itag=%d fps=%.3f", choice.video.itag, rate)
                    #endif
                }
                let rawSamples = videoBatch.buffers
                if let rapMs = videoBatch.selectedRAPMs,
                   !isInitialized, !hasQueuedFirstVideo,
                   let pendingEnd = SabrSampleTimingProbe.actualEndMs(pendingVideo),
                   pendingEnd <= presentationStartMs,
                   pendingEnd <= rapMs {
                    // A newer RAP supersedes older unsubmitted preroll GOPs.
                    // Never touch samples that the renderer already owns.
                    pendingVideo.removeAll()
                }
                #if DEBUG
                if let rapMs = videoBatch.selectedRAPMs,
                   SabrConsoleDiagnostics.verbose {
                    NSLog("TypeType SABR SEEK-RAP candidateMs=%lld targetMs=%lld",
                          rapMs, presentationStartMs)
                }
                #endif
                #if DEBUG
                let readMs = SabrConsoleDiagnostics.verbose ? Int((ProcessInfo.processInfo.systemUptime - readStarted) * 1_000) : 0
                #endif
                let sequence = Int(URL(string: segment.url)?.lastPathComponent ?? "")
                #if DEBUG
                if SabrConsoleDiagnostics.verbose, readMs >= 40 {
                    let now = Int64(max(0, playbackSeconds() * 1_000))
                    NSLog("TypeType SABR DEMUX track=video seq=%d elapsedMs=%d samples=%d clockMs=%lld audioAheadMs=%lld videoAheadMs=%lld",
                          sequence ?? -1, readMs, rawSamples.count, now,
                          queuedAudioEndMs - now, queuedVideoEndMs - now)
                }
                #endif
                // WebM reports its original cluster/block presentation
                // origin before seek trimming. fMP4 continues to use tfdt.
                let nativeStart = videoBatch.nativeStartMs ?? SabrMP4NativeTiming.decodeStartMs(
                    initialization: videoInit, fragment: bytes
                )
                let previousSampleEnd = videoTimeline.lastActualEndMs
                guard let mediaStartMs = SabrRecoveredFragmentAnchor.startMs(
                    metadataStartMs: segment.startMs,
                    isRecovered: segment.durationMs == 1,
                    nativeDecodeStartMs: nativeStart,
                    priorSampleEndMs: previousSampleEnd
                ) else {
                    #if DEBUG
                    NSLog("TypeType SABR REPAIR stage=decoder track=video seq=%d outcome=noncontiguous nativeMs=%lld previousEndMs=%lld",
                          sequence ?? -1, nativeStart ?? -1, previousSampleEnd ?? -1)
                    #endif
                    throw SabrFailure.invalidResponse(
                        "SABR recovered media has noncontiguous native timestamps"
                    )
                }
                let resolved = videoTimeline.resolve(
                    sequence: sequence, metadataStartMs: mediaStartMs,
                    decodeStartMs: nativeStart
                )
                let nativeSampleStartMs = SabrSampleTimingProbe.actualStartMs(rawSamples)
                // Trimming to a later RAP in the fragment must retain its
                // native tfdt/trun times, not get snapped back to moof start.
                let keepNative = videoBatch.selectedRAPMs != nil ||
                    SabrDirectTimestampPolicy.preserveNative(
                        nativeStartMs: nativeSampleStartMs,
                        expectedStartMs: resolved.startMs,
                        previousActualEndMs: previousSampleEnd,
                        previousSequence: previousVideoSequence, sequence: sequence
                    )
                let samples = keepNative ? rawSamples : try SabrSampleTimeline.aligned(
                    rawSamples, segmentStartMs: resolved.startMs
                )
                #if DEBUG
                if let nativeSampleStartMs,
                   abs(Double(nativeSampleStartMs) - Double(resolved.startMs)) > 10 {
                    NSLog("TypeType SABR DIRECT-TIME track=video seq=%d nativeStartMs=%lld expectedStartMs=%lld previousEndMs=%lld preserved=%d",
                          sequence ?? -1, nativeSampleStartMs, resolved.startMs,
                          previousSampleEnd ?? -1, keepNative ? 1 : 0)
                }
                #endif
                guard !samples.isEmpty else {
                    throw SabrFailure.unsupported("SABR video segment contains no compressed samples")
                }
                let actualEnd = SabrSampleTimingProbe.actualEndMs(samples)
                #if DEBUG
                if SabrConsoleDiagnostics.verbose {
                    let integrity = SabrSampleIntegrity.inspect(samples)
                    SabrSampleIntegrity.logAnomalies(
                        integrity, track: "video", sequence: sequence,
                        fragmentBytes: bytes.count, thresholdMs: 150
                    )
                    if let audioGap = recentAudioGap,
                       let videoGap = integrity.largestGap,
                       videoGap.lengthMs >= 150,
                       SabrSampleIntegrity.coincident(audioGap, videoGap) {
                        NSLog("TypeType SABR MEDIA-INTEGRITY correlated audioGapMs=%lld videoGapMs=%lld atMs=%lld",
                              audioGap.lengthMs, videoGap.lengthMs,
                              videoGap.startMs)
                    }
                }
                #endif
                videoTimeline.recordActualEndMs(actualEnd)
                if segment.durationMs == 1 {
                    #if DEBUG
                    NSLog("TypeType SABR REPAIR stage=decoder track=video seq=%d outcome=sample-verified nativeMs=%lld actualEndMs=%lld",
                          sequence ?? -1, nativeStart ?? -1, actualEnd ?? -1)
                    #endif
                }
                #if DEBUG
                SabrSampleTimingProbe.logEvidence(
                    track: "video", itag: choice.video.itag, sequence: sequence,
                    metadataStartMs: segment.startMs, metadataDurationMs: segment.durationMs,
                    nativeStartMs: nativeStart, resolvedStartMs: resolved.startMs,
                    priorSampleEndMs: previousSampleEnd, actualEndMs: actualEnd,
                    corrected: resolved.corrected
                )
                #endif
                pendingVideo.append(contentsOf: samples)
                previousVideoSequence = sequence
                try coverage.acceptVideo(SabrSampleTimingProbe.measuredFragment(
                    segment, startMs: resolved.startMs, actualEndMs: actualEnd
                ))
                seen.insert(key)
                // Feed the A/V common prefix immediately after this video
                // fragment, rather than extracting the entire ~28-second
                // window while both hardware renderer queues drain.
                try await enqueueReadyPrefix(
                    audio: &pendingAudio, video: &pendingVideo,
                    commonEndMs: coverage.safeEndMs, startMs: presentationStartMs,
                    softwareDecoder: softwareDecoder, prepared: prepared
                )
            }

            // Also drain audio-only advancement if video samples were
            // already pending from an earlier window.
            try await enqueueReadyPrefix(
                audio: &pendingAudio, video: &pendingVideo,
                commonEndMs: coverage.safeEndMs, startMs: presentationStartMs,
                softwareDecoder: softwareDecoder, prepared: prepared
            )

            try Task.checkCancellation()
            // The prepared queue advances positionMs on *joint feeder
            // completion*, never on demux/parse completion.
            if prepared == nil { positionMs = coverage.safeEndMs }
            if response.endOfStream == true {
                // Both feeders drain all accepted prefixes before EOS is
                // presented; this is a validated media end, not the disk edge.
                return durationMs > 0 ? min(durationMs, coverage.safeEndMs) : coverage.safeEndMs
            }
            if prepared == nil {
                state = TVL10n.value(
                    !isInitialized ? "player.buffering" :
                        (prefersPause ? "player.paused" : "player.playing")
                )
            } else if !isInitialized {
                let nextState = TVL10n.value("player.buffering")
                if state != nextState { state = nextState }
            }
        }
        return nil
    }

    private func finishDirectPlayback(endMs: Int64, start: Int64) async throws {
        guard isInitialized else {
            throw SabrFailure.invalidResponse(
                "SABR stream ended without playable audio/video startup"
            )
        }
        // A complete *network* window is not the same as fully
        // presented media. Keep renderers running to the common A/V
        // end before displaying the finished state.
        if isInitialized && endMs > start {
            // Data downloaded to disk does not prove that the audio
            // and video render clock is advancing. A renderer that
            // stops draining at EOS must recover, not wait forever.
            var drain = SabrEndDrainMonitor()
            while true {
                try Task.checkCancellation()
                let time = playbackSeconds()
                guard time.isFinite, time >= 0 else {
                    throw SabrFailure.stalled("invalid media clock at end of stream")
                }
                if time * 1_000 >= Double(endMs) { break }
                if drain.isStalled(
                    positionMs: Int64(min(time * 1_000, Double(Int64.max / 2))),
                    paused: prefersPause
                ) {
                    throw SabrFailure.stalled("media clock stalled before end of stream")
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            synchronizer.setRate(0, time: synchronizer.currentTime())
            isPlaying = false
            recordProgress(force: true)
        }
        TVPlaybackPresenceReporter.shared.stop(owner: presenceOwner)
        presenceReported = false
        state = TVL10n.value("player.end")
        playbackFinished = true
        refreshRemotePlayback()
    }

    /// If the raw mailbox is temporarily empty but prepared prefixes remain,
    /// the existing per-track feeders own progress. Only check for a missing
    /// buffer when there is no prepared work left (same as the old serial path).
    private func pauseForMissingPreparedMedia(_ prepared: SabrPreparedPrefixQueue<CMSampleBuffer>?) {
        guard prepared?.isEmpty != false else { return }
        pauseForEmptyBufferIfNeeded()
    }

    private func feedPreparedPrefixes(
        _ prepared: SabrPreparedPrefixQueue<CMSampleBuffer>,
        track: MP4TrackKind, startMs: Int64,
        softwareDecoder: SabrVP9SoftwareDecoder
    ) async throws {
        while let batch = try await prepared.next(track) {
            try Task.checkCancellation()
            #if DEBUG
            if SabrConsoleDiagnostics.verbose {
                if track == .audio { audioDiagnostics.beginAudioPrefix() }
                else { audioDiagnostics.beginVideoPrefix() }
                let clockMs = playbackSeconds() * 1_000
                NSLog("TypeType SABR PREFIX-FEED phase=begin id=%d track=%@ endMs=%lld batches=%d clockMs=%.1f audioAheadMs=%.1f videoAheadMs=%.1f",
                      batch.id, track == .audio ? "audio" : "video", batch.endMs,
                      batch.samples.count, clockMs, Double(queuedAudioEndMs) - clockMs,
                      Double(queuedVideoEndMs) - clockMs)
            }
            #endif
            if track == .audio {
                try await feedNativeAudio(batch.samples, startMs: startMs)
            } else {
                try await feedNativeVideo(batch.samples, startMs: startMs,
                                          softwareDecoder: softwareDecoder)
            }
            try Task.checkCancellation()
            #if DEBUG
            if SabrConsoleDiagnostics.verbose {
                let clockMs = playbackSeconds() * 1_000
                NSLog("TypeType SABR PREFIX-FEED phase=end id=%d track=%@ endMs=%lld clockMs=%.1f audioAheadMs=%.1f videoAheadMs=%.1f",
                      batch.id, track == .audio ? "audio" : "video", batch.endMs,
                      clockMs, Double(queuedAudioEndMs) - clockMs,
                      Double(queuedVideoEndMs) - clockMs)
            }
            #endif
            if let confirmedEnd = prepared.complete(track, id: batch.id) {
                if confirmedEnd != positionMs { positionMs = confirmedEnd }
            }
        }
    }

    /// Submit the maximum verified common A/V prefix as soon as it exists.
    /// With software VP9, also release an already-demuxed AAC batch that
    /// starts before the common end, to avoid starving the audio renderer
    /// while video drains. Only the renderer owns the presentation clock;
    /// shared coverage, seek and recovery boundaries are unchanged.
    private func enqueueReadyPrefix(audio pendingAudio: inout [CMSampleBuffer],
                                    video pendingVideo: inout [CMSampleBuffer],
                                    commonEndMs: Int64, startMs: Int64,
                                    softwareDecoder: SabrVP9SoftwareDecoder?,
                                    prepared: SabrPreparedPrefixQueue<CMSampleBuffer>?) async throws {
        let audioCount = SabrSampleWindow.prefixCount(
            pendingAudio, endingBeforeMs: commonEndMs,
            allowCrossingAudioBatch: softwareDecoder != nil
        )
        let videoCount = SabrSampleWindow.prefixCount(
            pendingVideo, endingBeforeMs: commonEndMs
        )
        guard audioCount > 0 || videoCount > 0 else { return }
        // Both tracks must be ready beyond the seek target before the new
        // clock starts, or we may freeze on pre-target reference frames.
        if !isInitialized && commonEndMs <= startMs + 250 { return }
        guard isInitialized || (audioCount > 0 && videoCount > 0) else { return }
        let audioReady = Array(pendingAudio.prefix(audioCount))
        let videoPrefix = pendingVideo.prefix(videoCount)
        let videoReady: [CMSampleBuffer]
        if softwareDecoder != nil && !isInitialized && !hasQueuedFirstVideo {
            let first = SabrVP9SoftwareDecoder.seekPrefixStart(in: videoPrefix, targetMs: startMs)
            #if DEBUG
            if first > videoPrefix.startIndex {
                NSLog("TypeType VP9 LIBVPX seek-skip packets=%d", first - videoPrefix.startIndex)
            }
            #endif
            videoReady = Array(videoPrefix[first...])
        } else {
            videoReady = Array(videoPrefix)
        }
        if let prepared, isInitialized {
            let id = try await prepared.offer(audio: audioReady, video: videoReady,
                                              endMs: commonEndMs)
            try Task.checkCancellation()
            #if DEBUG
            if SabrConsoleDiagnostics.verbose {
                let clockMs = playbackSeconds() * 1_000
                NSLog("TypeType SABR PREFIX-PREPARED id=%d commonEndMs=%lld clockMs=%.1f audioAheadMs=%.1f videoAheadMs=%.1f audioBatches=%d videoPackets=%d outstanding=%d",
                      id, commonEndMs, clockMs, Double(queuedAudioEndMs) - clockMs,
                      Double(queuedVideoEndMs) - clockMs, audioReady.count,
                      videoReady.count, prepared.outstandingCount)
            }
            #else
            _ = id
            #endif
            pendingAudio.removeFirst(audioCount)
            pendingVideo.removeFirst(videoCount)
            return
        }
        #if DEBUG
        let prefixEpoch = playbackEpoch
        if SabrConsoleDiagnostics.verbose {
            audioDiagnostics.beginPrefix()
            let prefixClock = playbackSeconds() * 1_000
            let audioFirst = audioReady.first.flatMap { SabrAudioFeedDiagnostics.sampleTimes($0).start }
            let audioLast = audioReady.last.flatMap { SabrAudioFeedDiagnostics.sampleTimes($0).end }
            let nextAudio = pendingAudio.dropFirst(audioCount).first.flatMap {
                SabrAudioFeedDiagnostics.sampleTimes($0).start
            }
            NSLog("TypeType SABR PREFIX-BOUNDARY phase=begin prefix=%d commonEndMs=%lld clockMs=%.1f audioAheadMs=%.1f videoAheadMs=%.1f audioFirstMs=%.3f audioLastEndMs=%.3f nextHeldAudioMs=%.3f audioBatches=%d videoPackets=%d pendingAudioAfter=%d pendingVideoAfter=%d epoch=%llu",
                  audioDiagnostics.prefix, commonEndMs, prefixClock,
                  Double(queuedAudioEndMs) - prefixClock, Double(queuedVideoEndMs) - prefixClock,
                  audioFirst ?? -1, audioLast ?? -1, nextAudio ?? -1, audioCount, videoReady.count,
                  pendingAudio.count - audioCount, pendingVideo.count - videoCount, playbackEpoch)
        }
        #endif
        try await enqueueInterleaved(
            audio: audioReady, video: videoReady, startMs: startMs,
            softwareDecoder: softwareDecoder
        )
        #if DEBUG
        if SabrConsoleDiagnostics.verbose, playbackEpoch == prefixEpoch, !Task.isCancelled {
            logPrefixPhase("end")
        }
        #endif
        try Task.checkCancellation()
        // Synchronous startup: both feeders completed this common prefix
        // before ownership passes to the independent queue workers.
        if prepared != nil, positionMs != commonEndMs { positionMs = commonEndMs }
        pendingAudio.removeFirst(audioCount)
        pendingVideo.removeFirst(videoCount)
    }

    /// Feed audio/video independently: video renderer backpressure must not
    /// starve audio when compressed media is already available.
    private func enqueueInterleaved(audio: [CMSampleBuffer], video: [CMSampleBuffer],
                                    startMs: Int64,
                                    softwareDecoder: SabrVP9SoftwareDecoder?) async throws {
        if let softwareDecoder {
            // Propagate a decoder failure immediately, even when the audio
            // queue is full. Cancel both feeders before flushing/retrying.
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.feedNativeAudio(audio, startMs: startMs) }
                group.addTask {
                    try await self.feedNativeVideo(video, startMs: startMs,
                                                   softwareDecoder: softwareDecoder)
                }
                do {
                    while try await group.next() != nil {}
                } catch {
                    group.cancelAll()
                    throw error
                }
            }
            return
        }
        // Both jobs are @MainActor-isolated for renderer state safety, but
        // proceed independently whenever either awaits its ready callback.
        // This is cooperative concurrency rather than two busy loops.
        async let audioDelivery: Void = feedNativeAudio(audio, startMs: startMs)
        async let videoDelivery: Void = feedNativeVideo(video, startMs: startMs)
        try await audioDelivery
        try await videoDelivery
    }

    private func feedNativeAudio(_ buffers: [CMSampleBuffer],
                                 startMs: Int64) async throws {
        for sample in buffers {
            try Task.checkCancellation()
            #if DEBUG
            let verbose = SabrConsoleDiagnostics.verbose
            let waitStarted = verbose ? ProcessInfo.processInfo.systemUptime : 0
            #endif
            try await SabrNativeRendererReadiness.waitUntilReady(audioRenderer)
            try Task.checkCancellation()
            guard audioRenderer.status != .failed else {
                #if DEBUG
                let underlying = audioRenderer.error.map { $0 as NSError }
                NSLog("TypeType SABR AUDIO-ERROR domain=%@ code=%d clockMs=%.1f",
                      underlying?.domain ?? "unknown", underlying?.code ?? 0, playbackSeconds() * 1_000)
                #endif
                throw SabrFailure.stalled("native audio renderer failed")
            }
            #if DEBUG
            let needsClock = collectRendererHUDDiagnostics || verbose
            #else
            let needsClock = collectRendererHUDDiagnostics
            #endif
            let runningClock = needsClock && isInitialized && !prefersPause &&
                !bufferingClockPaused && synchronizer.rate > 0
            let clockMs: Double? = runningClock
                ? CMTimeGetSeconds(synchronizer.currentTime()) * 1_000 : nil
            #if DEBUG
            let submittedAt = verbose ? ProcessInfo.processInfo.systemUptime : 0
            let audioBefore = queuedAudioEndMs
            let videoBefore = queuedVideoEndMs
            let ready = verbose && audioRenderer.isReadyForMoreMediaData
            #endif
            audioRenderer.enqueue(sample)
            if collectRendererHUDDiagnostics, let clockMs,
               SabrRendererHUDSnapshot.isLateSubmission(
                   firstPTSMs: CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample)) * 1_000,
                   clockMs: clockMs
               ) {
                lateAudioBatches += 1
            }
            #if DEBUG
            if let cutoff = spliceAwaitingAudioAfterMs,
               let end = SabrSampleTimingProbe.actualEndMs([sample]),
               end > cutoff {
                let first = SabrSampleTimingProbe.actualStartMs([sample]) ?? -1
                let clockMs = max(0, Int64(playbackSeconds() * 1_000))
                NSLog("TypeType SABR EARLY first-audio-enqueued firstMs=%lld endMs=%lld cutMs=%lld clockMs=%lld previousQueuedMs=%lld",
                      first, end, cutoff, clockMs, queuedAudioEndMs)
                spliceAwaitingAudioAfterMs = nil
            }
            if !hasQueuedFirstAudio { noteStartup(.audioQueued) }
            #endif
            noteQueuedMedia(.audio, sample: sample)
            hasQueuedFirstAudio = true
            startDirectClockIfReady(at: startMs)
            #if DEBUG
            if verbose {
                let times = SabrAudioFeedDiagnostics.sampleTimes(sample)
                let waitedMs = (submittedAt - waitStarted) * 1_000
                let observation = audioDiagnostics.record(
                    startMs: times.start, endMs: times.end, clockMs: clockMs,
                    waitMs: waitedMs, packets: CMSampleBufferGetNumSamples(sample),
                    ready: ready, uptime: submittedAt)
                if observation.reportTiming {
                    NSLog("TypeType SABR AUDIO-PTS-GAP prefix=%d startMs=%.3f endMs=%.3f deltaMs=%+.3f clockMs=%.1f",
                          audioDiagnostics.prefix, times.start ?? -1, times.end ?? -1,
                          observation.deltaMs ?? 0, clockMs ?? -1)
                }
                if observation.reportDeadline, let clockMs {
                    NSLog("TypeType SABR AUDIO-ENQUEUE-LATE prefix=%d clockMs=%.1f startMs=%.3f endMs=%.3f leadMs=%.1f waitMs=%.1f audioAheadBeforeMs=%.1f videoAheadBeforeMs=%.1f cacheAheadMs=%.1f ready=%d late=%d",
                          audioDiagnostics.prefix, clockMs, times.start ?? -1, times.end ?? -1,
                          observation.leadMs ?? 0, waitedMs, Double(audioBefore) - clockMs,
                          Double(videoBefore) - clockMs, Double(cachedThroughMs) - clockMs, ready ? 1 : 0,
                          (observation.leadMs ?? 0) < 0 ? 1 : 0)
                    if waitedMs >= 40 {
                        NSLog("TypeType SABR AUDIO-WAIT prefix=%d clockMs=%.1f elapsedMs=%.1f leadMs=%.1f ready=%d",
                              audioDiagnostics.prefix, clockMs, waitedMs, observation.leadMs ?? 0, ready ? 1 : 0)
                    }
                }
            }
            #endif
        }
        #if DEBUG
        if SabrConsoleDiagnostics.verbose, !Task.isCancelled {
            audioDiagnostics.finishAudio()
            logPrefixPhase("audio-done")
        }
        #endif
    }

    private func feedNativeVideo(_ buffers: [CMSampleBuffer],
                                 startMs: Int64,
                                 softwareDecoder: SabrVP9SoftwareDecoder? = nil) async throws {
        let renderer = videoLayer.sampleBufferRenderer
        var index = 0
        while index < buffers.count {
            try Task.checkCancellation()
            // Hidden seek references do not occupy renderer slots. Decode
            // them in small batches on the codec queue; keep exact PTS.
            if let softwareDecoder, !hasQueuedFirstVideo {
                let end = SabrVP9SoftwareDecoder.hiddenPrefixEnd(
                    in: buffers, from: index, discardBeforeMs: startMs)
                if end > index {
                    try await softwareDecoder.decodePreroll(
                        buffers[index..<end], discardBeforeMs: startMs)
                    index = end
                    continue
                }
            }
            let sample = buffers[index]
            index += 1
            #if DEBUG
            let spliceVideoEnqueueStart = (SabrConsoleDiagnostics.verbose || spliceAwaitingVideoAfterMs != nil)
                ? ProcessInfo.processInfo.systemUptime : 0
            let waitingSince = spliceVideoEnqueueStart
            #endif
            try await SabrNativeRendererReadiness.waitUntilReady(renderer)
            try Task.checkCancellation()
            guard renderer.status != .failed else {
                #if DEBUG
                NSLog("TypeType CODEC RENDERER-ERROR codec=%@ underlying=%@",
                      selection?.video.codec ?? "unknown",
                      renderer.error.map { SabrCodecDiagnostics.originalError($0) } ?? "none")
                #endif
                throw SabrFailure.stalled("native video renderer failed")
            }
            #if DEBUG
            if SabrConsoleDiagnostics.verbose {
                let waitedMS = Int(
                    (ProcessInfo.processInfo.systemUptime - waitingSince) * 1_000
                )
                if waitedMS > 0 {
                    maxVideoReadyWaitMs = max(maxVideoReadyWaitMs, waitedMS)
                    videoReadyWaits += 1
                }
            }
            #endif
            let rendered: CMSampleBuffer
            var decodeMs = 0.0
            if let softwareDecoder {
                var decoded: CMSampleBuffer?
                var blockedSince: Double?
                decodePacket: while true {
                    try Task.checkCancellation()
                    let measured = try await softwareDecoder.decodeTimed(sample, discardBeforeMs: startMs)
                    decodeMs = measured.milliseconds
                    switch measured.output {
                    case .frame(let frame):
                        decoded = frame
                        break decodePacket
                    case .skipped:
                        break decodePacket
                    case .backpressure:
                        // The pool did not consume this access unit. A fixed
                        // allocation limit bounds decoded video independently
                        // from the large compressed disk cache.
                        let now = ProcessInfo.processInfo.systemUptime
                        if !isInitialized || (!prefersPause && !bufferingClockPaused) {
                            if blockedSince == nil { blockedSince = now }
                            if let blockedSince, now - blockedSince > 3 {
                                throw SabrFailure.stalled("libvpx NV12 pool stalled")
                            }
                        } else { blockedSince = nil }
                        guard renderer.status != .failed else {
                            throw SabrFailure.stalled("libvpx video renderer failed")
                        }
                        try await Task.sleep(nanoseconds: 8_000_000)
                    }
                }
                try Task.checkCancellation()
                guard let decoded else { continue } // invisible/preroll only
                rendered = decoded
            } else {
                rendered = sample
            }
            // Measure after decoding and any renderer/pool wait, immediately
            // before submission. No additional clock reads without diagnostics.
            #if DEBUG
            let verbose = SabrConsoleDiagnostics.verbose
            let needsClock = collectRendererHUDDiagnostics || verbose
            #else
            let needsClock = collectRendererHUDDiagnostics
            #endif
            let lateFrame: Bool
            if needsClock, isInitialized, !prefersPause, !bufferingClockPaused,
               synchronizer.rate > 0 {
                lateFrame = SabrRendererHUDSnapshot.isLateVideoFrame(
                    presentationMs: CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(rendered)) * 1_000,
                    clockMs: CMTimeGetSeconds(synchronizer.currentTime()) * 1_000,
                    displayFromMs: startMs,
                    isHidden: softwareDecoder == nil &&
                        ((CMSampleBufferGetSampleAttachmentsArray(rendered,
                            createIfNecessary: false) as? [NSDictionary])?.first?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool == true)
                )
            } else {
                lateFrame = false
            }
            renderer.enqueue(rendered)
            if lateFrame {
                if collectRendererHUDDiagnostics { lateVideoFrames += 1 }
                #if DEBUG
                if verbose { lateVideoFramesInInterval += 1 }
                #endif
            }
            let sampleEndMs = SabrSampleTimingProbe.actualEndMs([sample])
            #if DEBUG
            if let cutoff = spliceAwaitingVideoAfterMs,
               let end = sampleEndMs,
               end > cutoff {
                let first = SabrSampleTimingProbe.actualStartMs([sample]) ?? -1
                let clockMs = max(0, Int64(playbackSeconds() * 1_000))
                NSLog("TypeType SABR EARLY first-video-enqueued firstMs=%lld endMs=%lld cutMs=%lld clockMs=%lld previousQueuedMs=%lld rendererWaitMs=%d",
                      first, end, cutoff, clockMs, queuedVideoEndMs,
                      Int((ProcessInfo.processInfo.systemUptime - spliceVideoEnqueueStart) * 1_000))
                spliceAwaitingVideoAfterMs = nil
            }
            if !hasQueuedFirstVideo { noteStartup(.videoQueued) }
            #endif
            TVHardwareDiagnostics.shared.recordNativeRendererSample(sample, softwareDecoder: softwareDecoder != nil ? "libvpx" : nil)
            if let endMs = sampleEndMs {
                noteQueuedTime(.video, seconds: Double(endMs) / 1_000)
                hasQueuedFirstVideo = true
            }
            #if DEBUG
            if SabrConsoleDiagnostics.verbose {
                videoSamplesDelivered += CMSampleBufferGetNumSamples(sample)
            }
            #endif
            if softwareDecoder != nil, isInitialized,
               evaluateVP9Performance(frame: rendered, decodeMs: decodeMs) {
                throw CancellationError()
            }
            startDirectClockIfReady(at: startMs)
        }
        #if DEBUG
        if SabrConsoleDiagnostics.verbose, !Task.isCancelled {
            audioDiagnostics.finishVideo()
            logPrefixPhase("video-done")
        }
        #endif
    }

    /// The caller is the current playback consumer. An actual downgrade
    /// starts a new epoch just like a quality change, cancelling this one.
    private func evaluateVP9Performance(frame: CMSampleBuffer, decodeMs: Double) -> Bool {
        guard !prefersPause, !bufferingClockPaused, isPlaying else {
            vp9Load = SabrVP9LoadMonitor()
            return false
        }
        let frameMs = CMTimeGetSeconds(CMSampleBufferGetDuration(frame)) * 1_000
        let audioEnd = queuedAudioEndMs, videoEnd = queuedVideoEndMs, cacheEnd = cachedThroughMs
        let clock = synchronizer
        guard let window = vp9Load.record(decodeMs: decodeMs, frameMs: frameMs, headroom: {
            let time = CMTimeGetSeconds(clock.currentTime())
            guard time.isFinite, time >= 0, time < Double(Int64.max / 1_000) else { return (0, 0, 0) }
            let now = Int64(time * 1_000)
            return (videoEnd - now, audioEnd - now, cacheEnd - now)
        }) else { return false }
        #if DEBUG
        if SabrConsoleDiagnostics.verbose {
            NSLog("TypeType VP9 LOAD ratio=%.3f strained=%d", window.load, window.consecutive)
        }
        #endif
        guard window.overloaded, fixedVideoItag == nil, requestedVideoItag == nil,
              pendingSeekTargetMs == nil, pendingAudioSwitch == nil, !isLivePlayback,
              let choice = selection, let height = choice.video.height, height > 1,
              let api = currentAPI, let video = currentVideo,
              let bootstrap = reusableBootstrap(api: api, video: video) else { return false }
        let options = HardwareCodec.candidates(from: bootstrap, maxHeight: height - 1,
                                               allowIntegratedVP9: SabrDecoderMode.current.allowIntegratedVP9)
        guard !options.isEmpty else { return false }
        let time = playbackSeconds()
        guard time.isFinite, time >= 0, time < Double(Int64.max / 1_000) else { return false }
        let position = Int64(time * 1_000)
        let previous = formatLabel(choice.video)
        #if DEBUG
        NSLog("TypeType VP9 LOAD downgrade itag=%d positionMs=%lld ratio=%.3f",
              choice.video.itag, position, window.load)
        #endif
        prepareStart(api: api, video: video, positionMs: position, reusing: nil,
                     initialBootstrap: bootstrap)
        // MainActor: these assignments precede the new playback task's run.
        automaticHeightLimit = height - 1
        performanceFallbackFrom = previous
        return true
    }

    private func startDirectClockIfReady(at startMs: Int64) {
        guard !isInitialized, hasQueuedFirstAudio && hasQueuedFirstVideo else {
            return
        }
        synchronizer.setRate(
            prefersPause ? 0 : 1,
            time: CMTime(value: startMs, timescale: 1_000)
        )
        isInitialized = true
        isPlaying = !prefersPause
        if let previous = performanceFallbackFrom, let selection {
            performanceFallbackFrom = nil
            let next = formatLabel(selection.video)
            postPlayerNotice(String(format: TVL10n.value("player.automaticQualitySwitch"),
                                    previous, next, TVL10n.value("player.decoderOverload")))
            #if DEBUG
            NSLog("TypeType VP9 LOAD notice=shown old=%@ new=%@", previous, next)
            #endif
        }
        if let failedManualFormat, let selection {
            let activeFormat = "\(SabrVideoCodecFamily(codec: selection.video.codec)?.title ?? selection.video.codec) \(selection.video.height ?? 0)p"
            qualityFallbackNotice = String(
                format: TVL10n.value("player.qualityFallback"),
                failedManualFormat, activeFormat
            )
            postPlayerNotice(qualityFallbackNotice!)
            self.failedManualFormat = nil
        }
        #if DEBUG
        if usesSoftwareVP9 {
            NSLog("TypeType VP9 LIBVPX clock-start mode=%@ elapsedMs=%d targetMs=%lld",
                  startupMode, Int((ProcessInfo.processInfo.systemUptime - startupStartedUptime) * 1_000),
                  startMs)
        }
        if SabrConsoleDiagnostics.verbose {
            startCodecDisplayProbe()
            NSLog("TypeType SABR AUDIO-DIAGNOSTICS enabled=1 videoItag=%d audioItag=%d decoder=%@ epoch=%llu",
                  currentVideoItag ?? -1, currentAudioItag ?? -1,
                  usesSoftwareVP9 ? "libvpx" : "native", playbackEpoch)
            startRendererProbe()
            if startupMetrics.elapsedMs(for: .clockStarted) == nil {
                noteStartup(.clockStarted)
                logStartup("clock-started")
                startStartupDisplayProbe()
            }
        }
        #endif
        state = TVL10n.value(
            prefersPause ? "player.paused" : "player.playing"
        )
        if !presenceReported, let api = currentAPI, let video = currentVideo {
            TVPlaybackPresenceReporter.shared.start(
                owner: presenceOwner, api: api, video: video,
                positionMs: max(0, Int64(playbackSeconds() * 1_000)),
                paused: prefersPause
            )
            presenceReported = true
        }
        recordProgress(started: !hasRecordedHistory, force: true)
        hasRecordedHistory = true
        #if DEBUG
        NSLog("TypeType SABR DIRECT-FEED independent audio/video started")
        #endif
    }


}
