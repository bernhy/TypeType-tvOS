import Foundation

/// WebM VP9 video demuxer. No codec decoding, remuxing or network I/O.
/// Read byte ranges in the original SABR fragment; retain block/decode order.
/// Format references: https://www.matroska.org/technical/elements.html
/// and https://www.webmproject.org/code/specs/container/.
enum SabrWebMDemuxer {
    enum Failure: Error, Equatable {
        case malformed
        case unsupportedTrack
        case missingTrack
        case unsupportedTiming
        case noSamples
    }

    struct Track: Equatable {
        let number: UInt64
        let width: Int
        let height: Int
        let timestampScale: Int64 // nanoseconds per Segment tick
        let defaultDuration: Int64? // nanoseconds per frame
        let features: [UInt8: UInt8]
        let primaries: UInt8
        let transfer: UInt8
        let matrix: UInt8
    }

    struct Keyframe: Equatable {
        let bytes: Range<Int>
        let profile: UInt8
        let depth: UInt8
        let chroma: UInt8
        let fullRange: Bool
        let width: Int
        let height: Int
        let visible: Bool
    }

    struct Sample: Equatable {
        let bytes: Range<Int>
        let ptsNS: Int64
        let durationNS: UInt32
        let isSync: Bool
        let invisible: Bool
        let keyframe: Keyframe?
    }

    struct Fragment {
        let samples: [Sample]
        let nativeStartMs: Int64

        var firstKeyframe: Keyframe? {
            var first: Keyframe?
            for sample in samples {
                guard let frame = sample.keyframe else { continue }
                if frame.visible { return frame }
                if first == nil { first = frame }
            }
            return first
        }

        func lastSyncBefore(targetMs: Int64) -> Int? {
            guard targetMs > 0 else { return nil }
            return samples.indices.last {
                samples[$0].isSync &&
                    Double(samples[$0].ptsNS) / 1_000_000 <= Double(targetMs)
            }
        }
    }

    private static let segmentID: UInt64 = 0x18538067
    private static let clusterID: UInt64 = 0x1F43B675
    private static let segmentChildren: Set<UInt64> = [
        0x114D9B74, 0x1549A966, 0x1654AE6B, 0x1F43B675,
        0x1C53BB6B, 0x1941A469, 0x1043A770, 0x1254C367
    ]
    private static let maxSamples = 50_000
    private static let maxTimestampNS: Int64 = 7 * 24 * 60 * 60 * 1_000_000_000

    private struct Element {
        let id: UInt64
        let body: Range<Int>
        let unknownSize: Bool
    }

    private struct VInt {
        let value: UInt64
        let next: Int
        let width: Int
        var unknownSize: Bool { value == (UInt64(1) << (7 * width)) - 1 }
    }

    private struct Reader {
        let data: Data
        var bounds: Range<Int> { 0..<data.count }
        func byte(_ offset: Int) -> UInt8 { data[data.startIndex + offset] }

        func vint(_ offset: Int, end: Int, id: Bool = false) throws -> VInt {
            guard offset < end, byte(offset) != 0 else { throw Failure.malformed }
            let width = byte(offset).leadingZeroBitCount + 1
            guard width <= (id ? 4 : 8), width <= end - offset else { throw Failure.malformed }
            let marker = UInt8(0x80) >> (width - 1)
            var value = UInt64(id ? byte(offset) : (byte(offset) & (marker - 1)))
            for index in 1..<width { value = (value << 8) | UInt64(byte(offset + index)) }
            return VInt(value: value, next: offset + width, width: width)
        }

        /// Only Segment/Cluster can be unknown-sized. The initialization
        /// response can contain just the beginning of a finite Segment.
        func element(_ offset: Int, end: Int, partialSegment: Bool = false) throws -> Element {
            let id = try vint(offset, end: end, id: true)
            let size = try vint(id.next, end: end)
            let remaining = end - size.next
            if size.unknownSize {
                guard id.value == segmentID || id.value == clusterID else { throw Failure.malformed }
                return Element(id: id.value, body: size.next..<end, unknownSize: true)
            }
            if size.value > UInt64(remaining) {
                guard partialSegment && id.value == segmentID else { throw Failure.malformed }
                return Element(id: id.value, body: size.next..<end, unknownSize: false)
            }
            return Element(id: id.value, body: size.next..<(size.next + Int(size.value)), unknownSize: false)
        }

        func fields(_ range: Range<Int>) throws -> [Element] {
            var position = range.lowerBound
            var result: [Element] = []
            while position < range.upperBound {
                guard result.count < 4096 else { throw Failure.malformed }
                let item = try element(position, end: range.upperBound)
                guard !item.unknownSize else { throw Failure.malformed }
                result.append(item)
                position = item.body.upperBound
            }
            return result
        }

        func integer(_ element: Element?) -> UInt64? {
            guard let body = element?.body, (1...8).contains(body.count) else { return nil }
            return body.reduce(0) { ($0 << 8) | UInt64(byte($1)) }
        }

        func float(_ element: Element) -> Double? {
            guard let value = integer(element) else { return nil }
            switch element.body.count {
            case 4: return Double(Float(bitPattern: UInt32(value)))
            case 8: return Double(bitPattern: value)
            default: return nil
            }
        }

        func features(_ element: Element?) throws -> [UInt8: UInt8] {
            guard let body = element?.body else { return [:] }
            guard body.count <= 256 else { throw Failure.unsupportedTrack }
            var result: [UInt8: UInt8] = [:]
            var offset = body.lowerBound
            while offset < body.upperBound {
                guard body.upperBound - offset >= 2 else { throw Failure.malformed }
                let id = byte(offset)
                let length = Int(byte(offset + 1))
                offset += 2
                guard length <= body.upperBound - offset else { throw Failure.malformed }
                if length == 1 { result[id] = byte(offset) }
                offset += length
            }
            return result
        }
    }

    static func isEBML(_ data: Data) -> Bool {
        data.starts(with: [0x1A, 0x45, 0xDF, 0xA3])
    }

    static func track(in initialization: Data) throws -> Track {
        guard isEBML(initialization) else { throw Failure.malformed }
        let reader = Reader(data: initialization)
        let header = try reader.element(0, end: initialization.count)
        guard header.id == 0x1A45DFA3 else { throw Failure.malformed }
        var position = header.body.upperBound
        var segment: Element?
        while position < initialization.count {
            let element = try reader.element(position, end: initialization.count, partialSegment: true)
            if element.id == segmentID { segment = element; break }
            position = element.body.upperBound
        }
        guard let segment else { throw Failure.missingTrack }
        position = segment.body.lowerBound
        var info: Element?
        var tracks: Element?
        while position < segment.body.upperBound {
            let id = try reader.vint(position, end: segment.body.upperBound, id: true)
            if id.value == clusterID { break } // media is not part of init metadata
            let element = try reader.element(position, end: segment.body.upperBound)
            if element.id == 0x1549A966 { info = element }
            if element.id == 0x1654AE6B { tracks = element }
            if info != nil && tracks != nil { break }
            position = element.body.upperBound
        }
        var scale: Int64 = 1_000_000
        if let info {
            let fields = try reader.fields(info.body)
            if let item = fields.first(where: { $0.id == 0x2AD7B1 }) {
                guard let value = reader.integer(item), value > 0, value <= 1_000_000_000 else {
                    throw Failure.unsupportedTiming
                }
                scale = Int64(value)
            }
        }
        guard let tracks else { throw Failure.missingTrack }
        for entry in try reader.fields(tracks.body) where entry.id == 0xAE {
            let fields = try reader.fields(entry.body)
            guard reader.integer(fields.first(where: { $0.id == 0x83 })) == 1,
                  let codec = fields.first(where: { $0.id == 0x86 }),
                  codec.body.count == 5,
                  codec.body.map({ reader.byte($0) }) == Array("V_VP9".utf8),
                  let number = reader.integer(fields.first(where: { $0.id == 0xD7 })), number > 0,
                  let video = fields.first(where: { $0.id == 0xE0 }) else { continue }
            // WebM VP9 uses Segment ticks; encrypted/compressed Matroska
            // tracks and nonstandard per-track time scales are not supported.
            if fields.contains(where: { $0.id == 0x6D80 }) { throw Failure.unsupportedTrack }
            if let item = fields.first(where: { $0.id == 0x23314F }),
               reader.float(item) != 1.0 { throw Failure.unsupportedTiming }
            if let item = fields.first(where: { $0.id == 0x56AA }),
               reader.integer(item) != 0 { throw Failure.unsupportedTiming }
            let dimensions = try reader.fields(video.body)
            guard let width = reader.integer(dimensions.first(where: { $0.id == 0xB0 })),
                  let height = reader.integer(dimensions.first(where: { $0.id == 0xBA })),
                  (1...65_536).contains(width), (1...65_536).contains(height) else { throw Failure.malformed }
            let colors = try dimensions.first(where: { $0.id == 0x55B0 }).map {
                try reader.fields($0.body)
            } ?? []
            func color(_ id: UInt64) -> UInt8 {
                guard let value = reader.integer(colors.first(where: { $0.id == id })),
                      let byte = UInt8(exactly: value) else { return 2 }
                return byte
            }
            var duration: Int64?
            if let item = fields.first(where: { $0.id == 0x23E383 }) {
                guard let ns = reader.integer(item), ns <= UInt64(UInt32.max) else {
                    throw Failure.unsupportedTiming
                }
                if ns > 0 { duration = Int64(ns) }
            }
            return Track(number: number, width: Int(width), height: Int(height),
                         timestampScale: scale, defaultDuration: duration,
                         features: try reader.features(fields.first(where: { $0.id == 0x63A2 })),
                         primaries: color(0x55BB), transfer: color(0x55BA), matrix: color(0x55B1))
        }
        throw Failure.missingTrack
    }

    private struct Block {
        let frames: [Range<Int>]
        let relativeTick: Int64
        let sync: Bool
        let invisible: Bool
        let durationTicks: UInt64?
    }

    private struct TimedBlock {
        let block: Block
        let ptsNS: Int64
    }

    /// Matroska lacing is outside the VP9 elementary stream. VP9 superframes
    /// INSIDE one lace frame remain untouched, including their index bytes.
    private static func laceFrames(_ reader: Reader, start: Int, end: Int, flags: UInt8) throws -> [Range<Int>] {
        let mode = (flags & 0x06) >> 1
        guard start < end else { throw Failure.malformed }
        if mode == 0 { return [start..<end] }
        let count = Int(reader.byte(start)) + 1
        guard count >= 2 else { throw Failure.malformed }
        var cursor = start + 1
        var sizes: [Int] = []
        sizes.reserveCapacity(count)
        switch mode {
        case 1: // Xiph
            for _ in 0..<(count - 1) {
                var size = 0
                while true {
                    guard cursor < end else { throw Failure.malformed }
                    let value = Int(reader.byte(cursor))
                    cursor += 1
                    guard size <= end - start - value else { throw Failure.malformed }
                    size += value
                    if value != 255 { break }
                }
                sizes.append(size)
            }
        case 2: // fixed-size
            let available = end - cursor
            guard available > 0, available % count == 0 else { throw Failure.malformed }
            sizes = Array(repeating: available / count, count: count - 1)
        case 3: // EBML, first unsigned then signed differences
            let first = try reader.vint(cursor, end: end)
            guard first.value > 0, first.value <= UInt64(end - start) else { throw Failure.malformed }
            var previous = Int64(first.value)
            sizes.append(Int(previous))
            cursor = first.next
            for _ in 1..<(count - 1) {
                let delta = try reader.vint(cursor, end: end)
                cursor = delta.next
                let bias = (Int64(1) << (7 * delta.width - 1)) - 1
                let length = previous + Int64(delta.value) - bias
                guard length > 0, length <= Int64(end - start) else { throw Failure.malformed }
                sizes.append(Int(length))
                previous = length
            }
        default: throw Failure.malformed
        }
        var frames: [Range<Int>] = []
        frames.reserveCapacity(count)
        for size in sizes {
            guard size > 0, size < end - cursor else { throw Failure.malformed }
            frames.append(cursor..<(cursor + size))
            cursor += size
        }
        guard cursor < end else { throw Failure.malformed }
        frames.append(cursor..<end)
        return frames
    }

    private static func block(_ reader: Reader, body: Range<Int>, track: Track,
                              simple: Bool, groupSync: Bool = false,
                              duration: UInt64? = nil) throws -> Block? {
        let number = try reader.vint(body.lowerBound, end: body.upperBound)
        guard number.value == track.number else { return nil }
        guard body.upperBound - number.next > 3 else { throw Failure.malformed }
        let rawTime = (UInt16(reader.byte(number.next)) << 8) | UInt16(reader.byte(number.next + 1))
        let flags = reader.byte(number.next + 2)
        return Block(frames: try laceFrames(reader, start: number.next + 3, end: body.upperBound, flags: flags),
                     relativeTick: Int64(Int16(bitPattern: rawTime)),
                     sync: simple ? flags & 0x80 != 0 : groupSync,
                     invisible: flags & 0x08 != 0,
                     durationTicks: duration)
    }

    private static func cluster(_ reader: Reader, element: Element, track: Track,
                                output: inout [TimedBlock], frameCount: inout Int) throws -> Int {
        var cursor = element.body.lowerBound
        var timestamp: UInt64?
        var blocks: [Block] = []
        while cursor < element.body.upperBound {
            // An unknown-sized Cluster ends at the next Segment-level
            // element, not at a byte pattern inside a compressed frame.
            let id = try reader.vint(cursor, end: element.body.upperBound, id: true)
            if element.unknownSize && segmentChildren.contains(id.value) { break }
            let child = try reader.element(cursor, end: element.body.upperBound)
            guard !child.unknownSize else { throw Failure.malformed }
            var parsed: Block?
            switch child.id {
            case 0xE7:
                guard timestamp == nil, let value = reader.integer(child) else { throw Failure.malformed }
                timestamp = value
            case 0xA3:
                parsed = try block(reader, body: child.body, track: track, simple: true)
            case 0xA0:
                let fields = try reader.fields(child.body)
                if let payload = fields.first(where: { $0.id == 0xA1 }) {
                    let durationField = fields.first(where: { $0.id == 0x9B })
                    let duration = reader.integer(durationField)
                    if durationField != nil && duration == nil { throw Failure.malformed }
                    parsed = try block(reader, body: payload.body, track: track, simple: false,
                                       groupSync: !fields.contains(where: { $0.id == 0xFB }),
                                       duration: duration == 0 ? nil : duration)
                    if parsed != nil && fields.contains(where: { $0.id == 0xA4 }) {
                        throw Failure.unsupportedTrack // changing CodecState
                    }
                }
            default: break
            }
            if let parsed {
                guard parsed.frames.count <= maxSamples - frameCount else { throw Failure.malformed }
                frameCount += parsed.frames.count
                blocks.append(parsed)
            }
            cursor = child.body.upperBound
        }
        if !blocks.isEmpty {
            guard let timestamp, let base = Int64(exactly: timestamp) else { throw Failure.malformed }
            for block in blocks {
                let (ticks, addOverflow) = base.addingReportingOverflow(block.relativeTick)
                let (ns, multiplyOverflow) = ticks.multipliedReportingOverflow(by: track.timestampScale)
                guard !addOverflow, !multiplyOverflow, ns >= 0, ns <= maxTimestampNS else {
                    throw Failure.unsupportedTiming
                }
                output.append(TimedBlock(block: block, ptsNS: ns))
            }
        }
        return cursor
    }

    private static func clusters(_ reader: Reader, in range: Range<Int>, track: Track,
                                 allowSegment: Bool, output: inout [TimedBlock], frameCount: inout Int) throws {
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            let item = try reader.element(cursor, end: range.upperBound)
            if item.id == clusterID {
                cursor = try cluster(reader, element: item, track: track,
                                     output: &output, frameCount: &frameCount)
            } else if allowSegment && item.id == segmentID {
                try clusters(reader, in: item.body, track: track, allowSegment: false,
                             output: &output, frameCount: &frameCount)
                cursor = item.body.upperBound
            } else {
                guard !item.unknownSize else { throw Failure.malformed }
                cursor = item.body.upperBound
            }
        }
    }

    static func fragment(_ data: Data, track: Track) throws -> Fragment {
        let reader = Reader(data: data)
        var blocks: [TimedBlock] = []
        var count = 0
        try clusters(reader, in: reader.bounds, track: track, allowSegment: true,
                     output: &blocks, frameCount: &count)
        guard let first = blocks.lazy.map(\.ptsNS).min(), count > 0 else { throw Failure.noSamples }

        // Durations are explicit BlockDuration / DefaultDuration first.
        // For VFR/last frames without either, infer from visible PTS while
        // preserving block/decode order. Do not fill large discontinuities.
        var next: [Int64: Int64] = [:]
        var typical: Int64?
        if track.defaultDuration == nil && blocks.contains(where: { $0.block.durationTicks == nil }) {
            let visible = blocks.filter { !$0.block.invisible }
            let timed = visible.isEmpty ? blocks : visible
            let times = Set(timed.map(\.ptsNS)).sorted()
            for (a, b) in zip(times, times.dropFirst()) { next[a] = b }
            let estimates = timed.compactMap { value -> Int64? in
                guard let end = next[value.ptsNS] else { return nil }
                let duration = (end - value.ptsNS) / Int64(value.block.frames.count)
                return (1...1_000_000_000).contains(duration) ? duration : nil
            }.sorted()
            typical = estimates.isEmpty ? nil : estimates[estimates.count / 2]
        }

        var samples: [Sample] = []
        samples.reserveCapacity(count)
        for timed in blocks {
            let block = timed.block
            let frames = Int64(block.frames.count)
            let total: Int64?
            if let ticks = block.durationTicks, let value = Int64(exactly: ticks) {
                let (ns, overflow) = value.multipliedReportingOverflow(by: track.timestampScale)
                guard !overflow, ns >= frames else { throw Failure.unsupportedTiming }
                total = ns
            } else if block.durationTicks != nil {
                throw Failure.unsupportedTiming
            } else if let duration = track.defaultDuration {
                total = duration * frames
            } else if let end = next[timed.ptsNS],
                      (1...1_000_000_000).contains((end - timed.ptsNS) / frames) {
                total = end - timed.ptsNS
            } else if let typical {
                total = typical * frames
            } else {
                // A lone video access unit without duration can still be
                // decoded; but frame boundaries for undated laces cannot.
                guard frames == 1 else { throw Failure.unsupportedTiming }
                total = 33_333_333
            }
            guard let total, total >= frames, total / frames <= Int64(UInt32.max),
                  total <= Int64(UInt32.max) * frames else { throw Failure.unsupportedTiming }
            // Divide with remainder, avoiding drift across laced frames.
            let unit = total / frames
            let remainder = total % frames
            var pts = timed.ptsNS
            for (index, bytes) in block.frames.enumerated() {
                let duration = unit + (Int64(index) < remainder ? 1 : 0)
                guard let ns = UInt32(exactly: duration), ns > 0, pts <= maxTimestampNS else {
                    throw Failure.unsupportedTiming
                }
                let key = block.sync ? keyframe(reader, bytes: bytes, track: track) : nil
                samples.append(Sample(bytes: bytes, ptsNS: pts, durationNS: ns,
                                      isSync: key != nil, invisible: block.invisible,
                                      keyframe: key))
                pts += duration
            }
        }
        return Fragment(samples: samples, nativeStartMs: first / 1_000_000)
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

    private static func keyframe(_ reader: Reader, bytes: Range<Int>, track: Track) -> Keyframe? {
        var bits = Bits(reader: reader, range: bytes)
        guard bits.read(2) == 2, let low = bits.read(1), let high = bits.read(1) else { return nil }
        let profile = low + 2 * high
        if profile == 3, bits.read(1) != 0 { return nil }
        guard bits.read(1) == 0, bits.read(1) == 0, let show = bits.read(1),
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
                chroma = track.features[4] == 1 ? 1 : 0
            }
        } else {
            guard profile == 1 || profile == 3, bits.read(1) == 0 else { return nil }
        }
        guard let width = bits.read(16), let height = bits.read(16) else { return nil }
        return Keyframe(bytes: bytes, profile: UInt8(profile), depth: UInt8(depth),
                        chroma: UInt8(chroma), fullRange: fullRange, width: width + 1,
                        height: height + 1, visible: show == 1)
    }

    /// vpcC FullBox version 1 (the payload expected by CoreMedia).
    /// Level 0 is ISO unspecified. Explicit level is a decoder diagnostic
    /// candidate, not an assertion about the stream's measured conformance.
    static func configuration(track: Track, frame: Keyframe, level: UInt8? = nil) -> Data {
        let packed = (frame.depth << 4) | (frame.chroma << 1) | (frame.fullRange ? 1 : 0)
        return Data([1, 0, 0, 0, frame.profile, level ?? track.features[2] ?? 0, packed,
                     track.primaries, track.transfer, track.matrix, 0, 0])
    }

    static func diagnosticLevel(frame: Keyframe) -> UInt8 {
        let long = max(frame.width, frame.height)
        let short = min(frame.width, frame.height)
        if long <= 1280 && short <= 720 { return 40 }
        if long <= 1920 && short <= 1080 { return 41 }
        if long <= 2560 && short <= 1440 { return 50 }
        if long <= 4096 && short <= 2160 { return 51 }
        return 62
    }
}
