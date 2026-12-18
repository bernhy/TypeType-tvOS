import Foundation
import CryptoKit

/// Local buffering preferences. Each stream still obeys the existing TypeType
/// SABR window protocol and may be limited by server-side window ceilings.
struct SabrBufferSettings: Equatable {
    static let defaultForwardSeconds = 600
    static let defaultBackSeconds = 120
    static let defaultCacheMiB = 1024

    let forwardSeconds: Int
    let backSeconds: Int
    let cacheMiB: Int

    init(forwardSeconds: Int = SabrBufferSettings.defaultForwardSeconds,
         backSeconds: Int = SabrBufferSettings.defaultBackSeconds,
         cacheMiB: Int = SabrBufferSettings.defaultCacheMiB,
         live: Bool = false) {
        self.forwardSeconds = live ? 12 : min(600, max(30, forwardSeconds))
        self.backSeconds = live ? 15 : min(300, max(30, backSeconds))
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
    private let directory: URL
    private var entries: [String: Entry] = [:]
    private var pending: [String: Task<Data, Error>] = [:]
    private var used = 0
    private var clock: UInt64 = 0
    private var invalidated = false
    private var replayWindows: [SabrWindow] = []
    private var evictionPlayheadMs: Int64 = 0
    #if DEBUG
    private var verifiedDiskReads = 0
    private var verifiedDiskReadMilliseconds = 0.0
    #endif

    init(maxMiB: Int, cacheDirectory: URL? = nil) {
        capacityBytes = max(64, min(1024, maxMiB)) * 1_048_576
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
            from: entries.values.compactMap { $0.media },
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
                from: entries.values.compactMap { $0.media }, retainFromMs: 0),
            audioItag: audioItag, videoItag: videoItag,
            positionMs: positionMs
        )
    }

    /// A snapshot of actual retained bytes, not a server-advertised range.
    /// Past fragments remain reusable until capacity pressure evicts them.
    func prefetchSnapshot(audioItag: Int, videoItag: Int, positionMs: Int64)
        -> (throughMs: Int64, bytesInUse: Int, forwardBytes: Int) {
        evictionPlayheadMs = max(0, positionMs)
        let aheadBytes = entries.values.reduce(0) { total, entry in
            total + (isPast(entry) ? 0 : entry.count)
        }
        return (cachedThroughMs(audioItag: audioItag, videoItag: videoItag,
                                positionMs: positionMs), used, aheadBytes)
    }

    private func isPast(_ entry: Entry) -> Bool {
        guard let media = entry.media, media.startMs >= 0, media.durationMs > 0,
              media.startMs <= Int64.max - media.durationMs else { return false }
        return media.startMs + media.durationMs <= evictionPlayheadMs
    }

    /// Keep a bounded archive of the descriptors that were actually committed
    /// to disk, not just timestamps advertised by the server.
    func recordReplayWindow(_ window: SabrWindow) {
        guard !invalidated, window.live == nil, hasReplayBytes(window) else { return }
        replayWindows.removeAll { !hasReplayBytes($0) }
        replayWindows.append(window)
        if replayWindows.count > 2048 {
            replayWindows.removeFirst(replayWindows.count - 2048)
        }
    }

    private func hasReplayBytes(_ window: SabrWindow) -> Bool {
        guard let audio = window.audio, let video = window.video,
              entries[audio.initUrl] != nil, entries[video.initUrl] != nil else { return false }
        return (audio.segments + video.segments).allSatisfy {
            entries[$0.url]?.media != nil
        }
    }

    /// Replay only a contiguous prefix whose initialization and media bytes
    /// still exist. Hash verification and native RAP selection happen in the
    /// existing decoder. Missing/evicted fragments force the ordinary seek.
    func replay(sessionId: String, generation: Int64,
                audioItag: Int, videoItag: Int, targetMs: Int64) -> SabrCachedReplay? {
        guard !invalidated, targetMs >= 0, targetMs < Int64.max - 1_000 else { return nil }
        let windows = replayWindows.filter {
            $0.sessionId == sessionId && $0.generation == generation
        }
        // Select the latest cached A/V window preceding the seek preroll.
        // On the first cached window (e.g. at time zero), allow the target
        // itself as long as a complete A/V prefix exists beyond it.
        for index in windows.indices.reversed() {
            let first = windows[index]
            guard hasReplayBytes(first), let a = first.audio, let v = first.video,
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
                guard hasReplayBytes(window), let audio = window.audio,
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
                NSLog("TypeType SABR CACHE integrity-failure expectedBytes=%d actualBytes=%d",
                      entry.count, bytes?.count ?? -1)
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
                        _ = try await self.data(for: item.url) {
                            try await service.fragmentData(
                                item.url, sessionId: sessionId,
                                itag: item.itag, generation: generation
                            )
                        }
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
        used = 0
        try? FileManager.default.removeItem(at: directory)
    }

    private func evictUntilAvailable(_ count: Int) {
        while used + count > capacityBytes {
            // A recently read past fragment must not evict an unread future
            // fragment merely because the latter has an older LRU timestamp.
            guard let oldest = entries.min(by: { lhs, rhs in
                let leftPast = isPast(lhs.value)
                let rightPast = isPast(rhs.value)
                if leftPast != rightPast { return leftPast }
                return lhs.value.access < rhs.value.access
            }) else { break }
            try? FileManager.default.removeItem(at: oldest.value.file)
            used = max(0, used - oldest.value.count)
            entries[oldest.key] = nil
        }
    }
}
