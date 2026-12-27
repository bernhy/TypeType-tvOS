import Foundation
import MediaPlayer

/// Media commands from AirPods and Control Center do not arrive as the
/// UIPress events handled by SiriRemotePlayerInput. AVPlayerViewController
/// handles these automatically for HLS; custom SABR must register its own
/// media transport and publish Now Playing metadata.
enum TVMediaTransportCommand {
    case play, pause, toggle

    func wantsPause(currentlyPaused: Bool) -> Bool {
        switch self {
        case .play: return false
        case .pause: return true
        case .toggle: return !currentlyPaused
        }
    }
}

/// Validate system-supplied intervals before converting seconds to Int64.
enum TVSystemMediaSeek {
    static let preferredInterval = 10

    static func milliseconds(_ seconds: TimeInterval) -> Int64? {
        let ms = seconds * 1_000
        guard ms.isFinite, ms >= 0, ms < Double(Int64.max) else { return nil }
        return Int64(ms)
    }

    static func offset(interval: TimeInterval, forward: Bool) -> Int64? {
        guard let ms = milliseconds(interval), ms > 0 else { return nil }
        return forward ? ms : -ms
    }
}

enum TVMediaTransportSource: Equatable {
    case siriRemote, system
}

/// tvOS can deliver one physical Siri Remote Play/Pause press through both
/// UIKit and MediaPlayer. Ignore only near-simultaneous *cross-source*
/// duplicates, never consecutive independent AirPods commands.
struct TVMediaCommandDeduplicator {
    private var previous: (source: TVMediaTransportSource, at: TimeInterval)?

    mutating func shouldHandle(source: TVMediaTransportSource, at uptime: TimeInterval) -> Bool {
        if let previous, source != previous.source,
           uptime >= previous.at && uptime - previous.at < 0.22 {
            return false
        }
        previous = (source, uptime)
        return true
    }
}

@MainActor
final class TVSabrNowPlayingCenter {
    static let shared = TVSabrNowPlayingCenter()

    private weak var engine: SabrPlayerController?
    private var activeID: ObjectIdentifier?
    private var video: VideoItem?
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private var deduplicator = TVMediaCommandDeduplicator()
    private var activation = UUID()
    private var savedSeekCommands: [(MPRemoteCommand, Bool)] = []
    private var savedSkipIntervals: [(MPSkipIntervalCommand, [NSNumber])] = []

    private init() {}

    func activate(for player: SabrPlayerController, video: VideoItem) {
        if activeID == ObjectIdentifier(player) {
            refresh(for: player)
            return
        }
        deactivateCurrent()
        engine = player
        activeID = ObjectIdentifier(player)
        self.video = video
        deduplicator = TVMediaCommandDeduplicator()

        let center = MPRemoteCommandCenter.shared()
        let currentActivation = activation
        for (remoteCommand, intent) in [
            (center.playCommand, TVMediaTransportCommand.play),
            (center.pauseCommand, TVMediaTransportCommand.pause),
            (center.togglePlayPauseCommand, TVMediaTransportCommand.toggle)
        ] {
            remoteCommand.isEnabled = true
            let token = remoteCommand.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard self?.activation == currentActivation else { return }
                    self?.receive(intent, source: .system)
                }
                return .success
            }
            commandTargets.append((remoteCommand, token))
        }
        // Advertise the standard iOS Remote skip actions, with their actual
        // interval carried by MPSkipIntervalCommandEvent.
        for (command, forward) in [(center.skipForwardCommand, true),
                                   (center.skipBackwardCommand, false)] {
            savedSeekCommands.append((command, command.isEnabled))
            savedSkipIntervals.append((command, command.preferredIntervals))
            command.preferredIntervals = [NSNumber(value: TVSystemMediaSeek.preferredInterval)]
            let token = command.addTarget { [weak self] event in
                guard let event = event as? MPSkipIntervalCommandEvent,
                      let offset = TVSystemMediaSeek.offset(interval: event.interval, forward: forward)
                else { return .commandFailed }
                Task { @MainActor [weak self] in
                    guard let self, self.activation == currentActivation else { return }
                    self.engine?.systemSeek(offsetMs: offset)
                }
                return .success
            }
            commandTargets.append((command, token))
        }
        let positionCommand = center.changePlaybackPositionCommand
        savedSeekCommands.append((positionCommand, positionCommand.isEnabled))
        let positionToken = positionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent,
                  let target = TVSystemMediaSeek.milliseconds(event.positionTime)
            else { return .commandFailed }
            Task { @MainActor [weak self] in
                guard let self, self.activation == currentActivation else { return }
                self.engine?.systemSeek(toMs: target)
            }
            return .success
        }
        commandTargets.append((positionCommand, positionToken))
        refresh(for: player)
    }

    func localToggle(for player: SabrPlayerController) {
        guard activeID == ObjectIdentifier(player) else {
            player.togglePause()
            return
        }
        receive(.toggle, source: .siriRemote)
    }

    private func receive(_ command: TVMediaTransportCommand, source: TVMediaTransportSource) {
        guard let engine, activeID == ObjectIdentifier(engine),
              deduplicator.shouldHandle(
                  source: source, at: ProcessInfo.processInfo.systemUptime
              ) else { return }
        let shouldPause = command.wantsPause(currentlyPaused: engine.userRequestedPause)
        if engine.setPaused(shouldPause) {
            #if DEBUG
            NSLog("TypeType MEDIA remote=%@ intent=%@ paused=%d",
                  source == .system ? "system" : "siri",
                  shouldPause ? "pause" : "play", shouldPause ? 1 : 0)
            #endif
            refresh(for: engine)
        }
    }

    func refresh(for player: SabrPlayerController) {
        guard activeID == ObjectIdentifier(player), let seed = video else { return }
        let video = player.resolvedPlaybackMetadata?.video ?? seed

        for (command, _) in savedSeekCommands {
            if command.isEnabled != player.canSystemSeek {
                command.isEnabled = player.canSystemSeek
            }
        }
        var info: [String: Any] = [
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: video.uploaderName ?? "TypeType",
            MPNowPlayingInfoPropertyPlaybackRate: player.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        let position = player.playbackSeconds()
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
            position.isFinite && position >= 0 ? position : 0
        let seconds = player.durationMs > 0
            ? Double(player.durationMs) / 1_000
            : Double(video.duration ?? 0)
        if player.isLivePlayback {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        } else if seconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = seconds
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func deactivate(for player: SabrPlayerController) {
        guard activeID == ObjectIdentifier(player) else { return }
        deactivateCurrent()
    }

    private func deactivateCurrent() {
        activation = UUID()
        for (remoteCommand, token) in commandTargets {
            remoteCommand.removeTarget(token)
        }
        commandTargets.removeAll()
        for (command, enabled) in savedSeekCommands { command.isEnabled = enabled }
        for (command, intervals) in savedSkipIntervals { command.preferredIntervals = intervals }
        savedSeekCommands.removeAll()
        savedSkipIntervals.removeAll()
        if activeID != nil {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
        engine = nil
        activeID = nil
        video = nil
        deduplicator = TVMediaCommandDeduplicator()
        // Restore the shared seek settings for a following native HLS player.
        // Leave the system play/pause commands available to AVKit.
    }
}
