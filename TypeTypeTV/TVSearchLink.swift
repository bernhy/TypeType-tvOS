import Foundation
import SwiftUI

/// Resolve only providers already supported by the native client. Unknown
/// URLs remain ordinary search text; never request arbitrary pasted hosts.
enum TVSearchLink: Hashable {
    case video(String)
    case channel(String)
    case playlist(String)

    static func resolve(_ text: String, origin: URL) -> Self? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = trimmed.split(whereSeparator: \.isWhitespace)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "<>\"")) }
            .filter { $0.hasPrefix("https://") || $0.hasPrefix("http://") }
        let raw: String
        if candidates.count == 1 { raw = candidates[0] }
        else if candidates.isEmpty && !trimmed.contains(where: \.isWhitespace) {
            raw = "https://" + trimmed
        } else { return nil }
        guard raw.count <= 2048, let url = URLComponents(string: raw),
              let host = url.host?.lowercased(), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.user == nil, url.password == nil else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        func query(_ name: String) -> String? { url.queryItems?.first(where: { $0.name == name })?.value }
        func valid(_ value: String, pattern: String) -> Bool {
            value.range(of: pattern, options: .regularExpression) != nil
        }
        let youtube = ["youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be", "www.youtu.be"].contains(host)
        if youtube {
            if let id = VideoAddress.youtubeID(raw) {
                // Keep canonical video identity (including Shorts/live path).
                if parts.first == "shorts" { return .video("https://www.youtube.com/shorts/" + id) }
                if parts.first == "live" { return .video("https://www.youtube.com/live/" + id) }
                return .video("https://www.youtube.com/watch?v=" + id)
            }
            if parts.first == "playlist", let list = query("list"),
               valid(list, pattern: "^[A-Za-z0-9_-]{1,128}$") {
                return .playlist("https://www.youtube.com/playlist?list=" + list)
            }
            if let first = parts.first {
                if valid(first, pattern: "^@[A-Za-z0-9_.-]{1,99}$") {
                    return .channel("https://www.youtube.com/" + first)
                }
                if ["channel", "c", "user"].contains(first), parts.count >= 2,
                   valid(parts[1], pattern: "^[A-Za-z0-9_.-]{1,100}$") {
                    return .channel("https://www.youtube.com/" + first + "/" + parts[1])
                }
            }
        }
        if ["www.bilibili.com", "bilibili.com", "m.bilibili.com"].contains(host),
           parts.count >= 2, parts[0] == "video",
           valid(parts[1], pattern: "^(BV[A-Za-z0-9]+|av[0-9]+)$") {
            return .video("https://www.bilibili.com/video/" + parts[1])
        }
        if host == "space.bilibili.com", let id = parts.first, valid(id, pattern: "^[0-9]+$") {
            // Collections and series have their own public playlist links.
            if parts.count > 1 && parts[1] == "lists" { return .playlist(raw) }
            return .channel("https://space.bilibili.com/" + id)
        }
        if ["www.nicovideo.jp", "nicovideo.jp", "nico.ms"].contains(host) {
            let videoID = host == "nico.ms" ? parts.first : (parts.first == "watch" ? parts.dropFirst().first : nil)
            if let id = videoID, valid(id, pattern: "^(sm|nm|so|lv)[0-9]+$") {
                return .video("https://www.nicovideo.jp/watch/" + id)
            }
            if parts.first == "mylist", parts.count == 2, valid(parts[1], pattern: "^[0-9]+$") {
                return .playlist("https://www.nicovideo.jp/mylist/" + parts[1])
            }
            if parts.first == "user", parts.count >= 2, valid(parts[1], pattern: "^[0-9]+$") {
                return .channel("https://www.nicovideo.jp/user/" + parts[1])
            }
        }
        // TypeType web links from our own configured instance only. Decode
        // provider URLs without ever following redirects to external hosts.
        let server = URLComponents(url: origin, resolvingAgainstBaseURL: false)
        if host == server?.host?.lowercased(), scheme == server?.scheme?.lowercased(),
           url.port == server?.port, parts.count <= 2 {
            switch parts.first {
            case "watch":
                if let id = query("v"), valid(id, pattern: "^[A-Za-z0-9_-]{11}$") {
                    return .video("https://www.youtube.com/watch?v=" + id)
                }
                if let source = query("v"), source != raw,
                   let target = resolveProvider(source, origin: origin), case .video = target { return target }
            case "channel":
                if let source = query("url"), let target = resolveProvider(source, origin: origin),
                   case .channel = target { return target }
            case "playlist":
                if let list = query("list"), UUID(uuidString: list) == nil,
                   valid(list, pattern: "^[A-Za-z0-9_-]{1,128}$") {
                    return .playlist("https://www.youtube.com/playlist?list=" + list)
                }
                if let source = query("url"), let target = resolveProvider(source, origin: origin),
                   case .playlist = target { return target }
            default: break
            }
        }
        return nil
    }

    private static func resolveProvider(_ text: String, origin: URL) -> Self? {
        // Do not recurse into nested TypeType URLs.
        guard let host = URLComponents(string: text)?.host?.lowercased(),
              host != origin.host?.lowercased() else { return nil }
        return resolve(text, origin: origin)
    }

    static func seedVideo(_ url: String, title: String? = nil,
                          channel: String? = nil, thumbnail: String? = nil,
                          duration: Int? = nil) -> VideoItem {
        let id = VideoAddress.youtubeID(url) ?? URL(string: url)?.lastPathComponent ?? url
        return VideoItem(id: id, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? id,
                         url: url, thumbnailUrl: thumbnail, uploaderName: channel,
                         duration: duration, isLive: url.contains("/live/"))
    }
}

struct TVLinkedVideoDetail: View {
    let api: TypeTypeAPI
    let url: String
    @State private var video: VideoItem?

    var body: some View {
        Group {
            if let video { VideoDetailView(api: api, video: video) }
            else { ProgressView("player.preparing") }
        }
        .task(id: url) {
            let seed = TVSearchLink.seedVideo(url)
            let metadata = await TVStreamMetadataCache.shared.details(for: seed, api: api)
            guard !Task.isCancelled else { return }
            if let metadata {
                let item = VideoItem(id: seed.id, title: metadata.title ?? seed.title,
                    url: url, thumbnailUrl: metadata.thumbnailUrl,
                    uploaderName: metadata.uploaderName, duration: metadata.duration,
                    isLive: metadata.isLive ?? seed.isLive)
                video = TVVideoMetadata.merged(item, stream: metadata)
            } else { video = seed }
        }
    }
}
