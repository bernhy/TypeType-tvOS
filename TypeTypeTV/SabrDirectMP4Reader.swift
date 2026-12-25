import AVFoundation
import CoreMedia
import CryptoKit
import Foundation
import VideoToolbox
#if DEBUG
import CoreVideo
#endif

/// Actual-format decoder preflight for VP9/AV1 only. A coarse codec-type
/// hardware probe is not sufficient to validate a VP9 profile or AV1
/// configuration. Cache successful descriptions in the corresponding reader.
enum SabrVideoDecoderPreflight {
    static func targets(_ codec: String) -> Bool {
        let family = SabrVideoCodecFamily(codec: codec)
        return family == .vp9 || family == .av1
    }

    static func validate(format: CMFormatDescription, codec: String,
                         allowSoftware: Bool, sample: CMSampleBuffer? = nil,
                         label: String = "") -> Bool {
        guard targets(codec) else { return true }
        // Ensure supplemental VP9 registration even if called outside the
        // normal candidate selection path, before any decoder creation.
        _ = HardwareCodec.supported(codec)
        #if DEBUG
        return SabrCodecDiagnostics.probe(format: format, codec: codec, sample: sample,
                                          allowSoftware: allowSoftware, label: label)
        #else
        let spec: [String: Bool] = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true,
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String: !allowSoftware
        ]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
            outputCallback: nil, decompressionSessionOut: &session)
        let available = status == noErr && session != nil
        if let session { VTDecompressionSessionInvalidate(session) }
        if !available {
            NSLog("TypeType CODEC unavailable codec=%@ status=%d", codec, status)
        }
        return available
        #endif
    }
}

#if DEBUG
/// Independent, one-off debug decoder probes. When supplied an actual
/// visible VP9 keyframe, verify decoding too, without a display layer.
enum SabrCodecDiagnostics {
    static func targets(_ codec: String) -> Bool { SabrVideoDecoderPreflight.targets(codec) }

    static func originalError(_ error: Error) -> String { String(reflecting: error) }

    private final class FrameResult: @unchecked Sendable {
        private let lock = NSLock()
        private var success = false
        func record(_ value: Bool) {
            lock.lock()
            success = success || value
            lock.unlock()
        }
        var decoded: Bool {
            lock.lock()
            defer { lock.unlock() }
            return success
        }
    }

    static func probe(format: CMFormatDescription, codec: String, sample: CMSampleBuffer? = nil,
                      allowSoftware: Bool, label: String) -> Bool {
        let enable = kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String
        let require = kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder as String
        let modes: [(String, [String: Bool])] = [
            ("hardware-required", [enable: true, require: true]),
            ("software-only", [enable: false, require: false]),
            ("automatic", [enable: true, require: false])
        ]
        var allowed = false
        for (mode, specification) in modes {
            var session: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault, formatDescription: format,
                decoderSpecification: specification as CFDictionary,
                imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session
            )
            NSLog("TypeType CODEC PROBE codec=%@ mode=%@ config=%@ status=%d sessionCreated=%d",
                  codec, mode, label, status, status == noErr && session != nil ? 1 : 0)
            var usable = status == noErr && session != nil
            if let session {
                if usable, let sample {
                    var hardware: CFTypeRef?
                    let propertyStatus = VTSessionCopyProperty(session,
                        key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                        allocator: kCFAllocatorDefault, valueOut: &hardware)
                    NSLog("TypeType CODEC PROBE HARDWARE codec=%@ mode=%@ config=%@ status=%d value=%@",
                          codec, mode, label, propertyStatus, hardware.map { String(describing: $0) } ?? "unknown")
                    let observation = FrameResult()
                    let decodeStatus = VTDecompressionSessionDecodeFrame(
                        session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
                    ) { result, flags, image, _, _ in
                        observation.record(result == noErr && image != nil)
                        NSLog("TypeType CODEC FRAME codec=%@ mode=%@ config=%@ status=%d flags=%u pixelBuffer=%d width=%ld height=%ld",
                              codec, mode, label, result, flags.rawValue, image == nil ? 0 : 1,
                              image.map { CVPixelBufferGetWidth($0) } ?? 0,
                              image.map { CVPixelBufferGetHeight($0) } ?? 0)
                    }
                    // Wait also flushes any delayed output.
                    let waitStatus = VTDecompressionSessionWaitForAsynchronousFrames(session)
                    usable = decodeStatus == noErr && waitStatus == noErr && observation.decoded
                    NSLog("TypeType CODEC FRAME SUBMIT codec=%@ mode=%@ config=%@ status=%d wait=%d decoded=%d",
                          codec, mode, label, decodeStatus, waitStatus, usable ? 1 : 0)
                }
                VTDecompressionSessionInvalidate(session)
            }
            if mode == (allowSoftware ? "automatic" : "hardware-required") {
                allowed = usable
            }
        }
        return allowed
    }
}
#endif

/// Native compressed samples (fMP4 or WebM VP9): no AVAssetReader, transcoding or temporary MP4 files.
enum SabrNativePlaybackPolicy {
    static func supports(videoCodec: String, audioCodec: String?,
                         audioMIME: String?) -> Bool {
        let codec = videoCodec.lowercased()
        let video = ["avc1", "avc3", "hvc1", "hev1", "vp09", "vp9", "av01"]
            .contains(where: { codec.hasPrefix($0) })
        let audio = (audioCodec ?? "").lowercased()
        let mime = (audioMIME ?? "").lowercased()
        return video && (audio.hasPrefix("mp4a") || mime.contains("audio/mp4"))
    }
}

/// Only malformed *media fragment bytes* use this marker; an unsupported
/// codec, bad initialization segment or CoreMedia setup error must not
/// trigger pointless segment redownloads.
enum SabrMalformedCompressedMedia: Error {
    case mediaFragment
}

struct SabrCompressedSampleBatch {
    let buffers: [CMSampleBuffer]
    /// Last *reliably flagged* random access frame not after the seek target.
    /// nil means no trustworthy RAP found; retain the existing preroll.
    let selectedRAPMs: Int64?
    /// WebM parser provides the original window timestamp before seek trimming.
    let nativeStartMs: Int64?

    let sourceFPS: Double?

    init(buffers: [CMSampleBuffer], selectedRAPMs: Int64?, nativeStartMs: Int64? = nil,
         sourceFPS: Double? = nil) {
        self.sourceFPS = sourceFPS
        self.buffers = buffers
        self.selectedRAPMs = selectedRAPMs
        self.nativeStartMs = nativeStartMs
    }
}

private final class SabrPreparedSampleTrack: NSObject {
    let track: MP4TrackInfo
    let format: CMFormatDescription
    let decoderSoftwareAllowed: Bool?

    init(track: MP4TrackInfo, format: CMFormatDescription, decoderSoftwareAllowed: Bool? = nil) {
        self.track = track
        self.format = format
        self.decoderSoftwareAllowed = decoderSoftwareAllowed
    }
}

enum SabrDirectMP4Reader {
    /// Same init segment and track means same format throughout a stream.
    /// Avoid re-parsing moov/stsd and rebuilding the CoreMedia description
    /// for every fragment. Content-hashed keys cannot mix two different inits.
    private static let trackCache: NSCache<NSString, SabrPreparedSampleTrack> = {
        let cache = NSCache<NSString, SabrPreparedSampleTrack>()
        cache.countLimit = 24
        return cache
    }()

    static func batchSize(for kind: MP4TrackKind) -> Int {
        switch kind {
        // tvOS CoreMedia emits AudioFormatDescription -12710 when enqueuing
        // compressed video CMSampleBuffers containing 2+ frames (850/850
        // two-frame enqueues on Apple TV); one frame produced 0 warnings
        // across 1,573 enqueues and preserved smooth playback/fast seeking.
        // Keep one compressed video access unit per renderer submission.
        case .video: return 1
        case .audio: return 16
        }
    }

    static func compressedSamples(initialization: Data, fragment: Data,
                                  mediaType: AVMediaType,
                                  presentationStartMs: Int64? = nil, softwareVP9: Bool = false) async throws -> [CMSampleBuffer] {
        try await decodeOffMain(
            initialization: initialization, fragment: fragment,
            mediaType: mediaType, presentationStartMs: presentationStartMs, softwareVP9: softwareVP9
        ).buffers
    }

    /// Seek-specific decode also reports the last usable keyframe. The
    /// controller can then discard earlier pending (not yet enqueued) GOPs.
    static func compressedSeekVideo(initialization: Data, fragment: Data,
                                    presentationStartMs: Int64?, softwareVP9: Bool = false) async throws -> SabrCompressedSampleBatch {
        try await decodeOffMain(
            initialization: initialization, fragment: fragment,
            mediaType: .video, presentationStartMs: presentationStartMs, softwareVP9: softwareVP9
        )
    }

    private static func decodeOffMain(
        initialization: Data, fragment: Data, mediaType: AVMediaType,
        presentationStartMs: Int64?, softwareVP9: Bool
    ) async throws -> SabrCompressedSampleBatch {
        // Parsing and compressed-data copies must not block tvOS' UI actor.
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<SabrCompressedSampleBatch, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try decode(
                        initialization: initialization, fragment: fragment,
                        mediaType: mediaType,
                        presentationStartMs: presentationStartMs, softwareVP9: softwareVP9
                    ))
                } catch is CancellationError {
                    continuation.resume(throwing: CancellationError())
                } catch let error as SabrMalformedCompressedMedia {
                    continuation.resume(throwing: error)
                } catch {
                    #if DEBUG
                    // Preserve the actual Swift error and embedded OSStatus
                    // before converting it to the existing playback failure.
                    let signature = initialization.prefix(12).map { String(format: "%02x", $0) }.joined()
                    NSLog("TypeType CODEC PREPARE-ERROR media=%@ initBytes=%ld fragmentBytes=%ld initPrefix=%@ underlying=%@",
                          mediaType.rawValue, initialization.count, fragment.count, signature,
                          SabrCodecDiagnostics.originalError(error))
                    #endif
                    if softwareVP9 {
                        continuation.resume(throwing: SabrFailure.unsupported(
                            "libvpx WebM preparation: \(error)"
                        ))
                    } else {
                        continuation.resume(throwing: SabrFailure.unsupported(
                            "Native compressed sample format unavailable"
                        ))
                    }
                }
            }
        }
    }

    private static func preparedTrack(initialization: Data,
                                      kind: MP4TrackKind) throws -> SabrPreparedSampleTrack {
        let digest = SHA256.hash(data: initialization)
            .map { String(format: "%02x", $0) }.joined()
        let key = "\(kind == .audio ? "a" : "v"):\(digest)" as NSString
        if let cached = trackCache.object(forKey: key) {
            if cached.decoderSoftwareAllowed == nil || cached.decoderSoftwareAllowed ==
                SabrDecoderMode.current.allowSystemSoftware { return cached }
        }
        let tracks = try MP4InitSegment.tracks(in: initialization)
        guard let track = tracks.first(where: { $0.kind == kind }) else {
            throw MP4Error.missingBox("trak")
        }
        let codec = track.codec.description
        #if DEBUG
        if kind == .video, SabrCodecDiagnostics.targets(codec) {
            let configPrefix = track.configuration.prefix(16)
                .map { String(format: "%02x", $0) }.joined()
            NSLog("TypeType CODEC FORMAT codec=%@ width=%d height=%d configBytes=%ld configPrefix=%@",
                  codec, track.width, track.height, track.configuration.count, configPrefix)
        }
        #endif
        let format = try MP4FormatDescription.make(for: track)
        var decoderSoftwareAllowed: Bool?
        if kind == .video, SabrVideoDecoderPreflight.targets(codec) {
            let allowSoftware = SabrDecoderMode.current.allowSystemSoftware
            guard SabrVideoDecoderPreflight.validate(format: format, codec: codec,
                                                     allowSoftware: allowSoftware, label: "fmp4") else {
                throw SabrFailure.unsupported("No usable native VideoToolbox decoder for \(codec)")
            }
            decoderSoftwareAllowed = allowSoftware
        }
        let cached = SabrPreparedSampleTrack(track: track, format: format,
                                             decoderSoftwareAllowed: decoderSoftwareAllowed)
        trackCache.setObject(cached, forKey: key)
        return cached
    }

    /// Validate that an fMP4 media fragment actually contains a coherent
    /// sample run for the selected track. A failed box read is distinct
    /// from a hardware codec/format-creation failure in preparedTrack().
    static func mediaSamples(fragment: Data, track: MP4TrackInfo) throws -> [MP4Sample] {
        do {
            guard let samples = try MP4Fragment.samples(
                in: fragment, tracks: [track]
            )[track.trackID], !samples.isEmpty, samples.count <= 50_000 else {
                throw SabrMalformedCompressedMedia.mediaFragment
            }
            return samples
        } catch {
            throw SabrMalformedCompressedMedia.mediaFragment
        }
    }

    private static func decode(initialization: Data, fragment: Data,
                               mediaType: AVMediaType,
                               presentationStartMs: Int64?, softwareVP9: Bool) throws -> SabrCompressedSampleBatch {
        let kind: MP4TrackKind
        switch mediaType {
        case .video: kind = .video
        case .audio: kind = .audio
        default: throw MP4Error.unsupportedCodec(mediaType.rawValue)
        }
        if kind == .video, SabrWebMDemuxer.isEBML(initialization) {
            return try SabrWebMReader.decode(initialization: initialization, fragment: fragment,
                                            presentationStartMs: presentationStartMs, softwareVP9: softwareVP9)
        }
        if softwareVP9 { throw SabrFailure.unsupported("libvpx requires WebM video") }
        let prepared = try preparedTrack(initialization: initialization, kind: kind)
        let track = prepared.track
        let source = try mediaSamples(fragment: fragment, track: track)

        let samples: [MP4Sample]
        var selectedRAPMs: Int64?
        if kind == .audio, let presentationStartMs, presentationStartMs > 0 {
            samples = source.filter {
                !SabrSeekPreroll.isBeforePresentation(
                    sampleStartTicks: $0.presentationTime,
                    durationTicks: $0.duration,
                    timescale: track.timescale,
                    targetMs: presentationStartMs
                )
            }
        } else if kind == .video, let presentationStartMs, presentationStartMs > 0,
                  let index = SabrSeekPreroll.lastReliableSyncBeforeTarget(
                    samples: source, timescale: track.timescale,
                    targetMs: presentationStartMs
                  ) {
            // Keep only samples from the latest true RAP in this fragment.
            // Earlier GOPs are not required to decode this GOP.
            samples = Array(source[index...])
            selectedRAPMs = Int64((Double(source[index].presentationTime) *
                1_000 / Double(track.timescale)).rounded())
        } else {
            samples = source
        }

        var buffers: [CMSampleBuffer] = []
        let chunk = batchSize(for: kind)
        buffers.reserveCapacity((samples.count + chunk - 1) / chunk)
        for position in stride(from: 0, to: samples.count, by: chunk) {
            let end = min(samples.count, position + chunk)
            let buffer = try MP4SampleBuffers.make(
                samples: Array(samples[position..<end]),
                data: fragment, timescale: track.timescale,
                format: prepared.format,
                hiddenBefore: kind == .video ? presentationStartMs.map {
                    CMTime(value: $0, timescale: 1_000)
                } : nil
            )
            guard let bytes = CMSampleBufferGetDataBuffer(buffer),
                  CMBlockBufferGetDataLength(bytes) > 0 else {
                throw SabrMalformedCompressedMedia.mediaFragment
            }
            buffers.append(buffer)
        }
        // Measure the full video fragment, including pre-seek samples. Avoid
        // inferring a rate from a single potentially shortened end frame.
        var sourceFPS: Double?
        if kind == .video, source.count >= 3, track.timescale > 0 {
            let ticks = source.reduce(0.0) { $0 + Double($1.duration) }
            if ticks > 0 { sourceFPS = Double(source.count) * Double(track.timescale) / ticks }
        }
        return SabrCompressedSampleBatch(buffers: buffers,
                                         selectedRAPMs: selectedRAPMs, sourceFPS: sourceFPS)
    }
}
