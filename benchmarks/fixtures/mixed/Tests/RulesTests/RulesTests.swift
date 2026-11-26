import Rules
import Testing
import XCTest

final class RulesTests: XCTestCase {
    func testEligibility() {
        XCTAssertFalse(eligible(16))
        XCTAssertTrue(eligible(21))
        _ = recordedButNotAsserted(5)
    }
}

@Test func testPriority() {
    #expect(!priority(50))
    #expect(priority(51))
}
