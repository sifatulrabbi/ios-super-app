import XCTest

final class IOSSuperAppUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAppLaunches() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testFirstPINMustMatchBeforeHomeOpens() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-pin-flow"]
        app.launch()

        app.buttons["Sign in or create account"].tap()
        let entry = app.secureTextFields["pinEntry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        entry.typeText("004286")
        app.buttons["pinSubmit"].tap()

        XCTAssertTrue(app.staticTexts["Confirm your app PIN"].waitForExistence(timeout: 5))
        entry.tap()
        entry.typeText("004287")
        app.buttons["pinSubmit"].tap()
        XCTAssertTrue(app.staticTexts["PINs did not match. Try again."].exists)
        XCTAssertFalse(app.staticTexts["Workspace ready"].exists)

        entry.tap()
        entry.typeText("004286")
        app.buttons["pinSubmit"].tap()
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
