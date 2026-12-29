import Foundation

/// Account-wide TypeType Server API v1 preference fields.
/// Optional fields allow partial local fixtures and defensive decoding; the Go
/// server returns a complete persisted settings object.
struct TVServerSettings: Decodable {
    var hideHomeRecommendations: Bool?
    // v1.25: server-side filtering of Home recommendations only.
    var hideMusicOnHome: Bool?
    var hideContinueWatching: Bool?
    var hideRelatedVideos: Bool?
    var hideEndScreens: Bool?
    var hideSubscriptionLiveStreams: Bool?
    var hideSubscriptionUpcomingStreams: Bool?
    // v1.20: account-synced subscriptions feed filter, shown only on that page.
    var hideWatchedSubscriptionVideos: Bool?
    var hideMembersOnlyContent: Bool?
    var hideAiLabeledVideos: Bool?
    var hideShorts: Bool?
    var hideComments: Bool?
    var disableWatchHistory: Bool?
    var watchedThresholdPercent: Int?
    var subtitlesEnabled: Bool?
    var defaultSubtitleLanguage: String?
    var defaultAudioLanguage: String?
    var preferOriginalLanguage: Bool?
    var autoplay: Bool?
    var sponsorBlockMode: String?
    var sponsorBlockCategoryActions: [String: String]?
    var sponsorBlockMinimumDuration: Int?
    var sponsorBlockShowCurrentSegment: Bool?
    var sponsorBlockShowChapters: Bool?
    var sponsorBlockShowFullVideoLabels: Bool?
    var sponsorBlockManualSkipOnFullVideo: Bool?
    var sponsorBlockSkipNonMusicOnlyOnMusicVideos: Bool?
    var sponsorBlockMuteInsteadOfSkip: Bool?
    var defaultQuality: String?
    var deArrowEnabled: Bool?
    var deArrowTitleMode: String?
    var deArrowThumbnailMode: String?
    var deArrowTrustMode: String?

    var effectiveWatchedThresholdPercent: Int {
        TVWatchedThresholdPolicy.resolved(watchedThresholdPercent)
    }

    func enabled(_ field: TVServerToggle) -> Bool {
        let hidden: Bool
        switch field {
        case .recommendations: hidden = hideHomeRecommendations ?? false
        case .musicOnHome: hidden = hideMusicOnHome ?? false
        case .continueWatching: hidden = hideContinueWatching ?? false
        case .relatedVideos: hidden = hideRelatedVideos ?? false
        case .endScreens: hidden = hideEndScreens ?? false
        case .subscriptionLiveStreams: hidden = hideSubscriptionLiveStreams ?? false
        case .subscriptionUpcomingStreams: hidden = hideSubscriptionUpcomingStreams ?? false
        case .membersOnlyContent: hidden = hideMembersOnlyContent ?? false
        case .aiLabeledVideos: hidden = hideAiLabeledVideos ?? false
        case .shorts: hidden = hideShorts ?? false
        case .comments: hidden = hideComments ?? false
        case .watchHistory: hidden = disableWatchHistory ?? false
        }
        return !hidden
    }

    mutating func setEnabled(_ field: TVServerToggle, _ enabled: Bool) {
        let hidden = !enabled
        switch field {
        case .recommendations: hideHomeRecommendations = hidden
        case .musicOnHome: hideMusicOnHome = hidden
        case .continueWatching: hideContinueWatching = hidden
        case .relatedVideos: hideRelatedVideos = hidden
        case .endScreens: hideEndScreens = hidden
        case .subscriptionLiveStreams: hideSubscriptionLiveStreams = hidden
        case .subscriptionUpcomingStreams: hideSubscriptionUpcomingStreams = hidden
        case .membersOnlyContent: hideMembersOnlyContent = hidden
        case .aiLabeledVideos: hideAiLabeledVideos = hidden
        case .shorts: hideShorts = hidden
        case .comments: hideComments = hidden
        case .watchHistory: disableWatchHistory = hidden
        }
    }
}

enum TVServerToggle: String, CaseIterable, Identifiable {
    case recommendations = "hideHomeRecommendations"
    case musicOnHome = "hideMusicOnHome"
    case continueWatching = "hideContinueWatching"
    case relatedVideos = "hideRelatedVideos"
    case endScreens = "hideEndScreens"
    case subscriptionLiveStreams = "hideSubscriptionLiveStreams"
    case subscriptionUpcomingStreams = "hideSubscriptionUpcomingStreams"
    case membersOnlyContent = "hideMembersOnlyContent"
    case aiLabeledVideos = "hideAiLabeledVideos"
    case shorts = "hideShorts"
    case comments = "hideComments"
    case watchHistory = "disableWatchHistory"
    var id: String { rawValue }

    var detailKey: String {
        switch self {
        case .recommendations: return "settings.explain.recommendations"
        case .musicOnHome: return "settings.explain.musicOnHome"
        case .continueWatching: return "settings.explain.continueWatching"
        case .relatedVideos: return "settings.explain.relatedVideos"
        case .endScreens: return "settings.explain.endScreens"
        case .subscriptionLiveStreams: return "settings.explain.subscriptionLiveStreams"
        case .subscriptionUpcomingStreams: return "settings.explain.subscriptionUpcomingStreams"
        case .membersOnlyContent: return "settings.explain.membersOnlyContent"
        case .aiLabeledVideos: return "settings.explain.aiLabeledVideos"
        case .shorts: return "settings.explain.shorts"
        case .comments: return "settings.explain.comments"
        case .watchHistory: return "settings.explain.watchHistory"
        }
    }

    var titleKey: String {
        switch self {
        case .recommendations: return "settings.remoteRecommendations"
        case .musicOnHome: return "settings.remoteMusicOnHome"
        case .continueWatching: return "settings.remoteContinue"
        case .relatedVideos: return "settings.remoteRelated"
        case .endScreens: return "settings.remoteEndScreens"
        case .subscriptionLiveStreams: return "settings.remoteLiveStreams"
        case .subscriptionUpcomingStreams: return "settings.remoteUpcomingStreams"
        case .membersOnlyContent: return "settings.remoteMembersOnly"
        case .aiLabeledVideos: return "settings.remoteAiLabeledVideos"
        case .shorts: return "settings.remoteShorts"
        case .comments: return "settings.remoteComments"
        case .watchHistory: return "settings.remoteWatchHistory"
        }
    }
}

enum TVSettingValue: Encodable {
    case boolean(Bool)
    case text(String)
    case integer(Int)
    case actions([String: String])
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .boolean(let v): try container.encode(v)
        case .text(let v): try container.encode(v)
        case .integer(let v): try container.encode(v)
        case .actions(let v): try container.encode(v)
        }
    }
}
