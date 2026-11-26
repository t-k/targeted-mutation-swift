import Rules
import XCTest

final class RulesXcodeTests: XCTestCase {
    func testOriginalThreshold() {
        XCTAssertTrue(eligible(18))
    }
}
