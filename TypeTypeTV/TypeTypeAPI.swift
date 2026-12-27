import Foundation

private struct TVPasswordLoginRequest: Encodable {
    let identifier: String
    let password: String
}

private struct TVPasswordLoginResponse: Decodable {
    let accessToken: String
}

struct TVAuthLoginSession {
    let accessToken: String
    let refreshToken: String?
}

/// Server identity from GET /auth/me. A token alone is not evidence
/// of a signed-in account: guest tokens use the same Keychain slot.
struct TVAccountIdentity: Decodable {
    let id: String
    let role: String?
    let publicUsername: String?

    var isGuest: Bool { id.hasPrefix("guest:") }
    var visibleName: String? {
        guard let name = publicUsername?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else { return nil }
        return name
    }
}

struct InstanceInfo: Decodable {
    let name: String
    let version: String
    let apiVersion: Int
    let guestAllowed: Bool?
    var aiLabels: TVInstanceCapability? = nil
    var returnYoutubeDislike: TVInstanceCapability? = nil
}

/// Same public reverse-proxy version endpoints as the official web app.
enum TVVersionComponent: String, CaseIterable, Sendable {
    case frontend = "web"
    case server, token, downloader, live, recommender

    var titleKey: String {
        switch self {
        case .frontend: return "settings.versionFrontend"
        case .server: return "settings.versionServer"
        case .token: return "settings.versionToken"
        case .downloader: return "settings.versionDownloader"
        case .live: return "settings.versionLive"
        case .recommender: return "settings.versionRecommender"
        }
    }

    var isOptional: Bool { self == .live || self == .recommender }
}

struct TVComponentVersion: Decodable, Equatable, Sendable {
    let service: String
    let version: String
    let revision: String
    let shortRevision: String
    let buildTime: String
}

struct TVInstanceCapability: Decodable {
    let enabled: Bool
}

struct VideoItem: Decodable, Hashable, Identifiable {
    let id: String
    var title: String
    let url: String
    var thumbnailUrl: String?
    var uploaderName: String?
    var duration: Int?
    let isLive: Bool?
    var uploaderUrl: String? = nil
    var watchPositionMs: Int64? = nil
    // The History row ID is distinct from media/grid identity.
    var historyEntryID: String? = nil
    var watched: Bool? = nil
    var hiddenFromContinue: Bool? = nil
    var hiddenFromSubscriptions: Bool? = nil
    // TypeType's video responses already expose these fields. Preserve them
    // for the recommendation cards instead of discarding view/time metadata.
    var viewCount: Int64? = nil
    var publishedAt: Int64? = nil // Unix epoch milliseconds
    var uploaded: Int64? = nil
    var uploadDate: String? = nil
    var requiresMembership: Bool? = nil
    var isLiveContent: Bool? = nil
    var isPostLive: Bool? = nil
    var uploaderVerified: Bool? = nil
    var shortDescription: String? = nil
    // This classification is supplied by TypeType Server.
    var isShortFormContent: Bool? = nil

    var isShort: Bool {
        TVShortsPolicy.isShort(isShortFormContent: isShortFormContent, url: url)
    }

    func withProgress(
        _ position: Int64,
        thresholdPercent: Int = TVWatchedThresholdPolicy.defaultPercent
    ) -> VideoItem {
        var result = self
        result.watchPositionMs = max(0, position)
        if let duration, duration > 0, !TVLiveStreamDisplayPolicy.isOngoing(self) {
            result.watched = TVWatchedThresholdPolicy.isComplete(
                durationSeconds: duration, positionMs: result.watchPositionMs ?? 0,
                thresholdPercent: thresholdPercent
            )
        }
        return result
    }
}

struct HomeRecommendations: Decodable {
    let items: [VideoItem]
    let nextCursor: String?
    let hasMore: Bool
}

/// GET /subscriptions is account-specific. The channel URL is passed without
/// guessing or rebuilding service/channel identifiers.
struct TVSubscription: Decodable, Identifiable {
    let channelUrl: String
    let name: String
    let avatarUrl: String
    let subscribedAt: Int64?
    var groupIds: [String]? = nil
    var id: String { channelUrl }
}

struct TVSubscriptionCreate: Encodable {
    let channelUrl: String
    let name: String
    let avatarUrl: String
}

struct TVChannelPage: Decodable {
    let name: String
    let description: String?
    let avatarUrl: String?
    let bannerUrl: String?
    let subscriberCount: Int64?
    let isVerified: Bool?
    let videos: [VideoItem]
    let nextpage: String?
    let hasCourses: Bool?
    var totalCount: Int? = nil
}

/// A feed page (HTTP 200) or first-generation "preparing" reply
/// (HTTP 202) share one non-throwing Decodable wire representation.
struct TVSubscriptionFeedPage: Decodable {
    let videos: [VideoItem]?
    let nextpage: String?
    let code: String?
    let retryAfterMs: Int?
    var progress: TVSubscriptionFeedProgress? = nil
    var generation: Int64? = nil
    var generatedAt: Int64? = nil
    var refreshing: Bool? = nil
}

struct TVSubscriptionFeedProgress: Decodable, Equatable {
    let channels: Int
    let left: Int
    let elapsedMs: Int64
    let remainingMs: Int64
    let held: Bool

    var completed: Int { max(0, channels) - min(max(0, channels), max(0, left)) }
    var total: Int { max(0, channels) }
    var roundedRemainingSeconds: Int {
        let ms = min(3_600_000, max(0, remainingMs))
        return Int((ms + 4_999) / 5_000 * 5)
    }
}

struct SearchResults: Decodable {
    let items: [VideoItem]
    let nextpage: String?
    let searchSuggestion: String?
    let isCorrectedSearch: Bool?
    let playlists: [TVPublicPlaylistSummary]?
    let channels: [TVChannelSearchResult]?
    var totalCount: Int? = nil
}

/// One route decision for YouTube playback and the stream-information API.
/// Post-live recordings use SABR/VOD, even if legacy metadata has isLive=true.
enum TVYouTubeStreamRouting {
    static func isLiveHLS(_ video: VideoItem) -> Bool {
        TVLiveStreamDisplayPolicy.isOngoing(video)
    }

    static func endpoint(for video: VideoItem) -> String {
        isLiveHLS(video) ? "streams/youtube/live" : "streams/youtube/sabr"
    }
}

/// Go /streams storyboard contract. A page contains a grid of preview
/// frames in row-major order; durationPerFrame is in milliseconds.
struct TVSeekStoryboard: Decodable, Equatable {
    let urls: [String]
    let frameWidth: Int
    let frameHeight: Int
    let totalCount: Int
    let durationPerFrame: Int
    let framesPerPageX: Int
    let framesPerPageY: Int

    struct Frame: Equatable {
        let url: URL
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    private var valid: Bool {
        (1...1024).contains(frameWidth) && (1...1024).contains(frameHeight) &&
        (1...64).contains(framesPerPageX) && (1...64).contains(framesPerPageY) &&
        frameWidth * framesPerPageX <= 4096 && frameHeight * framesPerPageY <= 4096 &&
        totalCount > 0 && durationPerFrame > 0 && !urls.isEmpty
    }

    static func frame(in storyboards: [Self], at milliseconds: Int64,
                      origin: URL) -> Frame? {
        // Prefer useful preview resolution; never fetch a gigantic sprite.
        for board in storyboards.filter({ $0.valid }).sorted(by: {
            $0.frameWidth * $0.frameHeight > $1.frameWidth * $1.frameHeight
        }) {
            let index = Int(min(Int64(board.totalCount - 1),
                                max(0, milliseconds) / Int64(board.durationPerFrame)))
            let perPage = board.framesPerPageX * board.framesPerPageY
            let page = index / perPage
            guard board.urls.indices.contains(page),
                  let remote = URLComponents(string: board.urls[page]),
                  remote.scheme == "https", remote.host?.lowercased() == "i.ytimg.com",
                  remote.path.hasPrefix("/sb/"), remote.user == nil,
                  remote.password == nil, remote.port == nil,
                  let remoteURL = remote.url else { continue }
            // Use the same dedicated Go storyboard proxy as the web client.
            var proxy = URLComponents(url: origin.appendingPathComponent("api")
                .appendingPathComponent("proxy/image"), resolvingAgainstBaseURL: false)
            proxy?.setTypeTypeQueryItems([URLQueryItem(name: "url", value: remoteURL.absoluteString)])
            guard let url = proxy?.url else { continue }
            let cell = index % perPage
            return Frame(url: url, x: (cell % board.framesPerPageX) * board.frameWidth,
                         y: (cell / board.framesPerPageX) * board.frameHeight,
                         width: board.frameWidth, height: board.frameHeight)
        }
        return nil
    }
}

/// Creator-supplied macro markers, separate from SponsorBlock intervals.
/// Go exposes whole seconds and may omit the independent preview image.
struct TVVideoChapter: Decodable, Equatable, Identifiable {
    let title: String
    let startMs: Int64
    let previewUrl: String?
    var id: Int64 { startMs }

    private enum CodingKeys: String, CodingKey {
        case title, startTimeSeconds, previewUrl
    }

    init(title: String, startMs: Int64, previewUrl: String? = nil) {
        self.title = title
        self.startMs = startMs
        self.previewUrl = previewUrl
    }

    // A broken individual chapter must not prevent stream metadata from
    // being decoded. Discard invalid values during normalization.
    init(from decoder: Decoder) throws {
        guard let fields = try? decoder.container(keyedBy: CodingKeys.self) else {
            self.init(title: "", startMs: -1)
            return
        }
        let seconds = (try? fields.decode(Int64.self, forKey: .startTimeSeconds)) ?? -1
        let (milliseconds, overflow) = seconds.multipliedReportingOverflow(by: 1_000)
        self.init(title: (try? fields.decode(String.self, forKey: .title)) ?? "",
                  startMs: overflow ? -1 : milliseconds,
                  previewUrl: try? fields.decode(String.self, forKey: .previewUrl))
    }
}

enum TVChapterTimeline {
    static func normalized(_ chapters: [TVVideoChapter]) -> [TVVideoChapter] {
        var byStart: [Int64: TVVideoChapter] = [:]
        for chapter in chapters {
            let title = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard chapter.startMs >= 0, !title.isEmpty else { continue }
            if byStart[chapter.startMs] == nil {
                byStart[chapter.startMs] = TVVideoChapter(
                    title: title, startMs: chapter.startMs, previewUrl: chapter.previewUrl)
            }
        }
        return byStart.values.sorted { $0.startMs < $1.startMs }
    }

    static func playable(_ chapters: [TVVideoChapter], durationMs: Int64,
                         live: Bool) -> [TVVideoChapter] {
        guard !live, durationMs > 0 else { return [] }
        if let last = chapters.last, last.startMs < durationMs { return chapters }
        return Array(chapters.prefix { $0.startMs < durationMs })
    }

    /// Input is normalized once when the metadata arrives. A position before
    /// the first chapter has no active chapter (do not invent an intro).
    static func index(in chapters: [TVVideoChapter], at positionMs: Int64) -> Int? {
        var low = 0
        var high = chapters.count
        while low < high {
            let middle = low + (high - low) / 2
            if chapters[middle].startMs <= positionMs { low = middle + 1 }
            else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }

    static func focusedRange(in chapters: [TVVideoChapter], id: Int64,
                             durationMs: Int64) -> Range<Int64>? {
        guard let i = index(in: chapters, at: id), chapters[i].id == id else { return nil }
        let start = chapters[i].startMs
        let end = i + 1 < chapters.count ? min(chapters[i + 1].startMs, durationMs) : durationMs
        guard start < end else { return nil }
        return start..<end
    }

    /// Only same-origin public proxy requests or trusted YouTube artwork.
    /// The special image route is reserved for the seek sprite sheets.
    static func previewURL(_ value: String?, origin: URL) -> URL? {
        guard let value, !value.isEmpty,
              let parts = URLComponents(string: value),
              parts.user == nil, parts.password == nil else { return nil }
        let relative = parts.scheme == nil && parts.host == nil && value.hasPrefix("/api/proxy?")
        let sameOrigin = parts.scheme == origin.scheme &&
            parts.host?.lowercased() == origin.host?.lowercased() && parts.port == origin.port
        if (relative || sameOrigin), parts.path == "/api/proxy",
           let nested = parts.queryItems?.first(where: { $0.name == "url" })?.value {
            return proxyURL(nested, origin: origin)
        }
        return proxyURL(value, origin: origin)
    }

    private static func proxyURL(_ value: String, origin: URL) -> URL? {
        guard let parts = URLComponents(string: value), parts.scheme == "https",
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(),
              host == "ytimg.com" || host.hasSuffix(".ytimg.com"),
              let remote = parts.url else { return nil }
        var proxy = URLComponents(url: origin.appendingPathComponent("api")
            .appendingPathComponent("proxy"), resolvingAgainstBaseURL: false)
        proxy?.setTypeTypeQueryItems([URLQueryItem(name: "url", value: remote.absoluteString)])
        return proxy?.url
    }
}

struct StreamInfo: Decodable {
    let id: String?
    let title: String?
    let isLive: Bool?
    let hlsUrl: String?
    let description: String?
    let sponsorBlockSegments: [TVSponsorBlockSegment]?
    let category: String?
    let uploaderName: String?
    let uploaderUrl: String?
    let viewCount: Int64?
    let likeCount: Int64?
    let dislikeCount: Int64?
    let relatedStreams: [VideoItem]?
    let endScreenElements: [TVEndScreenElement]?
    let publishedAt: Int64?
    let uploaded: Int64?
    let uploadDate: String?
    var duration: Int? = nil
    var isShortFormContent: Bool? = nil
    var subtitles: [SabrBootstrap.Subtitle]? = nil
    var previewFrames: [TVSeekStoryboard]? = nil
    var streamSegments: [TVVideoChapter]? = nil
    var thumbnailUrl: String? = nil
    var uploaderAvatarUrl: String? = nil
}

enum TypeTypeError: LocalizedError {
    case invalidServerAddress
    case insecureHTTP
    case incompatibleServer(Int)
    case http(Int, String)
    case unexpectedResponse
    case unavailableFormat
    case missingVideoDuration
    case videoUnavailable
    case retryAfter(Int, String, Int)
    case serverDetails(Int, String, String)
    case blocked(Int, String, TVStreamProblem)
    case loginMissingFields
    case loginInvalidCredentials
    case loginDisabled
    case accountSuspended
    case providerAccessBlocked(recovering: Bool, retryAfter: Int)

    var errorDescription: String? {
        switch self {
        case .invalidServerAddress:
            return TVL10n.value("error.serverAddress")
        case .insecureHTTP:
            return TVL10n.value("error.localHTTP")
        case .incompatibleServer(let version):
            return TVL10n.formatted("error.apiVersion", version)
        case .http(let status, let path):
            return TVL10n.formatted("error.http", status, path)
        case .unexpectedResponse:
            return TVL10n.value("error.invalidReply")
        case .unavailableFormat:
            return TVL10n.value("error.noFormat")
        case .missingVideoDuration:
            return TVL10n.value("action.durationUnavailable")
        case .videoUnavailable:
            return TVL10n.value("player.videoUnavailable")
        case .retryAfter(let status, let route, let seconds):
            return TVL10n.formatted("error.retryAfter", status, seconds, route)
        case .serverDetails(_, _, let message), .blocked(_, let message, _):
            return message
        case .loginMissingFields:
            return TVL10n.value("login.missingFields")
        case .loginInvalidCredentials:
            return TVL10n.value("login.invalidCredentials")
        case .loginDisabled:
            return TVL10n.value("login.disabled")
        case .accountSuspended:
            return TVL10n.value("login.accountSuspended")
        case .providerAccessBlocked(let recovering, _):
            return TVL10n.value(recovering ? "player.youtubeRecovering" : "player.youtubeBlocked")
        }
    }
}

extension URLComponents {
    /// Foundation leaves these characters literal. Go decodes "+" as a
    /// space and rejects a parameter containing an unescaped semicolon.
    mutating func setTypeTypeQueryItems(_ items: [URLQueryItem]?) {
        queryItems = items
        guard let encoded = percentEncodedQuery,
              encoded.contains("+") || encoded.contains(";") else { return }
        percentEncodedQuery = encoded
            .replacingOccurrences(of: "+", with: "%2B")
            .replacingOccurrences(of: ";", with: "%3B")
    }
}

/// Encode an external video URL as ONE path component, as the Android
/// LibraryWriteApi does. Slashes, queries and percent signs must not become
/// API route structure, especially when deleting favorites or Watch Later.
enum TVLibraryRoutes {
    static func mediaURL(base: URL, collection: String,
                         videoURL: String) throws -> URL {
        guard (collection == "favorites" || collection == "watch-later" ||
               collection == "progress" || collection == "videos" || collection == "dislikes"),
              !videoURL.isEmpty else { throw TypeTypeError.invalidServerAddress }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        guard let component = videoURL.addingPercentEncoding(withAllowedCharacters: allowed),
              var parts = URLComponents(
                url: base.appendingPathComponent(collection, isDirectory: true),
                resolvingAgainstBaseURL: false
              ) else { throw TypeTypeError.invalidServerAddress }
        parts.percentEncodedPath += component
        guard let url = parts.url else { throw TypeTypeError.invalidServerAddress }
        return url
    }
}

/// History is an event feed on some TypeType Server versions. A viewer
/// should see each video once, in most-recent-first order, even if it was
/// started repeatedly during testing. YouTube URL variants share one ID.
enum TVHistoryDeduplicator {
    static func key(for video: VideoItem) -> String {
        VideoAddress.youtubeID(video.url).map { "yt:" + $0 }
            ?? (!video.url.isEmpty ? "url:" + video.url : "id:" + video.id)
    }

    static func unique(_ videos: [VideoItem]) -> [VideoItem] {
        var seen = Set<String>()
        return videos.filter { seen.insert(key(for: $0)).inserted }
    }

    static func appendUnique(_ page: [VideoItem], to current: [VideoItem]) -> [VideoItem] {
        var seen = Set(current.map { key(for: $0) })
        return page.filter { seen.insert(key(for: $0)).inserted }
    }
}

struct TVWatchLaterWrite: Encodable {
    let url: String
    let title: String
    let thumbnail: String
    let duration: Int
    let channelName: String
    let channelUrl: String
    let channelAvatar: String

    init(video: VideoItem) {
        url = video.url
        title = video.title
        thumbnail = video.thumbnailUrl ?? ""
        duration = max(0, video.duration ?? 0)
        channelName = video.uploaderName ?? ""
        channelUrl = video.uploaderUrl ?? ""
        channelAvatar = ""
    }
}

/// The same /api/ v1 JSON contract used by TypeType-TV (Android).
/// No private Apple APIs, authentication token, or TLS bypass.
struct TypeTypeAPI {
    // Use the packaged version for every request, including authentication and SABR.
    static let userAgent: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        return "TypeTypeTV-tvOS/\(version)"
    }()

    let origin: URL
    private let base: URL
    private let session: URLSession
    private let injectedToken: String?
    private let tracksServerAvailability: Bool
    // A deferred operation must not pick up a different profile's token.
    // Keep renewal available for the original JWT subject.
    private let accountBinding: String?
    private var rawAccountToken: String? {
        injectedToken ?? TypeTypeCredentials.shared.token(for: origin)
    }
    private var accountToken: String? {
        let current = rawAccountToken
        guard let binding = accountBinding else { return current }
        guard !binding.isEmpty, let current,
              TVJWTClaims.sameAccount(binding, current) else { return nil }
        return current
    }

    /// Used by account-bound media transport without exposing credentials
    /// in logs, cache filenames, or UI state.
    var authorizationToken: String? { accountToken }

    var isCurrentAccount: Bool {
        guard let binding = accountBinding else { return true }
        if binding.isEmpty { return rawAccountToken?.isEmpty != false }
        return accountToken != nil
    }

    /// Capture before queuing work, not after waiting for a predecessor.
    func boundToCurrentAccount() -> TypeTypeAPI {
        guard accountBinding == nil else { return self }
        return TypeTypeAPI(bound: self, accountBinding: accountToken ?? "")
    }

    private init(bound api: TypeTypeAPI, accountBinding: String) {
        origin = api.origin
        base = api.base
        session = api.session
        injectedToken = api.injectedToken
        tracksServerAvailability = api.tracksServerAvailability
        self.accountBinding = accountBinding
    }

    // Read the existing token subject only to suppress guest history locally.
    // The server remains the sole authority for authentication/authorization.
    var isGuestSession: Bool {
        guard let token = accountToken, !token.isEmpty else { return true }
        return TVJWTClaims.userID(from: token)?.hasPrefix("guest:") == true
    }

    // Account-specific metadata must not leak between household profiles.
    // This key is process-local and never appears in logs or HTTP requests.
    var metadataCacheScope: String {
        origin.absoluteString + "|" + (accountToken ?? "guest")
    }

    /// Stable through access-token renewal but not through account switches.
    var accountIdentityScope: String {
        origin.absoluteString + "|" + (accountToken.flatMap { TVJWTClaims.userID(from: $0) } ?? accountToken ?? "anonymous")
    }

    init(address: String, session injectedSession: URLSession? = nil, token injectedToken: String? = nil) throws {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = URLComponents(string: text)?.scheme?.lowercased(),
              let mode = TVConnectionMode(rawValue: scheme) else {
            throw TypeTypeError.invalidServerAddress
        }
        origin = try TVServerAddress.make(hostInput: text, mode: mode)
        base = origin.appendingPathComponent("api", isDirectory: true)
        session = injectedSession ?? TVNetwork.session(for: origin)
        self.injectedToken = injectedToken
        tracksServerAvailability = injectedSession == nil
        accountBinding = nil
    }

    func relativeMediaURL(_ value: String?) -> URL? {
        guard let value, !value.isEmpty else { return nil }
        if let full = URL(string: value), let scheme = full.scheme {
            if scheme == "https" { return full }
            if scheme == "http", let host = full.host,
               TVServerAddress.isLocalHost(host) { return full }
            return nil
        }
        // TypeType generally emits absolute or origin-relative paths.
        // A scheme-relative URL (//other-host/...) is NOT an origin-relative
        // path. Reject it rather than implicitly inheriting our connection
        // scheme and accidentally accepting a remote HTTP media endpoint.
        guard !value.hasPrefix("//"),
              let parts = URLComponents(string: value),
              parts.scheme == nil, parts.host == nil,
              parts.user == nil, parts.password == nil,
              let resolved = URL(string: value, relativeTo: origin)?.absoluteURL,
              resolved.scheme == origin.scheme,
              resolved.host?.lowercased() == origin.host?.lowercased(),
              resolved.port == origin.port else { return nil }
        return resolved
    }

    /// Signed TypeType manifests are API-relative, not frontend-relative.
    /// The official web client also prefixes /api for this exact route.
    func hlsPlaybackURL(_ value: String?) -> URL? {
        guard let value else { return nil }
        if value.hasPrefix("/streams/hls-manifest?") {
            return relativeMediaURL("/api" + value)
        }
        return relativeMediaURL(value)
    }

    func instance(timeout: TimeInterval? = nil) async throws -> InstanceInfo {
        try await get("instance", timeout: timeout)
    }

    /// Optional services are independent of instance health and authentication.
    /// Fetch only from the Server settings screen, without global outage probes
    /// or token renewal when one component is unavailable.
    func componentVersions() async -> [TVVersionComponent: TVComponentVersion] {
        await withTaskGroup(of: (TVVersionComponent, TVComponentVersion?).self) { group in
            for component in TVVersionComponent.allCases {
                group.addTask { (component, await self.componentVersion(component)) }
            }
            var result: [TVVersionComponent: TVComponentVersion] = [:]
            for await (component, version) in group {
                if let version { result[component] = version }
            }
            return result
        }
    }

    private func componentVersion(_ component: TVVersionComponent) async -> TVComponentVersion? {
        var request = URLRequest(url: base.appendingPathComponent("version/" + component.rawValue),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode), !Task.isCancelled else { return nil }
        return try? JSONDecoder().decode(TVComponentVersion.self, from: data)
    }

    /// Public, lightweight health check. Do not retry authentication or
    /// run provider extraction to decide whether the instance is reachable.
    func probeServerAvailability() async -> TVServerProbe {
        var request = URLRequest(url: base.appendingPathComponent("instance"))
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return TVServerProbe(available: false) }
            // An authentication/authorization failure is not a network outage.
            if [401, 403].contains(http.statusCode) { return TVServerProbe(available: true) }
            guard (200..<300).contains(http.statusCode) else { return TVServerProbe(available: false) }
            let info = try JSONDecoder().decode(InstanceInfo.self, from: data)
            return TVServerProbe(available: true, version: info.version)
        } catch { return TVServerProbe(available: false) }
    }

    func validate() async throws {
        let info = try await instance()
        guard info.apiVersion == 1 else { throw TypeTypeError.incompatibleServer(info.apiVersion) }
    }

    /// TypeType's existing local account endpoint. Only the returned access
    /// token is persisted by the caller; the password is never saved.
    func passwordLogin(identifier: String, password: String) async throws -> String {
        try await passwordLoginSession(identifier: identifier, password: password).accessToken
    }

    func passwordLoginSession(identifier: String, password: String) async throws -> TVAuthLoginSession {
        let cleanIdentifier = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanIdentifier.isEmpty, !password.isEmpty else {
            throw TypeTypeError.loginMissingFields
        }
        var request = URLRequest(url: base.appendingPathComponent("auth/login"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(
            TVPasswordLoginRequest(identifier: cleanIdentifier, password: password)
        )
        // No guest/account bearer token on this credential-based endpoint.
        let (data, result) = try await session.data(for: request)
        guard let response = result as? HTTPURLResponse else {
            throw TypeTypeError.unexpectedResponse
        }
        switch response.statusCode {
        case 200: break
        case 401: throw TypeTypeError.loginInvalidCredentials
        case 403:
            if TVServerErrorMapping.decoded(data)?.error == "Account suspended" {
                throw TypeTypeError.accountSuspended
            }
            throw TypeTypeError.loginDisabled
        default: throw TVServerErrorMapping.apiError(
            data: data, response: response, route: "auth/login"
        )
        }
        let reply = try JSONDecoder().decode(TVPasswordLoginResponse.self, from: data)
        guard !reply.accessToken.isEmpty else { throw TypeTypeError.unexpectedResponse }
        return TVAuthLoginSession(
            accessToken: reply.accessToken,
            refreshToken: TVAuthCookie.token(from: response, for: origin)
        )
    }

    /// Resolve the actual signed-in account, or distinguish a guest token.
    /// This lookup is repeated when opening Account so a previous app launch
    /// can restore the correct visible identity from the existing Keychain token.
    func currentAccount() async throws -> TVAccountIdentity? {
        guard let bearer = accountToken, !bearer.isEmpty else { return nil }
        var request = URLRequest(url: base.appendingPathComponent("auth/me"))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let (data, result) = try await authenticatedData(for: request)
        guard let response = result as? HTTPURLResponse else {
            throw TypeTypeError.unexpectedResponse
        }
        guard response.statusCode == 200 else {
            if response.statusCode == 401 {
                // Helpful when diagnosing a signed-in account that becomes
                // unauthorized after an update. Never log credentials.
                NSLog("TypeType AUTH auth/me returned 401 (bearer was supplied)")
            }
            throw TVServerErrorMapping.apiError(
                data: data, response: response, route: "auth/me"
            )
        }
        return try JSONDecoder().decode(TVAccountIdentity.self, from: data)
    }

    /// A public handle is optional; the account endpoint exposes the real name.
    /// Only call it when adding a login or repairing a missing/opaque label.
    func resolvedAccountLabel(_ identity: TVAccountIdentity, fallback: String?,
                              lookUp: Bool = false) async -> String? {
        if let name = identity.visibleName { return name }
        let known = fallback?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usable = known.flatMap { value in
            value.isEmpty || value == identity.id || value == TVL10n.value("login.accountActive")
                ? nil : value
        }
        guard !identity.isGuest, lookUp || usable == nil else { return usable }
        let scope = accountIdentityScope
        struct Profile: Decodable { let name: String?; let email: String? }
        if let profile: Profile = try? await get("profile/account"),
           accountIdentityScope == scope {
            for field in [profile.name, profile.email] {
                if let value = field?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty { return value }
            }
        }
        return usable
    }

    /// Keep a stored display name in sync without querying profile/account
    /// on every launch or focus movement. Never persist another user's data.
    @MainActor
    func rememberActiveAccount(_ identity: TVAccountIdentity) async {
        let credentials = TypeTypeCredentials.shared
        guard !identity.isGuest, let token = credentials.token(for: origin) else { return }
        let label = await resolvedAccountLabel(identity, fallback: credentials.displayIdentifier(for: origin))
        guard !Task.isCancelled, let active = credentials.token(for: origin),
              TVJWTClaims.sameAccount(active, token),
              TVJWTClaims.userID(from: active) == identity.id else { return }
        if credentials.remember(identity, token: active, displayIdentifier: label, for: origin) {
            credentials.saveDisplayIdentifier(label, for: origin)
        }
    }

    /// Cursor based TypeType recommendations. The first page is delivered
    /// without a cursor; subsequent pages use the exact server cursor.
    func home(cursor: String? = nil, limit: Int = 30) async throws -> HomeRecommendations {
        var query = [
            URLQueryItem(name: "service", value: "0"),
            URLQueryItem(name: "limit", value: String(min(60, max(1, limit))))
        ]
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        return try await get("recommendations/home", query: query)
    }

    /// Mirrors the web client's channel list and channel route. The server
    /// expects the original subscribed channel URL as query parameter.
    func subscriptions() async throws -> [TVSubscription] {
        try await get("subscriptions")
    }

    /// Same account-scoped subscriptions API used by the server/web client.
    /// The server canonicalizes channel URLs; keep the returned URL as the
    /// authoritative key for displaying state and later unsubscription.
    func subscribe(channelURL: String, name: String,
                   avatarURL: String) async throws -> TVSubscription {
        try await postJSON("subscriptions", payload: TVSubscriptionCreate(
            channelUrl: channelURL, name: name, avatarUrl: avatarURL
        ))
    }

    func unsubscribe(channelURL: String) async throws {
        var parts = URLComponents(
            url: base.appendingPathComponent("subscriptions"),
            resolvingAgainstBaseURL: false
        )
        parts?.setTypeTypeQueryItems([URLQueryItem(name: "url", value: channelURL)])
        guard let url = parts?.url else { throw TypeTypeError.invalidServerAddress }
        try await writeLibrary(url, method: "DELETE", body: nil)
    }

    /// Stable server-side cursor ordering: dates are filtered client-side.
    /// The order must accompany every cursor request to keep the snapshot
    /// consistent; only the subscriptions screen changes this value.
    func subscriptionFeed(cursor: String? = nil, limit: Int = 30,
                          order: TVSubscriptionFeedOrder = .newest,
                          group: TVSubscriptionGroupFilter = .all) async throws -> TVSubscriptionFeedPage {
        var query = [
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 100)))),
            URLQueryItem(name: "order", value: order.rawValue)
        ]
        if let cursor, !cursor.isEmpty {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        switch group {
        case .all: break
        case .ungrouped: query.append(URLQueryItem(name: "ungrouped", value: "true"))
        case .group(let id): query.append(URLQueryItem(name: "groupId", value: id))
        }
        return try await get("subscriptions/feed", query: query)
    }

    func subscriptionGroups() async throws -> [TVSubscriptionGroup] {
        try await get("subscriptions/groups")
    }

    func subscriptionGroupMemberships() async throws -> [TVSubscription] {
        try await get("subscriptions/group-memberships")
    }

    func createSubscriptionGroup(name: String) async throws -> TVSubscriptionGroup {
        try await postJSON("subscriptions/groups", payload: TVSubscriptionGroupWrite(name: name))
    }

    private func subscriptionGroupURL(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw TypeTypeError.invalidServerAddress }
        return base.appendingPathComponent("subscriptions/groups").appendingPathComponent(id)
    }

    func changeSubscriptionGroup(_ id: String, name: String? = nil,
                                 hiddenFromAll: Bool? = nil) async throws {
        try await writeLibrary(try subscriptionGroupURL(id), method: "PUT",
            body: try JSONEncoder().encode(TVSubscriptionGroupWrite(name: name, hiddenFromAll: hiddenFromAll)))
    }

    func deleteSubscriptionGroup(_ id: String) async throws {
        try await writeLibrary(try subscriptionGroupURL(id), method: "DELETE", body: nil)
    }

    func setSubscriptionGroupMembership(_ id: String, channelURL: String, included: Bool) async throws {
        struct Write: Encodable { let channelUrl: String }
        let target = try subscriptionGroupURL(id).appendingPathComponent("channels")
        try await writeLibrary(target, method: included ? "PUT" : "DELETE",
                               body: try JSONEncoder().encode(Write(channelUrl: channelURL)))
    }

    func searchChannel(_ channelURL: String, term: String, nextpage: String? = nil) async throws -> TVChannelPage {
        let target = try TVChannelSearchAddress.url(channelURL: channelURL, term: term)
        return try await channel(target, nextpage: nextpage, sort: "")
    }

    func channel(_ channelURL: String, nextpage: String? = nil,
                 shorts: Bool = false, sort: String = "latest") async throws -> TVChannelPage {
        var requestURL = channelURL
        if shorts, var parts = URLComponents(string: channelURL),
           let host = parts.host?.lowercased(),
           host == "youtube.com" || host.hasSuffix(".youtube.com") {
            // The server's channel-tab resolver selects Shorts from the URL.
            let basePath = parts.path.replacingOccurrences(
                of: "/+$", with: "", options: .regularExpression
            )
            parts.path = basePath.hasSuffix("/shorts") ? basePath : basePath + "/shorts"
            parts.query = nil
            parts.fragment = nil
            requestURL = parts.url?.absoluteString ?? channelURL
        }
        var query = [URLQueryItem(name: "url", value: requestURL)]
        if !shorts && ["latest", "popular", "oldest"].contains(sort) {
            query.append(URLQueryItem(name: "sort", value: sort))
        }
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        let (result, response): (TVChannelPage, HTTPURLResponse) =
            try await getResponse("channel", query: query)
        var page = result
        page.totalCount = TVSearchResultCount.serverTotal(
            header: response.value(forHTTPHeaderField: "X-Total-Count"), body: page.totalCount)
        return page
    }

    func channelPlaylists(_ url: String, tab: String = "playlists",
                          nextpage: String? = nil) async throws -> TVChannelPlaylistPage {
        var query = [URLQueryItem(name: "url", value: url),
                     URLQueryItem(name: "tab", value: tab == "courses" ? "courses" : "playlists")]
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        return try await get("channel/playlists", query: query)
    }

    func channelPosts(_ url: String, nextpage: String? = nil) async throws -> TVCommunityPostsPage {
        var query = [URLQueryItem(name: "url", value: url)]
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        return try await get("channel/posts", query: query)
    }

    func channelPodcasts(_ url: String, nextpage: String? = nil) async throws -> TVPodcastPage {
        var query = [URLQueryItem(name: "url", value: url)]
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        return try await get("podcasts", query: query)
    }

    func podcastEpisodes(_ url: String, nextpage: String? = nil) async throws -> TVPodcastEpisodesPage {
        var query = [URLQueryItem(name: "url", value: url)]
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        return try await get("podcasts/episodes", query: query)
    }

    /// The current Go server supports DELETE /account. Read only the
    /// identity and profile information needed for confirmation and cleanup.
    func accountDeletionInfo() async throws -> TVAccountDeletionInfo {
        guard !isGuestSession, let token = accountToken else {
            throw TypeTypeError.http(401, "account")
        }
        async let identity: TVAccountDeletionIdentity = get("profile/account")
        async let profiles: TVAccountDeletionProfiles = get("profiles")
        let (account, household) = try await (identity, profiles)
        guard accountToken == token else { throw CancellationError() }
        guard !household.profiles.isEmpty,
              household.profiles.contains(where: { $0.id == household.activeProfileId })
        else { throw TypeTypeError.unexpectedResponse }
        return TVAccountDeletionInfo(managedByOidc: account.managedByOidc,
            profileIDs: Set(household.profiles.map(\.id)), token: token)
    }

    /// The destructive request is never a capability probe, and is never
    /// automatically retried after a network failure or account change.
    func deleteOwnAccount(_ info: TVAccountDeletionInfo, confirmation: String) async throws {
        guard !isGuestSession, accountToken == info.token, !confirmation.isEmpty else {
            throw TypeTypeError.http(401, "account")
        }
        var request = authorizedRequest(base.appendingPathComponent("account"), method: "DELETE")
        request.setValue("Bearer " + info.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = info.managedByOidc ? "email" : "currentPassword"
        request.httpBody = try JSONEncoder().encode([key: confirmation])
        let (data, reply) = try await session.data(for: request)
        guard let http = reply as? HTTPURLResponse else { throw TypeTypeError.unexpectedResponse }
        guard http.statusCode == 204 else {
            if http.statusCode == 403 {
                throw TVAccountDeletionError.confirmation
            }
            if http.statusCode == 409 {
                throw TVAccountDeletionError.lastAdmin
            }
            throw TVServerErrorMapping.apiError(data: data, response: http, route: "account")
        }
    }

    func libraryLayout() async throws -> TVLibraryLayout {
        try await get("settings/layouts/library", timeout: 4)
    }

    func setLibraryLayout(_ layout: TVLibraryLayout) async throws -> TVLibraryLayout {
        let path = "settings/layouts/library"
        guard !isGuestSession else { throw TypeTypeError.http(401, path) }
        guard layout.items.count <= 40 else { throw TypeTypeError.unexpectedResponse }
        var request = authorizedRequest(base.appendingPathComponent(path), method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(layout)
        let (data, response) = try await authenticatedData(for: request)
        guard let http = response as? HTTPURLResponse else { throw TypeTypeError.unexpectedResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw TVServerErrorMapping.apiError(data: data, response: http, route: path)
        }
        return try JSONDecoder().decode(TVLibraryLayout.self, from: data)
    }

    /// TypeType Server merges and validates the PUT payload with current settings.
    func accountSettings() async throws -> TVServerSettings {
        try await get("settings")
    }

    func setAccountSetting(_ field: String, value: TVSettingValue) async throws -> TVServerSettings {
        try await setAccountSettings([field: value])
    }

    /// Write related account preferences in one atomic PUT, like the web UI.
    func setAccountSettings(_ fields: [String: TVSettingValue]) async throws -> TVServerSettings {
        guard let url = URLComponents(url: base.appendingPathComponent("settings"), resolvingAgainstBaseURL: false)?.url else {
            throw TypeTypeError.invalidServerAddress
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        guard let token = accountToken, !token.isEmpty else {
            throw TypeTypeError.http(401, "settings")
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(fields)
        let (data, response) = try await authenticatedData(for: request)
        guard let response = response as? HTTPURLResponse else {
            throw TypeTypeError.unexpectedResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            throw TVServerErrorMapping.apiError(
                data: data, response: response, route: "settings"
            )
        }
        return try JSONDecoder().decode(TVServerSettings.self, from: data)
    }

    func remoteCommandStream(deviceID: String, name: String,
                             onEvent: @escaping @MainActor (TVRemoteCommand?) -> Void) async throws {
        guard !isGuestSession, isCurrentAccount else { throw CancellationError() }
        var parts = URLComponents(url: base.appendingPathComponent("remote/tv/commands"),
                                  resolvingAgainstBaseURL: false)
        parts?.setTypeTypeQueryItems([
            URLQueryItem(name: "deviceId", value: deviceID),
            URLQueryItem(name: "name", value: name)
        ])
        guard let url = parts?.url else { throw TypeTypeError.invalidServerAddress }
        var request = authorizedRequest(url, method: "GET")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 60
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TypeTypeError.unexpectedResponse }
        if http.statusCode == 401 {
            // Use the ordinary authenticated request path for single-flight
            // JWT renewal, then reconnect with the refreshed account token.
            _ = try? await currentAccount()
        }
        guard http.statusCode == 200,
              http.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true
        else { throw TypeTypeError.http(http.statusCode, "remote/tv/commands") }
        var event = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard isCurrentAccount else { throw CancellationError() }
            if line.hasPrefix("event: ") { event = String(line.dropFirst(7)) }
            else if line.hasPrefix("data: ") {
                // The server emits single-line JSON events and comment
                // heartbeats. Ignore unknown/malformed commands.
                if event == "hello" { await onEvent(nil) }
                if event == "command", line.utf8.count <= 16_384,
                   let command = try? JSONDecoder().decode(TVRemoteCommand.self,
                        from: Data(line.dropFirst(6).utf8)) {
                    await onEvent(command)
                }
                event = ""
            }
        }
    }

    func setRemoteTVState(_ state: TVRemoteState) async throws {
        guard !isGuestSession else { throw CancellationError() }
        try await writeLibrary(base.appendingPathComponent("remote/tv/state"), method: "POST",
                               body: try JSONEncoder().encode(state))
    }

    /// Active playback presence is separate from saved /progress and may
    /// be disabled by the administrator. It must not block media playback.
    func sessionPlaybackStart(_ payload: TVPlaybackPresenceVideo) async throws {
        try await writeLibrary(
            base.appendingPathComponent("sessions/playback/start"),
            method: "POST", body: try JSONEncoder().encode(payload)
        )
    }

    func sessionPlaybackProgress(_ payload: TVPlaybackPresenceVideo) async throws {
        try await writeLibrary(
            base.appendingPathComponent("sessions/playback/progress"),
            method: "POST", body: try JSONEncoder().encode(payload)
        )
    }

    func sessionPlaybackStop(_ identity: TVPlaybackPresenceIdentity) async throws {
        try await writeLibrary(
            base.appendingPathComponent("sessions/playback/stop"),
            method: "POST", body: try JSONEncoder().encode(identity)
        )
    }

    /// Progress is a separate account endpoint. Fetching it in batches avoids
    /// 30-60 independent network requests while browsing a thumbnail grid.
    func withProgress(_ videos: [VideoItem]) async -> [VideoItem] {
        let scoped = boundToCurrentAccount()
        let uniqueURLs = Array(Set(videos.map(\.url).filter { !$0.isEmpty }))
        guard !uniqueURLs.isEmpty, !scoped.isGuestSession else { return videos }
        var values: [String: Int64] = [:]
        for start in stride(from: 0, to: uniqueURLs.count, by: 200) {
            let group = Array(uniqueURLs[start..<min(start + 200, uniqueURLs.count)])
            do {
                let result: [TVProgressDTO] = try await scoped.postJSON(
                    "progress/batch", payload: TVProgressBatchWrite(videoUrls: group)
                )
                for item in result {
                    if let url = item.videoUrl { values[url] = max(0, item.position) }
                }
            } catch {
                // Progress is optional decoration. Do not hide videos when the
                // server/account cannot provide saved progress.
                break
            }
        }
        // One existing settings snapshot per batch; no per-row GET/observer.
        let threshold = await TVContentPreferences.shared.watchedThresholdPercent
        guard scoped.isCurrentAccount, !Task.isCancelled else { return videos }
        return videos.map { row in
            values[row.url].map {
                row.withProgress($0, thresholdPercent: threshold)
            } ?? row
        }
    }

    func playlists() async throws -> [TVPlaylistDTO] {
        try await get("playlists")
    }

    func playlist(_ id: String) async throws -> TVPlaylistDTO {
        try await get("playlists/\(id)")
    }

    func createPlaylist(name: String) async throws -> TVPlaylistDTO {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw TypeTypeError.unexpectedResponse }
        return try await postJSON("playlists", payload: TVCreatePlaylistWrite(name: clean))
    }

    private func validatedPlaylistID(_ id: String) throws -> String {
        guard !id.isEmpty,
              id.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil
        else { throw TypeTypeError.invalidServerAddress }
        return id
    }

    func renamePlaylist(_ id: String, name: String,
                        description: String = "") async throws {
        let id = try validatedPlaylistID(id)
        let next = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty else { throw TypeTypeError.invalidServerAddress }
        try await writeLibrary(
            base.appendingPathComponent("playlists/\(id)"),
            method: "PUT", body: try JSONEncoder().encode(
                TVUpdatePlaylistWrite(name: next, description: description)
            )
        )
    }

    func deletePlaylist(_ id: String) async throws {
        let id = try validatedPlaylistID(id)
        try await writeLibrary(base.appendingPathComponent("playlists/\(id)"),
                               method: "DELETE", body: nil)
    }

    func removeFromPlaylist(_ id: String, videoURL: String) async throws {
        let id = try validatedPlaylistID(id)
        let path = base.appendingPathComponent(
            "playlists/\(id)/videos", isDirectory: true
        )
        let url = try TVLibraryRoutes.mediaURL(
            base: path.deletingLastPathComponent(),
            collection: path.lastPathComponent, videoURL: videoURL
        )
        try await writeLibrary(url, method: "DELETE", body: nil)
    }

    func addToPlaylist(_ id: String, video: VideoItem) async throws {
        let id = try validatedPlaylistID(id)
        let payload = TVPlaylistVideoWrite(video: video)
        try await writeLibrary(base.appendingPathComponent("playlists/\(id)/videos"),
                               method: "POST", body: try JSONEncoder().encode(payload))
    }

    func blockedVideos() async throws -> [TVBlockedItem] {
        try await get("blocked/videos")
    }

    func blockedChannels() async throws -> [TVBlockedItem] {
        try await get("blocked/channels")
    }

    func blockedKeywords() async throws -> [TVBlockedKeyword] {
        try await get("blocked/keywords")
    }

    func removeBlock(_ category: TVBlockedCategory, value: String) async throws {
        let url = try TVBlockedRoutes.itemURL(base: base, category: category, key: value)
        try await writeLibrary(url, method: "DELETE", body: nil)
    }

    func addBlockedKeyword(_ raw: String) async throws {
        let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...100).contains(keyword.count) else {
            throw TypeTypeError.invalidServerAddress
        }
        try await writeLibrary(base.appendingPathComponent("blocked/keywords"),
                               method: "POST",
                               body: try JSONEncoder().encode(TVBlockedKeywordWrite(keyword: keyword)))
    }

    func blockVideo(_ video: VideoItem) async throws {
        try await writeLibrary(
            base.appendingPathComponent("blocked/videos"), method: "POST",
            body: try JSONEncoder().encode(TVBlockWrite(url: video.url, name: video.title,
                                                        thumbnailUrl: video.thumbnailUrl))
        )
    }

    func blockChannel(_ video: VideoItem) async throws {
        guard let channel = video.uploaderUrl, !channel.isEmpty else {
            throw TypeTypeError.unavailableFormat
        }
        try await writeLibrary(
            base.appendingPathComponent("blocked/channels"), method: "POST",
            body: try JSONEncoder().encode(
                TVBlockWrite(url: channel, name: video.uploaderName,
                             thumbnailUrl: nil)
            )
        )
    }

    private func postJSON<Reply: Decodable, Payload: Encodable>(
        _ path: String, payload: Payload
    ) async throws -> Reply {
        var request = authorizedRequest(base.appendingPathComponent(path), method: "POST")
        guard accountToken != nil else { throw TypeTypeError.http(401, path) }
        request.httpBody = try JSONEncoder().encode(payload)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await authenticatedData(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TypeTypeError.unexpectedResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw TVServerErrorMapping.apiError(
                data: data, response: http, route: path
            )
        }
        return try JSONDecoder().decode(Reply.self, from: data)
    }

    /// The server defaults GET /history to 60 raw events, often far fewer
    /// unique videos after deduplication. Fetch explicit pages by raw OFFSET;
    /// the UI merges unique videos and requests additional pages as needed.
    func historyPage(offset: Int, limit: Int = 100) async throws -> [VideoItem] {
        try await historyResultPage(offset: offset, limit: limit).items
    }

    /// Search title and channel name on the server, over the complete history.
    /// No local scan of already-loaded cards or request on individual keystrokes.
    func historyResultPage(offset: Int, limit: Int = 100,
                           search: String = "") async throws -> TVHistoryPage {
        guard !isGuestSession else { return TVHistoryPage(items: [], totalCount: 0) }
        var query = [
            URLQueryItem(name: "limit", value: String(max(1, min(1_000, limit)))),
            URLQueryItem(name: "offset", value: String(max(0, offset)))
        ]
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty { query.append(URLQueryItem(name: "q", value: term)) }
        let (rows, response): ([TVHistoryDTO], HTTPURLResponse) =
            try await getResponse("history", query: query)
        let total = TVSearchResultCount.serverTotal(
            header: response.value(forHTTPHeaderField: "X-Total-Count"))
        // A proxy can omit the count header, and the server may repair
        // titles/channel metadata after matching the stored history query.
        // Do not infer an unsupported search from the returned display text;
        // actual HTTP/decode failures still propagate through getResponse.
        return TVHistoryPage(items: rows.map(\.video), totalCount: total)
    }

    func library(_ section: TVLibrarySection) async throws -> [VideoItem] {
        switch section {
        case .history:
            guard !isGuestSession else { return [] }
            let rows: [TVHistoryDTO] = try await get("history")
            return TVHistoryDeduplicator.unique(rows.map(\.video))
        case .favorites:
            let rows: [TVFavoriteDTO] = try await get("favorites")
            return rows.map(\.video)
        case .dislikes:
            return try await dislikes().map(\.video)
        case .watchLater:
            let rows: [TVWatchLaterDTO] = try await get("watch-later")
            return rows.map(\.video)
        }
    }

    /// A badge/menu snapshot needs only exact stored URLs, not a fully
    /// decoded VideoItem for every saved video. Keep the same list endpoint
    /// and one request per account; optional metadata cannot break membership.
    func watchLaterMembershipURLs(timeout: TimeInterval? = nil) async throws -> [String] {
        struct Row: Decodable { let url: String }
        let rows: [Row] = try await get("watch-later", timeout: timeout)
        return rows.map(\.url)
    }

    /// Mutate the same server-side library as the Android TV app. No
    /// tvOS-local shadow favorites and no optimistic write without rollback.
    /// Favorites and Watch Later are keyed by exact URL on TypeType.
    /// Resolve equivalent YouTube URLs before inserting or deleting.
    func setHidden(videoURL: String, place: TVHiddenVideoPlace, hidden: Bool) async throws {
        guard !isGuestSession else { throw TypeTypeError.http(401, "hidden-videos") }
        struct Write: Encodable {
            let url: String
            let place: TVHiddenVideoPlace
            let hidden: Bool
        }
        try await writeLibrary(base.appendingPathComponent("hidden-videos"), method: "PUT",
                               body: try JSONEncoder().encode(Write(url: videoURL, place: place, hidden: hidden)))
    }

    func dislikes(timeout: TimeInterval? = nil) async throws -> [TVDislikedDTO] {
        guard !isGuestSession else { return [] }
        return try await get("dislikes", timeout: timeout)
    }

    func setDislike(videoURL: String, enabled: Bool) async throws {
        guard !isGuestSession else { throw TypeTypeError.http(401, "dislikes") }
        let url = try TVLibraryRoutes.mediaURL(base: base, collection: "dislikes", videoURL: videoURL)
        try await writeLibrary(url, method: enabled ? "POST" : "DELETE", body: nil)
    }

    /// These writes use the exact URL resolved by the account membership
    /// snapshot. Go upserts additions, so no duplicate-key recovery or
    /// second read of the entire collection is necessary.
    func setFavorite(videoURL: String, enabled: Bool) async throws {
        guard !isGuestSession else { throw TypeTypeError.http(401, "favorites") }
        let url = try TVLibraryRoutes.mediaURL(base: base, collection: "favorites",
                                               videoURL: videoURL)
        try await writeLibrary(url, method: enabled ? "POST" : "DELETE", body: nil)
    }

    func favoriteMembershipURLs(timeout: TimeInterval? = nil) async throws -> [String] {
        guard !isGuestSession else { return [] }
        struct Row: Decodable { let videoUrl: String }
        let rows: [Row] = try await get("favorites", timeout: timeout)
        return rows.map(\.videoUrl)
    }

    func setWatchLater(video: VideoItem, enabled: Bool, storedURL: String? = nil) async throws {
        let target: URL
        let body: Data?
        if enabled {
            target = base.appendingPathComponent("watch-later")
            body = try JSONEncoder().encode(TVWatchLaterWrite(video: video))
        } else {
            target = try TVLibraryRoutes.mediaURL(
                base: base, collection: "watch-later", videoURL: storedURL ?? video.url
            )
            body = nil
        }
        try await writeLibrary(target, method: enabled ? "POST" : "DELETE", body: body)
    }

    /// The Go server owns the SponsorBlock cache and upstream lookup.
    /// No client-side third-party network request or full stream extraction.
    func sponsorBlockSegments(videoID: String) async throws -> TVSponsorBlockSegmentsResponse {
        guard videoID.count == 11, videoID.allSatisfy({
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
        }) else { throw TypeTypeError.unavailableFormat }
        return try await get("sponsorblock/segments", query: [
            URLQueryItem(name: "videoId", value: videoID)
        ], timeout: 8)
    }

    /// Android's library/progress API contract: GET progress/<encoded-video-url>,
    /// PUT progress?url=<video-url> with {"position": milliseconds}.
    /// HTTP 404 means no saved position. No token means no account progress.
    func savedPosition(videoURL: String) async throws -> Int64? {
        guard !isGuestSession else { return nil }
        let url = try TVLibraryRoutes.mediaURL(
            base: base, collection: "progress", videoURL: videoURL
        )
        var request = authorizedRequest(url, method: "GET")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await authenticatedData(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TypeTypeError.unexpectedResponse
        }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else {
            throw TVServerErrorMapping.apiError(
                data: data, response: http, route: "progress"
            )
        }
        return max(0, try JSONDecoder().decode(TVProgressDTO.self, from: data).position)
    }

    func savePosition(videoURL: String, milliseconds: Int64) async throws {
        guard !isGuestSession else { throw TypeTypeError.http(401, "progress") }
        guard var parts = URLComponents(
            url: base.appendingPathComponent("progress"),
            resolvingAgainstBaseURL: false
        ) else { throw TypeTypeError.invalidServerAddress }
        parts.setTypeTypeQueryItems([URLQueryItem(name: "url", value: videoURL)])
        guard let url = parts.url else { throw TypeTypeError.invalidServerAddress }
        let body = try JSONEncoder().encode(TVSaveProgressWrite(
            position: max(0, milliseconds)
        ))
        try await writeLibrary(url, method: "PUT", body: body)
    }

    /// TypeType's canonical watched state is saved progress, not a local flag.
    /// The web client sets duration*1000 to mark watched and zero to mark new.
    /// This endpoint is authenticated and syncs the same grayscale status to
    /// other TypeType clients. A guest without a token must not report success.
    func setWatched(_ watched: Bool, video: VideoItem) async throws {
        #if DEBUG
        // The isolated simulator fixture has no server or account. The
        // detail still records real local progress and mutates the shelf.
        if origin.host == "preview.invalid" { return }
        #endif
        guard !isGuestSession else {
            throw TypeTypeError.http(401, "progress")
        }
        guard !TVLiveStreamDisplayPolicy.isOngoing(video), let duration = video.duration,
              duration > 0, duration <= Int64.max / 1_000 else {
            throw TypeTypeError.unavailableFormat
        }
        try await savePosition(
            videoURL: video.url,
            milliseconds: watched ? Int64(duration) * 1_000 : 0
        )
    }

    /// Go v1.24.1 removes every viewing for the selected history row's
    /// exact stored URL and its progress. Do not send viewing=single.
    func removeHistory(entryID: String) async throws {
        guard !isGuestSession else { throw TypeTypeError.http(401, "history") }
        guard UUID(uuidString: entryID) != nil else { throw TypeTypeError.unexpectedResponse }
        try await writeLibrary(
            base.appendingPathComponent("history").appendingPathComponent(entryID),
            method: "DELETE", body: nil
        )
    }

    func addHistory(video: VideoItem, milliseconds: Int64) async throws {
        guard !isGuestSession else { return }
        try await writeLibrary(
            base.appendingPathComponent("history"), method: "POST",
            body: try JSONEncoder().encode(
                TVHistoryWrite(video: video, positionMs: milliseconds)
            )
        )
    }

    /// Retry an authenticated request once after renewing the one-hour JWT.
    /// Concurrent calls share the same refresh task; injected test tokens are
    /// never persisted to the real Apple TV Keychain.
    private func authenticatedData(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard isCurrentAccount else { throw CancellationError() }
        let first = try await observedAPIData(for: request)
        guard isCurrentAccount else { throw CancellationError() }
        guard injectedToken == nil,
              let http = first.1 as? HTTPURLResponse, http.statusCode == 401,
              let header = request.value(forHTTPHeaderField: "Authorization"),
              header.hasPrefix("Bearer ") else { return first }
        let stale = String(header.dropFirst("Bearer ".count))
        guard !stale.isEmpty,
              let updated = try? await TVAuthRefreshCoordinator.shared.refresh(
                origin: origin, session: session, failedAccessToken: stale
              ), updated != stale else { return first }
        var retry = request
        retry.setValue("Bearer \(updated)", forHTTPHeaderField: "Authorization")
        guard isCurrentAccount else { throw CancellationError() }
        let result = try await observedAPIData(for: retry)
        guard isCurrentAccount else { throw CancellationError() }
        return result
    }

    private func observedAPIData(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            let result = try await session.data(for: request)
            if tracksServerAvailability, !Task.isCancelled,
               let http = result.1 as? HTTPURLResponse,
               [502, 503, 504].contains(http.statusCode) {
                await TVServerAvailability.shared.suspectFailure(api: self)
            }
            return result
        } catch {
            if tracksServerAvailability, !Task.isCancelled,
               TVServerAvailability.warrantsProbe(error) {
                await TVServerAvailability.shared.suspectFailure(api: self)
            }
            throw error
        }
    }

    private func authorizedRequest(_ url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = accountToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func writeLibrary(_ url: URL, method: String,
                              body: Data?) async throws {
        guard let token = accountToken, !token.isEmpty else {
            throw TypeTypeError.http(401, "library")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, result) = try await authenticatedData(for: request)
        guard let response = result as? HTTPURLResponse else {
            throw TypeTypeError.unexpectedResponse
        }
        guard (200..<300).contains(response.statusCode) else {
            throw TVServerErrorMapping.apiError(
                data: data, response: response, route: "library"
            )
        }
    }

    /// Account-owned server history, newest first. Never use device UserDefaults.
    func searchHistory(limit: Int = 100) async throws -> [TVSearchHistoryItem] {
        guard !isGuestSession else { return [] }
        return try await get("search-history", query: [
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "limit", value: String(min(100, max(1, limit))))
        ])
    }

    func addSearchHistory(_ query: String) async throws -> TVSearchHistoryItem {
        guard !isGuestSession else { throw TypeTypeError.http(401, "search-history") }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { throw TypeTypeError.unexpectedResponse }
        return try await postJSON("search-history",
                                  payload: TVSearchHistoryWrite(term: term))
    }

    func clearSearchHistory() async throws {
        guard !isGuestSession else { return }
        try await writeLibrary(base.appendingPathComponent("search-history"),
                               method: "DELETE", body: nil)
    }

    /// Dynamic search capabilities and opaque continuation values belong to
    /// the Server. Repeat the 'filter' query parameter for grouped filters.
    func searchFilters(contentFilter: String? = nil) async throws -> TVSearchFiltersResponse {
        var query = [URLQueryItem(name: "service", value: "0")]
        if let contentFilter, !contentFilter.isEmpty {
            query.append(URLQueryItem(name: "contentFilter", value: contentFilter))
        }
        return try await get("search/filters", query: query)
    }

    func search(_ term: String, nextpage: String? = nil,
                contentFilter: String? = nil, filters: [String] = []) async throws -> SearchResults {
        var query = [
            URLQueryItem(name: "q", value: term),
            URLQueryItem(name: "service", value: "0")
        ]
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        if let contentFilter, !contentFilter.isEmpty {
            query.append(URLQueryItem(name: "contentFilter", value: contentFilter))
        }
        query += filters.filter { !$0.isEmpty }.map {
            URLQueryItem(name: "filter", value: $0)
        }
        let (result, response): (SearchResults, HTTPURLResponse) =
            try await getResponse("search", query: query)
        var page = result
        page.totalCount = TVSearchResultCount.serverTotal(
            header: response.value(forHTTPHeaderField: "X-Total-Count"), body: page.totalCount)
        return page
    }


    func translateComment(_ text: String, language: String) async throws -> String {
        struct Request: Encodable { let text: String; let language: String }
        struct Reply: Decodable { let text: String }
        var request = authorizedRequest(base.appendingPathComponent("comments/translate"), method: "POST")
        request.httpBody = try JSONEncoder().encode(Request(text: text, language: language))
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await authenticatedData(for: request)
        guard let http = response as? HTTPURLResponse else { throw TypeTypeError.unexpectedResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw TVServerErrorMapping.apiError(data: data, response: http, route: "comments/translate")
        }
        return try JSONDecoder().decode(Reply.self, from: data).text
    }

    /// Comment pages are read-only. No comments are fetched until the user
    /// opens the details page's Comments tab.
    func comments(videoURL: String, nextpage: String? = nil) async throws -> TVCommentsPage {
        var query = [URLQueryItem(name: "url", value: videoURL)]
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        return try await get("comments", query: query)
    }

    func commentReplies(videoURL: String, repliesPage: String) async throws -> TVCommentsPage {
        guard !repliesPage.isEmpty else { throw TypeTypeError.unexpectedResponse }
        return try await get("comments/replies", query: [
            URLQueryItem(name: "url", value: videoURL),
            URLQueryItem(name: "repliesPage", value: repliesPage)
        ])
    }

    /// Voice replies require a private server media endpoint and must never
    /// expose the account token in the audio URL or a log message.
    func commentVoiceAudio(watchURL: String) async throws -> Data {
        guard VideoAddress.youtubeID(watchURL) != nil else {
            throw TypeTypeError.unavailableFormat
        }
        var parts = URLComponents(
            url: base.appendingPathComponent("comments/voice"),
            resolvingAgainstBaseURL: false
        )
        parts?.setTypeTypeQueryItems([URLQueryItem(name: "url", value: watchURL)])
        guard let address = parts?.url else { throw TypeTypeError.invalidServerAddress }
        var request = authorizedRequest(address, method: "GET")
        request.setValue("audio/mp4", forHTTPHeaderField: "Accept")
        let (bytes, result) = try await authenticatedData(for: request)
        guard let response = result as? HTTPURLResponse else {
            throw TypeTypeError.unexpectedResponse
        }
        guard response.statusCode == 200 else {
            throw TVServerErrorMapping.apiError(
                data: bytes, response: response, route: "comments/voice"
            )
        }
        // Server caps audio duration at two minutes; also bound client memory.
        guard bytes.count > 0 && bytes.count <= 16_000_000 else {
            throw TypeTypeError.unexpectedResponse
        }
        return bytes
    }

    func publicPlaylist(_ url: String, nextpage: String? = nil) async throws -> TVPublicPlaylistPage {
        var query = [URLQueryItem(name: "url", value: url)]
        if let nextpage, !nextpage.isEmpty {
            query.append(URLQueryItem(name: "nextpage", value: nextpage))
        }
        return try await get("playlist", query: query)
    }

    /// Public server-side DeArrow metadata, never the third-party service.
    /// Eight seconds bounds optional artwork/title lookup latency.
    func deArrow(videoID: String) async throws -> TVDeArrowItem {
        guard videoID.count == 11,
              videoID.allSatisfy({ $0.isASCII &&
                  ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else { throw TypeTypeError.unavailableFormat }
        return try await get(
            "dearrow", query: [URLQueryItem(name: "videoId", value: videoID)],
            timeout: 8
        )
    }

    func stream(for video: VideoItem) async throws -> StreamInfo {
        let endpoint: String
        let host = URLComponents(string: video.url)?.host?.lowercased()
        if VideoAddress.youtubeID(video.url) != nil {
            endpoint = TVYouTubeStreamRouting.endpoint(for: video)
        } else if let host, host == "bilibili.com" || host.hasSuffix(".bilibili.com") ||
                    host == "b23.tv" || host.hasSuffix(".b23.tv") {
            endpoint = "streams/bilibili"
        } else if let host, host == "nicovideo.jp" || host.hasSuffix(".nicovideo.jp") ||
                    host == "nico.ms" || host.hasSuffix(".nico.ms") {
            endpoint = "streams/niconico"
        } else {
            throw TypeTypeError.unavailableFormat
        }
        return try await get(endpoint, query: [URLQueryItem(name: "url", value: video.url)])
    }

    private func get<T: Decodable>(
        _ endpoint: String, query: [URLQueryItem] = [],
        timeout: TimeInterval? = nil
    ) async throws -> T {
        let (value, _): (T, HTTPURLResponse) =
            try await getResponse(endpoint, query: query, timeout: timeout)
        return value
    }

    private func getResponse<T: Decodable>(
        _ endpoint: String, query: [URLQueryItem] = [],
        timeout: TimeInterval? = nil
    ) async throws -> (T, HTTPURLResponse) {
        var parts = URLComponents(url: base.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false)
        parts?.setTypeTypeQueryItems(query.isEmpty ? nil : query)
        guard let url = parts?.url else { throw TypeTypeError.invalidServerAddress }
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        request.setValue(TypeTypeAPI.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer = accountToken {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await authenticatedData(for: request)
        guard let response = response as? HTTPURLResponse else { throw TypeTypeError.unexpectedResponse }
        guard (200..<300).contains(response.statusCode) else {
            throw TVServerErrorMapping.apiError(
                data: data, response: response, route: endpoint
            )
        }
        return (try JSONDecoder().decode(T.self, from: data), response)
    }
}
