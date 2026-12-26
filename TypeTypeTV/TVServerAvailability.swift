import Foundation
import SwiftUI

/// Minimum server feature level used by the app, independent of the reviewed
/// development checkpoint. Update only for required newer features.
enum TVServerCompatibility {
    static let featureLevel = "1.24.1"

    private struct Version: Comparable {
        let core: [Int]
        let prerelease: [String]

        private static func isNumeric(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
        }

        private static func identifiers(_ value: Substring) -> [String]? {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ part in
                !part.isEmpty && part.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || $0 == 45
                }
            }) else { return nil }
            return parts.map(String.init)
        }

        init?(_ reported: String) {
            var value = reported.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.first == "v" || value.first == "V" { value.removeFirst() }
            guard !value.isEmpty else { return nil }
            let build = value.split(separator: "+", maxSplits: 1,
                                    omittingEmptySubsequences: false)
            guard let base = build.first, !base.isEmpty else { return nil }
            if build.count == 2, Self.identifiers(build[1]) == nil { return nil }

            let parts = base.split(separator: "-", maxSplits: 1,
                                   omittingEmptySubsequences: false)
            guard let main = parts.first else { return nil }
            let numbers = main.split(separator: ".", omittingEmptySubsequences: false)
                .map(String.init)
            guard numbers.count == 3, numbers.allSatisfy({
                Self.isNumeric($0) && ($0.count == 1 || $0.first != "0")
            }) else { return nil }
            let parsed = numbers.compactMap { Int($0) }
            guard parsed.count == 3 else { return nil }
            core = parsed
            if parts.count == 2 {
                guard let identifiers = Self.identifiers(parts[1]),
                      identifiers.allSatisfy({
                          !Self.isNumeric($0) || $0.count == 1 || $0.first != "0"
                      }) else { return nil }
                prerelease = identifiers
            } else {
                prerelease = []
            }
        }

        static func < (lhs: Version, rhs: Version) -> Bool {
            if lhs.core != rhs.core { return lhs.core.lexicographicallyPrecedes(rhs.core) }
            if lhs.prerelease.isEmpty { return false }
            if rhs.prerelease.isEmpty { return true }
            for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
                switch (Self.isNumeric(a), Self.isNumeric(b)) {
                case (true, true):
                    // Numeric identifiers have no leading zeros. Compare
                    // length first to avoid integer overflow.
                    return a.count == b.count ? a < b : a.count < b.count
                case (true, false): return true
                case (false, true): return false
                case (false, false): return a < b
                }
            }
            return lhs.prerelease.count < rhs.prerelease.count
        }
    }

    /// Unknown versions are not evidence of an outdated server.
    static func needsWarning(_ reported: String) -> Bool {
        guard let version = Version(reported), let minimum = Version(featureLevel) else { return false }
        return version < minimum
    }
}

struct TVServerProbe {
    let available: Bool
    var version: String? = nil
}

/// Reachability belongs to the configured instance, not to an account, feed
/// or upstream video provider. A small public /api/instance probe confirms
/// failures without changing credentials or the media transport.
@MainActor
final class TVServerAvailability: ObservableObject {
    static let shared = TVServerAvailability()
    @Published private(set) var unavailableOrigins: Set<URL> = []
    @Published private(set) var versionWarnings: [URL: String] = [:]
    private var acknowledgedVersions: [URL: Set<String>] = [:]
    private var lastResult: [URL: (available: Bool, uptime: Double)] = [:]
    private var probes: [URL: Task<Bool, Never>] = [:]
    private var lastFailureProbe: [URL: Double] = [:]

    func isUnavailable(_ origin: URL) -> Bool {
        unavailableOrigins.contains(origin)
    }

    func acknowledgeVersionWarning(for origin: URL) {
        guard let version = versionWarnings[origin] else { return }
        acknowledgedVersions[origin, default: []].insert(version)
        versionWarnings.removeValue(forKey: origin)
    }

    private func updateVersion(_ version: String?, origin: URL) {
        let warning: String? = version.flatMap { reported in
            TVServerCompatibility.needsWarning(reported) &&
                !(acknowledgedVersions[origin]?.contains(reported) ?? false) ? reported : nil
        }
        // Only a freshly confirmed old version warrants an advisory. An
        // outage, authorization failure or unrecognized version does not.
        if versionWarnings[origin] != warning { versionWarnings[origin] = warning }
    }

    /// The caller can cancel its own screen task without cancelling a probe
    /// that another tab or Home refresh is already awaiting.
    @discardableResult
    func check(api: TypeTypeAPI, force: Bool = false) async -> Bool {
        guard api.origin.host != "preview.invalid" else { return true }
        let origin = api.origin
        if let probe = probes[origin] { return await probe.value }
        if !force, let last = lastResult[origin],
           ProcessInfo.processInfo.systemUptime - last.uptime < (last.available ? 10 : 2) {
            return last.available
        }

        let probe = Task { @MainActor in
            let result = await api.probeServerAvailability()
            let available = result.available
            self.updateVersion(result.version, origin: origin)
            self.lastResult[origin] = (available, ProcessInfo.processInfo.systemUptime)
            if available {
                if self.unavailableOrigins.contains(origin) {
                    self.unavailableOrigins.remove(origin)
                }
            } else if !self.unavailableOrigins.contains(origin) {
                self.unavailableOrigins.insert(origin)
            }
            self.probes[origin] = nil
            return available
        }
        probes[origin] = probe
        return await probe.value
    }

    nonisolated static func warrantsProbe(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost,
             .dnsLookupFailed, .networkConnectionLost, .timedOut,
             .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid:
            return true
        default:
            return false
        }
    }

    /// A slow YouTube/provider request is not evidence that TypeType is
    /// offline. Confirm suspect transport/gateway errors via the instance
    /// endpoint, coalescing bursts from concurrent API calls.
    func suspectFailure(api: TypeTypeAPI) {
        let origin = api.origin
        guard origin.host != "preview.invalid", probes[origin] == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastFailureProbe[origin], now - last < 5 { return }
        lastFailureProbe[origin] = now
        Task { await check(api: api, force: true) }
    }
}

/// A noninteractive overlay on the browse shell. Only this small view
/// observes status changes: no grid layout, focus, or per-card invalidation.
struct TVServerAvailabilityBanner: View {
    let api: TypeTypeAPI
    let active: Bool
    @ObservedObject private var availability = TVServerAvailability.shared

    private struct ProbeScope: Equatable {
        let origin: URL
        let active: Bool
        let unavailable: Bool
    }

    private var unavailable: Bool { availability.isUnavailable(api.origin) }

    var body: some View {
        ZStack {
            // Keep the task mounted even before the first status is known.
            Color.clear.frame(width: 0, height: 0)
            if unavailable && active {
                Label("home.serverUnavailable", systemImage: "wifi.exclamationmark")
                    .font(.callout.bold())
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(TTTheme.surface, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("server-offline-indicator")
                    .padding(24)
            }
        }
        .allowsHitTesting(false)
        .alert(TVL10n.value("server.featureLevelTitle"), isPresented: Binding(
            get: { active && availability.versionWarnings[api.origin] != nil },
            set: { presented in
                if !presented && active { availability.acknowledgeVersionWarning(for: api.origin) }
            }
        )) {
            Button("common.ok", role: .cancel) {
                availability.acknowledgeVersionWarning(for: api.origin)
            }
        } message: {
            if let version = availability.versionWarnings[api.origin] {
                Text(TVL10n.formatted("server.featureLevelWarning", version, TVServerCompatibility.featureLevel))
            }
        }
        .task(id: ProbeScope(origin: api.origin, active: active, unavailable: unavailable)) {
            guard active, api.origin.host != "preview.invalid" else { return }
            await availability.check(api: api)
            // Detect idle outages too. Only this public local request is
            // repeated, never feeds or video resources; stop in background
            // and during playback. Offline recovery is checked more often.
            while !Task.isCancelled {
                let interval = availability.isUnavailable(api.origin) ? 8 : 30
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                guard !Task.isCancelled else { return }
                await availability.check(api: api, force: true)
            }
        }
    }
}
