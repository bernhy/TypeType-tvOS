import XCTest
@testable import TypeTypeTV

final class TVRailVisualFocusTests: XCTestCase {
    func testResumeReplacementKeepsNativeButtonIdentityAndNeverDuplicatesKeys() {
        var identity = TVHomeResumeFocusIdentity()
        let origin = identity.id(for: "b")
        let oldSuccessor = identity.id(for: "c")
        XCTAssertEqual(identity.replaceOrigin("b", with: "c"), origin)
        XCTAssertEqual(identity.id(for: "c"), origin)
        XCTAssertNotEqual(identity.id(for: "c"), oldSuccessor)
        // Undo or marking the old item unwatched can reintroduce it.
        XCTAssertNotEqual(identity.id(for: "b"), origin)
        let keys = ["a", "b", "c", "d"].map { identity.id(for: $0) }
        XCTAssertEqual(Set(keys).count, keys.count)
        // The same native slot can be reused again when the next item
        // is removed, with no ambiguity if either old video reappears.
        XCTAssertEqual(identity.replaceOrigin("c", with: "d"), origin)
        XCTAssertEqual(identity.id(for: "d"), origin)
        let repeated = ["a", "b", "c", "d"].map { identity.id(for: $0) }
        XCTAssertEqual(Set(repeated).count, repeated.count)
    }

    func testHeaderFocusMemoryRestoresOriginalCardAndRejectsRemovedOrOtherLists() {
        var memory = TVListHeaderFocusMemory()
        let ids = ["left", "middle", "right"]
        memory.update(context: "list-a", focusedID: "left", headerFocused: false, visibleIDs: ids)
        XCTAssertNil(memory.returnID)
        memory.update(context: "list-a", focusedID: nil, headerFocused: true, visibleIDs: ids)
        XCTAssertEqual(memory.target(in: ids), "left")
        // Moving between controls must not replace the origin.
        memory.update(context: "list-a", focusedID: nil, headerFocused: true, visibleIDs: ids)
        XCTAssertEqual(memory.returnID, "left")
        memory.update(context: "list-a", focusedID: "left", headerFocused: false, visibleIDs: ids)
        XCTAssertNil(memory.returnID)
        memory.update(context: "list-a", focusedID: nil, headerFocused: true, visibleIDs: ["middle", "right"])
        XCTAssertNil(memory.returnID)
        memory.update(context: "list-a", focusedID: "right", headerFocused: false, visibleIDs: ids)
        memory.update(context: "list-b", focusedID: nil, headerFocused: true, visibleIDs: ids)
        XCTAssertNil(memory.returnID)
    }

    func testMainNavigationSharesOneWidthTransitionAcrossAllSections() {
        // The rail's width is the only layout input. The adjacent page
        // receives its remaining width in the same animated HStack pass,
        // instead of reserving 214 points through a second completion phase.
        XCTAssertEqual(TVMainNavigationLayout.duration, 0.28)
        for destination in TVSection.allCases {
            XCTAssertEqual(TVMainNavigationLayout.width(expanded: true),
                           214, "\(destination): menu open")
            XCTAssertEqual(TVMainNavigationLayout.width(expanded: false),
                           56, "\(destination): menu closed")
            XCTAssertEqual(
                TVMainNavigationLayout.width(expanded: true) -
                TVMainNavigationLayout.width(expanded: false),
                158, "\(destination): content gains the same freed width"
            )
        }
    }

    func testHomeZoomUsesOneGridWidthThroughoutMainNavigationAnimation() {
        let screenWidth: CGFloat = 1920
        let gridWidth = TVHomeNavigationZoom.layoutWidth(outerWidth: screenWidth)
        XCTAssertEqual(gridWidth, 1864)
        XCTAssertEqual(TVMainNavigationLayout.width(expanded: false), 56)
        XCTAssertEqual(TVMainNavigationLayout.width(expanded: true), 214)

        // Check intermediate HStack widths too: none may recompute the
        // four-column LazyVGrid's logical width.
        for railWidth in [CGFloat(56), 80, 130, 168, 190, 214] {
            let availableWidth = screenWidth - railWidth
            let scale = TVHomeNavigationZoom.scale(
                visibleWidth: availableWidth, layoutWidth: gridWidth
            )
            XCTAssertEqual(gridWidth * scale, availableWidth,
                           accuracy: 0.0001)
            XCTAssertEqual(gridWidth, 1864)
            XCTAssertGreaterThan(scale, 0)
            XCTAssertLessThanOrEqual(scale, 1)
        }
        XCTAssertEqual(
            TVHomeNavigationZoom.scale(visibleWidth: gridWidth,
                                        layoutWidth: gridWidth),
            1
        )
        XCTAssertEqual(
            TVHomeNavigationZoom.scale(visibleWidth: 0,
                                        layoutWidth: gridWidth),
            1
        )
    }

    func testReturningFromAboutDoesNotPaintNearbyAccountInMainRail() {
        // tvOS may first report Account because it lies next to About.
        // The app must paint the white pill on the current Settings icon.
        XCTAssertTrue(TVRailVisualFocus.highlights(
            TVSection.settings, focused: .account, selected: .settings))
        XCTAssertFalse(TVRailVisualFocus.highlights(
            TVSection.account, focused: .account, selected: .settings))
    }

    func testSettingsControlReturnOnlyPaintsSelectedCategory() {
        XCTAssertTrue(TVRailVisualFocus.highlights(
            TVSettingsGroup.about, focused: .account, selected: .about))
        XCTAssertFalse(TVRailVisualFocus.highlights(
            TVSettingsGroup.account, focused: .account, selected: .about))
    }

    func testLibraryAndChannelsIgnoreWrongFirstRailFocus() {
        XCTAssertTrue(TVRailVisualFocus.highlights(
            "playlist-a", focused: "playlist-b", selected: "playlist-a"))
        XCTAssertFalse(TVRailVisualFocus.highlights(
            "playlist-b", focused: "playlist-b", selected: "playlist-a"))
        XCTAssertTrue(TVRailVisualFocus.highlights(
            "channel-a", focused: "channel-b", selected: "channel-a"))
        XCTAssertFalse(TVRailVisualFocus.highlights(
            "channel-b", focused: "channel-b", selected: "channel-a"))
    }

    func testVerticalRailTraversalStillFollowsRealFocus() {
        XCTAssertTrue(TVRailVisualFocus.highlights(
            "playlist-b", focused: "playlist-b", selected: "playlist-a",
            browsingWithinRail: true))
        XCTAssertFalse(TVRailVisualFocus.highlights(
            "playlist-a", focused: "playlist-b", selected: "playlist-a",
            browsingWithinRail: true))
    }

    func testRepeatedHomeRailRoundTripsCannotDriftTowardFirstRow() {
        let original = "recommendation-row-4"
        let available: Set<String> = [
            "recommendation-row-0", "recommendation-row-4",
            "recommendation-row-8"
        ]
        var current = original
        for _ in 0..<12 {
            current = TVHomeReturnFocusPolicy.target(
                saved: current,
                visibleIDs: available,
                fallback: "recommendation-row-0"
            )
            XCTAssertEqual(current, original)
        }
    }

    func testHomeLeftRailReentryRestoresCardButBackKeepsFirst() {
        let first = "recommendation-first"
        let middle = "recommendation-middle"
        let recent = "recent-resume"
        let visible: Set<String> = [first, middle, recent]
        XCTAssertEqual(TVHomeReturnFocusPolicy.target(
            saved: middle, visibleIDs: visible, fallback: first), middle)
        XCTAssertEqual(TVHomeReturnFocusPolicy.target(
            saved: recent, visibleIDs: visible, fallback: first), recent)
        XCTAssertEqual(TVHomeReturnFocusPolicy.target(
            saved: nil, visibleIDs: visible, fallback: first), first)
        XCTAssertEqual(TVHomeReturnFocusPolicy.target(
            saved: "recommendation-deleted", visibleIDs: visible, fallback: first), first)
    }

    func testResumeRemovalKeepsFocusInSameRail() {
        let before = ["recent-a", "recent-b", "recent-c"]
        XCTAssertEqual(TVHomeReturnFocusPolicy.afterRemoving("recent-b",
            previous: before, remaining: ["recent-a", "recent-c"]), "recent-c")
        XCTAssertEqual(TVHomeReturnFocusPolicy.afterRemoving("recent-c",
            previous: before, remaining: ["recent-a", "recent-b"]), "recent-b")
        XCTAssertEqual(TVHomeReturnFocusPolicy.afterRemoving("recent-a",
            previous: before, remaining: ["recent-b", "recent-c"]), "recent-b")
        XCTAssertNil(TVHomeReturnFocusPolicy.afterRemoving("recent-a",
            previous: ["recent-a"], remaining: []))
    }

    func testResumeRemovalWithMultipleMissingNeighborsUsesSurvivingRightTile() {
        let before = ["recent-a", "recent-b", "recent-c", "recent-d"]
        XCTAssertEqual(TVHomeReturnFocusPolicy.afterRemoving("recent-b",
            previous: before, remaining: ["recent-a", "recent-d"]), "recent-d")
        XCTAssertEqual(TVHomeReturnFocusPolicy.afterRemoving("recent-d",
            previous: before, remaining: ["recent-a", "recent-b"]), "recent-b")
    }

    func testNoWhitePillWhileFocusIsInContent() {
        XCTAssertFalse(TVRailVisualFocus.highlights(
            TVSection.settings, focused: nil, selected: .settings))
        XCTAssertFalse(TVRailVisualFocus.highlights(
            "channel-a", focused: nil, selected: "channel-a",
            browsingWithinRail: true))
    }
}
