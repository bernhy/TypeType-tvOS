import XCTest
@testable import TypeTypeTV

final class TVPlaylistAdvanceTests: XCTestCase {
    func testHUDPreferencesAndAutoHideEligibility() {
        XCTAssertEqual(TVPlayerHUDPreferences.defaultSeconds, 5)
        XCTAssertTrue(TVPlayerHUDPreferences.defaultDiagnostics)
        for seconds in TVPlayerHUDPreferences.choices {
            XCTAssertEqual(TVPlayerHUDPreferences.seconds(seconds), seconds)
        }
        XCTAssertEqual(TVPlayerHUDPreferences.seconds(0), 5)
        XCTAssertEqual(TVPlayerHUDPreferences.seconds(999), 5)
        func schedule(_ index: Int = 0, _ seconds: Int = 5, visible: Bool = true,
                      playing: Bool = true, options: Bool = false, seek: Bool = false,
                      failed: Bool = false) -> TVPlayerHUDAutoHideSchedule {
            TVPlayerHUDAutoHideSchedule(revealIndex: index, selectedSeconds: seconds,
                visible: visible, playing: playing, optionsVisible: options,
                scrubbing: seek, failed: failed)
        }
        XCTAssertTrue(schedule().eligible)
        XCTAssertNotEqual(schedule(), schedule(1))
        XCTAssertNotEqual(schedule(), schedule(0, 15))
        XCTAssertFalse(schedule(visible: false).eligible)
        XCTAssertFalse(schedule(playing: false).eligible)
        XCTAssertFalse(schedule(options: true).eligible)
        XCTAssertFalse(schedule(seek: true).eligible)
        XCTAssertFalse(schedule(failed: true).eligible)
        XCTAssertNotEqual(schedule(), schedule(playing: false))
    }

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

    func testQueueJumpToAnyValidDifferentTitle() {
        XCTAssertEqual(TVPlaylistAdvancePolicy.selectionIndex(4, current: 0, count: 5), 4)
        XCTAssertEqual(TVPlaylistAdvancePolicy.selectionIndex(0, current: 4, count: 5), 0)
        XCTAssertNil(TVPlaylistAdvancePolicy.selectionIndex(2, current: 2, count: 5))
        XCTAssertNil(TVPlaylistAdvancePolicy.selectionIndex(-1, current: 0, count: 5))
        XCTAssertNil(TVPlaylistAdvancePolicy.selectionIndex(5, current: 0, count: 5))
        XCTAssertNil(TVPlaylistAdvancePolicy.selectionIndex(1, current: 0, count: 0))
    }

    func testHUDSelectionUsesOnlyAvailableQueueActions() {
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .up,
            hasPrevious: true, hasNext: true), .previous)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .previous, swipe: .right,
            hasPrevious: true, hasNext: true), .next)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .left,
            hasPrevious: false, hasNext: true), .next)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .right,
            hasPrevious: true, hasNext: false), .previous)
        XCTAssertNil(TVPlayerHUDSelection.moved(from: .next, swipe: .down,
            hasPrevious: true, hasNext: true))
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .up,
            hasPrevious: false, hasNext: false), .menu)
    }

    func testHUDReactionNavigationPreservesPlaylistEntryAndUsesAdjacentActions() {
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .up,
            hasPrevious: true, hasNext: true, hasReactions: true), .previous)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .previous, swipe: .left,
            hasPrevious: true, hasNext: true, hasReactions: true), .track(.subtitles))
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .dislike, swipe: .left,
            hasPrevious: true, hasNext: true, hasReactions: true), .like)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .dislike, swipe: .right,
            hasPrevious: true, hasNext: true, hasReactions: true), .track(.quality))
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .up,
            hasPrevious: false, hasNext: false, hasReactions: true), .like)
        XCTAssertNil(TVPlayerHUDSelection.moved(from: .like, swipe: .down,
            hasPrevious: false, hasNext: false, hasReactions: true))
    }

    func testHUDMenuIsLeftOfLikeAndReachableWithoutAccountOrPlaylist() {
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .like, swipe: .left,
            hasPrevious: true, hasNext: true, hasReactions: true), .menu)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .menu, swipe: .right,
            hasPrevious: false, hasNext: false, hasReactions: true), .like)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .previous, swipe: .left,
            hasPrevious: true, hasNext: true), .track(.subtitles))
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .up,
            hasPrevious: false, hasNext: false), .menu)
        XCTAssertNil(TVPlayerHUDSelection.moved(from: .menu, swipe: .down,
            hasPrevious: false, hasNext: false))
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .menu, swipe: .right,
            hasPrevious: false, hasNext: false), .track(.quality))
    }

    func testHUDMenuBackReturnsToMenuBeforeReturningToPlayback() {
        for panel in [TVSabrHUDPanel.duration, .skip, .noticeDuration, .playlist, .queue(fromMenu: true), .description, .chapters(fromMenu: true), .helpOSD, .helpControls, .helpDeArrow, .helpSponsorBlock] {
            XCTAssertEqual(panel.backTarget, .menu)
        }
        XCTAssertNil(TVSabrHUDPanel.menu.backTarget)
        XCTAssertEqual(TVPlayerHUDPreferences.skipChoices, [5, 10, 15, 20])
    }

    func testHUDDirectOptionsInVisualOrderAndReturnToTheirOwnIcons() {
        for signedIn in [false, true] {
            var actions: [TVPlayerHUDSelection] = [.menu]
            if signedIn { actions += [.like, .dislike] }
            actions += [.track(.quality), .track(.audio), .track(.subtitles), .previous, .next]
            for (index, action) in actions.enumerated() {
                XCTAssertEqual(TVPlayerHUDSelection.moved(from: action, swipe: .left,
                    hasPrevious: true, hasNext: true, hasReactions: signedIn),
                    actions[max(0, index - 1)])
                XCTAssertEqual(TVPlayerHUDSelection.moved(from: action, swipe: .right,
                    hasPrevious: true, hasNext: true, hasReactions: signedIn),
                    actions[min(actions.count - 1, index + 1)])
            }
        }
        for section in SabrPlayerOptionSection.allCases {
            let panel = TVSabrHUDPanel.tracks(section, fromMenu: false)
            XCTAssertNil(panel.backTarget)
            XCTAssertEqual(panel.returnSelection, .track(section))
            XCTAssertTrue(panel.returnSelection.iconOnly)
            let submenu = TVSabrHUDPanel.tracks(section, fromMenu: true)
            XCTAssertEqual(submenu.backTarget, .menu)
            XCTAssertEqual(submenu.returnSelection, .menu)
        }
        XCTAssertEqual(TVSabrHUDPanel.menu.returnSelection, .menu)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .track(.audio), swipe: .right,
            hasPrevious: false, hasNext: false), .track(.subtitles))
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .track(.subtitles), swipe: .right,
            hasPrevious: false, hasNext: false), .track(.subtitles))
        XCTAssertNil(TVPlayerHUDSelection.moved(from: .track(.quality), swipe: .down,
            hasPrevious: false, hasNext: false))
    }

    func testChapterIconIsSelectableOnlyWithPlayableChapters() {
        for signedIn in [false, true] {
            for hasChapters in [false, true] {
                var actions: [TVPlayerHUDSelection] = [.menu]
                if signedIn { actions += [.like, .dislike] }
                if hasChapters { actions.append(.chapters) }
                actions += [.track(.quality), .track(.audio), .track(.subtitles), .previous, .next]
                for (index, action) in actions.enumerated() {
                    XCTAssertEqual(TVPlayerHUDSelection.moved(from: action, swipe: .left,
                        hasPrevious: true, hasNext: true, hasReactions: signedIn,
                        hasChapters: hasChapters), actions[max(0, index - 1)])
                    XCTAssertEqual(TVPlayerHUDSelection.moved(from: action, swipe: .right,
                        hasPrevious: true, hasNext: true, hasReactions: signedIn,
                        hasChapters: hasChapters), actions[min(actions.count - 1, index + 1)])
                }
                XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .up,
                    hasPrevious: true, hasNext: true, hasReactions: signedIn,
                    hasChapters: hasChapters), .previous)
            }
        }
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .menu, swipe: .right,
            hasPrevious: false, hasNext: false, hasChapters: true), .chapters)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .menu, swipe: .right,
            hasPrevious: false, hasNext: false, hasChapters: false), .track(.quality))
    }

    func testHUDRowOnlyContainsAvailableActionsAndQueueUsesItsOwnIcon() {
        let actions = TVPlayerHUDSelection.actions(
            hasPrevious: false, hasNext: false, hasQueue: true, tracks: [.quality, .audio])
        XCTAssertEqual(actions, [.menu, .track(.quality), .track(.audio), .queue])
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .track(.audio), swipe: .right,
            available: actions), .queue)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: nil, swipe: .up,
            available: actions), .queue)
        XCTAssertEqual(TVPlayerHUDSelection.moved(from: .queue, swipe: .left,
            available: actions), .track(.audio))
        XCTAssertEqual(TVPlayerHUDSelection.actions(hasPrevious: false, hasNext: false,
            tracks: []), [.menu])
        XCTAssertEqual(TVPlayerHUDSelection.actions(hasPrevious: true, hasNext: false,
            hasReactions: true, hasChapters: true, hasQueue: true, tracks: [.audio]),
            [.menu, .like, .dislike, .chapters, .track(.audio), .queue, .previous])
        let direct = TVSabrHUDPanel.queue(fromMenu: false)
        XCTAssertTrue(direct.isQueueBrowser)
        XCTAssertNil(direct.backTarget)
        XCTAssertEqual(direct.returnSelection, .queue)
        XCTAssertTrue(direct.returnSelection.iconOnly)
        let menu = TVSabrHUDPanel.queue(fromMenu: true)
        XCTAssertTrue(menu.isQueueBrowser)
        XCTAssertEqual(menu.backTarget, .menu)
        XCTAssertEqual(menu.returnSelection, .menu)
    }

    func testChapterPanelBackFollowsItsEntryPoint() {
        let direct = TVSabrHUDPanel.chapters(fromMenu: false)
        XCTAssertTrue(direct.isChapterBrowser)
        XCTAssertNil(direct.backTarget)
        XCTAssertEqual(direct.returnSelection, .chapters)
        XCTAssertTrue(direct.returnSelection.iconOnly)

        let submenu = TVSabrHUDPanel.chapters(fromMenu: true)
        XCTAssertTrue(submenu.isChapterBrowser)
        XCTAssertEqual(submenu.backTarget, .menu)
        XCTAssertEqual(submenu.returnSelection, .menu)
        XCTAssertFalse(TVSabrHUDPanel.menu.isChapterBrowser)
        XCTAssertFalse(TVSabrHUDPanel.tracks(.quality, fromMenu: true).isChapterBrowser)
    }

    func testNoticeDurationKeepsExistingDevicePreferenceAndChoices() {
        XCTAssertEqual(TVPlayerNoticePolicy.settingsKey, "typetype.playerNoticeSeconds")
        XCTAssertEqual(TVPlayerNoticePolicy.defaultSeconds, 10)
        XCTAssertEqual(TVPlayerNoticePolicy.availableChoices(for: 30), [10, 15, 20, 30, 45, 60])
        XCTAssertEqual(TVPlayerNoticePolicy.availableChoices(for: 0), TVPlayerNoticePolicy.choices)
        XCTAssertEqual(TVPlayerNoticePolicy.availableChoices(for: 90), [10, 15, 20, 30, 45, 60, 90])
        XCTAssertEqual(TVPlayerNoticePolicy.seconds(999), 120)
    }

    func testPlayerChannelRoutePrefersTrustedProvidedURLAndFallsBackToMetadata() throws {
        let direct = VideoItem(id: "1", title: "Video", url: "https://youtube.com/watch?v=1",
            thumbnailUrl: nil, uploaderName: " Creator ", duration: nil, isLive: false,
            uploaderUrl: "https://youtube.com/@creator")
        XCTAssertEqual(TVPlayerChannelRoute.resolved(video: direct, stream: nil),
            TVPlayerChannelRoute(url: "https://youtube.com/@creator", name: "Creator"))

        var incomplete = direct
        incomplete.uploaderUrl = "file:///tmp/channel"
        XCTAssertNil(TVPlayerChannelRoute.resolved(video: incomplete, stream: nil))
        let metadata = try JSONDecoder().decode(StreamInfo.self, from: Data(
            #"{"uploaderUrl":"https://youtube.com/channel/UC123","uploaderName":"Channel"}"#.utf8))
        XCTAssertEqual(TVPlayerChannelRoute.resolved(video: incomplete, stream: metadata)?.url,
            "https://youtube.com/channel/UC123")
        XCTAssertEqual(TVPlayerChannelRoute.resolved(video: direct, stream: metadata)?.url,
            "https://youtube.com/@creator")
    }

    func testHUDOpacityTargetChangesWithoutCompletingFadeOrAllowingEarlyExit() {
        var hud = TVPlayerHUDVisibility()
        XCTAssertEqual(hud.opacity, 1)
        hud.beginHide(manual: true)
        XCTAssertEqual(hud.opacity, 0)
        XCTAssertEqual(hud.phase, .fadingOut)
        XCTAssertEqual(hud.back(now: 0.1), .wait)
        XCTAssertTrue(hud.finishHide(revision: hud.revision, now: 0.28))
        XCTAssertEqual(hud.opacity, 0)
        hud.show()
        XCTAssertEqual(hud.opacity, 1)
        XCTAssertEqual(hud.phase, .visible)
    }

    func testBackExitsOnlyAfterFadeCompletionAndExplicitSecondPress() {
        var hud = TVPlayerHUDVisibility()
        XCTAssertEqual(hud.back(now: 0), .hide)
        hud.beginHide(manual: true)
        XCTAssertEqual(hud.back(now: 0.1), .wait)
        XCTAssertEqual(hud.phase, .fadingOut)
        XCTAssertTrue(hud.finishHide(revision: hud.revision, now: 0.28))
        XCTAssertEqual(hud.phase, .hidden)
    }

    func testAutomaticFadeGraceAndSingleBackNeverSchedulesExit() {
        var hud = TVPlayerHUDVisibility()
        hud.beginHide(manual: false)
        XCTAssertEqual(hud.back(now: 0.1), .wait)
        XCTAssertFalse(hud.finishHide(revision: hud.revision, now: 0.28))
        XCTAssertEqual(hud.back(now: 0.3), .exit)
        hud.show()
        hud.beginHide(manual: false)
        XCTAssertFalse(hud.finishHide(revision: hud.revision, now: 2))
        XCTAssertEqual(hud.back(now: 2.5), .wait)
        XCTAssertEqual(hud.back(now: 2.6), .exit)
        hud.show()
        hud.beginHide(manual: false)
        XCTAssertFalse(hud.finishHide(revision: hud.revision, now: 4))
        XCTAssertEqual(hud.back(now: 5.1), .exit)
    }

    func testReopeningHUDInvalidatesPendingFadeExit() {
        var hud = TVPlayerHUDVisibility()
        hud.beginHide(manual: true)
        XCTAssertEqual(hud.back(now: 0.1), .wait)
        let oldRevision = hud.revision
        hud.show()
        XCTAssertFalse(hud.finishHide(revision: oldRevision, now: 0.3))
        XCTAssertEqual(hud.phase, .visible)
    }

    func testInvalidIndicesAndEmptyList() {
        XCTAssertNil(TVPlaylistAdvancePolicy.validIndex(0, count: 0))
        XCTAssertNil(TVPlaylistAdvancePolicy.validIndex(-1, count: 4))
        XCTAssertNil(TVPlaylistAdvancePolicy.validIndex(4, count: 4))
        XCTAssertEqual(TVPlaylistAdvancePolicy.validIndex(2, count: 4), 2)
        XCTAssertNil(TVPlaylistAdvancePolicy.nextIndex(after: -1, count: 4))
    }
}
