import CoreMedia
import CryptoKit
import Foundation

/// Turn demuxed VP9 byte ranges into native compressed CMSampleBuffers.
/// The same SABR window/cache/renderer and independent AAC fMP4 track are
/// used as for H.264/HEVC. The integrated path decodes the same packets with libvpx.
enum SabrWebMReader {
    private static let timescale: UInt32 = 1_000_000_000

    private final class TrackMetadata: NSObject {
        let track: SabrWebMDemuxer.Track
        init(_ track: SabrWebMDemuxer.Track) { self.track = track }
    }

    private final class Prepared: NSObject {
        let canonicalConfig: Data
        let width: Int
        let height: Int
        let format: CMFormatDescription

        init(config: Data, width: Int, height: Int, format: CMFormatDescription) {
            canonicalConfig = config
            self.width = width
            self.height = height
            self.format = format
        }
    }

    private static let trackCache: NSCache<NSString, TrackMetadata> = {
        let cache = NSCache<NSString, TrackMetadata>()
        cache.countLimit = 24
        return cache
    }()
    private static let formatCache: NSCache<NSString, Prepared> = {
        let cache = NSCache<NSString, Prepared>()
        cache.countLimit = 24
        return cache
    }()

    static func decode(initialization: Data, fragment bytes: Data,
                       presentationStartMs: Int64?, softwareVP9: Bool = false) throws -> SabrCompressedSampleBatch {
        let key = SHA256.hash(data: initialization).map { String(format: "%02x", $0) }.joined()
        let track: SabrWebMDemuxer.Track
        if let cached = trackCache.object(forKey: key as NSString) {
            track = cached.track
        } else {
            track = try SabrWebMDemuxer.track(in: initialization)
            trackCache.setObject(TrackMetadata(track), forKey: key as NSString)
            #if DEBUG
            NSLog("TypeType WEBM TRACK codec=V_VP9 track=%llu width=%d height=%d scaleNS=%lld defaultDurationNS=%lld codecPrivate=%@",
                  track.number, track.width, track.height, track.timestampScale, track.defaultDuration ?? -1,
                  track.features.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }.joined(separator: ","))
            #endif
        }

        let media: SabrWebMDemuxer.Fragment
        do {
            media = try SabrWebMDemuxer.fragment(bytes, track: track)
        } catch SabrWebMDemuxer.Failure.malformed {
            throw SabrMalformedCompressedMedia.mediaFragment
        } catch SabrWebMDemuxer.Failure.noSamples {
            throw SabrMalformedCompressedMedia.mediaFragment
        }

        let measured = SabrVP9SoftwarePolicy.measuredFPS(track: track, media: media)
        let firstKeyframe = media.firstKeyframe
        if softwareVP9 {
            let frame = firstKeyframe
            let width = max(track.width, frame?.width ?? 0)
            let height = max(track.height, frame?.height ?? 0)
            guard SabrVP9SoftwarePolicy.supportsDimensions(width: width, height: height)
            else { throw SabrFailure.unsupported("libvpx: unsupported WebM dimensions") }
            if let fps = measured,
               !SabrVP9SoftwarePolicy.supportsFrameRate(fps, width: width, height: height) {
                #if DEBUG
                NSLog("TypeType VP9 LIBVPX rejected rate=%.3f size=%dx%d maxFPS=%d",
                      fps, width, height, SabrVP9SoftwarePolicy.maximumFPS(width: width, height: height))
                #endif
                throw SabrFailure.unsupported("libvpx: WebM frame rate exceeds the supported limit")
            }
        }

        let allowSoftware = SabrDecoderMode.current.allowSystemSoftware
        let formatKey = "\(softwareVP9 ? "vpx" : (allowSoftware ? "s" : "h")):\(key)" as NSString
        let format = try preparedFormat(track: track, media: media, frame: firstKeyframe, bytes: bytes,
                                        key: formatKey, allowSoftware: allowSoftware, softwareVP9: softwareVP9)
        let first = presentationStartMs.flatMap { media.lastSyncBefore(targetMs: $0) }
        let source = media.samples[(first ?? 0)...]
        var buffers: [CMSampleBuffer] = []
        buffers.reserveCapacity(source.count)
        let hiddenBefore = presentationStartMs.map { CMTime(value: $0, timescale: 1_000) }
        for sample in source {
            // The decoder generation and its output pool have one format.
            // Check later keyframes too, before they can reach libvpx.
            if softwareVP9, let frame = sample.keyframe, let reference = firstKeyframe,
               (frame.width != reference.width || frame.height != reference.height ||
                frame.profile != reference.profile || frame.depth != reference.depth ||
                frame.chroma != reference.chroma || frame.fullRange != reference.fullRange) {
                throw SabrFailure.unsupported("libvpx: midstream keyframe format change")
            }
            let buffer = try makeSample(sample, bytes: bytes, format: format, hiddenBefore: hiddenBefore)
            guard let block = CMSampleBufferGetDataBuffer(buffer),
                  CMBlockBufferGetDataLength(block) > 0 else {
                throw SabrMalformedCompressedMedia.mediaFragment
            }
            buffers.append(buffer)
        }
        let rap = first.map { media.samples[$0].ptsNS / 1_000_000 }
        let reliable = track.defaultDuration != nil || media.samples.lazy.filter { !$0.invisible }.prefix(3).count == 3
        return SabrCompressedSampleBatch(buffers: buffers, selectedRAPMs: rap,
                                         nativeStartMs: media.nativeStartMs, sourceFPS: reliable ? measured : nil)
    }

    private static func makeSample(_ sample: SabrWebMDemuxer.Sample, bytes: Data,
                                   format: CMFormatDescription, hiddenBefore: CMTime? = nil) throws -> CMSampleBuffer {
        let entry = MP4Sample(offset: sample.bytes.lowerBound, size: sample.bytes.count,
                              decodeTime: sample.ptsNS, duration: sample.durationNS,
                              compositionOffset: 0, isSync: sample.isSync)
        // WebM records PTS, not DTS. Deliver compressed packets in original
        // block order; don't synthesize a decode clock from reordered PTS.
        return try MP4SampleBuffers.make(samples: [entry], data: bytes, timescale: timescale,
                                         format: format, hiddenBefore: hiddenBefore,
                                         decodeTimeKnown: false, forceDoNotDisplay: sample.invisible)
    }

    private static func preparedFormat(track: SabrWebMDemuxer.Track, media: SabrWebMDemuxer.Fragment,
                                       frame: SabrWebMDemuxer.Keyframe?, bytes: Data, key: NSString, allowSoftware: Bool, softwareVP9: Bool) throws -> CMFormatDescription {
        let cached = formatCache.object(forKey: key)
        guard let frame else {
            if let cached { return cached.format }
            throw SabrFailure.unsupported("WebM initial VP9 window has no keyframe")
        }
        if softwareVP9 {
            guard SabrVP9SoftwarePolicy.supportsProfile(frame.profile, depth: frame.depth),
                  frame.chroma <= 1,
                  SabrVP9SoftwarePolicy.supportsDimensions(width: frame.width, height: frame.height)
            else { throw SabrFailure.unsupported("libvpx: unsupported VP9 keyframe") }
        }
        let canonical = SabrWebMDemuxer.configuration(track: track, frame: frame)
        if let cached, cached.canonicalConfig == canonical,
           cached.width == frame.width, cached.height == frame.height { return cached.format }
        #if DEBUG
        NSLog("TypeType WEBM FRAGMENT samples=%ld startMs=%lld bytes=%ld keyframeBytes=%ld",
              media.samples.count, media.nativeStartMs, bytes.count, frame.bytes.count)
        #endif

        // Real stream keyframe provides profile, bit depth, subsampling and
        // dimensions. If the optional VP9 CodecPrivate lacks a level, probe
        // both valid ISO "undefined" and a conservative explicit level.
        let levels: [UInt8] = (track.features[2] ?? 0) == 0
            ? [0, SabrWebMDemuxer.diagnosticLevel(frame: frame)]
            : [track.features[2] ?? 0]
        var chosen: CMFormatDescription?
        for level in levels {
            let config = SabrWebMDemuxer.configuration(track: track, frame: frame, level: level)
            let extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["vpcC": config]] as CFDictionary
            var format: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                codecType: kCMVideoCodecType_VP9, width: Int32(frame.width), height: Int32(frame.height),
                extensions: extensions, formatDescriptionOut: &format)
            #if DEBUG
            NSLog("TypeType WEBM FORMAT profile=%d depth=%d chroma=%d width=%d height=%d level=%d status=%d created=%d vpcC=%@",
                  Int(frame.profile), Int(frame.depth), Int(frame.chroma), frame.width, frame.height,
                  Int(level), status, format == nil ? 0 : 1,
                  config.map { String(format: "%02x", $0) }.joined())
            #endif
            guard status == noErr, let format else { continue }
            if softwareVP9 {
                // CoreMedia carries the compressed access unit and metadata
                // only. No VideoToolbox decoder/session is created here.
                chosen = format
                #if DEBUG
                NSLog("TypeType VP9 LIBVPX FORMAT width=%d height=%d rate=%.3f",
                      frame.width, frame.height,
                      SabrVP9SoftwarePolicy.measuredFPS(track: track, media: media) ?? 0)
                #endif
                break
            }
            var diagnosticSample: CMSampleBuffer?
            #if DEBUG
            if frame.visible, frame.bytes.count <= 16 * 1024 * 1024,
               let sample = media.samples.first(where: { $0.bytes == frame.bytes && !$0.invisible }) {
                // A real, visible keyframe, isolated from the renderer.
                // The probe is only run on a prepared-format cache miss.
                do {
                    diagnosticSample = try makeSample(sample, bytes: bytes, format: format)
                } catch {
                    NSLog("TypeType WEBM SAMPLE status=error underlying=%@", String(reflecting: error))
                }
            }
            #endif
            if SabrVideoDecoderPreflight.validate(format: format, codec: "vp09", allowSoftware: allowSoftware,
                                                 sample: diagnosticSample, label: "webm-level-\(level)") {
                if chosen == nil { chosen = format }
                #if !DEBUG
                break
                #endif
                // Debug also tests the explicit level even if 0 worked.
            }
        }
        guard let chosen else {
            throw SabrFailure.unsupported("No usable native VideoToolbox VP9 decoder")
        }
        formatCache.setObject(Prepared(config: canonical, width: frame.width,
                                       height: frame.height, format: chosen), forKey: key)
        #if DEBUG
        NSLog("TypeType WEBM PLAYBACK prepared=1 samples=%ld startMs=%lld",
              media.samples.count, media.nativeStartMs)
        #endif
        return chosen
    }
}
