import XCTest

final class IOSSuperAppUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAppLaunches() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-reset"]
        app.launch()
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testFirstPINMustMatchBeforeHomeOpens() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-reset"]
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
    func testForceQuitRelaunchRequiresPINEvenOfflineAndCorrectPINOpensHome() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()

        XCTAssertTrue(app.staticTexts["Enter your app PIN"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Workspace ready"].exists)
        enterUnlockPIN(app, "004287")
        XCTAssertTrue(app.staticTexts["Incorrect PIN. Try again."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Workspace ready"].exists)

        enterUnlockPIN(app, "004286")
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testLockoutSurvivesForceQuitAndThenExpires() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Enter your app PIN"].waitForExistence(timeout: 10))

        for _ in 1...4 {
            enterUnlockPIN(app, "999999")
            XCTAssertTrue(app.staticTexts["Incorrect PIN. Try again."].waitForExistence(timeout: 10))
        }
        enterUnlockPIN(app, "999999")
        XCTAssertTrue(app.staticTexts["Too many attempts. Try again in 30 seconds."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["unlockSubmit"].isEnabled)
        let lockedAt = Date()

        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Enter your app PIN"].waitForExistence(timeout: 10))
        let feedback = app.staticTexts["unlockFeedback"]
        XCTAssertTrue(feedback.waitForExistence(timeout: 10))
        XCTAssertTrue(feedback.label.hasPrefix("Too many attempts."), feedback.label)
        XCTAssertFalse(app.buttons["unlockSubmit"].isEnabled)
        XCTAssertFalse(app.secureTextFields["unlockPINEntry"].isEnabled)

        // The gate re-enables itself once the lockout runs out.
        let remaining = 31 - Date().timeIntervalSince(lockedAt)
        XCTAssertTrue(app.buttons["unlockSubmit"].wait(for: \.isEnabled, toEqual: true, timeout: max(remaining, 0) + 10))
        XCTAssertFalse(feedback.exists)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func createFirstPIN(_ app: XCUIApplication, pin: String) {
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-reset"]
        app.launch()
        app.buttons["Sign in or create account"].tap()
        let entry = app.secureTextFields["pinEntry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        for _ in 1...2 {
            entry.tap()
            entry.typeText(pin)
            app.buttons["pinSubmit"].tap()
        }
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 10))
    }

    @MainActor
    private func enterUnlockPIN(_ app: XCUIApplication, _ pin: String) {
        let entry = app.secureTextFields["unlockPINEntry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        entry.typeText(pin)
        app.buttons["unlockSubmit"].tap()
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
