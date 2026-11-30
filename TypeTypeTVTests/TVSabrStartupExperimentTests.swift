import XCTest
@testable import TypeTypeTV

final class TVSabrStartupExperimentTests: XCTestCase {
    private func video(_ url: String, live: Bool = false) -> VideoItem {
        VideoItem(
            id: "startup-test", title: "Startup Test", url: url,
            thumbnailUrl: nil, uploaderName: nil,
            duration: 600, isLive: live
        )
    }

    func testEarlyBootstrapIsOffByDefault() {
        let defaults = UserDefaults.standard
        let key = TVSabrStartupExperiment.settingsKey
        let original = defaults.object(forKey: key)
        defer {
            if let original { defaults.set(original, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        defaults.removeObject(forKey: key)
        XCTAssertFalse(TVSabrStartupExperiment.enabled)
        XCTAssertFalse(TVSabrStartupExperiment.allows(
            video("https://www.youtube.com/watch?v=JouTDoiAxDE"),
            enabled: TVSabrStartupExperiment.enabled
        ))
    }

    func testExperimentalBootstrapOnlyOnEligibleYouTubeVOD() {
        let vod = video("https://www.youtube.com/watch?v=JouTDoiAxDE")
        let live = video("https://www.youtube.com/watch?v=JouTDoiAxDE", live: true)
        let other = video("https://www.bilibili.com/video/BV1xx411c7mD")
        XCTAssertTrue(TVSabrStartupExperiment.allows(vod, enabled: true))
        XCTAssertFalse(TVSabrStartupExperiment.allows(vod, enabled: false))
        XCTAssertFalse(TVSabrStartupExperiment.allows(live, enabled: true))
        XCTAssertFalse(TVSabrStartupExperiment.allows(other, enabled: true))
    }

    func testStartupMeasurementsKeepBaselineAndExperimentStagesSeparate() {
        var baseline = SabrStartupMetrics()
        baseline.record(.accountSettings, elapsedMs: 80)
        baseline.record(.historyReady, elapsedMs: 100)
        baseline.record(.positionReady, elapsedMs: 150)
        baseline.record(.bootstrap, elapsedMs: 450)

        var early = SabrStartupMetrics()
        early.record(.accountSettings, elapsedMs: 80)
        early.record(.historyReady, elapsedMs: 100)
        early.record(.positionReady, elapsedMs: 150)
        early.record(.bootstrap, elapsedMs: 175)
        XCTAssertEqual(baseline.elapsedMs(for: .bootstrap), 450)
        XCTAssertEqual(early.elapsedMs(for: .bootstrap), 175)
        XCTAssertEqual(early.elapsedMs(for: .positionReady), 150)
        XCTAssertNil(early.elapsedMs(for: .session))
        // These are synthetic fixture timings, not benchmark results.
    }
}
