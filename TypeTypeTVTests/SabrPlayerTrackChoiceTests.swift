import XCTest
import Foundation
@testable import TypeTypeTV

final class SabrPlayerTrackChoiceTests: XCTestCase {
    func testReselectingQualityDoesNotChangeMode() {
        XCTAssertTrue(SabrPlayerOptionSelection.qualityMatches(current: nil, requested: nil))
        XCTAssertTrue(SabrPlayerOptionSelection.qualityMatches(current: 137, requested: 137))
        XCTAssertFalse(SabrPlayerOptionSelection.qualityMatches(current: nil, requested: 137))
        XCTAssertFalse(SabrPlayerOptionSelection.qualityMatches(current: 137, requested: nil))
        XCTAssertFalse(SabrPlayerOptionSelection.qualityMatches(current: 137, requested: 136))
    }

    func testReselectingAudioRequiresIdenticalRepresentationAndLanguage() {
        XCTAssertTrue(SabrPlayerOptionSelection.audioMatches(
            currentItag: 140, currentTrackID: "de", requestedItag: 140, requestedTrackID: "de"))
        XCTAssertTrue(SabrPlayerOptionSelection.audioMatches(
            currentItag: 140, currentTrackID: nil, requestedItag: 140, requestedTrackID: nil))
        XCTAssertFalse(SabrPlayerOptionSelection.audioMatches(
            currentItag: 140, currentTrackID: "de", requestedItag: 140, requestedTrackID: "en"))
        XCTAssertFalse(SabrPlayerOptionSelection.audioMatches(
            currentItag: 140, currentTrackID: "de", requestedItag: 141, requestedTrackID: "de"))
        XCTAssertFalse(SabrPlayerOptionSelection.audioMatches(
            currentItag: nil, currentTrackID: nil, requestedItag: 140, requestedTrackID: nil))
    }

    func testReselectingCaptionsOnlyReloadsOnChangeRetryOrRestoration() {
        XCTAssertFalse(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: nil, requested: nil, failed: false))
        XCTAssertFalse(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: "de", requested: "de", failed: false))
        XCTAssertTrue(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: "de", requested: "en", failed: false))
        XCTAssertTrue(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: "de", requested: nil, failed: false))
        XCTAssertTrue(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: nil, requested: "de", failed: false))
        XCTAssertTrue(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: "de", requested: "de", failed: true))
        XCTAssertTrue(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: "de", requested: "de", failed: false, restore: true))
        XCTAssertFalse(SabrPlayerOptionSelection.shouldLoadSubtitle(
            current: nil, requested: nil, failed: false, restore: true))
    }

    func testAudioLanguageChoicesRemainDistinct() throws {
        let input = try JSONDecoder().decode(SabrBootstrap.self, from: Data(
            #"""
            {"audioStreams":[
                {"itag":140,"codec":"mp4a.40.2","deliveryMethod":"sabr",
                  "audioTrackId":"en","audioTrackName":"English","isOriginal":true},
                {"itag":140,"codec":"mp4a.40.2","deliveryMethod":"sabr",
                  "audioTrackId":"fr","audioTrackName":"Français"},
                {"itag":251,"codec":"opus","deliveryMethod":"sabr",
                  "audioTrackId":"de"}
            ]}
            """#.utf8
        ))
        XCTAssertEqual(
            HardwareCodec.audioCandidates(from: input).map { $0.audioTrackId ?? "" },
            ["en", "fr"]
        )
    }
}
