import XCTest
@testable import TypeTypeTV

final class TVSettingsTypographyTests: XCTestCase {
    func testSharedSettingsHierarchyKeepsDescriptionOnePointSmaller() {
        XCTAssertGreaterThan(TVSettingsTypography.headingSize, TVSettingsTypography.optionSize)
        XCTAssertEqual(TVSettingsTypography.optionSize - TVSettingsTypography.descriptionSize, 1)
    }
}
