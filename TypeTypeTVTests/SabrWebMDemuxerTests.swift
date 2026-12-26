import CoreMedia
import Foundation
import XCTest
@testable import TypeTypeTV

final class SabrWebMDemuxerTests: XCTestCase {
    private func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
        precondition(body.count < 16_383)
        let size: [UInt8] = body.count < 127
            ? [UInt8(body.count) | 0x80]
            : [0x40 | UInt8(body.count >> 8), UInt8(truncatingIfNeeded: body.count)]
        return id + size + body
    }

    private func integer(_ value: UInt64) -> [UInt8] {
        var bytes = (0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        while bytes.count > 1 && bytes.first == 0 { bytes.removeFirst() }
        return bytes
    }

    private func initialization(profile: UInt8 = 0, depth: UInt8 = 8, level: UInt8? = 51,
                                scale: UInt64 = 1_000_000, defaultDuration: UInt64? = nil,
                                finiteSegment: Bool = false, privateData: Bool = true) -> Data {
        let header = element([0x1A, 0x45, 0xDF, 0xA3],
                             element([0x42, 0x82], Array("webm".utf8)))
        let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], integer(scale)))
        let video = element([0xE0], element([0xB0], [0x07, 0x80]) +
                            element([0xBA], [0x04, 0x38]))
        var codecPrivate: [UInt8] = [1, 1, profile, 3, 1, depth, 4, 1, 1]
        if let level { codecPrivate += [2, 1, level] }
        let features = element([0x63, 0xA2], codecPrivate)
        var fields = element([0xD7], [1]) + element([0x83], [1])
        fields += element([0x86], Array("V_VP9".utf8))
        if privateData { fields += features }
        fields += video
        if let defaultDuration { fields += element([0x23, 0xE3, 0x83], integer(defaultDuration)) }
        let track = element([0xAE], fields)
        // The finite Segment may extend well past the end of the init, as
        // in a real WebM DASH response. The unknown-size form is valid too.
        let size: [UInt8] = finiteSegment ? [0x40, 0x7F] : [0xFF]
        return Data(header + [0x18, 0x53, 0x80, 0x67] + size + info +
                    element([0x16, 0x54, 0xAE, 0x6B], track))
    }

    // Only the VP9 uncompressed keyframe header is needed for pure parser
    // tests. These fixtures are not valid compressed pictures.
    private func keyframe(profile: Int = 0, tenBit: Bool = false,
                          width: Int = 1920, height: Int = 1080) -> [UInt8] {
        var bits: [Int] = []
        func append(_ value: Int, _ count: Int) {
            for shift in (0..<count).reversed() { bits.append((value >> shift) & 1) }
        }
        append(2, 2); append(profile & 1, 1); append(profile >> 1, 1)
        if profile == 3 { append(0, 1) }
        append(0, 1); append(0, 1); append(1, 1); append(0, 1)
        append(0x498342, 24)
        if profile >= 2 { append(tenBit ? 0 : 1, 1) }
        append(1, 3); append(0, 1)
        if profile == 1 || profile == 3 { append(1, 1); append(0, 1); append(0, 1) }
        append(width - 1, 16); append(height - 1, 16)
        while bits.count % 8 != 0 { bits.append(0) }
        return stride(from: 0, to: bits.count, by: 8).map { offset in
            UInt8(bits[offset..<(offset + 8)].reduce(0) { ($0 << 1) | $1 })
        }
    }

    private func block(_ payload: [UInt8], track: UInt8 = 1, relative: Int16 = 0,
                       flags: UInt8 = 0x80, group: Bool = false,
                       duration: UInt64? = nil, referenced: Bool = false) -> [UInt8] {
        let time = UInt16(bitPattern: relative)
        let header: [UInt8] = [0x80 | track, UInt8(time >> 8), UInt8(truncatingIfNeeded: time), flags]
        let bytes = element([group ? 0xA1 : 0xA3], header + payload)
        guard group else { return bytes }
        var fields = bytes
        if let duration { fields += element([0x9B], integer(duration)) }
        if referenced { fields += element([0xFB], [0xFF]) }
        return element([0xA0], fields)
    }

    private func cluster(_ blocks: [UInt8], timestamp: UInt64 = 0, unknown: Bool = true) -> [UInt8] {
        let payload = element([0xE7], integer(timestamp)) + blocks
        let id: [UInt8] = [0x1F, 0x43, 0xB6, 0x75]
        return unknown ? id + [0xFF] + payload : element(id, payload)
    }

    private func payload(_ sample: SabrWebMDemuxer.Sample, from bytes: Data) -> Data {
        Data(bytes[sample.bytes])
    }

    func testSoftwareReaderRejectsChangedKeyframeFormatInsideFragment() throws {
        let initData = initialization(defaultDuration: 40_000_000)
        let media = Data(cluster(block(keyframe()) +
                                 block(keyframe(width: 1280, height: 720), relative: 40)))
        XCTAssertThrowsError(try SabrWebMReader.decode(initialization: initData, fragment: media,
                                                       presentationStartMs: nil, softwareVP9: true)) { error in
            guard case SabrFailure.unsupported(let reason) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(reason.contains("keyframe format change"))
        }
    }

    func testRealBlockLayoutTimingAndSeek() throws {
        let initData = initialization(scale: 500_000, defaultDuration: 20_000_000, finiteSegment: true)
        XCTAssertTrue(SabrWebMDemuxer.isEBML(initData))
        let track = try SabrWebMDemuxer.track(in: initData)
        XCTAssertEqual(track.number, 1)
        XCTAssertEqual(track.width, 1920)
        XCTAssertEqual(track.height, 1080)
        XCTAssertEqual(track.timestampScale, 500_000)
        XCTAssertEqual(track.defaultDuration, 20_000_000)
        XCTAssertEqual(track.features[2], 51)
        let key = keyframe()
        var blocks = block(key, relative: -10)
        blocks += block([0x86, 0x01], relative: 30, flags: 0)
        blocks += block([0x99], track: 2, relative: 50, flags: 0)
        blocks += block(key, relative: 70)
        let media = Data(cluster(blocks, timestamp: 100))
        let result = try SabrWebMDemuxer.fragment(media, track: track)
        XCTAssertEqual(result.nativeStartMs, 45)
        XCTAssertEqual(result.samples.map(\.ptsNS), [45_000_000, 65_000_000, 85_000_000])
        XCTAssertEqual(result.samples.map(\.durationNS), [20_000_000, 20_000_000, 20_000_000])
        XCTAssertEqual(result.samples.map(\.isSync), [true, false, true])
        XCTAssertEqual(result.lastSyncBefore(targetMs: 80), 0)
        XCTAssertEqual(result.lastSyncBefore(targetMs: 85), 2)
        XCTAssertNil(result.lastSyncBefore(targetMs: 20))
        XCTAssertEqual(payload(result.samples[0], from: media), Data(key))
        let frame = try XCTUnwrap(result.firstKeyframe)
        XCTAssertEqual(frame.profile, 0)
        XCTAssertEqual(frame.depth, 8)
        XCTAssertEqual(frame.width, 1920)
        XCTAssertEqual(frame.height, 1080)
        XCTAssertEqual(SabrWebMDemuxer.configuration(track: track, frame: frame),
                       Data([1, 0, 0, 0, 0, 51, 0x82, 2, 2, 2, 0, 0]))
    }

    func testProfileTwoBlockGroupAndExplicitLevel() throws {
        let track = try SabrWebMDemuxer.track(in: initialization(profile: 2, depth: 10, level: nil))
        let key = keyframe(profile: 2, tenBit: true)
        let first = block(key, flags: 0, group: true, duration: 40)
        let second = block([0x86, 0x01], relative: 40, flags: 0x08, group: true, duration: 40, referenced: true)
        let bytes = Data(cluster(first + second, timestamp: 200, unknown: false))
        let media = try SabrWebMDemuxer.fragment(bytes, track: track)
        let frame = try XCTUnwrap(media.firstKeyframe)
        XCTAssertEqual(media.samples.map(\.isSync), [true, false])
        XCTAssertEqual(media.samples.map(\.invisible), [false, true])
        XCTAssertEqual(media.samples.map(\.durationNS), [40_000_000, 40_000_000])
        XCTAssertEqual(frame.profile, 2)
        XCTAssertEqual(frame.depth, 10)
        XCTAssertEqual(frame.chroma, 1)
        let explicit = SabrWebMDemuxer.diagnosticLevel(frame: frame)
        XCTAssertEqual(explicit, 41)
        let config = SabrWebMDemuxer.configuration(track: track, frame: frame, level: explicit)
        XCTAssertEqual(config[5], 41)
        XCTAssertEqual(config[6], 0xA2)
        XCTAssertEqual(SabrWebMDemuxer.configuration(track: track, frame: frame)[5], 0)
    }

    func testAllThreeLacingModesKeepBytesAndTimestamps() throws {
        let track = try SabrWebMDemuxer.track(in: initialization(defaultDuration: 20_000_000))
        let a: [UInt8] = [0x86, 1]
        let b: [UInt8] = [0x86, 2, 3]
        let c: [UInt8] = [0x86, 4, 5, 6]
        // Three lace frames: Xiph sizes 2,3; EBML first 2 then +1;
        // fixed size with equal sized frame data.
        let variable = a + b + c
        let fixtures: [(UInt8, [UInt8], [[UInt8]])] = [
            (0x02, [2, 2, 3] + variable, [a, b, c]),
            (0x06, [2, 0x82, 0xC0] + variable, [a, b, c]),
            (0x04, [2] + a + a + a, [a, a, a])
        ]
        for (flags, data, expected) in fixtures {
            let bytes = Data(cluster(block(data, flags: flags), timestamp: 100))
            let media = try SabrWebMDemuxer.fragment(bytes, track: track)
            XCTAssertEqual(media.samples.map { payload($0, from: bytes) }, expected.map { Data($0) })
            XCTAssertEqual(media.samples.map(\.ptsNS), [100_000_000, 120_000_000, 140_000_000])
            XCTAssertEqual(media.samples.map(\.durationNS), [20_000_000, 20_000_000, 20_000_000])
        }
    }

    func testMissingCodecPrivateUsesRealKeyframeAndLevelCandidates() throws {
        let track = try SabrWebMDemuxer.track(in: initialization(privateData: false))
        XCTAssertTrue(track.features.isEmpty)
        let bytes = Data(cluster(block(keyframe()), timestamp: 100))
        let media = try SabrWebMDemuxer.fragment(bytes, track: track)
        let frame = try XCTUnwrap(media.firstKeyframe)
        XCTAssertEqual(frame.profile, 0)
        XCTAssertEqual(frame.depth, 8)
        XCTAssertEqual(frame.chroma, 0)
        XCTAssertEqual(SabrWebMDemuxer.configuration(track: track, frame: frame),
                       Data([1, 0, 0, 0, 0, 0, 0x80, 2, 2, 2, 0, 0]))
        XCTAssertEqual(SabrWebMDemuxer.configuration(track: track, frame: frame,
            level: SabrWebMDemuxer.diagnosticLevel(frame: frame))[5], 41)
    }

    func testLaceWithLongXiphAndNegativeEBMLDelta() throws {
        let track = try SabrWebMDemuxer.track(in: initialization(defaultDuration: 20_000_000))
        let long = [UInt8](repeating: 0x11, count: 256)
        let short: [UInt8] = [0x22, 0x33]
        let xiph = Data(cluster(block([1, 255, 1] + long + short, flags: 0x02)))
        XCTAssertEqual(try SabrWebMDemuxer.fragment(xiph, track: track).samples.map { payload($0, from: xiph) },
                       [Data(long), Data(short)])
        let a: [UInt8] = [1, 2, 3, 4]
        let b: [UInt8] = [5, 6]
        let c: [UInt8] = [7, 8, 9]
        let ebml = Data(cluster(block([2, 0x84, 0xBD] + a + b + c, flags: 0x06)))
        XCTAssertEqual(try SabrWebMDemuxer.fragment(ebml, track: track).samples.map { payload($0, from: ebml) },
                       [Data(a), Data(b), Data(c)])
    }

    func testMultipleUnknownClustersDoNotMisinterpretVP9BytesAsEBML() throws {
        let track = try SabrWebMDemuxer.track(in: initialization())
        let fakeCluster: [UInt8] = [0x86, 0x1F, 0x43, 0xB6, 0x75]
        let bytes = Data(cluster(block(fakeCluster, flags: 0), timestamp: 100) +
                         cluster(block([0x86, 0x55], flags: 0), timestamp: 140))
        let result = try SabrWebMDemuxer.fragment(bytes, track: track)
        XCTAssertEqual(result.samples.map(\.ptsNS), [100_000_000, 140_000_000])
        XCTAssertEqual(result.samples.map(\.durationNS), [40_000_000, 40_000_000])
        XCTAssertEqual(payload(result.samples[0], from: bytes), Data(fakeCluster))
    }

    func testMalformedTruncatedAndInvalidLaceDataAreRejected() throws {
        let initData = initialization()
        let track = try SabrWebMDemuxer.track(in: initData)
        XCTAssertFalse(SabrWebMDemuxer.isEBML(Data([0, 0, 0, 8])))
        XCTAssertThrowsError(try SabrWebMDemuxer.track(in: Data(initData.dropLast())))
        let valid = Data(cluster(block(keyframe())))
        XCTAssertThrowsError(try SabrWebMDemuxer.fragment(Data(valid.dropLast()), track: track))
        let badLace = Data(cluster(block([2, 125, 3, 1], flags: 0x02)))
        XCTAssertThrowsError(try SabrWebMDemuxer.fragment(badLace, track: track))
        let audioOnly = Data(cluster(block([1], track: 2, flags: 0)))
        XCTAssertThrowsError(try SabrWebMDemuxer.fragment(audioOnly, track: track))
    }

    func testNativeSampleBuilderKeepsVPTimingAndPayload() throws {
        let track = try SabrWebMDemuxer.track(in: initialization(defaultDuration: 40_000_000))
        let bytes = Data(cluster(block(keyframe()), timestamp: 5_000))
        let media = try SabrWebMDemuxer.fragment(bytes, track: track)
        let sample = try XCTUnwrap(media.samples.first)
        let key = try XCTUnwrap(media.firstKeyframe)
        let config = SabrWebMDemuxer.configuration(track: track, frame: key)
        var format: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_VP9, width: 1920, height: 1080,
            extensions: [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["vpcC": config]] as CFDictionary,
            formatDescriptionOut: &format)
        XCTAssertEqual(status, noErr)
        let buffer = try MP4SampleBuffers.make(samples: [
            MP4Sample(offset: sample.bytes.lowerBound, size: sample.bytes.count,
                      decodeTime: sample.ptsNS, duration: sample.durationNS,
                      compositionOffset: 0, isSync: true)
        ], data: bytes, timescale: 1_000_000_000, format: XCTUnwrap(format),
           decodeTimeKnown: false, forceDoNotDisplay: true)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(buffer), CMTime(value: 5, timescale: 1))
        XCTAssertFalse(CMSampleBufferGetDecodeTimeStamp(buffer).isValid)
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(buffer), keyframe().count)
        let data = try XCTUnwrap(CMSampleBufferGetDataBuffer(buffer))
        var copied = [UInt8](repeating: 0, count: sample.bytes.count)
        XCTAssertEqual(CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: copied.count, destination: &copied), noErr)
        XCTAssertEqual(copied, keyframe())
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]])
        XCTAssertEqual(attachments.first?[kCMSampleAttachmentKey_DoNotDisplay] as? Bool, true)
    }
}
