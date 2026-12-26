#if DEBUG
import XCTest
@testable import TypeTypeTV

final class SabrAudioFeedDiagnosticsTests: XCTestCase {
    func testFractionalAACContinuityAndSignedDiscontinuities() throws {
        var trace = SabrAudioFeedDiagnostics()
        let first = trace.record(startMs: 0, endMs: 341.333, clockMs: nil,
                                 waitMs: 0, packets: 16, ready: true, uptime: 0)
        XCTAssertNil(first.deltaMs)
        XCTAssertNil(first.leadMs)
        let contiguous = trace.record(startMs: 341.333, endMs: 682.666, clockMs: 10,
                                      waitMs: 2, packets: 16, ready: true, uptime: 1)
        XCTAssertFalse(contiguous.reportTiming)
        XCTAssertEqual(try XCTUnwrap(contiguous.deltaMs), 0, accuracy: 0.001)
        let gap = trace.record(startMs: 704, endMs: 1_045.333, clockMs: 700,
                               waitMs: 20, packets: 16, ready: true, uptime: 2)
        XCTAssertTrue(gap.reportTiming)
        XCTAssertTrue(gap.reportDeadline)
        XCTAssertEqual(try XCTUnwrap(gap.deltaMs), 21.334, accuracy: 0.001)
        let overlap = trace.record(startMs: 1_024, endMs: 1_365.333, clockMs: 1_030,
                                   waitMs: 90, packets: 16, ready: false, uptime: 3)
        XCTAssertTrue(overlap.reportTiming)
        XCTAssertTrue(overlap.reportDeadline)
        XCTAssertEqual(try XCTUnwrap(overlap.deltaMs), -21.333, accuracy: 0.001)
        let summary = trace.takeInterval()
        XCTAssertEqual(summary.batches, 4)
        XCTAssertEqual(summary.packets, 64)
        XCTAssertEqual(summary.clockValidBatches, 3)
        XCTAssertEqual(summary.timestampGaps, 1)
        XCTAssertEqual(summary.timestampOverlaps, 1)
        XCTAssertEqual(summary.lowLeadBatches, 2)
        XCTAssertEqual(summary.lateBatches, 1)
        XCTAssertEqual(summary.maxWaitMs, 90)
        XCTAssertEqual(summary.notReady, 1)
        XCTAssertEqual(try XCTUnwrap(summary.minLeadMs), -6, accuracy: 0.001)
        XCTAssertEqual(trace.takeInterval().batches, 0)
        // The summary resets statistics, never cross-prefix continuity.
        let next = trace.record(startMs: 1_365.333, endMs: 1_706.666, clockMs: 1_000,
                                waitMs: 0, packets: 16, ready: true, uptime: 4)
        XCTAssertEqual(try XCTUnwrap(next.deltaMs), 0, accuracy: 0.001)
    }

    func testThrottledConsoleEventsStillCountEveryOccurrence() {
        var trace = SabrAudioFeedDiagnostics()
        _ = trace.record(startMs: 0, endMs: 20, clockMs: nil,
                         waitMs: 0, packets: 1, ready: true, uptime: 0)
        let first = trace.record(startMs: 30, endMs: 50, clockMs: 31,
                                 waitMs: 0, packets: 1, ready: true, uptime: 1)
        let second = trace.record(startMs: 60, endMs: 80, clockMs: 61,
                                  waitMs: 0, packets: 1, ready: true, uptime: 1.1)
        XCTAssertTrue(first.reportTiming)
        XCTAssertTrue(first.reportDeadline)
        XCTAssertFalse(second.reportTiming)
        XCTAssertFalse(second.reportDeadline)
        let summary = trace.takeInterval()
        XCTAssertEqual(summary.timestampGaps, 2)
        XCTAssertEqual(summary.lateBatches, 2)
    }

    func testPrefixStagesAndReset() {
        var trace = SabrAudioFeedDiagnostics()
        trace.beginPrefix()
        XCTAssertEqual(trace.prefix, 1)
        XCTAssertFalse(trace.audioFinished)
        XCTAssertFalse(trace.videoFinished)
        trace.finishAudio()
        XCTAssertTrue(trace.audioFinished)
        XCTAssertFalse(trace.videoFinished)
        trace.finishVideo()
        XCTAssertTrue(trace.videoFinished)
        trace.beginPrefix()
        XCTAssertEqual(trace.prefix, 2)
        XCTAssertFalse(trace.audioFinished)
        XCTAssertFalse(trace.videoFinished)
        trace = SabrAudioFeedDiagnostics()
        XCTAssertEqual(trace.prefix, 0)
        XCTAssertTrue(trace.audioFinished)
        XCTAssertTrue(trace.videoFinished)
    }

    func testPreparedAudioAndVideoHaveIndependentPrefixCounters() {
        var trace = SabrAudioFeedDiagnostics()
        trace.beginPrefix()
        trace.finishAudio()
        trace.beginAudioPrefix()
        XCTAssertEqual(trace.prefix, 2)
        XCTAssertEqual(trace.videoPrefix, 1)
        XCTAssertFalse(trace.audioFinished)
        XCTAssertFalse(trace.videoFinished)
        trace.finishVideo()
        XCTAssertTrue(trace.videoFinished)
        XCTAssertFalse(trace.audioFinished)
        trace.beginVideoPrefix()
        XCTAssertEqual(trace.videoPrefix, 2)
        XCTAssertFalse(trace.videoFinished)
    }

    func testUnknownTimingAndPausedClockDoNotFabricateGapsOrLateAudio() {
        var trace = SabrAudioFeedDiagnostics()
        _ = trace.record(startMs: 0, endMs: 20, clockMs: nil,
                         waitMs: 200, packets: 1, ready: true, uptime: 0)
        let invalid = trace.record(startMs: .nan, endMs: nil, clockMs: nil,
                                   waitMs: 200, packets: 1, ready: true, uptime: 1)
        let later = trace.record(startMs: 100, endMs: 120, clockMs: nil,
                                 waitMs: 200, packets: 1, ready: true, uptime: 2)
        XCTAssertNil(invalid.deltaMs)
        XCTAssertNil(later.deltaMs)
        XCTAssertNil(later.leadMs)
        XCTAssertEqual(trace.takeInterval().lateBatches, 0)
    }
}
#endif
