import Foundation

/// Tracks completed SABR downloads without ever advertising a later
/// fragment ahead of an earlier missing sequence on the same track.
struct SabrPrefetchDelivery {
    private let audio: [SabrFragment]
    private let video: [SabrFragment]
    private var ready: Set<String> = []
    private var sent: Set<String> = []

    init(audio: [SabrFragment], video: [SabrFragment]) {
        self.audio = SabrSequenceOrder.ordered(audio)
        self.video = SabrSequenceOrder.ordered(video)
    }

    mutating func completed(_ batch: [SabrMediaReference])
        -> (audio: [SabrFragment], video: [SabrFragment]) {
        for part in batch { ready.insert(part.url) }
        return (takeReadyPrefix(audio), takeReadyPrefix(video))
    }

    private mutating func takeReadyPrefix(_ fragments: [SabrFragment]) -> [SabrFragment] {
        var newlyAvailable: [SabrFragment] = []
        for part in fragments {
            guard ready.contains(part.url) else { break }
            if sent.insert(part.url).inserted { newlyAvailable.append(part) }
        }
        return newlyAvailable
    }
}

/// Policy for compressed media held locally, independent from decoded frame
/// backpressure. The server is allowed to deliver fewer segments than requested.
enum SabrLookaheadPolicy {
    static let maxQueuedWindows = 12

    /// The Go server pumps sequentially and evicts old server media as the
    /// discovery cursor advances. Local compressed media is independent of
    /// the server's short lead window; budget it against the Apple TV disk.
    static func targetMilliseconds(_ settings: SabrBufferSettings,
                                   videoBitrate: Int?,
                                   audioBitrateKbps: Int? = nil) -> Int64 {
        let goal = Int64(settings.forwardMilliseconds)
        // Unknown bitrate is bounded by the actual forward-byte guard below,
        // not an arbitrary twelve-second cap.
        guard let videoBitrate, videoBitrate > 0 else { return goal }
        let audioBits = Double(max(1, audioBitrateKbps ?? 256)) * 1_000
        let rate = Double(videoBitrate) + audioBits
        // Reserve space for retained past media, VBR bursts and whole fragments.
        let budgetBits = Double(settings.cacheMiB) * 1_048_576 * 8 * 0.65
        let estimatedMs = min(Double(goal), budgetBits / rate * 1_000)
        return max(1_000, Int64(estimatedMs))
    }

    /// The local forward target is NOT the server's per-request window size.
    /// Walk short windows sequentially; don't ask Go to retain minutes of media.
    static func windowMilliseconds(normalGoalMs: Int64) -> Int64 {
        min(20_000, max(1_000, normalGoalMs))
    }

    /// Progressive delivery may publish several metadata batches per window.
    /// Twelve batches used to throttle a large disk cache behind the renderer.
    /// Keep a finite metadata-only queue sized to the configured VOD duration.
    static func mailboxCapacity(_ settings: SabrBufferSettings) -> Int {
        settings.forwardSeconds < 30 ? maxQueuedWindows :
            max(maxQueuedWindows, settings.forwardSeconds * 2 + maxQueuedWindows)
    }

    /// Ask for four seconds of presentation media, plus decoder preroll,
    /// for the first Go window only. The server still returns whole
    /// fragments and can return fewer while preparing. Never increase the
    /// user's normal bitrate-aware buffer limit.
    static func startupMilliseconds(normalGoalMs: Int64, transportStartMs: Int64,
                                    presentationStartMs: Int64) -> Int64 {
        let start = max(0, transportStartMs)
        let presentation = max(start, presentationStartMs)
        let preroll = min(SabrSeekPreroll.maximumMilliseconds, presentation - start)
        return min(max(1_000, normalGoalMs), 4_000 + preroll)
    }

    /// A producer-only session replacement may begin minutes ahead of
    /// the renderer. Its discovery cursor must never become the disk budget
    /// clock; doing so adds a second full lookahead and evicts useful media.
    static func budgetPlayhead(playbackSeconds: Double, transportStartMs: Int64,
                               continuingPlayback: Bool) -> Int64 {
        guard playbackSeconds.isFinite, playbackSeconds >= 0,
              playbackSeconds < Double(Int64.max) / 1_000 else {
            return max(0, transportStartMs)
        }
        let clockMs = Int64(playbackSeconds * 1_000)
        return continuingPlayback ? clockMs : max(transportStartMs, clockMs)
    }

    /// Keep mandatory splice metadata delivery possible even when the cache
    /// is full, but ask for only a minimal whole-fragment window at the
    /// current horizon instead of another normal twenty-second batch.
    static func spliceWindowMilliseconds(nominalGoalMs: Int64, playheadMs: Int64,
                                         requestPositionMs: Int64, targetMs: Int64) -> Int64 {
        let discoveryAhead = max(0, requestPositionMs - playheadMs)
        let remaining = max(1_000, targetMs - discoveryAhead)
        return min(max(1_000, nominalGoalMs), remaining)
    }

    static func shouldRequestMore(cachedThroughMs: Int64, playheadMs: Int64,
                                  targetMs: Int64, forwardBytes: Int = 0,
                                  capacityBytes: Int = 0) -> Bool {
        let ahead = max(0, cachedThroughMs - max(0, playheadMs))
        let goal = max(1_000, targetMs)
        // VBR or missing bitrate: use actual retained bytes as a second limit.
        // Leave headroom for the next whole fragment and the back cache.
        // Do not suppress recovery of an empty/discontinuous playable prefix.
        if capacityBytes > 0, forwardBytes >= capacityBytes * 65 / 100,
           ahead >= min(goal, 10_000) {
            return false
        }
        return ahead < goal
    }
}

/// Never jump the upstream SABR session past media that was not actually
/// downloaded for BOTH tracks. The playback clock may run ahead during a
/// renderer/network underrun; using it directly would skip the missing
/// segment and produce an unrecoverable timestamp gap.
enum SabrWindowRequestPosition {
    static func position(playheadMs: Int64, contiguousThroughMs: Int64) -> Int64 {
        min(max(0, playheadMs), max(0, contiguousThroughMs))
    }
}

/// Sequential VOD window discovery: the server's 'bufferedRanges' field is
/// NOT merely diagnostic. Its window builder treats a cached range covering
/// playerTimeMs as permission to advance directly to that range's end.
/// Supplying a multi-minute disk cache while the decoder has consumed only
/// the first window can therefore skip metadata windows and produce the
/// observable 20-25-second playback gap. Keep the discovery cursor at the
/// contiguous end of metadata windows we have actually delivered.
enum SabrSequentialWindowPolicy {
    static func requestPosition(first: Bool, startMs: Int64,
                                continuousEndMs: Int64) -> Int64 {
        first ? max(0, startMs) : max(0, continuousEndMs)
    }

    /// Let the server return the segment descriptors for the next window.
    /// The client still reuses the bytes in SabrFragmentCache by URL, without
    /// allowing its stored fragments to suppress important window metadata.
    static var advertisedRanges: [SabrBufferedRange] { [] }
}

/// Rebuild advertised SABR ranges only from fragments *currently on disk*.
/// A historic high-water mark is not proof that an evicted fragment is buffered.
enum SabrCachedRangePlanner {
    /// The local *lookahead* needs a playable frontier, not a byte-exact
    /// one. A stream may use adjacent SABR sequence numbers with a bounded
    /// PTS jump; use the same tolerance as the actual producer and decoder
    /// so cached-through cannot stall after successful playback admission.
    /// Without this, the lookahead is stuck at 24.391 forever and repeatedly
    /// fetches windows until the server hits its own 24 MiB throttle.
    ///
    /// Do not use these softened ranges in server bufferedRanges requests:
    /// those must still represent actually cached bytes. Do not bridge
    /// missing or unparseable sequence numbers.
    static func playableRanges(from fragments: [SabrMediaReference],
                               retainFromMs: Int64) -> [SabrBufferedRange] {
        struct Piece {
            var range: SabrBufferedRange
            var lastSequence: Int?
        }
        let earliest = max(0, retainFromMs)
        let prepared = fragments.compactMap { item -> (SabrBufferedRange, Int?)? in
            guard item.startMs >= 0, item.durationMs > 0,
                  item.startMs <= Int64.max - item.durationMs else { return nil }
            let end = item.startMs + item.durationMs
            let start = max(earliest, item.startMs)
            guard end > start else { return nil }
            let last = URL(string: item.url)?.lastPathComponent ?? ""
            let sequence = Int(last).flatMap { $0 > 0 ? $0 : nil }
            return (SabrBufferedRange(itag: item.itag, startMs: start, endMs: end),
                    sequence)
        }
        let sequencedTracks = Dictionary(grouping: prepared, by: { $0.0.itag })
            .mapValues { $0.allSatisfy { $0.1 != nil } }
        let ordered = prepared.sorted {
            if $0.0.itag != $1.0.itag { return $0.0.itag < $1.0.itag }
            if sequencedTracks[$0.0.itag] == true,
               let left = $0.1, let right = $1.1, left != right {
                return left < right
            }
            if $0.0.startMs != $1.0.startMs { return $0.0.startMs < $1.0.startMs }
            return $0.0.endMs < $1.0.endMs
        }
        var merged: [Piece] = []
        for (part, sequence) in ordered {
            if var previous = merged.last, previous.range.itag == part.itag {
                let touches = part.startMs <= previous.range.endMs
                let nextSequence = previous.lastSequence.flatMap { last in
                    last < Int.max && sequence == last + 1 ? true : nil
                } ?? false
                let allowedGap = nextSequence && part.startMs > previous.range.endMs &&
                    part.startMs - previous.range.endMs <=
                    SabrMediaGapPolicy.consecutiveSequenceToleranceMs
                if touches || allowedGap {
                    previous.range = SabrBufferedRange(
                        itag: part.itag,
                        startMs: min(previous.range.startMs, part.startMs),
                        endMs: max(previous.range.endMs, part.endMs))
                    previous.lastSequence = sequence
                    merged[merged.count - 1] = previous
                    continue
                }
            }
            merged.append(Piece(range: part, lastSequence: sequence))
        }
        return merged.map(\.range)
    }

    static func ranges(from fragments: [SabrMediaReference], retainFromMs: Int64) -> [SabrBufferedRange] {
        let earliest = max(0, retainFromMs)
        let ordered = fragments.compactMap { item -> SabrBufferedRange? in
            guard item.startMs >= 0, item.durationMs > 0,
                  item.startMs <= Int64.max - item.durationMs else { return nil }
            let end = item.startMs + item.durationMs
            let start = max(earliest, item.startMs)
            guard end > start else { return nil }
            return SabrBufferedRange(itag: item.itag, startMs: start, endMs: end)
        }.sorted {
            if $0.itag != $1.itag { return $0.itag < $1.itag }
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            return $0.endMs < $1.endMs
        }
        var merged: [SabrBufferedRange] = []
        for item in ordered {
            if let last = merged.last, last.itag == item.itag,
               item.startMs <= last.endMs {
                merged[merged.count - 1] = SabrBufferedRange(
                    itag: item.itag, startMs: last.startMs,
                    endMs: max(last.endMs, item.endMs)
                )
            } else {
                merged.append(item)
            }
        }
        return merged
    }

    static func cachedThrough(_ ranges: [SabrBufferedRange],
                              audioItag: Int, videoItag: Int,
                              positionMs: Int64) -> Int64 {
        min(trackThrough(ranges, itag: audioItag, positionMs: positionMs),
            trackThrough(ranges, itag: videoItag, positionMs: positionMs))
    }

    static func trackThrough(_ ranges: [SabrBufferedRange], itag: Int,
                             positionMs: Int64) -> Int64 {
        let position = max(0, positionMs)
        return ranges.filter {
            $0.itag == itag && $0.startMs <= position && $0.endMs > position
        }.map(\.endMs).max() ?? position
    }
}

/// UI-only view of time intervals actually retained for BOTH selected tracks.
/// The producer already has its merged playable ranges; intersect those
/// without walking the disk cache again, requesting media or bridging holes.
struct SabrTimelineBufferRange: Equatable {
    let startMs: Int64
    let endMs: Int64

    func fraction(durationMs: Int64) -> ClosedRange<Double>? {
        guard durationMs > 0 else { return nil }
        let start = max(0, min(durationMs, startMs))
        let end = max(0, min(durationMs, endMs))
        guard end > start else { return nil }
        return (Double(start) / Double(durationMs))...(Double(end) / Double(durationMs))
    }
}

enum SabrTimelineBufferCoverage {
    static func common(_ ranges: [SabrBufferedRange], audioItag: Int,
                       videoItag: Int) -> [SabrTimelineBufferRange] {
        guard audioItag != videoItag else { return [] }
        // Sequence-merged ranges need not arrive in media-time order. Make
        // chronological, nonoverlapping unions before the linear intersection.
        func merged(_ itag: Int) -> [SabrTimelineBufferRange] {
            let ordered = ranges.filter {
                $0.itag == itag && $0.startMs >= 0 && $0.endMs > $0.startMs
            }.sorted { $0.startMs < $1.startMs }
            var result: [SabrTimelineBufferRange] = []
            for range in ordered {
                if let last = result.last, range.startMs <= last.endMs {
                    result[result.count - 1] = SabrTimelineBufferRange(
                        startMs: last.startMs, endMs: max(last.endMs, range.endMs))
                } else {
                    result.append(SabrTimelineBufferRange(
                        startMs: range.startMs, endMs: range.endMs))
                }
            }
            return result
        }
        let audio = merged(audioItag)
        let video = merged(videoItag)
        var a = 0, v = 0
        var result: [SabrTimelineBufferRange] = []
        while a < audio.count && v < video.count {
            let start = max(audio[a].startMs, video[v].startMs)
            let end = min(audio[a].endMs, video[v].endMs)
            if end > start {
                result.append(SabrTimelineBufferRange(startMs: start, endMs: end))
            }
            if audio[a].endMs <= video[v].endMs { a += 1 }
            else { v += 1 }
        }
        return result
    }
}

/// Bounded, ordered handoff between the SABR network/cache producer and the
/// A/V decoder consumer. No completed window may silently disappear.
/// Poll waits are cancellation-aware and do not block the UI thread.
actor SabrWindowMailbox {
    private var windows: [SabrWindow] = []
    private var closed = false
    private var terminalError: Error?
    let capacity: Int

    init(capacity: Int = SabrLookaheadPolicy.maxQueuedWindows) {
        self.capacity = max(1, capacity)
    }

    var queuedCount: Int { windows.count }

    func offer(_ window: SabrWindow) async throws {
        while windows.count >= capacity && !closed {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        windows.append(window)
    }

    /// Optional heartbeat lets playback pause its shared A/V clock when the
    /// compressed-media queue is empty, while the server prepares the next
    /// SABR window. This prevents the audio clock running into a video gap.
    func next(onWait: (@Sendable () async -> Void)? = nil) async throws -> SabrWindow? {
        while windows.isEmpty {
            try Task.checkCancellation()
            if let terminalError { throw terminalError }
            if closed { return nil }
            if let onWait { await onWait() }
            try await Task.sleep(nanoseconds: 60_000_000)
        }
        return windows.removeFirst()
    }

    func finish(error: Error? = nil) {
        // The producer's original network/media error must not be replaced
        // by a late cancellation from another cleanup path.
        guard !closed else { return }
        terminalError = error
        closed = true
    }
}

/// Bounded, event-driven handoff of *validated compressed* A/V prefixes.
/// The software decoder's small pixel-buffer pool no longer determines when
/// the next fragment can be demuxed, or when already prepared audio can feed.
/// Only two prefixes may be outstanding (active + one lookahead); the parser
/// can prepare one more while waiting for space. No decoded frames are stored.
/// All three participants are scoped to one structured playback task group.
@MainActor
final class SabrPreparedPrefixQueue<Sample> {
    struct Batch {
        let id: Int
        let endMs: Int64
        let samples: [Sample]
    }

    private struct Entry {
        let id: Int
        let endMs: Int64
        var audio: [Sample]?
        var video: [Sample]?
        var audioDone = false
        var videoDone = false
    }

    private enum Waiter: Hashable {
        case producer, audio, video
    }

    private let capacity: Int
    private var entries: [Entry] = []
    private var nextID = 0
    private var closed = false
    private var waiters: [Waiter: CheckedContinuation<Void, Never>] = [:]

    init(capacity: Int = 2) {
        self.capacity = max(1, capacity)
    }

    var isEmpty: Bool { entries.isEmpty }
    var outstandingCount: Int { entries.count }

    /// Backpressure counts prefixes until *both* feeders finish them, not
    /// merely until their arrays have been claimed. Never drop media on full.
    @discardableResult
    func offer(audio: [Sample], video: [Sample], endMs: Int64) async throws -> Int {
        while entries.count >= capacity && !closed {
            try await wait(.producer)
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        nextID += 1
        let id = nextID
        entries.append(Entry(id: id, endMs: endMs, audio: audio, video: video))
        signal(.audio)
        signal(.video)
        return id
    }

    /// A single consumer for each track takes entries in FIFO order.
    /// Empty track arrays still carry the shared completion boundary.
    func next(_ track: MP4TrackKind) async throws -> Batch? {
        let waiter: Waiter = track == .audio ? .audio : .video
        while true {
            try Task.checkCancellation()
            if let index = entries.firstIndex(where: {
                track == .audio ? $0.audio != nil : $0.video != nil
            }) {
                let samples = track == .audio ? entries[index].audio : entries[index].video
                let batch = Batch(id: entries[index].id, endMs: entries[index].endMs,
                                  samples: samples ?? [])
                if track == .audio { entries[index].audio = nil }
                else { entries[index].video = nil }
                return batch
            }
            if closed { return nil }
            try await wait(waiter)
        }
    }

    /// The recovery cursor advances only after actual submission of the
    /// contiguous common prefix, even if the parser or audio ran ahead.
    func complete(_ track: MP4TrackKind, id: Int) -> Int64? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        if track == .audio {
            guard entries[index].audio == nil else { return nil }
            entries[index].audioDone = true
        } else {
            guard entries[index].video == nil else { return nil }
            entries[index].videoDone = true
        }
        var end: Int64?
        while let first = entries.first, first.audioDone, first.videoDone {
            end = first.endMs
            entries.removeFirst()
        }
        if end != nil { signal(.producer) }
        return end
    }

    /// Normal EOF drains outstanding work. An error discards unclaimed work;
    /// structured task cancellation stops the active feeders before recovery.
    func close(discard: Bool = false) {
        closed = true
        if discard { entries.removeAll() }
        signal(.producer)
        signal(.audio)
        signal(.video)
    }

    private func signal(_ waiter: Waiter) {
        waiters.removeValue(forKey: waiter)?.resume()
    }

    private func canProceed(_ waiter: Waiter) -> Bool {
        if closed { return true }
        switch waiter {
        case .producer: return entries.count < capacity
        case .audio: return entries.contains { $0.audio != nil }
        case .video: return entries.contains { $0.video != nil }
        }
    }

    private func wait(_ waiter: Waiter) async throws {
        try Task.checkCancellation()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                // Recheck the condition at registration to avoid a lost
                // wakeup if another participant progressed at an await.
                // Cancellation can also arrive before registration.
                if Task.isCancelled || canProceed(waiter) {
                    continuation.resume()
                } else {
                    precondition(waiters[waiter] == nil)
                    waiters[waiter] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.signal(waiter) }
        }
        try Task.checkCancellation()
    }
}
