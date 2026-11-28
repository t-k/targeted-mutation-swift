import XCTest

final class DemoAppUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testEligibilityFlow() {
        let app = XCUIApplication()
        app.launch()
        let button = app.buttons["check-eligibility"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        let label = app.staticTexts["eligibility-result"]
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertEqual(label.label, "denied/allowed")
    }

    @MainActor
    func testDiscountFlow() {
        let app = XCUIApplication()
        app.launch()
        let button = app.buttons["check-discount"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        let label = app.staticTexts["discount-status"]
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        XCTAssertEqual(label.label, "checked")
    }
}
