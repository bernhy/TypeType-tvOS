import XCTest
@testable import TypeTypeTV

final class TVSettingsTypographyTests: XCTestCase {
    func testSharedSettingsHierarchyKeepsDescriptionSmallerThanOption() {
        XCTAssertGreaterThan(TVSettingsTypography.headingSize, TVSettingsTypography.optionSize)
        XCTAssertLessThan(TVSettingsTypography.descriptionSize, TVSettingsTypography.optionSize)
    }
}
