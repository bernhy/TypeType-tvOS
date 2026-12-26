import Foundation

/// The Go API returns distinct item shapes for history, reactions and Watch Later.
enum TVLibrarySection: String, CaseIterable, Identifiable {
    case history = "history"
    case favorites = "favorites"
    case dislikes = "dislikes"
    case watchLater = "watch-later"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .history: return TVL10n.value("library.history")
        case .favorites: return TVL10n.value("library.favorites")
        case .dislikes: return TVL10n.value("library.dislikes")
        case .watchLater: return TVL10n.value("library.watchLater")
        }
    }
    var symbol: String {
        switch self {
        case .history: return "clock.arrow.circlepath"
        case .favorites: return "hand.thumbsup"
        case .dislikes: return "hand.thumbsdown"
        case .watchLater: return "bookmark"
        }
    }
    var emptyMessage: String {
        switch self {
        case .history: return TVL10n.value("library.historyEmpty")
        case .favorites: return TVL10n.value("library.favoritesEmpty")
        case .dislikes: return TVL10n.value("library.dislikesEmpty")
        case .watchLater: return TVL10n.value("library.watchLaterEmpty")
        }
    }
}

/// The count header describes raw matching events, not unique video tiles.
struct TVHistoryPage {
    let items: [VideoItem]
    let totalCount: Int?

    func hasMore(offset: Int, limit: Int) -> Bool {
        guard !items.isEmpty else { return false }
        if let totalCount {
            return max(0, offset) < totalCount &&
                items.count < totalCount - max(0, offset)
        }
        // Older servers and intermediaries may omit the count header.
        return items.count == limit
    }
}

/// Raw server offsets/counts are independent of the deduplicated video grid.
/// Keep them together so a replacement or deletion cannot leave a stale count.
struct TVHistoryPagination: Equatable {
    private(set) var offset = 0
    private(set) var totalCount: Int?
    private(set) var hasMore = false

    mutating func receive(_ page: TVHistoryPage, limit: Int) {
        hasMore = page.hasMore(offset: offset, limit: limit)
        offset += page.items.count
        totalCount = page.totalCount
    }

    /// The server may delete several raw viewings for one visible video.
    /// Drop the now-unknown total and rescan at the next existing page request.
    mutating func rebase(keepingMore: Bool = false) {
        offset = 0
        totalCount = nil
        hasMore = keepingMore
    }
}

struct TVHistoryDTO: Decodable {
    let id: String
    let url: String
    let title: String
    let thumbnail: String
    let channelName: String
    let duration: Int
    let progress: Int
    let hiddenFromContinue: Bool?
    let channelUrl: String?
    let viewCount: Int64?
    let publishedAt: Int64?

    var video: VideoItem {
        var row = VideoItem(id: url, title: title, url: url, thumbnailUrl: thumbnail,
                            uploaderName: channelName, duration: duration, isLive: false)
        row.uploaderUrl = channelUrl
        row.viewCount = viewCount
        row.publishedAt = publishedAt
        // History uses seconds; a malformed or corrupt server value must
        // not trap the entire library screen via Int64 multiplication.
        let boundedSeconds = min(Int64(max(0, progress)), Int64.max / 1_000)
        row.watchPositionMs = boundedSeconds * 1_000
        row.hiddenFromContinue = hiddenFromContinue
        row.historyEntryID = id
        return row
    }
}

struct TVFavoriteDTO: Decodable {
    let videoUrl: String
    let title: String
    let thumbnail: String
    let channelName: String
    let duration: Int
    let channelUrl: String?
    let viewCount: Int64?
    let publishedAt: Int64?

    var video: VideoItem {
        var row = VideoItem(id: videoUrl, title: title, url: videoUrl, thumbnailUrl: thumbnail,
                            uploaderName: channelName, duration: duration, isLive: false)
        row.uploaderUrl = channelUrl
        row.viewCount = viewCount
        row.publishedAt = publishedAt
        return row
    }
}

struct TVWatchLaterDTO: Decodable {
    let url: String
    let title: String
    let thumbnail: String
    let channelName: String
    let duration: Int
    let channelUrl: String?
    let viewCount: Int64?
    let publishedAt: Int64?

    var video: VideoItem {
        var row = VideoItem(id: url, title: title, url: url, thumbnailUrl: thumbnail,
                            uploaderName: channelName, duration: duration, isLive: false)
        row.uploaderUrl = channelUrl
        row.viewCount = viewCount
        row.publishedAt = publishedAt
        return row
    }
}

/// Dislikes carry only a URL and timestamp. Use existing lazy metadata loading.
struct TVDislikedDTO: Decodable {
    let videoUrl: String
    let dislikedAt: Int64?
    var video: VideoItem {
        VideoItem(id: videoUrl, title: videoUrl, url: videoUrl, thumbnailUrl: nil,
                  uploaderName: nil, duration: nil, isLive: nil)
    }
}

/// The shared /settings/layouts/library contract uses stable IDs, not
/// translated titles or playlist UUIDs. Other clients can have extra sections.
struct TVLibraryLayoutItem: Codable, Equatable, Identifiable {
    let id: String
    var visible: Bool
}

struct TVLibraryLayout: Codable, Equatable {
    var items: [TVLibraryLayoutItem]

    static let sectionIDs = ["watch-later", "history", "favorites", "dislikes", "playlists"]
    static let defaults = sectionIDs.map { TVLibraryLayoutItem(id: $0, visible: true) }

    var rows: [TVLibraryLayoutItem] {
        var seen = Set<String>()
        var result = items.filter { Self.sectionIDs.contains($0.id) && seen.insert($0.id).inserted }
        result += Self.defaults.filter { seen.insert($0.id).inserted }
        // Always keep a usable built-in destination, even when another app
        // has hidden every section this TV supports.
        if !result.contains(where: { $0.visible && TVLibrarySection(rawValue: $0.id) != nil }),
           let index = result.firstIndex(where: { $0.id == "watch-later" }) {
            result[index].visible = true
        }
        return result
    }

    /// Keep unknown client IDs (e.g. downloads) and their visibility on save.
    func replacingRows(_ rows: [TVLibraryLayoutItem]) -> TVLibraryLayout {
        var known = ArraySlice(rows)
        var merged: [TVLibraryLayoutItem] = []
        var seen = Set<String>()
        for item in items where seen.insert(item.id).inserted {
            if Self.sectionIDs.contains(item.id) {
                if let next = known.popFirst() { merged.append(next) }
            } else {
                merged.append(item)
            }
        }
        return TVLibraryLayout(items: merged + Array(known))
    }
}
