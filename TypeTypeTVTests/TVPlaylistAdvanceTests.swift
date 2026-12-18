import XCTest
@testable import TypeTypeTV

final class TVPlaylistAdvanceTests: XCTestCase {
    func testNextAndEnd() {
        XCTAssertEqual(TVPlaylistAdvancePolicy.nextIndex(after: 0, count: 3), 1)
        XCTAssertEqual(TVPlaylistAdvancePolicy.nextIndex(after: 1, count: 3), 2)
        XCTAssertNil(TVPlaylistAdvancePolicy.nextIndex(after: 2, count: 3))
        XCTAssertNil(TVPlaylistAdvancePolicy.nextIndex(after: 0, count: 1))
    }
    func testPreviousAndQueueBoundaries() {
        XCTAssertNil(TVPlaylistAdvancePolicy.previousIndex(before: 0, count: 3))
        XCTAssertEqual(TVPlaylistAdvancePolicy.previousIndex(before: 1, count: 3), 0)
        XCTAssertEqual(TVPlaylistAdvancePolicy.previousIndex(before: 2, count: 3), 1)
        XCTAssertNil(TVPlaylistAdvancePolicy.previousIndex(before: 3, count: 3))
        XCTAssertNil(TVPlaylistAdvancePolicy.previousIndex(before: -1, count: 3))
        XCTAssertNil(TVPlaylistAdvancePolicy.previousIndex(before: 1, count: 0))
    }

    func testHUDSelectionUsesOnlyAvailableQueueActions() {
        XCTAssertEqual(TVPlaylistHUDSelection.moved(from: nil, swipe: .up,
            hasPrevious: true, hasNext: true), .previous)
        XCTAssertEqual(TVPlaylistHUDSelection.moved(from: .previous, swipe: .right,
            hasPrevious: true, hasNext: true), .next)
        XCTAssertEqual(TVPlaylistHUDSelection.moved(from: nil, swipe: .left,
            hasPrevious: false, hasNext: true), .next)
        XCTAssertEqual(TVPlaylistHUDSelection.moved(from: nil, swipe: .right,
            hasPrevious: true, hasNext: false), .previous)
        XCTAssertNil(TVPlaylistHUDSelection.moved(from: .next, swipe: .down,
            hasPrevious: true, hasNext: true))
        XCTAssertNil(TVPlaylistHUDSelection.moved(from: nil, swipe: .up,
            hasPrevious: false, hasNext: false))
    }

    func testInvalidIndicesAndEmptyList() {
        XCTAssertNil(TVPlaylistAdvancePolicy.validIndex(0, count: 0))
        XCTAssertNil(TVPlaylistAdvancePolicy.validIndex(-1, count: 4))
        XCTAssertNil(TVPlaylistAdvancePolicy.validIndex(4, count: 4))
        XCTAssertEqual(TVPlaylistAdvancePolicy.validIndex(2, count: 4), 2)
        XCTAssertNil(TVPlaylistAdvancePolicy.nextIndex(after: -1, count: 4))
    }
}
