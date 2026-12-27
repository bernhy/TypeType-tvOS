import Foundation

/// Metadata is supplied by TypeType Server: viewCount and publishedAt are
/// first-class VideoItem fields. Avoid guessing from thumbnail text.
enum TVVideoMetadata {
    // Immutable formatter configurations are safe to share; building these
    // objects for every frequently redrawn thumbnail costs CPU and memory.
    private static let uploadDateParser: DateFormatter = {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.timeZone = TimeZone(secondsFromGMT: 0)
        parser.dateFormat = "yyyy-MM-dd"
        return parser
    }()
    private static let relativeFormatters = NSCache<NSString, RelativeDateTimeFormatter>()

    private static func relativeFormatter(for language: String) -> RelativeDateTimeFormatter {
        let key = language as NSString
        if let cached = relativeFormatters.object(forKey: key) { return cached }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = TVLanguages.locale(for: language)
        formatter.unitsStyle = .full
        formatter.dateTimeStyle = .named
        relativeFormatters.setObject(formatter, forKey: key)
        return formatter
    }

    /// Use provider-supplied channel URLs only. Never infer or synthesize
    /// a channel from the display name, and never open local/unsafe schemes.
    static func channelURL(for video: VideoItem, stream: StreamInfo?) -> String? {
        for raw in [video.uploaderUrl, stream?.uploaderUrl] {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty,
                  let url = URLComponents(string: value),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil else { continue }
            return value
        }
        return nil
    }
    static func viewLabel(_ count: Int64, language: String = TVLanguages.activeLanguage) -> String? {
        guard count >= 0 else { return nil }
        let compact: String
        switch count {
        case 1_000_000_000...:
            compact = String(format: "%.1fB", Double(count) / 1_000_000_000)
        case 1_000_000...:
            compact = String(format: "%.1fM", Double(count) / 1_000_000)
        case 1_000...:
            compact = "\(Int((count + 500) / 1_000))K"
        default:
            compact = "\(count)"
        }
        return "\(compact) \(TVL10n.value("video.views", language: language))"
    }

    static func publicationDate(for video: VideoItem) -> Date? {
        if let timestamp = [video.publishedAt, video.uploaded]
            .compactMap({ $0 }).first(where: { $0 > 0 }) {
            // The TypeType frontend passes publishedAt directly to Date(),
            // so the server field is epoch milliseconds, NOT Unix seconds.
            return Date(timeIntervalSince1970: Double(timestamp) / 1_000)
        }
        guard let text = video.uploadDate, !text.isEmpty else { return nil }
        return uploadDateParser.date(from: String(text.prefix(10)))
    }

    static func subtitle(for video: VideoItem,
                         now: Date = Date(),
                         language: String = TVLanguages.activeLanguage) -> String? {
        var parts: [String] = []
        if let count = video.viewCount,
           let label = viewLabel(count, language: language) {
            parts.append(label)
        }
        if let date = publicationDate(for: video) {
            parts.append(relativeFormatter(for: language)
                .localizedString(for: date, relativeTo: now))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The server's public aggregate counts, independent of the current
/// account's own favorite/dislike state. Missing or negative is unknown;
/// zero is a valid count. YouTube dislike numbers are estimates.
struct TVVideoReactionCounts: Equatable {
    let likes: Int64?
    let dislikes: Int64?

    init(likes: Int64? = nil, dislikes: Int64? = nil) {
        self.likes = likes.flatMap { $0 >= 0 ? $0 : nil }
        self.dislikes = dislikes.flatMap { $0 >= 0 ? $0 : nil }
    }

    init(stream: StreamInfo?) {
        self.init(likes: stream?.likeCount, dislikes: stream?.dislikeCount)
    }

    func label(dislike: Bool, estimated: Bool = false, compact: Bool = false,
               language: String = TVLanguages.activeLanguage) -> String? {
        guard let count = dislike ? dislikes : likes else { return nil }
        let style = IntegerFormatStyle<Int64>.number.locale(Locale(identifier: language))
        let value = compact ? count.formatted(style.notation(.compactName)) : count.formatted(style)
        return dislike && estimated ? "≈ " + value : value
    }
}

/// Account-independent video identity; a URL spelling is not a video identity.
enum TVVideoIdentity {
    static func equivalent(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return !lhs.isEmpty }
        guard let id = VideoAddress.youtubeID(lhs) else { return false }
        return VideoAddress.youtubeID(rhs) == id
    }
}

extension TVVideoMetadata {
    static func merged(_ video: VideoItem, stream: StreamInfo?) -> VideoItem {
        guard let stream else { return video }
        var row = video
        if (row.duration ?? 0) <= 0, let duration = stream.duration, duration > 0 {
            row.duration = duration
        }
        if row.isShortFormContent == nil { row.isShortFormContent = stream.isShortFormContent }
        if (row.viewCount ?? -1) <= 0, let views = stream.viewCount, views >= 0 {
            row.viewCount = views
        }
        if row.publishedAt == nil || row.publishedAt! <= 0 { row.publishedAt = stream.publishedAt }
        if row.uploaded == nil || row.uploaded! <= 0 { row.uploaded = stream.uploaded }
        if row.uploadDate?.isEmpty != false { row.uploadDate = stream.uploadDate }
        if row.uploaderUrl?.isEmpty != false { row.uploaderUrl = stream.uploaderUrl }
        return row
    }
}

/// Enrich a URL-only playback seed from responses already needed by the
/// player. Do not overwrite a known original title, channel or thumbnail,
/// and never change the video URL, identity, live routing or account flags.
struct TVPlaybackMetadata: Equatable {
    var video: VideoItem
    var avatarURL: String? = nil

    func merging(bootstrap: SabrBootstrap) -> Self {
        var result = self
        result.fill(title: bootstrap.title, channel: bootstrap.uploaderName,
            channelURL: bootstrap.uploaderUrl, thumbnail: bootstrap.thumbnailUrl,
            avatar: bootstrap.uploaderAvatarUrl)
        if (result.video.duration ?? 0) <= 0, let duration = bootstrap.duration, duration > 0 {
            result.video.duration = duration
        }
        if (result.video.viewCount ?? -1) <= 0, let views = bootstrap.viewCount, views >= 0 {
            result.video.viewCount = views
        }
        if (result.video.publishedAt ?? 0) <= 0, let at = bootstrap.publishedAt, at > 0 {
            result.video.publishedAt = at
        }
        if (result.video.uploaded ?? 0) <= 0, let at = bootstrap.uploaded, at > 0 {
            result.video.uploaded = at
        }
        if clean(result.video.uploadDate) == nil { result.video.uploadDate = clean(bootstrap.uploadDate) }
        return result
    }

    func merging(stream: StreamInfo?) -> Self {
        guard let stream else { return self }
        var result = self
        result.fill(title: stream.title, channel: stream.uploaderName,
                    channelURL: stream.uploaderUrl, thumbnail: stream.thumbnailUrl,
                    avatar: stream.uploaderAvatarUrl)
        result.video = TVVideoMetadata.merged(result.video, stream: stream)
        return result
    }

    private mutating func fill(title: String?, channel: String?, channelURL: String?,
                               thumbnail: String?, avatar: String?) {
        if clean(video.title) == nil || video.title == video.id || video.title == video.url,
           let title = clean(title) {
            video.title = title
        }
        if clean(video.uploaderName) == nil { video.uploaderName = clean(channel) }
        if clean(video.uploaderUrl) == nil { video.uploaderUrl = clean(channelURL) }
        if clean(video.thumbnailUrl) == nil { video.thumbnailUrl = clean(thumbnail) }
        if clean(avatarURL) == nil { avatarURL = clean(avatar) }
    }

    private func clean(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}

/// Deduplicated and bounded on-demand metadata lookups. /history has no
/// view-count/publication fields; /streams does. Limit the extraction load.
actor TVStreamMetadataCache {
    static let shared = TVStreamMetadataCache()
    private var completed: [String: StreamInfo] = [:]
    private var pending: [String: Task<StreamInfo?, Never>] = [:]
    private var failedUntil: [String: Date] = [:]
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Return only already-cached details; end screens must not initiate an
    /// additional stream extraction while SABR is starting.
    func cachedDetails(for video: VideoItem, api: TypeTypeAPI) -> StreamInfo? {
        completed[api.metadataCacheScope + "|" + video.url]
    }

    func details(for video: VideoItem, api: TypeTypeAPI) async -> StreamInfo? {
        let scoped = api.boundToCurrentAccount()
        guard scoped.isCurrentAccount else { return nil }
        let key = scoped.metadataCacheScope + "|" + video.url
        if let value = completed[key] { return value }
        if let until = failedUntil[key] {
            if until > Date() { return nil }
            // Expired negative-cache entries should not accumulate forever.
            failedUntil[key] = nil
        }
        if let task = pending[key] {
            let value = await task.value
            return scoped.isCurrentAccount && !Task.isCancelled ? value : nil
        }
        let task = Task<StreamInfo?, Never> { await fetch(video: video, api: scoped) }
        pending[key] = task
        let result = await task.value
        pending[key] = nil
        guard scoped.isCurrentAccount else { return nil }
        if let result {
            if completed.count >= 128, let first = completed.keys.first {
                completed.removeValue(forKey: first)
            }
            completed[key] = result
            failedUntil[key] = nil
        } else {
            // Bound the negative cache independently of successful entries.
            // Prefer evicting expired failures, then the earliest expiry.
            let now = Date()
            if failedUntil.count >= 128 {
                failedUntil = failedUntil.filter { $0.value > now }
                if failedUntil.count >= 128,
                   let earliest = failedUntil.min(by: { $0.value < $1.value }) {
                    failedUntil[earliest.key] = nil
                }
            }
            failedUntil[key] = now.addingTimeInterval(120)
        }
        return Task.isCancelled ? nil : result
    }

    private func fetch(video: VideoItem, api: TypeTypeAPI) async -> StreamInfo? {
        await acquire()
        defer { release() }
        guard !Task.isCancelled, api.isCurrentAccount else { return nil }
        return try? await api.stream(for: video)
    }

    private func acquire() async {
        if active < 3 {
            active += 1
            return
        }
        await withCheckedContinuation { waiter in waiters.append(waiter) }
    }

    private func release() {
        if waiters.isEmpty { active -= 1 }
        else { waiters.removeFirst().resume() }
    }
}

// Only reuse fields from Home recommendations that are already in memory.
// No network requests, SwiftUI tasks, view observers or focus-dependent work.
extension TVVideoMetadata {
    static func reusingRecommendationMetadata(
        _ history: [VideoItem], from recommendations: [VideoItem]
    ) -> [VideoItem] {
        guard !history.isEmpty, !recommendations.isEmpty else { return history }
        var byVideoKey: [String: VideoItem] = [:]
        byVideoKey.reserveCapacity(recommendations.count)
        for candidate in recommendations {
            let key = TVHistoryDeduplicator.key(for: candidate)
            if byVideoKey[key] == nil { byVideoKey[key] = candidate }
        }
        return history.map { row in
            guard let source = byVideoKey[TVHistoryDeduplicator.key(for: row)] else {
                return row
            }
            var merged = row
            // Never replace history progress, duration, watched state or title.
            if (merged.viewCount ?? -1) <= 0, let views = source.viewCount, views >= 0 {
                merged.viewCount = views
            }
            if (merged.publishedAt ?? 0) <= 0, let timestamp = source.publishedAt,
               timestamp > 0 {
                merged.publishedAt = timestamp
            }
            if (merged.uploaded ?? 0) <= 0, let timestamp = source.uploaded,
               timestamp > 0 {
                merged.uploaded = timestamp
            }
            if merged.uploadDate?.isEmpty != false, let date = source.uploadDate,
               !date.isEmpty {
                merged.uploadDate = date
            }
            if merged.uploaderUrl?.isEmpty != false {
                merged.uploaderUrl = source.uploaderUrl
            }
            if merged.isLiveContent == nil {
                merged.isLiveContent = source.isLiveContent ??
                    (source.isLive == true ? true : nil)
            }
            if merged.isPostLive == nil { merged.isPostLive = source.isPostLive }
            if merged.isShortFormContent == nil {
                merged.isShortFormContent = source.isShortFormContent
            }
            if merged.requiresMembership == nil {
                merged.requiresMembership = source.requiresMembership
            }
            return merged
        }
    }
}
