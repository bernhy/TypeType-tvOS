#if DEBUG
import Foundation
import CoreMedia

/// Diagnostic only: read WebM initialization metadata and a single unlaced
/// VP9 keyframe. Not a complete Matroska demuxer or playback implementation.
/// EBML/WebM and vpcC layout: https://www.webmproject.org/code/specs/container/
/// and https://www.webmproject.org/vp9/mp4/
enum SabrWebMHeaderProbe {
    struct Track {
        let number: UInt64
        let width: Int
        let height: Int
        let features: [UInt8: UInt8]
        let primaries: UInt8
        let transfer: UInt8
        let matrix: UInt8
    }

    struct Keyframe {
        let bytes: Range<Int>
        let profile: UInt8
        let depth: UInt8
        let chroma: UInt8
        let fullRange: Bool
        let width: Int
        let height: Int
    }

    private struct Element {
        let id: UInt64
        let body: Range<Int>
    }

    private struct Reader {
        let data: Data
        var bounds: Range<Int> { 0..<data.count }
        func byte(_ offset: Int) -> UInt8 { data[data.startIndex + offset] }

        // EBML IDs retain the marker; sizes and block track numbers do not.
        func vint(_ offset: Int, end: Int, id: Bool = false) -> (UInt64, Int, Bool)? {
            guard offset < end, byte(offset) != 0 else { return nil }
            let width = byte(offset).leadingZeroBitCount + 1
            guard width <= (id ? 4 : 8), width <= end - offset else { return nil }
            let marker = UInt8(0x80) >> (width - 1)
            var value = UInt64(id ? byte(offset) : (byte(offset) & (marker - 1)))
            for index in 1..<width { value = (value << 8) | UInt64(byte(offset + index)) }
            let unknown = !id && value == (UInt64(1) << (7 * width)) - 1
            return (value, offset + width, unknown)
        }

        // The init can end inside Segment; media may end inside Cluster.
        // Only these master elements may have unknown/partial sizes here.
        func elements(_ range: Range<Int>) -> [Element] {
            var result: [Element] = []
            var position = range.lowerBound
            while position < range.upperBound, result.count < 256 {
                guard let (id, next, _) = vint(position, end: range.upperBound, id: true),
                      let (size, start, unknown) = vint(next, end: range.upperBound) else { break }
                let remaining = range.upperBound - start
                let streaming = id == 0x18538067 || id == 0x1F43B675
                if unknown || size > UInt64(remaining) {
                    guard streaming else { break }
                }
                let end = unknown || size > UInt64(remaining) ? range.upperBound : start + Int(size)
                result.append(Element(id: id, body: start..<end))
                position = end
            }
            return result
        }

        func integer(_ element: Element?) -> UInt64? {
            guard let body = element?.body, (1...8).contains(body.count) else { return nil }
            return body.reduce(0) { ($0 << 8) | UInt64(byte($1)) }
        }

        func features(_ element: Element?) -> [UInt8: UInt8] {
            guard let body = element?.body, body.count <= 256 else { return [:] }
            var result: [UInt8: UInt8] = [:]
            var offset = body.lowerBound
            while body.upperBound - offset >= 2 {
                let id = byte(offset)
                let length = Int(byte(offset + 1))
                offset += 2
                guard length <= body.upperBound - offset else { return [:] }
                if length == 1 { result[id] = byte(offset) }
                offset += length
            }
            return offset == body.upperBound ? result : [:]
        }
    }

    static func isEBML(_ data: Data) -> Bool {
        data.starts(with: [0x1A, 0x45, 0xDF, 0xA3])
    }

    static func track(in initialization: Data) -> Track? {
        guard isEBML(initialization) else { return nil }
        let reader = Reader(data: initialization)
        guard let segment = reader.elements(reader.bounds).first(where: { $0.id == 0x18538067 }),
              let tracks = reader.elements(segment.body).first(where: { $0.id == 0x1654AE6B }) else { return nil }
        for entry in reader.elements(tracks.body) where entry.id == 0xAE {
            let fields = reader.elements(entry.body)
            guard reader.integer(fields.first(where: { $0.id == 0x83 })) == 1,
                  let codec = fields.first(where: { $0.id == 0x86 }),
                  codec.body.count == 5,
                  codec.body.map({ reader.byte($0) }) == Array("V_VP9".utf8),
                  let number = reader.integer(fields.first(where: { $0.id == 0xD7 })), number > 0,
                  let video = fields.first(where: { $0.id == 0xE0 }) else { continue }
            let dimensions = reader.elements(video.body)
            guard let width = reader.integer(dimensions.first(where: { $0.id == 0xB0 })),
                  let height = reader.integer(dimensions.first(where: { $0.id == 0xBA })),
                  (1...65_536).contains(width), (1...65_536).contains(height) else { continue }
            let colors = dimensions.first(where: { $0.id == 0x55B0 }).map { reader.elements($0.body) } ?? []
            func color(_ id: UInt64) -> UInt8 {
                guard let value = reader.integer(colors.first(where: { $0.id == id })),
                      let byte = UInt8(exactly: value) else { return 2 } // ISO unspecified
                return byte
            }
            return Track(number: number, width: Int(width), height: Int(height),
                         features: reader.features(fields.first(where: { $0.id == 0x63A2 })),
                         primaries: color(0x55BB), transfer: color(0x55BA), matrix: color(0x55B1))
        }
        return nil
    }

    private struct Bits {
        let reader: Reader
        let range: Range<Int>
        var position = 0

        mutating func read(_ count: Int) -> Int? {
            guard count <= range.count * 8 - position else { return nil }
            var value = 0
            for _ in 0..<count {
                let byte = reader.byte(range.lowerBound + position / 8)
                value = (value << 1) | Int((byte >> (7 - position % 8)) & 1)
                position += 1
            }
            return value
        }
    }

    private static func keyframe(_ reader: Reader, block: Range<Int>, track: Track) -> Keyframe? {
        guard let (number, afterTrack, unknown) = reader.vint(block.lowerBound, end: block.upperBound),
              !unknown, number == track.number, block.upperBound - afterTrack > 3,
              reader.byte(afterTrack + 2) & 0x06 == 0 else { return nil } // no lacing
        let bytes = (afterTrack + 3)..<block.upperBound
        var bits = Bits(reader: reader, range: bytes)
        guard bits.read(2) == 2, let low = bits.read(1), let high = bits.read(1) else { return nil }
        let profile = low + 2 * high
        if profile == 3, bits.read(1) != 0 { return nil }
        // show_existing_frame=0, frame_type=KEY_FRAME, show_frame=1
        guard bits.read(1) == 0, bits.read(1) == 0, bits.read(1) == 1,
              bits.read(1) != nil, bits.read(24) == 0x498342 else { return nil }
        var depth = 8
        if profile >= 2 {
            guard let highDepth = bits.read(1) else { return nil }
            depth = highDepth == 0 ? 10 : 12
        }
        guard let space = bits.read(3) else { return nil }
        var fullRange = true
        var chroma = 3
        if space != 7 {
            guard let range = bits.read(1) else { return nil }
            fullRange = range == 1
            if profile == 1 || profile == 3 {
                guard let x = bits.read(1), let y = bits.read(1),
                      bits.read(1) == 0, y == 0 else { return nil }
                chroma = x == 1 ? 2 : 3
            } else {
                // VP9 4:2:0 bitstream does not signal chroma siting.
                chroma = track.features[4] == 1 ? 1 : 0
            }
        } else {
            guard profile == 1 || profile == 3, bits.read(1) == 0 else { return nil }
        }
        guard let width = bits.read(16), let height = bits.read(16) else { return nil }
        return Keyframe(bytes: bytes, profile: UInt8(profile), depth: UInt8(depth),
                        chroma: UInt8(chroma), fullRange: fullRange, width: width + 1, height: height + 1)
    }

    static func firstKeyframe(in fragment: Data, track: Track) -> Keyframe? {
        let reader = Reader(data: fragment)
        // Look only at the start of the first window (at most 256 elements
        // per level, no copies or per-frame playback processing).
        func blocks(_ elements: [Element]) -> Keyframe? {
            for element in elements {
                if element.id == 0xA3 || element.id == 0xA1 {
                    if let frame = keyframe(reader, block: element.body, track: track) { return frame }
                } else if element.id == 0xA0 {
                    for block in reader.elements(element.body) where block.id == 0xA1 {
                        if let frame = keyframe(reader, block: block.body, track: track) { return frame }
                    }
                }
            }
            return nil
        }
        let roots = reader.elements(reader.bounds)
        for cluster in roots where cluster.id == 0x1F43B675 {
            if let frame = blocks(reader.elements(cluster.body)) { return frame }
        }
        return blocks(roots)
    }

    static func configuration(track: Track, frame: Keyframe) -> Data {
        // ISO VP Codec Configuration Box, version 1. Level 0 = unspecified.
        // Profile/depth come from the actual bitstream, not a guessed itag.
        let packed = (frame.depth << 4) | (frame.chroma << 1) | (frame.fullRange ? 1 : 0)
        return Data([1, 0, 0, 0, frame.profile, track.features[2] ?? 0, packed,
                     track.primaries, track.transfer, track.matrix, 0, 0])
    }

    static func inspect(initialization: Data, fragment: Data) {
        NSLog("TypeType WEBM HEADER detected=1 initBytes=%ld fragmentBytes=%ld fragmentPrefix=%@",
              initialization.count, fragment.count, fragment.prefix(12).map { String(format: "%02x", $0) }.joined())
        guard let track = track(in: initialization) else {
            NSLog("TypeType WEBM TRACK status=no-vp9-track")
            return
        }
        NSLog("TypeType WEBM TRACK codec=V_VP9 track=%llu width=%d height=%d codecPrivate=%@",
              track.number, track.width, track.height,
              track.features.sorted(by: { $0.key < $1.key }).map { "\($0.key):\($0.value)" }.joined(separator: ","))
        guard let frame = firstKeyframe(in: fragment, track: track) else {
            NSLog("TypeType WEBM KEYFRAME status=not-found (no decoder conclusion)")
            return
        }
        let config = configuration(track: track, frame: frame)
        NSLog("TypeType WEBM KEYFRAME profile=%d depth=%d chroma=%d fullRange=%d width=%d height=%d bytes=%ld vpcC=%@",
              Int(frame.profile), Int(frame.depth), Int(frame.chroma), frame.fullRange ? 1 : 0,
              frame.width, frame.height, frame.bytes.count,
              config.map { String(format: "%02x", $0) }.joined())
        let extensions = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["vpcC": config]] as CFDictionary
        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_VP9, width: Int32(frame.width), height: Int32(frame.height),
            extensions: extensions, formatDescriptionOut: &format)
        NSLog("TypeType WEBM FORMAT status=%d created=%d", status, format == nil ? 0 : 1)
        guard status == noErr, let format else { return }
        guard frame.bytes.count <= 16 * 1024 * 1024 else {
            NSLog("TypeType WEBM SAMPLE status=too-large")
            SabrCodecDiagnostics.probe(format: format, codec: "vp09")
            return
        }
        // Reuse the existing compressed-sample builder; it only needs a byte
        // range and timing, not an actual MP4 container.
        let sample = MP4Sample(offset: frame.bytes.lowerBound, size: frame.bytes.count,
                               decodeTime: 0, duration: 1, compositionOffset: 0, isSync: true)
        do {
            let buffer = try MP4SampleBuffers.make(samples: [sample], data: fragment, timescale: 30, format: format)
            SabrCodecDiagnostics.probe(format: format, codec: "vp09", sample: buffer)
        } catch {
            NSLog("TypeType WEBM SAMPLE status=error underlying=%@", String(reflecting: error))
            SabrCodecDiagnostics.probe(format: format, codec: "vp09")
        }
    }
}
#endif
