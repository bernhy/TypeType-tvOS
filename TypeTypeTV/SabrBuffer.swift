import Foundation
import CryptoKit

/// Local buffering preferences. Each stream still obeys the existing TypeType
/// SABR window protocol and may be limited by server-side window ceilings.
struct SabrBufferSettings: Equatable {
    static let minimumVODSeconds = 30
    static let maximumVODSeconds = 600
    static let durationChoices = [minimumVODSeconds, 60, 120, 180, 300, maximumVODSeconds]
    static let defaultForwardSeconds = maximumVODSeconds
    static let defaultBackSeconds = 120
    static let defaultCacheMiB = 1024

    let forwardSeconds: Int
    let backSeconds: Int
    let cacheMiB: Int

    init(forwardSeconds: Int = SabrBufferSettings.defaultForwardSeconds,
         backSeconds: Int = SabrBufferSettings.defaultBackSeconds,
         cacheMiB: Int = SabrBufferSettings.defaultCacheMiB,
         live: Bool = false) {
        self.forwardSeconds = live ? 12 :
            min(Self.maximumVODSeconds, max(Self.minimumVODSeconds, forwardSeconds))
        self.backSeconds = live ? 15 :
            min(Self.maximumVODSeconds, max(Self.minimumVODSeconds, backSeconds))
        self.cacheMiB = min(1024, max(64, cacheMiB))
    }

    static func preferences(live: Bool = false, defaults: UserDefaults = .standard) -> SabrBufferSettings {
        let forward = defaults.integer(forKey: "typetype.bufferForwardSeconds")
        let back = defaults.integer(forKey: "typetype.bufferBackSeconds")
        let memory = defaults.integer(forKey: "typetype.bufferCacheMiB")
        return SabrBufferSettings(
            forwardSeconds: forward > 0 ? forward : defaultForwardSeconds,
            backSeconds: back > 0 ? back : defaultBackSeconds,
            cacheMiB: memory > 0 ? memory : defaultCacheMiB,
            live: live
        )
    }

    var forwardMilliseconds: Int { forwardSeconds * 1_000 }
    var backMilliseconds: Int { backSeconds * 1_000 }
}

/// Compare disk hits against the original HTTP payload, not just file size.
enum SabrCachedPayloadIntegrity {
    static func matches(_ data: Data, count: Int, sha256: SHA256.Digest) -> Bool {
        data.count == count && SHA256.hash(data: data) == sha256
    }
}

struct SabrMediaReference: Sendable {
    let url: String
    let itag: Int
    let startMs: Int64
    let durationMs: Int64
}

/// A replay is tied to the exact session generation and selected tracks
/// that supplied the bytes. A new generation is never inferred from an itag.
struct SabrCachedReplay {
    let startMs: Int64
    let throughMs: Int64
    let windows: [SabrWindow]
}

/// The Go same-format /seek advances the generation but explicitly retains
/// the session's media store. Reauthorize only these exact relative Go media
/// paths, never another session, itag, external URL or arbitrary query.
enum SabrRetainedGeneration {
    static func reference(_ raw: String, sessionId: String,
                          from old: Int64, to new: Int64) -> String? {
        guard old >= 0, new >= old, !sessionId.isEmpty,
              let source = URLComponents(string: raw),
              source.scheme == nil, source.host == nil,
              source.user == nil, source.password == nil, source.port == nil,
              source.fragment == nil,
              let query = source.queryItems, query.count == 1,
              query[0].name == "generation", query[0].value == String(old) else { return nil }
        let parts = source.path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count == 6 || parts.count == 7,
              parts[0] == "api", parts[1] == "sabr", parts[2] == "playback",
              parts[3] == sessionId, let itag = Int(parts[4]), itag > 0 else { return nil }
        if parts.count == 6 {
            guard parts[5] == "init" else { return nil }
        } else {
            guard parts[5] == "segment", let seq = Int(parts[6]), seq >= 0 else { return nil }
        }
        guard source.path == "/" + parts.joined(separator: "/") else { return nil }
        var result = source
        result.queryItems = [URLQueryItem(name: "generation", value: String(new))]
        return result.string
    }

    static func window(_ window: SabrWindow, sessionId: String,
                       from old: Int64, to new: Int64) -> SabrWindow? {
        guard window.sessionId == sessionId, window.generation == old,
              let audio = window.audio, let video = window.video else { return nil }
        func map(_ track: SabrTrack) -> SabrTrack? {
            guard let initialization = reference(track.initUrl, sessionId: sessionId,
                                                 from: old, to: new) else { return nil }
            let segments = track.segments.compactMap { part -> SabrFragment? in
                guard let url = reference(part.url, sessionId: sessionId,
                                          from: old, to: new) else { return nil }
                return SabrFragment(url: url, startMs: part.startMs, durationMs: part.durationMs)
            }
            guard segments.count == track.segments.count else { return nil }
            return SabrTrack(mime: track.mime, initUrl: initialization, segments: segments)
        }
        guard let a = map(audio), let v = map(video) else { return nil }
        return SabrWindow(sessionId: sessionId, generation: new, ready: window.ready,
            retryAfterMs: window.retryAfterMs, status: window.status,
            durationMs: window.durationMs, endOfStream: window.endOfStream,
            startTimeMs: window.startTimeMs, audio: a, video: v,
            terminalError: window.terminalError, recoveryAction: window.recoveryAction,
            retryVideoItags: window.retryVideoItags, blockedBy: window.blockedBy,
            live: window.live)
    }
}

/// Reuse candidates are limited to the unchanged video representation of the
/// same VOD/account during a confirmed audio switch. The fresh session must
/// provide identical initialization and exact segment sequence/timing.
struct SabrVideoReuseSource: Sendable {
    let sourceSession: String
    let sourceGeneration: Int64
    let targetSession: String
    var targetGeneration: Int64
    let itag: Int

    var sourceInit: String {
        "/api/sabr/playback/\(sourceSession)/\(itag)/init?generation=\(sourceGeneration)"
    }
    var targetInit: String {
        "/api/sabr/playback/\(targetSession)/\(itag)/init?generation=\(targetGeneration)"
    }
    func sourceReference(_ target: String) -> String? {
        let prefix = "/api/sabr/playback/\(targetSession)/\(itag)/"
        guard target.hasPrefix(prefix),
              SabrRetainedGeneration.reference(target, sessionId: targetSession,
                  from: targetGeneration, to: targetGeneration) != nil,
              var components = URLComponents(string: target) else { return nil }
        components.path = "/api/sabr/playback/\(sourceSession)/\(itag)/" +
            String(components.path.dropFirst(prefix.count))
        components.queryItems = [URLQueryItem(name: "generation", value: String(sourceGeneration))]
        guard let raw = components.string else { return nil }
        return SabrRetainedGeneration.reference(raw, sessionId: sourceSession,
            from: sourceGeneration, to: sourceGeneration)
    }
}

/// Bounded, session-local disk cache for *compressed* media only.
/// Compressed-media files are cached, not decoded video renderer frames.
/// Keys are kept in memory; disk filenames contain UUIDs, not bearer tokens or session IDs.
actor SabrFragmentCache {
    private struct Entry {
        let file: URL
        let count: Int
        let sha256: SHA256.Digest
        var access: UInt64
        var media: SabrMediaReference?
    }

    let capacityBytes: Int
    private let backBufferMs: Int64
    private let directory: URL
    private var entries: [String: Entry] = [:]
    private var pending: [String: Task<Data, Error>] = [:]
    private var used = 0
    private var clock: UInt64 = 0
    private var invalidated = false
    private var replayWindows: [SabrWindow] = [] {
        didSet { replayTimeIndex = nil }
    }
    // A numeric index only. The bounded archive keeps its original eviction
    // order. Generation, track and byte availability are rechecked every seek.
    private var replayTimeIndex: [Int]?

    private func chronologicalReplayIndices() -> [Int] {
        if let replayTimeIndex { return replayTimeIndex }
        let starts = replayWindows.map { window -> Int64 in
            let audio = window.audio?.segments.lazy.map(\.startMs).min() ?? Int64.max
            let video = window.video?.segments.lazy.map(\.startMs).min() ?? Int64.max
            return min(audio, video)
        }
        let order = replayWindows.indices.sorted { left, right in
            starts[left] == starts[right] ? left < right : starts[left] < starts[right]
        }
        replayTimeIndex = order
        return order
    }

    private struct ReplayIdentity: Hashable {
        let session: String
        let generation: Int64
    }
    private var replayAncestors: [ReplayIdentity: Set<ReplayIdentity>] = [:]

    /// The caller verified a contiguous A/V splice for the same selected
    /// tracks and account. Old cached windows remain eligible for offline
    /// seeking with their original session and generation credentials.
    func registerVerifiedSplice(from oldSession: String, generation old: Int64,
                                to newSession: String, generation new: Int64) {
        guard !invalidated, oldSession != newSession else { return }
        let prior = ReplayIdentity(session: oldSession, generation: old)
        let next = ReplayIdentity(session: newSession, generation: new)
        replayAncestors[next] = (replayAncestors[prior] ?? []).union([prior])
    }
    private var stagingSessions = Set<String>()
    private var videoReuse: SabrVideoReuseSource?
    private var evictionPlayheadMs: Int64 = 0
    #if DEBUG
    private var verifiedDiskReads = 0
    private var verifiedDiskReadMilliseconds = 0.0
    #endif

    init(maxMiB: Int, backBufferMs: Int = SabrBufferSettings.defaultBackSeconds * 1_000,
         cacheDirectory: URL? = nil) {
        capacityBytes = max(64, min(1024, maxMiB)) * 1_048_576
        self.backBufferMs = Int64(max(0, backBufferMs))
        // An injectable private directory makes on-disk corruption and
        // eviction behavior testable without exposing internal cache paths.
        directory = cacheDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("typetype-sabr-cache-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    var bytesInUse: Int { used }
    var itemCount: Int { entries.count }

    // Only completed, retained downloads may be advertised as buffered to the
    // server. Both the reported headroom and server ranges reflect evictions.
    func cachedRanges(retainFromMs: Int64) -> [SabrBufferedRange] {
        SabrCachedRangePlanner.ranges(
            from: entries.values.filter { isPlayable($0) }.compactMap { $0.media },
            retainFromMs: retainFromMs
        )
    }

    func cachedThroughMs(audioItag: Int, videoItag: Int,
                         positionMs: Int64) -> Int64 {
        // Keep strict byte-exact cachedRanges for server protocols; the
        // local lookahead may bridge bounded gaps only when the two cached
        // fragments carry consecutive SABR sequence numbers.
        SabrCachedRangePlanner.cachedThrough(
            SabrCachedRangePlanner.playableRanges(
                from: entries.values.filter { isPlayable($0) }.compactMap { $0.media }, retainFromMs: 0),
            audioItag: audioItag, videoItag: videoItag,
            positionMs: positionMs
        )
    }

    /// A snapshot of actual retained bytes, not a server-advertised range.
    /// Past fragments remain reusable until capacity pressure evicts them;
    /// the configured back-buffer target gives recent played media priority.
    func prefetchSnapshot(audioItag: Int, videoItag: Int, positionMs: Int64)
        -> (throughMs: Int64, bytesInUse: Int, forwardBytes: Int,
            audioThroughMs: Int64, retainedVideoThroughMs: Int64,
            timelineRanges: [SabrTimelineBufferRange]) {
        evictionPlayheadMs = max(0, positionMs)
        let playable = entries.values.filter { isPlayable($0) }.compactMap { $0.media }
        let ranges = SabrCachedRangePlanner.playableRanges(from: playable, retainFromMs: 0)
        let audioEnd = SabrCachedRangePlanner.trackThrough(ranges, itag: audioItag, positionMs: positionMs)
        let videoEnd = SabrCachedRangePlanner.trackThrough(ranges, itag: videoItag, positionMs: positionMs)
        // Compatible old video may still await its new session descriptor.
        // Show it as retained, never as playable A/V or server bufferedRanges.
        var retainedVideo = playable.filter { $0.itag == videoItag }
        if let source = videoReuse, source.itag == videoItag, matchingInitialization(source) {
            retainedVideo += entries.values.compactMap { entry in
                guard let media = entry.media, media.itag == videoItag,
                      belongs(media.url, to: source.sourceSession) else { return nil }
                return media
            }
        }
        let retainedEnd = SabrCachedRangePlanner.trackThrough(
            SabrCachedRangePlanner.playableRanges(from: retainedVideo, retainFromMs: 0),
            itag: videoItag, positionMs: positionMs)
        let aheadBytes = entries.values.reduce(0) { total, entry in
            total + (isPast(entry) || !isPlayable(entry) ? 0 : entry.count)
        }
        let timelineRanges = SabrTimelineBufferCoverage.common(
            ranges, audioItag: audioItag, videoItag: videoItag)
        return (min(audioEnd, videoEnd), used, aheadBytes, audioEnd, retainedEnd, timelineRanges)
    }

    private func belongs(_ key: String, to session: String) -> Bool {
        key.hasPrefix("/api/sabr/playback/\(session)/")
    }

    private func isPlayable(_ entry: Entry) -> Bool {
        guard let media = entry.media else { return false }
        if stagingSessions.contains(where: { belongs(media.url, to: $0) }) { return false }
        if let source = videoReuse, belongs(media.url, to: source.sourceSession) {
            // Unmatched old video must not count as new A/V coverage.
            return false
        }
        return true
    }

    func beginStaging(sessionId: String) {
        guard !invalidated else { return }
        stagingSessions.insert(sessionId)
    }

    func discardStaging(sessionId: String) {
        guard stagingSessions.remove(sessionId) != nil else { return }
        for (key, task) in pending where belongs(key, to: sessionId) { task.cancel() }
        for key in Array(entries.keys) where belongs(key, to: sessionId) { discard(key) }
        replayWindows.removeAll { $0.sessionId == sessionId }
    }

    private func matchingInitialization(_ source: SabrVideoReuseSource) -> Bool {
        guard let old = entries[source.sourceInit], let new = entries[source.targetInit] else { return false }
        return old.count == new.count && old.sha256 == new.sha256
    }

    func verifiedVideoReuse(_ source: SabrVideoReuseSource) -> SabrVideoReuseSource? {
        guard !invalidated, source.sourceSession != source.targetSession,
              matchingInitialization(source) else { return nil }
        return source
    }

    private func matchingVideoEntry(_ item: SabrMediaReference,
                                    source: SabrVideoReuseSource) -> (String, Entry)? {
        guard item.itag == source.itag, item.durationMs > 1,
              matchingInitialization(source),
              let key = source.sourceReference(item.url),
              let old = entries[key], let media = old.media,
              media.itag == item.itag, media.startMs == item.startMs,
              media.durationMs == item.durationMs else { return nil }
        return (key, old)
    }

    /// Before adopting a different session, compare a freshly downloaded
    /// overlapping video fragment as well as the initialization bytes.
    func hasVideoProbe(_ item: SabrMediaReference, source: SabrVideoReuseSource) -> Bool {
        matchingVideoEntry(item, source: source) != nil
    }

    func videoProbeMatches(_ item: SabrMediaReference, source: SabrVideoReuseSource,
                           fresh: Data) -> Bool {
        guard let (_, entry) = matchingVideoEntry(item, source: source) else { return false }
        return SabrCachedPayloadIntegrity.matches(fresh, count: entry.count, sha256: entry.sha256)
    }

    /// During preparation the old decoder may still need the same file.
    /// Copy only verified startup bytes, within the same disk budget.
    private func stagedVideoData(_ item: SabrMediaReference,
                                 source: SabrVideoReuseSource) -> Data? {
        guard let (_, entry) = matchingVideoEntry(item, source: source),
              let bytes = try? Data(contentsOf: entry.file, options: .mappedIfSafe),
              SabrCachedPayloadIntegrity.matches(bytes, count: entry.count,
                                                 sha256: entry.sha256) else { return nil }
        return bytes
    }

    /// After handover move matching files instead of downloading or
    /// duplicating them. Normal cache integrity checks still run on read.
    private func promoteVideo(_ item: SabrMediaReference) {
        guard entries[item.url] == nil, let source = videoReuse,
              let (oldKey, old) = matchingVideoEntry(item, source: source) else { return }
        var promoted = old
        promoted.media = item
        entries.removeValue(forKey: oldKey)
        entries[item.url] = promoted
        #if DEBUG
        NSLog("TypeType SABR AUDIO-SWITCH reused-video seq=%d",
              SabrSequenceOrder.sequence(item.url) ?? -1)
        #endif
    }

    /// The new track is completely staged. Old audio (possibly with the
    /// same itag as the new language) is not interchangeable.
    func activateStaging(sessionId: String, reuse: SabrVideoReuseSource?) {
        guard !invalidated, stagingSessions.remove(sessionId) != nil else { return }
        videoReuse = reuse.flatMap { matchingInitialization($0) ? $0 : nil }
        let source = videoReuse
        func keep(_ key: String) -> Bool {
            if belongs(key, to: sessionId) { return true }
            guard let source else { return false }
            let prefix = "/api/sabr/playback/\(source.sourceSession)/\(source.itag)/"
            return key.hasPrefix(prefix) && SabrRetainedGeneration.reference(
                key, sessionId: source.sourceSession, from: source.sourceGeneration,
                to: source.sourceGeneration) != nil
        }
        for (key, task) in pending where !keep(key) { task.cancel() }
        for key in Array(entries.keys) where !keep(key) { discard(key) }
        replayWindows.removeAll { $0.sessionId != sessionId || !hasReplayBytes($0) }
        replayAncestors.removeAll()
    }

    private func isPast(_ entry: Entry) -> Bool {
        guard let media = entry.media, media.startMs >= 0, media.durationMs > 0,
              media.startMs <= Int64.max - media.durationMs else { return false }
        return media.startMs + media.durationMs <= evictionPlayheadMs
    }

    /// Keep a bounded archive of the descriptors that were actually committed
    /// to disk, not just timestamps advertised by the server.
    func recordReplayWindow(_ window: SabrWindow) {
        guard !invalidated, hasReplayBytes(window) else { return }
        let members = Set((window.audio?.segments ?? []) + (window.video?.segments ?? []))
        // A completed full window replaces its progressively committed
        // subsets, but never removes the EOS marker or other track init.
        replayWindows.removeAll { old in
            if !hasReplayBytes(old) { return true }
            guard old.sessionId == window.sessionId, old.generation == window.generation,
                  old.audio?.initUrl == window.audio?.initUrl,
                  old.video?.initUrl == window.video?.initUrl,
                  old.endOfStream != true, !members.isEmpty else { return false }
            return Set((old.audio?.segments ?? []) + (old.video?.segments ?? [])).isSubset(of: members)
        }
        replayWindows.append(window)
        if replayWindows.count > 2048 {
            replayWindows.removeFirst(replayWindows.count - 2048)
        }
    }

    /// Called only after a successful same-session same-format Go /seek.
    /// Move disk entries (not copy them), preserving the capacity budget and
    /// hashes. Stale in-flight downloads cannot publish under the new keys.
    func rebindGeneration(sessionId: String, from old: Int64, to new: Int64) {
        guard !invalidated, new > old else { return }
        for (key, task) in pending {
            if SabrRetainedGeneration.reference(key, sessionId: sessionId,
                                                 from: old, to: new) != nil {
                task.cancel()
            }
        }
        let previous = entries
        for (key, var entry) in previous {
            guard let replacement = SabrRetainedGeneration.reference(
                key, sessionId: sessionId, from: old, to: new
            ), entries[replacement] == nil else { continue }
            if let media = entry.media {
                entry.media = SabrMediaReference(url: replacement, itag: media.itag,
                    startMs: media.startMs, durationMs: media.durationMs)
            }
            entries.removeValue(forKey: key)
            entries[replacement] = entry
        }
        if var source = videoReuse, source.targetSession == sessionId,
           source.targetGeneration == old {
            source.targetGeneration = new
            videoReuse = source
        }
        let prior = ReplayIdentity(session: sessionId, generation: old)
        let next = ReplayIdentity(session: sessionId, generation: new)
        if let ancestors = replayAncestors.removeValue(forKey: prior) {
            replayAncestors[next] = ancestors
        }
        replayWindows = replayWindows.compactMap { window in
            guard window.sessionId == sessionId, window.generation == old else { return window }
            return SabrRetainedGeneration.window(window, sessionId: sessionId, from: old, to: new)
        }.filter { hasReplayBytes($0) }
    }

    private func hasReplayBytes(_ window: SabrWindow) -> Bool {
        guard let audio = window.audio, let video = window.video,
              entries[audio.initUrl] != nil, entries[video.initUrl] != nil else { return false }
        return audio.segments.allSatisfy { entries[$0.url]?.media != nil } &&
            video.segments.allSatisfy { entries[$0.url]?.media != nil }
    }

    /// Replay only a contiguous prefix whose initialization and media bytes
    /// still exist. Hash verification and native RAP selection happen in the
    /// existing decoder. Missing/evicted fragments force the ordinary seek.
    func replay(sessionId: String, generation: Int64,
                audioItag: Int, videoItag: Int, targetMs: Int64) -> SabrCachedReplay? {
        guard !invalidated, targetMs >= 0, targetMs < Int64.max - 1_000 else { return nil }
        let current = ReplayIdentity(session: sessionId, generation: generation)
        let allowed = (replayAncestors[current] ?? []).union([current])
        let windows = chronologicalReplayIndices().compactMap { index -> SabrWindow? in
            let window = replayWindows[index]
            guard let sid = window.sessionId, let gen = window.generation,
                  allowed.contains(ReplayIdentity(session: sid, generation: gen)),
                  hasReplayBytes(window) else { return nil }
            return window
        }
        // Select the latest cached A/V window preceding the seek preroll.
        // On the first cached window (e.g. at time zero), allow the target
        // itself as long as a complete A/V prefix exists beyond it.
        for index in windows.indices.reversed() {
            let first = windows[index]
            guard let a = first.audio, let v = first.video,
                  let aStart = a.segments.map(\.startMs).min(),
                  let vStart = v.segments.map(\.startMs).min() else { continue }
            let start = max(aStart, vStart)
            guard start <= targetMs,
                  start <= SabrSeekPreroll.requestStart(targetMs: targetMs, explicit: targetMs > 0) ||
                    index == windows.startIndex else { continue }
            var coverage = SabrPlaybackCoverage(audioItag: audioItag, videoItag: videoItag,
                                                positionMs: start, stage: "cache-replay")
            var selected: [SabrWindow] = []
            for window in windows[index...] {
                guard let audio = window.audio,
                      let video = window.video,
                      audio.segments.allSatisfy({ entries[$0.url]?.media?.itag == audioItag }),
                      video.segments.allSatisfy({ entries[$0.url]?.media?.itag == videoItag })
                else { break }
                var next = coverage
                do {
                    for part in SabrSequenceOrder.ordered(audio.segments) { try next.acceptAudio(part) }
                    for part in SabrSequenceOrder.ordered(video.segments) { try next.acceptVideo(part) }
                } catch { break }
                coverage = next
                selected.append(window)
                if window.endOfStream == true { break }
            }
            guard coverage.safeEndMs >= targetMs + 1_000, !selected.isEmpty else { continue }
            return SabrCachedReplay(startMs: start, throughMs: coverage.safeEndMs, windows: selected)
        }
        return nil
    }

    func recordCachedMedia(_ item: SabrMediaReference) {
        guard var entry = entries[item.url] else { return }
        entry.media = item
        entries[item.url] = entry
    }

    func data(for key: String, load: @escaping @Sendable () async throws -> Data) async throws -> Data {
        guard !invalidated else { throw CancellationError() }
        clock &+= 1
        if var entry = entries[key] {
            // Never hand altered or truncated compressed media to the native fMP4 parser.
            // The server does not supply content hashes, so this only proves
            // that the on-disk bytes still equal the successful HTTP payload.
            #if DEBUG
            let verificationStarted = ProcessInfo.processInfo.systemUptime
            #endif
            // Map immutable on-disk fragments when possible to avoid an
            // additional heap allocation on each cache hit. Still hash the
            // complete file: disk corruption must never reach CoreMedia.
            let bytes = try? Data(contentsOf: entry.file, options: .mappedIfSafe)
            let verified = bytes.map {
                SabrCachedPayloadIntegrity.matches(
                    $0, count: entry.count, sha256: entry.sha256
                )
            } ?? false
            #if DEBUG
            verifiedDiskReads += 1
            verifiedDiskReadMilliseconds +=
                (ProcessInfo.processInfo.systemUptime - verificationStarted) * 1_000
            if verifiedDiskReads.isMultiple(of: 128) {
                NSLog("TypeType SABR CACHE perf verifiedReads=%d avgReadHashMs=%.2f",
                      verifiedDiskReads,
                      verifiedDiskReadMilliseconds / Double(verifiedDiskReads))
            }
            #endif
            if let bytes, verified {
                entry.access = clock
                entries[key] = entry
                return bytes
            }
            if bytes != nil {
                // This log deliberately excludes the session-scoped media URL.
                #if DEBUG
                NSLog("TypeType SABR CACHE integrity-failure expectedBytes=%d actualBytes=%d",
                      entry.count, bytes?.count ?? -1)
                #endif
            }
            try? FileManager.default.removeItem(at: entry.file)
            entries[key] = nil
            used = max(0, used - entry.count)
        }
        if let task = pending[key] { return try await task.value }
        // The shared task owns BOTH the download and its disk commit.
        // Every waiter observes the completed entry before recording media
        // coverage; no waiter can return the bytes ahead of the disk write.
        let task = Task<Data, Error> {
            defer { pending[key] = nil }
            let value = try await load()
            try Task.checkCancellation()
            guard !invalidated else { throw CancellationError() }
            if value.count > 0 && value.count <= capacityBytes && entries[key] == nil {
                evictUntilAvailable(value.count)
                let file = directory.appendingPathComponent(UUID().uuidString)
                do {
                    try value.write(to: file, options: .atomic)
                    clock &+= 1
                    entries[key] = Entry(
                        file: file, count: value.count, sha256: SHA256.hash(data: value),
                        access: clock, media: nil
                    )
                    used += value.count
                } catch {
                    try? FileManager.default.removeItem(at: file)
                    // Disk caching is best-effort; playback still receives its fragment.
                }
            }
            return value
        }
        pending[key] = task
        return try await task.value
    }

    /// A structurally malformed fragment must not be served again from the
    /// verified-on-disk cache. Hash matching only verifies byte stability,
    /// not whether the upstream fragment is playable.
    func discard(_ key: String) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        try? FileManager.default.removeItem(at: entry.file)
        used = max(0, used - entry.count)
    }

    /// Bounded two-download media prefetch, *before* advancing the next
    /// server window. A failed or cancelled segment never counts as buffered.
    func preloadFully(
        _ references: [SabrMediaReference], service: SabrService,
        sessionId: String, generation: Int64,
        stagingVideoReuse: SabrVideoReuseSource? = nil,
        onBatch: (@MainActor ([SabrMediaReference]) async throws -> Void)? = nil
    ) async throws {
        // Preserve each track's real segment sequence even when the SABR
        // metadata reports non-monotonic startMs. Never skip ahead to N+1
        // simply because the server advertised an earlier timestamp.
        for batch in SabrPrefetchOrder.batches(references) {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: Void.self) { group in
                for item in batch {
                    group.addTask {
                        if let source = stagingVideoReuse,
                           let bytes = await self.stagedVideoData(item, source: source) {
                            _ = try await self.data(for: item.url) { bytes }
                        } else {
                            await self.promoteVideo(item)
                            _ = try await self.data(for: item.url) {
                                try await service.fragmentData(
                                    item.url, sessionId: sessionId,
                                    itag: item.itag, generation: generation
                                )
                            }
                        }
                        try Task.checkCancellation()
                        await self.recordCachedMedia(item)
                    }
                }
                try await group.waitForAll()
            }
            // Publish only finished downloads, never in-flight HTTP 202s.
            if let onBatch { try await onBatch(batch) }
        }
    }

    func clear() {
        invalidated = true
        for task in pending.values { task.cancel() }
        pending.removeAll()
        entries.removeAll()
        replayWindows.removeAll()
        replayAncestors.removeAll()
        stagingSessions.removeAll()
        videoReuse = nil
        used = 0
        try? FileManager.default.removeItem(at: directory)
    }

    /// Only consulted during the existing capacity-pressure scan.
    /// Prioritize past media outside the configured rewind horizon before
    /// any inside it. All played media still yields to unread media, and
    /// spare capacity may keep older fragments for fast local replay.
    private func evictionPriority(_ entry: Entry) -> Int {
        guard let media = entry.media else { return 3 }
        guard isPast(entry) else { return 2 }
        let floor = max(0, evictionPlayheadMs - backBufferMs)
        return media.startMs + media.durationMs <= floor ? 0 : 1
    }

    private func evictUntilAvailable(_ count: Int) {
        while used + count > capacityBytes {
            // A recently read past fragment must not evict an unread future
            // fragment merely because the latter has an older LRU timestamp.
            guard let oldest = entries.min(by: { lhs, rhs in
                // Initialization ranks last so cached compressed fragments
                // remain decodable; recent played media yields to future media.
                let lhsPriority = evictionPriority(lhs.value)
                let rhsPriority = evictionPriority(rhs.value)
                if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
                return lhs.value.access < rhs.value.access
            }) else { break }
            try? FileManager.default.removeItem(at: oldest.value.file)
            used = max(0, used - oldest.value.count)
            entries[oldest.key] = nil
        }
    }
}
