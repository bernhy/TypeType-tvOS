import Foundation
import Combine
import SwiftUI

/// A single cheap observable token per canonical video/account, not four
/// global ObservableObject subscriptions for every visible thumbnail.
/// A membership/progress mutation invalidates exactly the affected video's
/// badge/position. First-time membership loading refreshes all *visible*
/// tokens once so existing badges can appear without per-card network work.
@MainActor
final class TVVideoCardStatusSignal: ObservableObject {
    @Published private(set) var revision = 0
    func notifyChanged() { revision &+= 1 }
}

@MainActor
enum TVVideoCardStatusCenter {
    private final class WeakToken {
        weak var value: TVVideoCardStatusSignal?
        init(_ value: TVVideoCardStatusSignal) { self.value = value }
    }

    private static var tokens: [String: [String: WeakToken]] = [:]

    static func signal(url: String, scope: String) -> TVVideoCardStatusSignal {
        let identity = TVPlaylistMembership.videoKey(url)
        if let existing = tokens[scope]?[identity]?.value { return existing }
        let result = TVVideoCardStatusSignal()
        tokens[scope, default: [:]][identity] = WeakToken(result)
        // Weak tokens cannot keep scrolled-off cells alive indefinitely.
        if tokens[scope, default: [:]].count > 1024 {
            tokens[scope] = tokens[scope]?.filter { $0.value.value != nil }
        }
        return result
    }

    static func changed(videoURL: String, scope: String? = nil) {
        let identity = TVPlaylistMembership.videoKey(videoURL)
        if let scope {
            tokens[scope]?[identity]?.value?.notifyChanged()
        } else {
            for rows in tokens.values {
                rows[identity]?.value?.notifyChanged()
            }
        }
    }

    static func changedAll(scope: String? = nil) {
        // Do not mutate the token dictionary while iterating its values.
        // Dead weak entries are pruned on future signal acquisition.
        for (account, rows) in tokens where scope == nil || account == scope {
            for weakToken in rows.values {
                weakToken.value?.notifyChanged()
            }
        }
    }
}


/// The card and player use one definition for library status icons and colors.
enum TVVideoBadge: String, CaseIterable {
    case watchLater, playlist, liked, disliked
    case watched, inProgress, membersOnly, shorts, upcoming, live, recording, deArrowTitle

    static func library(watchLater: Bool, playlistCount: Int,
                        liked: Bool, disliked: Bool) -> [Self] {
        var badges: [Self] = []
        if watchLater { badges.append(.watchLater) }
        if playlistCount > 0 { badges.append(.playlist) }
        if liked { badges.append(.liked) }
        else if disliked { badges.append(.disliked) }
        return badges
    }

    static func playback(video: VideoItem, positionMs: Int64?,
                         thresholdPercent: Int, deArrowTitle: Bool) -> [Self] {
        var badges: [Self] = []
        let ongoing = TVLiveStreamDisplayPolicy.isOngoing(video)
        if video.requiresMembership == true { badges.append(.membersOnly) }
        if ongoing {
            badges.append(TVLiveStreamDisplayPolicy.isUpcoming(video) ? .upcoming : .live)
        } else {
            if TVLiveStreamDisplayPolicy.isRecording(video) { badges.append(.recording) }
            if video.isShort { badges.append(.shorts) }
            if TVWatchedState.isWatched(video, positionMs: positionMs,
                                        thresholdPercent: thresholdPercent) {
                badges.append(.watched)
            } else if let positionMs, positionMs > 0 {
                badges.append(.inProgress)
            }
        }
        // The thumbnail logo refers to artwork. In the OSD it denotes an
        // actual replacement of the displayed title, never just an enabled setting.
        if deArrowTitle { badges.append(.deArrowTitle) }
        return badges
    }

    var symbol: String {
        switch self {
        case .watchLater: return "bookmark.fill"
        case .playlist: return "list.bullet.rectangle"
        case .liked: return "hand.thumbsup.fill"
        case .disliked: return "hand.thumbsdown.fill"
        case .watched: return "checkmark.circle.fill"
        case .inProgress: return "play.circle"
        case .membersOnly: return "person.crop.circle.badge.checkmark"
        case .shorts: return "play.rectangle.fill"
        case .upcoming: return "calendar"
        case .live: return "dot.radiowaves.left.and.right"
        case .recording: return "record.circle"
        case .deArrowTitle: return "DeArrowLogo"
        }
    }

    var color: Color {
        switch self {
        case .watchLater, .upcoming, .live: return TTTheme.accent
        case .playlist: return Color(red: 0.26, green: 0.56, blue: 1)
        case .liked: return Color(red: 0.96, green: 0.25, blue: 0.38)
        case .disliked: return TTTheme.muted
        default: return .white
        }
    }

    var labelKey: String {
        switch self {
        case .watchLater: return "library.watchLater"
        case .playlist: return "action.playlists"
        case .liked: return "library.favorites"
        case .disliked: return "action.dislike"
        case .watched: return "video.watchedBadge"
        case .inProgress: return "video.inProgressBadge"
        case .membersOnly: return "video.membersOnly"
        case .shorts: return "video.shortsBadge"
        case .upcoming: return "video.upcomingBadge"
        case .live: return "video.liveBadge"
        case .recording: return "video.recordingBadge"
        case .deArrowTitle: return "settings.deArrow.title"
        }
    }

    var helpLabelKey: String {
        switch self {
        case .liked: return "action.like"
        case .playlist: return "player.helpPlaylistMembership"
        default: return labelKey
        }
    }

    var helpAppearanceKey: String {
        switch self {
        case .watchLater, .liked, .live, .upcoming: return "player.helpRed"
        case .playlist: return "player.helpBlue"
        case .disliked: return "player.helpGray"
        case .deArrowTitle: return "player.helpDeArrowMeaning"
        default: return "player.helpWhite"
        }
    }

    @ViewBuilder
    var icon: some View {
        if self == .deArrowTitle {
            Image(symbol)
                .resizable()
                .scaledToFit()
                .frame(width: 19, height: 19)
        } else {
            Image(systemName: symbol)
                .foregroundStyle(color)
        }
    }

    var accessibilityID: String {
        switch self {
        case .playlist: return "playlist-membership-badge"
        case .liked: return "favorite-membership-badge"
        default: return "video-badge-" + rawValue
        }
    }
}

struct TVVideoBadges: View {
    let badges: [TVVideoBadge]

    var body: some View {
        HStack(spacing: 9) {
            ForEach(badges, id: \.self) { badge in
                badge.icon
                .accessibilityIdentifier(badge.accessibilityID)
                .accessibilityLabel(Text(LocalizedStringKey(badge.labelKey)))
            }
        }
        .font(.system(size: 19, weight: .semibold))
        .fixedSize(horizontal: true, vertical: false)
        .allowsHitTesting(false)
    }
}

/// A scoped observer in just the visible HUD badge row. Account-wide
/// library changes do not cause the playback surface to be recreated.
struct TVPlayerStatusBadges: View {
    let video: VideoItem
    let scope: String
    let showLibrary: Bool
    let thresholdPercent: Int
    let deArrowTitle: Bool
    @ObservedObject private var status: TVVideoCardStatusSignal

    init(video: VideoItem, scope: String, showLibrary: Bool,
         thresholdPercent: Int, deArrowTitle: Bool) {
        self.video = video
        self.scope = scope
        self.showLibrary = showLibrary
        self.thresholdPercent = thresholdPercent
        self.deArrowTitle = deArrowTitle
        _status = ObservedObject(wrappedValue: TVVideoCardStatusCenter.signal(
            url: video.url, scope: scope
        ))
    }

    var body: some View {
        let _ = status.revision
        let library = showLibrary ? TVVideoBadge.library(
            watchLater: TVWatchLaterMembership.shared.contains(video.url, scope: scope),
            playlistCount: TVPlaylistMembership.shared.count(for: video.url, scope: scope),
            liked: TVFavoriteMembership.shared.contains(video.url, scope: scope),
            disliked: TVFavoriteMembership.shared.dislikes(video.url, scope: scope)
        ) : []
        let playback = TVVideoBadge.playback(
            video: video,
            positionMs: TVLocalProgress.shared.position(for: video.url) ?? video.watchPositionMs,
            thresholdPercent: thresholdPercent,
            deArrowTitle: deArrowTitle
        )
        if !library.isEmpty || !playback.isEmpty {
            TVVideoBadges(badges: playback + library)
        }
    }
}
