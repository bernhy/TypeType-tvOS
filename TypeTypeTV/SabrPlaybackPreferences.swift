import Foundation

/// One device-local start policy for the server hint and the actual selection.
/// Do not change the account default on other devices.
enum SabrPlaybackPreferences {
    static let heightKey = "typetype.maxHeight"
    // A single picker backed by the existing defaults. Keep the old opt-in
    // readable even on the first launch after upgrading the test build.
    static let display = -1
    static let account = -2
    static let useAccountQualityKey = "typetype.useAccountStartQuality"

    static func resolutionChoice(height: Int, useAccount: Bool) -> Int {
        if useAccount || height == account { return account }
        return [display, 2160, 1440, 1080, 720, 480].contains(height) ? height : 2160
    }

    static var currentResolution: Int {
        storedResolution(in: .standard)
    }

    static func storedResolution(in defaults: UserDefaults) -> Int {
        resolutionChoice(height: defaults.object(forKey: heightKey) as? Int ?? account,
                         useAccount: defaults.bool(forKey: useAccountQualityKey))
    }

    static func resolutionLimit(_ choice: Int, displayHeight: @autoclosure () -> Int?) -> Int {
        // The account controls initial quality, but the display is the
        // hard ceiling for both automatic and manual choices in this mode.
        if choice == display || choice == account {
            guard let height = displayHeight(), height > 0 else { return 1080 }
            return min(height, 2160)
        }
        return choice
    }

    static func startQuality(account: String?, useAccount: Bool) -> String? {
        useAccount ? account : nil
    }

    static func defaultHeight(_ server: String?, deviceMax: Int) -> Int {
        let raw = (server ?? "").lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let height: Int?
        if raw == "4k" || raw == "uhd" {
            height = 2160
        } else if raw.hasSuffix("p") {
            height = Int(raw.dropLast())
        } else {
            height = nil
        }
        guard let height, height > 0 else { return deviceMax }
        return min(deviceMax, height)
    }

    /// Apple TV HD has a 1080p output. Keep manual choices separate.
    static func automaticLimit(deviceMax: Int, model: String, loadLimit: Int?) -> Int {
        min(deviceMax, model == "AppleTV5,3" ? 1080 : 2160, loadLimit ?? 2160)
    }

    /// Candidates have already passed the device/decoder gate. Rank usable
    /// VP9 alongside native tracks, with hardware winning equal resolutions.
    /// Other experimental software codecs remain manual-only.
    static func orderedAutomaticVideos(
        _ candidates: [SabrSelection],
        defaultQuality: String?,
        deviceMax: Int,
        hardwareSupported: (String) -> Bool = { HardwareCodec.supported($0) }
    ) -> [SabrSelection] {
        let cap = defaultHeight(defaultQuality, deviceMax: deviceMax)
        var ranked: [(item: SabrSelection, height: Int, native: Bool, index: Int)] = []
        for (index, item) in candidates.enumerated() {
            let video = item.video
            guard let height = video.height, height > 0, height <= deviceMax else { continue }
            let native = hardwareSupported(video.codec)
            guard native || SabrVP9SoftwarePolicy.supports(video) else { continue }
            ranked.append((item, height, native, index))
        }
        return ranked.sorted { a, b in
            if (a.height <= cap) != (b.height <= cap) { return a.height <= cap }
            if a.height != b.height { return a.height > b.height }
            if a.native != b.native { return a.native }
            return a.index < b.index
        }.map { $0.item }
    }

    /// A manually requested resolution should not silently fall straight
    /// back to a lower-resolution automatic choice when a different codec
    /// at the same height is still available for a real decoder attempt.
    /// Preserve the exact requested itag first and use the normal automatic
    /// order only after same-height alternatives have been tried.
    static func orderedForManualVideo(
        _ requested: SabrSelection,
        automaticOrder: [SabrSelection]
    ) -> [SabrSelection] {
        let alternatives = automaticOrder.filter {
            $0.video.itag != requested.video.itag &&
                $0.video.height == requested.video.height
        }
        // Never raise the resolution above what the user selected.
        // Decrease one resolution tier at a time and exhaust that tier's
        // alternative codecs before moving to the next lower tier.
        let lower = automaticOrder.enumerated()
            .filter {
                $0.element.video.itag != requested.video.itag &&
                    ($0.element.video.height ?? 0) < (requested.video.height ?? 0)
            }
            .sorted { left, right in
                let lh = left.element.video.height ?? 0
                let rh = right.element.video.height ?? 0
                return lh == rh ? left.offset < right.offset : lh > rh
            }
            .map(\.element)
        return [requested] + alternatives + lower
    }

    static func preferredAudio(
        _ tracks: [SabrBootstrap.Audio],
        language: String?, preferOriginal: Bool
    ) -> SabrBootstrap.Audio? {
        if preferOriginal {
            return tracks.first { $0.isOriginal == true } ?? tracks.first
        }
        if let language, !language.isEmpty {
            let code = language.lowercased().split(separator: "-").first.map(String.init) ?? ""
            if let found = tracks.first(where: {
                ($0.audioLocale ?? "").lowercased().hasPrefix(code)
            }) { return found }
        }
        return tracks.first
    }

    static func preferredSubtitle(
        _ tracks: [SabrBootstrap.Subtitle], language: String
    ) -> SabrBootstrap.Subtitle? {
        let code = language.lowercased().split(separator: "-").first.map(String.init) ?? ""
        return tracks.sorted {
            ($0.isAutoGenerated ?? false) == false &&
            ($1.isAutoGenerated ?? false) == true
        }.first {
            ($0.languageTag ?? "").lowercased().hasPrefix(code)
        }
    }
}

enum SabrDecoderMode: String {
    case automatic, hardware, experimental

    static let key = "typetype.decoderMode"
    static var current: Self { read(from: .standard) }

    static func read(from defaults: UserDefaults) -> Self {
        if let raw = defaults.string(forKey: key), let value = Self(rawValue: raw) {
            return value
        }
        // Preserve an explicit opt-out. A prior opt-in gets the integrated
        // decoder without automatically exposing unverified software codecs.
        if let legacy = defaults.object(forKey: "typetype.allowSoftwareDecode") as? Bool,
           !legacy { return .hardware }
        return .automatic
    }

    var allowIntegratedVP9: Bool { self != .hardware }
    var allowSystemSoftware: Bool { self == .experimental }
}

enum SabrFrameRate {
    static func label(_ rate: Double?) -> String? {
        guard let rate, rate.isFinite, rate >= 1, rate <= 240 else { return nil }
        let digits = abs(rate - rate.rounded()) < 0.005 ? "%.0f" : "%.2f"
        return String(format: digits, rate) + " fps"
    }
}
