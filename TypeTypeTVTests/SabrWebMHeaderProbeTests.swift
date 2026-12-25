#if DEBUG
import Foundation
import XCTest
@testable import TypeTypeTV

final class SabrWebMHeaderProbeTests: XCTestCase {
    private func element(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] {
        precondition(body.count < 127)
        return id + [UInt8(body.count) | 0x80] + body
    }

    private func initialization(profile: UInt8 = 0, depth: UInt8 = 8) -> Data {
        let header = element([0x1A, 0x45, 0xDF, 0xA3],
                             element([0x42, 0x82], Array("webm".utf8)))
        let video = element([0xE0], element([0xB0], [0x07, 0x80]) +
                            element([0xBA], [0x04, 0x38]))
        let features = element([0x63, 0xA2], [1, 1, profile, 2, 1, 51, 3, 1, depth, 4, 1, 1])
        let track = element([0xAE], element([0xD7], [1]) + element([0x83], [1]) +
                            element([0x86], Array("V_VP9".utf8)) + features + video)
        return Data(header + [0x18, 0x53, 0x80, 0x67, 0xFF] +
                    element([0x16, 0x54, 0xAE, 0x6B], track))
    }

    // Only the VP9 uncompressed keyframe header is needed for parser tests.
    // These are not compressed pictures and are never submitted to a decoder.
    private func frame(profile: Int = 0, tenBit: Bool = false) -> [UInt8] {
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
        append(1919, 16); append(1079, 16)
        while bits.count % 8 != 0 { bits.append(0) }
        return stride(from: 0, to: bits.count, by: 8).map { offset in
            UInt8(bits[offset..<(offset + 8)].reduce(0) { ($0 << 1) | $1 })
        }
    }

    private func fragment(_ frame: [UInt8], track: UInt8 = 1, flags: UInt8 = 0x80,
                          grouped: Bool = false) -> Data {
        let block = element([grouped ? 0xA1 : 0xA3], [0x80 | track, 0, 0, flags] + frame)
        let cluster = element([0xE7], [0]) + (grouped ? element([0xA0], block) : block)
        return Data([0x1F, 0x43, 0xB6, 0x75, 0xFF] + cluster)
    }

    func testUnknownSizeSegmentAndSimpleBlock() throws {
        let initData = initialization()
        XCTAssertTrue(SabrWebMHeaderProbe.isEBML(initData))
        let track = try XCTUnwrap(SabrWebMHeaderProbe.track(in: initData))
        XCTAssertEqual(track.number, 1)
        XCTAssertEqual(track.width, 1920)
        XCTAssertEqual(track.height, 1080)
        XCTAssertEqual(track.features[2], 51)
        let bytes = frame()
        let media = fragment(bytes)
        let key = try XCTUnwrap(SabrWebMHeaderProbe.firstKeyframe(in: media, track: track))
        XCTAssertEqual(key.width, 1920)
        XCTAssertEqual(key.height, 1080)
        XCTAssertEqual(key.profile, 0)
        XCTAssertEqual(key.depth, 8)
        XCTAssertEqual(Data(media[key.bytes]), Data(bytes))
        XCTAssertEqual(SabrWebMHeaderProbe.configuration(track: track, frame: key),
                       Data([1, 0, 0, 0, 0, 51, 0x82, 2, 2, 2, 0, 0]))
    }

    func testProfileTwoTenBitInBlockGroup() throws {
        let track = try XCTUnwrap(SabrWebMHeaderProbe.track(in: initialization(profile: 2, depth: 10)))
        let media = fragment(frame(profile: 2, tenBit: true), grouped: true)
        let key = try XCTUnwrap(SabrWebMHeaderProbe.firstKeyframe(in: media, track: track))
        XCTAssertEqual(key.profile, 2)
        XCTAssertEqual(key.depth, 10)
        XCTAssertEqual(key.chroma, 1)
        XCTAssertEqual(SabrWebMHeaderProbe.configuration(track: track, frame: key)[6], 0xA2)
    }

    func testInvalidTruncatedAndLacedDataAreNotProbed() throws {
        let initData = initialization()
        let track = try XCTUnwrap(SabrWebMHeaderProbe.track(in: initData))
        XCTAssertFalse(SabrWebMHeaderProbe.isEBML(Data([0, 0, 0, 8])))
        XCTAssertNil(SabrWebMHeaderProbe.track(in: Data(initData.dropLast())))
        XCTAssertNil(SabrWebMHeaderProbe.firstKeyframe(in: fragment(frame(), track: 2), track: track))
        XCTAssertNil(SabrWebMHeaderProbe.firstKeyframe(in: fragment(frame(), flags: 0x82), track: track))
        XCTAssertNil(SabrWebMHeaderProbe.firstKeyframe(in: fragment([0x82, 0x49]), track: track))
        XCTAssertNil(SabrWebMHeaderProbe.firstKeyframe(in: Data(fragment(frame()).dropLast()), track: track))
    }
}
#endif
