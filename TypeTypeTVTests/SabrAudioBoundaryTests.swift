import CoreMedia
import Foundation
import XCTest
@testable import TypeTypeTV

final class SabrAudioBoundaryTests: XCTestCase {
    // Match the failing AAC stream: 44.1 kHz, 1024 PCM samples per packet,
    // groups of 16 compressed packets. Payload bytes are synthetic and
    // never decoded; only the real CoreMedia timing path is under test.
    private func audioBatch(startPacket: Int64, count: Int = 16,
                            spacing: Int64 = 1_024,
                            startTicks: Int64? = nil,
                            decodeTimeKnown: Bool = true) throws -> CMSampleBuffer {
        let bytes = MP4TestBoxes.initSegment(
            video: false, timescale: 44_100,
            configuration: MP4AudioConfigurationTests.aacStereo44k
        )
        let track = try XCTUnwrap(try MP4InitSegment.tracks(in: Data(bytes)).first)
        let format = try MP4FormatDescription.make(for: track)
        let start = startTicks ?? startPacket * 1_024
        let samples = (0..<count).map { index in
            MP4Sample(offset: index * 2, size: 2,
                      decodeTime: start + Int64(index) * spacing,
                      duration: 1_024, compositionOffset: 0, isSync: true)
        }
        return try MP4SampleBuffers.make(
            samples: samples, data: Data(repeating: 0, count: count * 2),
            timescale: 44_100, format: format, decodeTimeKnown: decodeTimeKnown
        )
    }

    func testRealFirstVP9BoundaryReleasesHeldAACBatchWithoutSplitting() throws {
        // First audio fragment: 430 packets (26 full batches + 14).
        let audio = try stride(from: 0, to: 430, by: 16).map { packet in
            try audioBatch(startPacket: Int64(packet), count: min(16, 430 - packet))
        }
        let edge: Int64 = 5_120
        let strictCount = SabrSampleWindow.prefixCount(audio, endingBeforeMs: edge)
        let softCount = SabrSampleWindow.prefixCount(
            audio, endingBeforeMs: edge, allowCrossingAudioBatch: true)
        XCTAssertEqual(strictCount, 13)
        XCTAssertEqual(softCount, 14)
        XCTAssertEqual(CMSampleBufferGetNumSamples(audio[softCount - 1]), 16)
        XCTAssertEqual(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(audio[13])),
                       4.8297505669, accuracy: 0.000_001)
        XCTAssertEqual(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(audio[14])),
                       5.2012698413, accuracy: 0.000_001)
        // The controller removes precisely the selected prefix. Subsequent
        // coverage must drain the remaining buffers, never replay the batch.
        let pending = Array(audio.dropFirst(softCount))
        let rest = SabrSampleWindow.prefixCount(
            pending, endingBeforeMs: 9_985, allowCrossingAudioBatch: true)
        XCTAssertEqual(rest, 13)
        XCTAssertEqual(softCount + rest, audio.count)
        let sentPackets = audio.prefix(softCount).reduce(0) {
            $0 + CMSampleBufferGetNumSamples($1)
        }
        let remainingPackets = pending.prefix(rest).reduce(0) {
            $0 + CMSampleBufferGetNumSamples($1)
        }
        XCTAssertEqual(sentPackets + remainingPackets, 430)
    }

    func testCrossingRuleMatchesAllFiveReportedDropouts() throws {
        let observations: [(edge: Int64, firstPacket: Int64)] = [
            (5_120, 208), (35_840, 1_530), (46_080, 1_976),
            (66_560, 2_852), (71_680, 3_074)
        ]
        for observation in observations {
            let audio = try [
                audioBatch(startPacket: observation.firstPacket - 16),
                audioBatch(startPacket: observation.firstPacket),
                audioBatch(startPacket: observation.firstPacket + 16)
            ]
            XCTAssertEqual(SabrSampleWindow.prefixCount(audio, endingBeforeMs: observation.edge), 1)
            XCTAssertEqual(SabrSampleWindow.prefixCount(
                audio, endingBeforeMs: observation.edge, allowCrossingAudioBatch: true), 2)
        }
    }

    func testExactBoundaryAndFutureAudioRemainHeld() throws {
        let beginsAtEdge = try audioBatch(startPacket: 0, startTicks: 220_500)
        let afterEdge = try audioBatch(startPacket: 0, startTicks: 220_501)
        for batch in [beginsAtEdge, afterEdge] {
            XCTAssertEqual(SabrSampleWindow.prefixCount(
                [batch], endingBeforeMs: 5_000, allowCrossingAudioBatch: true), 0)
        }
        XCTAssertEqual(SabrSampleWindow.prefixCount(
            [beginsAtEdge], endingBeforeMs: 0, allowCrossingAudioBatch: true), 0)
    }

    func testCrossingRuleUsesPTSWhenDTSIsUnknown() throws {
        let batch = try audioBatch(startPacket: 208, decodeTimeKnown: false)
        XCTAssertEqual(SabrSampleWindow.prefixCount([batch], endingBeforeMs: 5_120), 0)
        XCTAssertEqual(SabrSampleWindow.prefixCount(
            [batch], endingBeforeMs: 5_120, allowCrossingAudioBatch: true), 1)
    }

    func testRejectsDiscontinuousOversizedCrossingBatch() throws {
        let oversized = try audioBatch(startPacket: 208, spacing: 10_240)
        XCTAssertEqual(SabrSampleWindow.prefixCount(
            [oversized], endingBeforeMs: 5_120, allowCrossingAudioBatch: true), 0)
        // A future batch must not bypass a malformed/withheld predecessor.
        let normal = try audioBatch(startPacket: 208)
        XCTAssertEqual(SabrSampleWindow.prefixCount(
            [oversized, normal], endingBeforeMs: 5_120, allowCrossingAudioBatch: true), 0)
    }
}
