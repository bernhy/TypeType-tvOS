import Foundation

/// Typed, safe mapping of optional TypeType error JSON and HTTP diagnostics.
enum TVServerErrorMapping {
    static func decoded(_ data: Data) -> TVStreamProblem? {
        try? JSONDecoder().decode(TVStreamProblem.self, from: data)
    }

    private static let messageKeys: [String: String] = [
        "device_login_disabled": "login.deviceDisabled",
        "age_restricted": "apiError.ageRestricted",
        "geographic_restriction": "apiError.geographic",
        "members_only": "apiError.membersOnly",
        "paid_content": "apiError.paidContent",
        "private_content": "apiError.privateContent",
        "youtube_session_required": "apiError.youtubeSession",
        "youtube_session_rejected": "apiError.youtubeReconnect",
        "youtube_session_needs_reconnect": "apiError.youtubeReconnect",
        "live_not_started": "apiError.liveNotStarted",
        "scheduled_premiere": "apiError.liveNotStarted",
        "provider_rate_limited": "apiError.rateLimited",
        "provider_paced": "apiError.rateLimited",
        "provider_access_blocked": "apiError.providerBlocked",
        "upstream_timeout": "apiError.upstreamTimeout",
        "media_handle_unavailable": "apiError.temporary",
        "provider_data_missing": "apiError.temporary",
        "no_playable_streams": "apiError.noStreams",
        "content_unavailable": "player.videoUnavailable",
        "video_unavailable": "player.videoUnavailable",
        "sabr_content_unavailable": "player.videoUnavailable"
    ]

    static func safeRequestID(_ raw: String?) -> String? {
        guard let raw, raw.count <= 100, !raw.isEmpty,
              raw.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
        else { return nil }
        return raw
    }

    static func displayedMessage(status: Int, route: String, problem: TVStreamProblem?,
                                 headerRequestID: String?) -> String {
        let code = problem?.code?.lowercased() ?? ""
        let restriction = problem?.restriction?.lowercased() ?? ""
        let title = (messageKeys[restriction] ?? messageKeys[code]).map { TVL10n.value($0) } ??
                    TVL10n.formatted("error.http", status, route)
        let requestID = safeRequestID(headerRequestID) ??
                        safeRequestID(problem?.requestId)
        return requestID.map { title + " (ID: " + $0 + ")" } ?? title
    }

    static func retrySeconds(_ response: HTTPURLResponse,
                             problem: TVStreamProblem?) -> Int? {
        if let header = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = SabrRetryAfter.seconds(header) { return seconds }
        if let ms = problem?.retryAfterMs, ms > 0 {
            // JSON can contain Int.max; clamp before adding for ceil-divide
            // so a malformed Retry-After value cannot overflow and crash.
            let cappedMs = min(ms, 3_600_000)
            return max(1, (cappedMs + 999) / 1_000)
        }
        return nil
    }

    static func apiError(data: Data, response: HTTPURLResponse,
                         route: String) -> TypeTypeError {
        let problem = decoded(data)
        let status = response.statusCode
        if status == 503, let problem, problem.code == "provider_access_blocked",
           let recovering = problem.recovering {
            return .providerAccessBlocked(recovering: recovering,
                retryAfter: retrySeconds(response, problem: problem) ?? (recovering ? 2 : 60))
        }
        // A non-YouTube extractor's terminal 422/no_playable_streams is
        // permanent for this video. The same code during SABR setup may
        // recover with another session or codec and must remain retryable.
        if (400..<500).contains(status), let problem, problem.isYoutubeRestriction,
           route.contains("streams/youtube/") {
            return .blocked(status, displayedMessage(status: status, route: route,
                problem: problem, headerRequestID: response.value(forHTTPHeaderField: "X-Request-ID")), problem)
        }
        let extractorUnavailable = status == 422 &&
            problem?.code == "no_playable_streams" && !route.contains("sabr")
        if [404, 410, 422].contains(status),
           problem?.isPermanentlyUnavailable == true || extractorUnavailable {
            return .videoUnavailable
        }
        if [429, 503, 504].contains(status),
           let wait = retrySeconds(response, problem: problem) {
            return .retryAfter(status, route, wait)
        }
        if problem?.code == nil,
           safeRequestID(response.value(forHTTPHeaderField: "X-Request-ID")) == nil,
           safeRequestID(problem?.requestId) == nil {
            return .http(status, route)
        }
        return .serverDetails(status, route, displayedMessage(
            status: status, route: route, problem: problem,
            headerRequestID: response.value(forHTTPHeaderField: "X-Request-ID")
        ))
    }

    static func sabrError(data: Data, response: HTTPURLResponse,
                          route: String) -> SabrFailure {
        let problem = decoded(data)
        let status = response.statusCode
        if status == 503, let problem, problem.code == "provider_access_blocked",
           let recovering = problem.recovering {
            return .providerAccessBlocked(recovering: recovering,
                retryAfter: retrySeconds(response, problem: problem) ?? (recovering ? 2 : 60))
        }
        // A terminal bootstrap 422 means no playable video formats exist.
        // Do not confuse that with a transient no-streams error while
        // preparing or recovering an already established SABR session.
        if status == 503, let problem, problem.code == "resume_refused", problem.startOver == true {
            return .resumeRefused(retrySeconds(response, problem: problem) ?? 4,
                                  TVL10n.value("player.resumeRefused"))
        }
        if (400..<500).contains(status), let problem, problem.isYoutubeRestriction,
           route.contains("sabr") {
            return .blocked(status, displayedMessage(status: status, route: route,
                problem: problem, headerRequestID: response.value(forHTTPHeaderField: "X-Request-ID")), problem)
        }
        let bootstrapUnavailable = status == 422 &&
            problem?.code == "no_playable_streams" &&
            route.contains("streams/youtube/sabr/bootstrap")
        if [404, 410, 422].contains(status),
           problem?.isPermanentlyUnavailable == true || bootstrapUnavailable {
            return .unavailable
        }
        if [429, 503, 504].contains(status),
           let wait = retrySeconds(response, problem: problem) {
            return .throttled(status, route, wait)
        }
        return .server(status, displayedMessage(
            status: status, route: route, problem: problem,
            headerRequestID: response.value(forHTTPHeaderField: "X-Request-ID")
        ))
    }

    static func httpStatus(_ error: Error) -> Int? {
        if case TypeTypeError.http(let status, _) = error { return status }
        if case TypeTypeError.serverDetails(let status, _, _) = error { return status }
        if case TypeTypeError.blocked(let status, _, _) = error { return status }
        if case TypeTypeError.providerAccessBlocked = error { return 503 }
        return nil
    }
}
