import Foundation
import SwiftUI

/// Reachability belongs to the configured instance, not to an account, feed
/// or upstream video provider. A small public /api/instance probe confirms
/// failures without changing credentials or the media transport.
@MainActor
final class TVServerAvailability: ObservableObject {
    static let shared = TVServerAvailability()
    @Published private(set) var unavailableOrigins: Set<URL> = []
    private var lastResult: [URL: (available: Bool, date: Date)] = [:]
    private var probes: [URL: Task<Bool, Never>] = [:]
    private var lastFailureProbe: [URL: Date] = [:]

    func isUnavailable(_ origin: URL) -> Bool {
        unavailableOrigins.contains(origin)
    }

    /// The caller can cancel its own screen task without cancelling a probe
    /// that another tab or Home refresh is already awaiting.
    @discardableResult
    func check(api: TypeTypeAPI, force: Bool = false) async -> Bool {
        guard api.origin.host != "preview.invalid" else { return true }
        let origin = api.origin
        if let probe = probes[origin] { return await probe.value }
        if !force, let last = lastResult[origin],
           Date().timeIntervalSince(last.date) < (last.available ? 10 : 2) {
            return last.available
        }

        let probe = Task { @MainActor in
            let available = await api.probeServerAvailability()
            self.lastResult[origin] = (available, Date())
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
        if let last = lastFailureProbe[origin], Date().timeIntervalSince(last) < 5 { return }
        lastFailureProbe[origin] = Date()
        Task { await check(api: api, force: true) }
    }
}

/// A noninteractive overlay on the browse shell. Only this small view
/// observes status changes: no grid layout, focus, or per-card invalidation.
struct TVServerAvailabilityBanner: View {
    let api: TypeTypeAPI
    let section: TVSection
    let active: Bool
    @ObservedObject private var availability = TVServerAvailability.shared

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
        .task(id: "\(api.origin)|\(section.rawValue)|\(active)|\(unavailable)") {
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
