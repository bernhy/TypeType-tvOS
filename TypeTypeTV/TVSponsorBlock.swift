import Foundation

struct TVSponsorBlockSegment: Decodable, Hashable {
    let startTime: Double
    let endTime: Double
    let category: String
    let action: String

    // In-memory values are seconds; Go supplies milliseconds on the wire.
    init(startTime: Double, endTime: Double, category: String, action: String) {
        self.startTime = startTime
        self.endTime = endTime
        self.category = category
        self.action = action
    }

    private enum CodingKeys: String, CodingKey {
        case startTime, endTime, category, action
    }

    // TypeType's wire contract uses milliseconds, independent of video length.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(startTime: try c.decode(Double.self, forKey: .startTime) / 1000,
                  endTime: try c.decode(Double.self, forKey: .endTime) / 1000,
                  category: try c.decode(String.self, forKey: .category),
                  action: try c.decode(String.self, forKey: .action))
    }
}

struct TVSponsorBlockActive: Equatable {
    // Stable across periodic playback refreshes; Back suppresses one interval.
    let id: String
    let category: String
    let endTime: Double
}

/// Matches TypeType Server's category rules, for both SABR and HLS.
enum TVSponsorBlock {
    // Keep the server identifiers, display order and localization keys
    // together so a removed or renamed catalog key is caught by CI.
    private static let categoryTitles: [(id: String, key: String)] = [
        ("sponsor", "sponsor.sponsor"),
        ("selfpromo", "sponsor.selfpromo"),
        ("exclusive_access", "sponsor.exclusiveAccess"),
        ("interaction", "sponsor.interaction"),
        ("poi_highlight", "sponsor.poiHighlight"),
        ("intro", "sponsor.intro"),
        ("outro", "sponsor.outro"),
        ("preview", "sponsor.preview"),
        ("filler", "sponsor.filler"),
        ("chapter", "sponsor.chapter"),
        ("music_offtopic", "sponsor.musicOfftopic")
    ]
    static let categories = categoryTitles.map { $0.id }
    private static let titleKeys = Dictionary(uniqueKeysWithValues:
        categoryTitles.map { ($0.id, $0.key) })
    static let defaults: [String: String] = [
        "sponsor": "auto_skip", "selfpromo": "auto_skip",
        "exclusive_access": "mark_only", "interaction": "auto_skip",
        "poi_highlight": "mark_only", "intro": "auto_skip",
        "outro": "auto_skip", "preview": "auto_skip",
        "filler": "auto_skip", "chapter": "mark_only",
        "music_offtopic": "auto_skip"
    ]

    static func titleKey(_ category: String) -> String {
        if let key = titleKeys[category] { return key }
        // Preserve the fallback for new categories from future servers.
        let components = category.split(separator: "_").map(String.init)
        return "sponsor." + (components.first ?? category) +
            components.dropFirst().map { $0.capitalized }.joined()
    }

    static func action(_ category: String, settings: TVServerSettings) -> String {
        settings.sponsorBlockCategoryActions?[category] ?? defaults[category] ?? "mark_only"
    }

    static func bounds(_ segment: TVSponsorBlockSegment, duration: Double) -> ClosedRange<Double>? {
        guard segment.startTime.isFinite && segment.endTime.isFinite else { return nil }
        let start = max(0, segment.startTime)
        let rawEnd = max(0, segment.endTime)
        let end = duration > 0 ? min(duration, rawEnd) : rawEnd
        guard end > start else { return nil }
        return start...end
    }

    static func isFullVideo(_ range: ClosedRange<Double>, duration: Double) -> Bool {
        duration > 0 && range.lowerBound <= 5 && range.upperBound >= duration * 0.9
    }

    static func visible(_ segment: TVSponsorBlockSegment, settings: TVServerSettings,
                        duration: Double) -> Bool {
        guard settings.sponsorBlockMode != "disabled",
              (segment.category != "chapter" || settings.sponsorBlockShowChapters == true),
              action(segment.category, settings: settings) != "disabled",
              let range = bounds(segment, duration: duration),
              range.upperBound - range.lowerBound >=
                  Double(max(0, settings.sponsorBlockMinimumDuration ?? 0)) else { return false }
        return settings.sponsorBlockShowFullVideoLabels != false ||
            !isFullVideo(range, duration: duration)
    }

    /// Timeline markers are visual only and use the same category policy
    /// as the notice. Point highlights have zero duration by definition.
    struct TimelineMarker: Equatable {
        let start: Double
        let end: Double
        let rgb: UInt32
    }

    static func timelineColor(_ category: String) -> UInt32 {
        switch category {
        case "sponsor": return 0x00D400
        case "selfpromo": return 0xFFFF00
        case "exclusive_access": return 0x008A5C
        case "interaction": return 0xCC00FF
        case "poi_highlight": return 0xFF1684
        case "intro": return 0x00FFFF
        case "outro": return 0x0202ED
        case "preview": return 0x008FD6
        case "filler": return 0x7300FF
        case "chapter": return 0xFFFFFF
        case "music_offtopic": return 0xFF9900
        default: return 0xB0B0B0
        }
    }

    static func timelineMarkers(segments: [TVSponsorBlockSegment],
                                settings: TVServerSettings,
                                duration: Double) -> [TimelineMarker] {
        guard duration.isFinite, duration > 0,
              settings.sponsorBlockMode != "disabled" else { return [] }
        return segments.compactMap {
            timelineMarker($0, settings: settings, duration: duration)
        }
    }

    static func timelineCategories(segments: [TVSponsorBlockSegment],
                                   settings: TVServerSettings, duration: Double) -> [String] {
        guard duration.isFinite, duration > 0,
              settings.sponsorBlockMode != "disabled" else { return [] }
        let present: Set<String> = Set(segments.compactMap { segment in
            timelineMarker(segment, settings: settings, duration: duration) == nil
                ? nil : segment.category
        })
        return categories.filter { present.contains($0) } + present.subtracting(categories).sorted()
    }

    private static func timelineMarker(_ segment: TVSponsorBlockSegment,
                                       settings: TVServerSettings, duration: Double) -> TimelineMarker? {
        if segment.action == "poi", segment.startTime.isFinite,
           segment.endTime.isFinite, segment.startTime == segment.endTime {
            guard segment.startTime >= 0, segment.startTime <= duration,
                  action(segment.category, settings: settings) != "disabled"
            else { return nil }
            let point = segment.startTime / duration
            return TimelineMarker(start: point, end: point,
                                  rgb: timelineColor(segment.category))
        }
        guard visible(segment, settings: settings, duration: duration),
              let range = bounds(segment, duration: duration) else { return nil }
        return TimelineMarker(start: range.lowerBound / duration,
                              end: range.upperBound / duration,
                              rgb: timelineColor(segment.category))
    }

    static func shouldAutoSkip(_ segment: TVSponsorBlockSegment, settings: TVServerSettings,
                               duration: Double, streamCategory: String?) -> Bool {
        // SponsorBlock's 'mute', 'poi', 'chapter' and 'full' actions
        // are markers/other behaviors, never automatic seek requests.
        guard segment.action == "skip",
              (settings.sponsorBlockMode ?? "auto_skip") == "auto_skip",
              action(segment.category, settings: settings) == "auto_skip",
              visible(segment, settings: settings, duration: duration),
              let range = bounds(segment, duration: duration) else { return false }
        let length = range.upperBound - range.lowerBound
        guard length <= 1_800 && (duration <= 0 || length <= duration * 0.5),
              !(settings.sponsorBlockManualSkipOnFullVideo != false &&
                isFullVideo(range, duration: duration)) else { return false }
        if segment.category == "music_offtopic" &&
            settings.sponsorBlockSkipNonMusicOnlyOnMusicVideos == true {
            return streamCategory?.lowercased() == "music"
        }
        return true
    }

    static func target(segments: [TVSponsorBlockSegment], settings: TVServerSettings,
                       position: Double, duration: Double,
                       streamCategory: String?) -> Double? {
        guard position.isFinite, position >= 0 else { return nil }
        return segments.compactMap { segment -> Double? in
            guard shouldAutoSkip(segment, settings: settings,
                                 duration: duration, streamCategory: streamCategory),
                  let range = bounds(segment, duration: duration),
                  position >= range.lowerBound,
                  position < range.upperBound - 0.12 else { return nil }
            return range.upperBound
        }.max()
    }

    static func activeSegment(segments: [TVSponsorBlockSegment], settings: TVServerSettings,
                              position: Double, duration: Double) -> TVSponsorBlockActive? {
        guard position.isFinite, position >= 0,
              settings.sponsorBlockMode != "disabled",
              settings.sponsorBlockShowCurrentSegment != false else { return nil }
        for segment in segments {
            guard visible(segment, settings: settings, duration: duration),
                  let range = bounds(segment, duration: duration),
                  position >= range.lowerBound, position < range.upperBound else { continue }
            let id = "\(segment.category):\(range.lowerBound):\(range.upperBound):\(segment.action)"
            return TVSponsorBlockActive(id: id, category: segment.category,
                                        endTime: range.upperBound)
        }
        return nil
    }

}
