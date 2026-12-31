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
        // ISA-88: a mismatch starts over at Create, so a new PIN typed twice is the one saved.
        XCTAssertTrue(app.staticTexts["Create your app PIN"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["PINs did not match. Create your PIN again."].exists)
        XCTAssertFalse(app.staticTexts["Workspace ready"].exists)

        entry.tap()
        entry.typeText("135790")
        app.buttons["pinSubmit"].tap()
        XCTAssertTrue(app.staticTexts["Confirm your app PIN"].waitForExistence(timeout: 5))
        entry.tap()
        entry.typeText("135790")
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

    /// ISA-41: Forgot PIN from a locked-out gate replaces only the PIN; the fixture's private data is still there.
    @MainActor
    func testForgotPINFromALockoutReplacesThePINAndKeepsModuleData() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        let count = app.staticTexts["fixtureCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        app.buttons["fixtureIncrement"].tap()
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(count, "Count: 2"))

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow"]
        app.launch()
        for _ in 1...5 { enterUnlockPIN(app, "999999") }
        XCTAssertTrue(app.staticTexts["Too many attempts. Try again in 30 seconds."].waitForExistence(timeout: 10))

        app.buttons["forgotPIN"].tap()
        // Nothing is requested until the confirm step's Request; the code comes from the operator, not an email.
        XCTAssertTrue(waitForLabel(app.staticTexts["pinRecoveryConfirmText"], "Request a recovery code?"))
        XCTAssertEqual(app.buttons["pinRecoveryConfirmSend"].label, "Request")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "fixture@example.com")).firstMatch.exists, "Forgot PIN names no email address")
        XCTAssertFalse(app.textFields["recoveryCodeEntry"].exists)
        app.buttons["pinRecoveryConfirmSend"].tap()
        let code = app.textFields["recoveryCodeEntry"]
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Ask the operator for your code, then enter it here"].exists)
        XCTAssertEqual(app.buttons["recoverySendNewCode"].label, "Request a new code")
        code.tap()
        code.typeText("000000")
        app.buttons["recoveryCodeSubmit"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["recoveryFeedback"], "That code is incorrect. Try again."))
        code.tap()
        code.typeText("123456")
        app.buttons["recoveryCodeSubmit"].tap()

        let newPIN = app.secureTextFields["recoveryPINEntry"]
        XCTAssertTrue(newPIN.waitForExistence(timeout: 10))
        newPIN.tap()
        newPIN.typeText("551177")
        app.buttons["recoveryPINSubmit"].tap()
        XCTAssertTrue(app.staticTexts["Confirm your new app PIN"].waitForExistence(timeout: 5))
        newPIN.tap()
        newPIN.typeText("551177")
        app.buttons["recoveryPINSubmit"].tap()

        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 10))
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 2"), "Recovery keeps module data")

        // The new PIN is the one saved: the old one no longer opens the gate.
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(app.staticTexts["Incorrect PIN. Try again."].waitForExistence(timeout: 10))
        enterUnlockPIN(app, "551177")
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 10))
    }

    /// ISA-59: VoiceOver hears each wrong PIN, the lockout and Forgot PIN's errors as they appear, never the digits.
    /// A UI test can't hear VoiceOver, so UI-test mode shows every announcement in `uiTestAnnouncements`: its label is
    /// the count and the latest, its value the whole list.
    @MainActor
    func testTheGateAnnouncesEachWrongPINTheLockoutAndForgotPINErrorsWithoutTheDigits() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Enter your app PIN"].waitForExistence(timeout: 10))
        let announced = app.staticTexts["uiTestAnnouncements"]
        XCTAssertFalse(announced.exists, "Opening the gate announces nothing")

        enterUnlockPIN(app, "999999")
        XCTAssertTrue(waitForLabel(announced, "1: Incorrect PIN. Try again."))
        // The same message again is a new announcement, not a re-render.
        enterUnlockPIN(app, "999998")
        XCTAssertTrue(waitForLabel(announced, "2: Incorrect PIN. Try again."))
        for pin in ["999997", "999996", "999995"] { enterUnlockPIN(app, pin) }
        XCTAssertTrue(waitForLabel(announced, "5: Too many attempts. Try again in 30 seconds."))

        app.buttons["forgotPIN"].tap()
        XCTAssertTrue(app.buttons["pinRecoveryConfirmSend"].waitForExistence(timeout: 5))
        app.buttons["pinRecoveryConfirmSend"].tap()
        let code = app.textFields["recoveryCodeEntry"]
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        code.tap()
        code.typeText("000000")
        app.buttons["recoveryCodeSubmit"].tap()
        XCTAssertTrue(waitForLabel(announced, "6: That code is incorrect. Try again."))

        let all = announced.value as? String ?? ""
        XCTAssertEqual(all.components(separatedBy: "\n").count, 6, all)
        for typed in ["999999", "999998", "999997", "999996", "999995", "000000", "004286"] {
            XCTAssertFalse(all.contains(typed), "An announcement repeats \(typed): \(all)")
        }
    }

    @MainActor
    private func createFirstPIN(_ app: XCUIApplication, pin: String, extraArguments: [String] = []) {
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-reset"] + extraArguments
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
    func testFixtureUsesShellSettingsTheCapabilityBusBadgesAndReturnHome() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        // A shell-owned setting, changed in the central Settings screen, changes how much Add adds and survives a relaunch.
        setFixtureCountByTen(app)
        openFixture(app)
        let add = app.buttons["fixtureIncrement"]
        XCTAssertTrue(waitForLabel(add, "Add 10"))
        add.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 10"))

        // The fixture calls its own fixture.echo capability through the shell's bus.
        app.buttons["fixturePing"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureReply"], "Fixture heard: ping 10"))

        // The badge shows on the Home tile, and the module's Back to Home closes its screen.
        app.buttons["fixtureBadge"].tap()
        app.buttons["fixtureHome"].tap()
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 5))
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleBadge.dev.fixture"], "10 new"))

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.buttons["fixtureIncrement"], "Add 10"), "The setting is kept in shell.sqlite across a relaunch")
    }

    @MainActor
    func testFixtureStartsAfterUnlockAndItsPrivateDataSurvivesARelaunch() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        let status = app.staticTexts["moduleStatus.dev.fixture"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForLabel(status, "Ready"))

        openFixture(app)
        let count = app.staticTexts["fixtureCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForLabel(count, "Count: 0"), "The count loads off the main actor, so wait for it")
        app.buttons["fixtureIncrement"].tap()
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(count, "Count: 2"))

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Enter your app PIN"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["moduleStatus.dev.fixture"].exists, "No module before the PIN")
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 2"))
    }

    /// ISA-46: data a storage-version-1 fixture saved (a count of 7) goes through the real migrator on the first start,
    /// and the module then reads and writes the migrated data, across a relaunch.
    @MainActor
    func testTheFixtureMigratesItsVersionOneDataAndKeepsCountingOnIt() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-fixture-old-data"])
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        let count = app.staticTexts["fixtureCount"]
        XCTAssertTrue(waitForLabel(count, "Count: 7"), "The count from the v1 data shows")
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(count, "Count: 8"))

        // The same flag again: the seam never overwrites, so this shows the migrated data the module saved.
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline", "-ui-test-fixture-old-data"]
        app.launch()
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 8"))
    }

    @MainActor
    func testAFailedFixtureStaysOnHomeAndRetryRecoversIt() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-fixture-start", "failOnce"])
        let status = app.staticTexts["moduleStatus.dev.fixture"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForLabel(status, "Could not start"))
        XCTAssertFalse(app.buttons["moduleOpen.dev.fixture"].exists)

        app.buttons["moduleRetry.dev.fixture"].tap()
        XCTAssertTrue(waitForLabel(status, "Ready"))
        openFixture(app)
        XCTAssertTrue(app.staticTexts["fixtureCount"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testAHangingFixtureNeverHoldsBackHomeAndTimesOut() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-fixture-start", "hang", "-ui-test-startup-limit", "3"])
        let status = app.staticTexts["moduleStatus.dev.fixture"]
        XCTAssertTrue(status.waitForExistence(timeout: 10))
        XCTAssertEqual(status.label, "Starting…", "Home is already showing while the module is still starting")
        XCTAssertTrue(waitForLabel(status, "Took too long to start", timeout: 15))
        XCTAssertTrue(app.buttons["moduleRetry.dev.fixture"].exists)
    }

    @MainActor
    func testSettingsDisablesAndReenablesTheFixtureWithoutLosingItsData() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"))
        app.buttons["shellHome"].tap()

        app.buttons["shellSettings"].tap()
        let toggle = app.switches["moduleEnabled.dev.fixture"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.switches.firstMatch.tap()
        app.buttons["shellHome"].tap()
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["moduleStatus.dev.fixture"].waitForExistence(timeout: 2), "A disabled module leaves Home")

        app.buttons["shellSettings"].tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.switches.firstMatch.tap()
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"), "Disabling kept the module's data")
    }

    @MainActor
    func testTheShellBarStaysOnAModulesScreenAndHomeLeavesIt() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        XCTAssertTrue(app.buttons["shellSettings"].exists, "Settings is a fixed item on Home")
        XCTAssertTrue(app.buttons["shellNotifications"].exists, "Notifications is a fixed item on Home")

        openFixture(app)
        XCTAssertTrue(app.staticTexts["fixtureCount"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["shellHome"].isHittable)
        XCTAssertTrue(app.buttons["shellRecents"].isHittable)

        app.buttons["shellRecents"].tap()
        XCTAssertTrue(app.staticTexts["Recents"].waitForExistence(timeout: 5))
        app.buttons["shellHome"].tap()
        XCTAssertTrue(app.staticTexts["Workspace ready"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["fixtureCount"].exists, "Home leaves the module")
        XCTAssertFalse(app.buttons["shellBack"].isEnabled, "Back is dimmed on Home")
    }

    /// ISA-86: the floating bar shrinks to one round button in the bottom-right corner and expands again; a lock keeps
    /// it shrunk, and edge swipes still go Back while it is shrunk.
    @MainActor
    func testTheNavigationBarShrinksToOneButtonAndExpandsAgain() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        let home = app.buttons["shellHome"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        // Start on Settings, so a Back while shrunk has somewhere to go.
        app.buttons["shellSettings"].tap()
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 5))

        app.buttons["shellBarCollapse"].tap()
        let expand = app.buttons["shellBarExpand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 5), "Shrunk to one button")
        XCTAssertFalse(home.exists, "The bar's buttons are gone while it is shrunk")
        XCTAssertGreaterThan(expand.frame.minX, app.frame.midX, "The round button sits on the right")
        XCTAssertGreaterThan(expand.frame.minY, app.frame.height * 0.8, "and at the bottom")

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(expand.waitForExistence(timeout: 10), "A lock keeps it shrunk")
        swipeFromEdge(app, left: true)
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5), "A left-edge swipe still goes Back while shrunk")
        XCTAssertTrue(expand.exists, "and the bar stays shrunk")

        expand.tap()
        XCTAssertTrue(home.waitForExistence(timeout: 5), "Expanding brings the bar back")
        XCTAssertFalse(expand.exists)
        XCTAssertTrue(app.buttons["shellBarCollapse"].exists, "The full bar offers to shrink again")
    }

    // MARK: The navigation bar, Back and edge swipes (ISA-86)

    /// A swipe from the left or right edge of the screen, the way a finger does it: from the very edge, quickly.
    @MainActor
    private func swipeFromEdge(_ app: XCUIApplication, left: Bool) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.0 : 1.0, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.7 : 0.3, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
    }

    @MainActor
    private func screenTitle(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        app.staticTexts.matching(identifier: "screenTitle").matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    /// Back closes shell screens one at a time (Permissions, then Settings), then rests on Home, where it is dimmed.
    @MainActor
    func testBackGoesThroughShellScreensThenHomeWhereItIsDimmed() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        let back = app.buttons["shellBack"]
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        XCTAssertFalse(back.isEnabled, "Nothing to go back to on Home")

        app.buttons["shellSettings"].tap()
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 5))
        settingsRow(app, "settingsPermissions").tap()
        XCTAssertTrue(screenTitle(app, "Permissions").waitForExistence(timeout: 5))
        XCTAssertTrue(back.isEnabled)

        back.tap()
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 5), "Permissions goes back to Settings")
        back.tap()
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5), "Settings goes back to Home")
        XCTAssertTrue(waitFor(back) { !back.isEnabled }, "Dimmed on Home again")

        app.buttons["shellRecents"].tap()
        XCTAssertTrue(screenTitle(app, "Recents").waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5), "Recents goes back to Home")
    }

    /// A left-edge swipe is exactly the bar's Back.
    @MainActor
    func testALeftEdgeSwipeGoesBackLikeTheBarsBack() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(app.buttons["shellSettings"].waitForExistence(timeout: 10))
        app.buttons["shellSettings"].tap()
        settingsRow(app, "settingsPermissions").tap()
        XCTAssertTrue(screenTitle(app, "Permissions").waitForExistence(timeout: 5))

        swipeFromEdge(app, left: true)
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 5), "Permissions goes back to Settings")
        swipeFromEdge(app, left: true)
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5), "Settings goes back to Home")
        swipeFromEdge(app, left: false)
        XCTAssertTrue(screenTitle(app, "Home").exists, "A right-edge swipe on a shell screen does nothing")
    }

    /// Notes' buttons show in the bar only while its screen does, change with its sub-screen, and Back leaves the editor
    /// for the list (saving the note) before it leaves Notes.
    @MainActor
    func testNotesBarButtonsFollowItsScreenAndBackLeavesTheEditor() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        XCTAssertFalse(app.buttons["notesNew"].exists, "No module buttons on Home")
        openNotes(app)
        let new = app.buttons["notesNew"]
        XCTAssertTrue(new.waitForExistence(timeout: 10), "The list has New note in the bar")
        XCTAssertFalse(app.buttons["notesDelete"].exists)

        new.tap()
        let editor = app.textViews["notesEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["notesDelete"].waitForExistence(timeout: 5), "The editor adds Delete")
        XCTAssertTrue(new.exists, "and keeps New note")
        editor.tap()
        editor.typeText("Saved by Back")
        // The bar rides on a software keyboard, so Back stays in reach while typing.
        XCTAssertTrue(waitForHittable(app.buttons["shellBack"]))

        app.buttons["shellBack"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Saved by Back")).firstMatch.waitForExistence(timeout: 10), "The list shows the saved note")
        // The bar takes a screen's new buttons once the screen reports them, a frame after the screen itself changes.
        XCTAssertTrue(app.buttons["notesDelete"].waitForNonExistence(timeout: 2), "Delete left with the editor")

        app.buttons["shellBack"].tap()
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5), "At its root, Back leaves Notes")
        XCTAssertFalse(app.buttons["notesNew"].exists, "Notes' buttons left with its screen")
    }

    /// A lock builds Notes' screen again; its bar buttons and Back come back with it.
    @MainActor
    func testNotesEditorButtonsComeBackAfterALock() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        app.buttons["notesNew"].tap()
        XCTAssertTrue(app.buttons["notesDelete"].waitForExistence(timeout: 10))

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(app.buttons["notesDelete"].waitForExistence(timeout: 10), "Delete is back in the bar")
        XCTAssertTrue(app.buttons["notesNew"].exists)
        app.buttons["shellBack"].tap()
        XCTAssertTrue(screenTitle(app, "Notes").waitForExistence(timeout: 5), "Back is Notes' own again: the editor goes to the list")
    }

    /// Notes' delete confirmation (a popover on iOS 26) is presented over the shell, so the swipe guard refuses an edge
    /// swipe that starts while it shows: the swipe never runs Back. iOS closes the dialog on that touch, as on any touch
    /// outside it, and the delete never runs.
    @MainActor
    func testAnEdgeSwipeDoesNothingWhileNotesDeleteConfirmationShows() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        app.buttons["notesNew"].tap()
        let editor = app.textViews["notesEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("Kept under the dialog")
        // The bar rides on a software keyboard, so Delete stays in reach while typing.
        XCTAssertTrue(waitForHittable(app.buttons["notesDelete"]))
        app.buttons["notesDelete"].tap()
        let confirm = app.buttons["notesConfirmDelete"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))

        swipeFromEdge(app, left: true)

        XCTAssertTrue(confirm.waitForNonExistence(timeout: 5), "iOS closes the dialog on the touch")
        XCTAssertFalse(screenTitle(app, "Notes").waitForExistence(timeout: 2), "Back never ran: the list doesn't show")
        XCTAssertTrue(editor.exists, "Still in the editor")
        XCTAssertTrue(waitForValue(editor, "Kept under the dialog"), "with its text")

        // The note wasn't deleted: Back now saves it and the list shows it.
        app.buttons["shellBack"].tap()
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Kept under the dialog")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The note is still there")
    }

    /// The share sheet is a presented controller the swipe guard sees: an edge swipe while it shows never runs Back
    /// underneath it.
    @MainActor
    func testAnEdgeSwipeDoesNothingWhileASheetShows() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(app.buttons["shellSettings"].waitForExistence(timeout: 10))
        app.buttons["shellSettings"].tap()
        settingsRow(app, "settingsDiagnostics").tap()
        XCTAssertTrue(screenTitle(app, "Diagnostics").waitForExistence(timeout: 5))
        let export = app.buttons["diagnosticsExport"]
        XCTAssertTrue(waitFor(export) { export.isEnabled }, "Export is ready once the report is written")
        export.tap()
        let sheet = app.otherElements["ActivityListView"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "The share sheet shows")

        swipeFromEdge(app, left: true)

        XCTAssertFalse(screenTitle(app, "Settings").waitForExistence(timeout: 2), "Back never ran under the sheet")
        if sheet.exists { app.buttons["Close"].firstMatch.tap() }
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertTrue(screenTitle(app, "Diagnostics").waitForExistence(timeout: 5), "Diagnostics is still underneath")
        XCTAssertFalse(screenTitle(app, "Settings").exists)
    }

    /// Change B: pickers that would have pushed a list need no navigation stack. Auto-lock is a menu in Settings; Notes'
    /// sort is a segmented control in its settings and a menu in its list.
    @MainActor
    func testSettingsChangesAutoLockAndNotesSortWithoutANavigationStack() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        app.buttons["shellSettings"].tap()
        let autoLock = settingsRow(app, "settingsAutoLock")
        autoLock.tap()
        let fiveMinutes = app.buttons["After 5 minutes"]
        XCTAssertTrue(fiveMinutes.waitForExistence(timeout: 5), "The choices show as a menu")
        fiveMinutes.tap()
        XCTAssertTrue(waitFor(autoLock) { autoLock.label.contains("After 5 minutes") }, "Auto-lock: \(autoLock.label)")

        openNotesSettings(app)
        let sort = app.segmentedControls["notesSettingsSort"]
        XCTAssertTrue(sort.waitForExistence(timeout: 5))
        sort.buttons["Title"].tap()
        XCTAssertTrue(waitForSelected(sort.buttons["Title"]))
        app.buttons["shellBack"].tap()
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 5), "Back from Notes settings is Settings")
        _ = settingsRow(app, "settingsAutoLock")
        XCTAssertTrue(autoLock.label.contains("After 5 minutes"), "Still saved: \(autoLock.label)")

        app.buttons["shellHome"].tap()
        openNotes(app)
        let listSort = app.buttons["notesSort"]
        XCTAssertTrue(listSort.waitForExistence(timeout: 10))
        XCTAssertTrue(listSort.label.contains("Title"), "The list follows the setting: \(listSort.label)")
        listSort.tap()
        let lastChanged = app.buttons["Last changed"]
        XCTAssertTrue(lastChanged.waitForExistence(timeout: 5), "The list's sort is a menu too")
        lastChanged.tap()
        XCTAssertTrue(waitFor(listSort) { listSort.label.contains("Last changed") })
    }

    /// Found in the ISA-19 review: without the saved choices, Settings showed every module as off.
    @MainActor
    func testSettingsSaysItCannotReadModulesInsteadOfShowingThemOff() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-unreadable-module-state"])
        XCTAssertTrue(app.staticTexts["Could not load your modules"].waitForExistence(timeout: 15))

        app.buttons["shellSettings"].tap()
        XCTAssertTrue(app.staticTexts["Could not read which modules are on. Nothing was changed."].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["settingsReload"].exists)
        XCTAssertFalse(app.switches["moduleEnabled.dev.fixture"].exists, "No toggle that would wrongly show off")
    }

    /// Found in the ISA-19 review: switching to Recents left the module open behind it.
    @MainActor
    func testRecentsClosesTheOpenModuleScreen() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(app.staticTexts["fixtureCount"].waitForExistence(timeout: 5))

        app.buttons["shellRecents"].tap()
        XCTAssertTrue(app.staticTexts["Recents"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["fixtureCount"].exists)
    }

    @MainActor
    func testRecentsShowsTheSessionTitleReopensItAndClosingKeepsTheModule() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"))

        app.buttons["shellRecents"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["recentTitle.dev.fixture"], "Count: 1"))
        app.buttons["recentOpen.dev.fixture"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"), "Recents reopens the module")

        app.buttons["shellRecents"].tap()
        app.buttons["recentClose.dev.fixture"].tap()
        XCTAssertTrue(app.staticTexts["Nothing open"].waitForExistence(timeout: 5))
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"), "Closing the session keeps the module enabled")
    }

    @MainActor
    func testRecentsComeBackAfterARelaunchAndUnlock() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureIncrement"].tap()
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 2"))
        // The title is saved by a background writer; give it a moment before the force-quit, which a real user wouldn't do this fast.
        Thread.sleep(forTimeInterval: 1.5)

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        app.buttons["shellRecents"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["recentTitle.dev.fixture"], "Count: 2"))
    }

    @MainActor
    func testClearDataAsksFirstThenStartsTheFixtureOnEmptyDataAndDefaultSettings() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        setFixtureCountByTen(app)
        openFixture(app)
        // The step is read when the screen loads, so wait for it before adding.
        let add = app.buttons["fixtureIncrement"]
        XCTAssertTrue(waitForLabel(add, "Add 10"))
        add.tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 10"))
        app.buttons["shellHome"].tap()

        app.buttons["shellSettings"].tap()
        let clear = app.buttons["moduleClearData.dev.fixture"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        let alert = app.alerts["Clear Fixture data?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "There is no backup")).firstMatch.exists, "It says the data can't be recovered")
        alert.buttons["Cancel"].tap()
        app.buttons["shellHome"].tap()
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 10"), "Cancel changes nothing")
        app.buttons["shellHome"].tap()

        app.buttons["shellSettings"].tap()
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Clear data"].tap()
        XCTAssertTrue(app.buttons["moduleSettings.dev.fixture"].waitForExistence(timeout: 10), "Settings sees the fixture running again")
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 0"), "Its data is gone")
        XCTAssertTrue(waitForLabel(app.buttons["fixtureIncrement"], "Add 1"), "Its settings are back to the defaults")
    }

    /// ISA-68: a failed external cleanup used to be swallowed. Settings now says the rest wasn't removed, clearing again
    /// retries it and the message goes, and Diagnostics lists the failure once, by code.
    @MainActor
    func testAFailedExternalCleanupIsShownAndLoggedAndClearingAgainRetriesIt() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-fixture-cleanup", "failOnce"])
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        app.buttons["shellSettings"].tap()
        let clear = app.buttons["moduleClearData.dev.fixture"]
        let alert = app.alerts["Clear Fixture data?"]
        let problem = app.staticTexts["settingsProblem"]

        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Clear data"].tap()
        XCTAssertTrue(waitForLabel(problem, "Fixture data was cleared, but some of its data stored elsewhere on this iPhone could not be removed. Clear again to retry."))

        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: clear)], timeout: 10), .completed)
        clear.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Clear data"].tap()
        XCTAssertTrue(problem.waitForNonExistence(timeout: 10), "The retry succeeded, so the message is gone")

        settingsRow(app, "settingsDiagnostics").tap()
        let logged = app.staticTexts.matching(identifier: "diagnosticsRecentError").matching(NSPredicate(format: "label == %@", "module: external_cleanup_failed"))
        for _ in 0..<4 where !logged.firstMatch.exists { app.swipeUp() }
        XCTAssertTrue(logged.firstMatch.waitForExistence(timeout: 5), "The failure is listed under Recent errors")
        XCTAssertEqual(logged.count, 1, "Only the failed run is logged")
    }

    @MainActor
    func testTheFixturePostsANotificationAndHomeShowsTheUnreadCountUntilItIsRead() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        let tile = app.buttons["shellNotifications"]
        XCTAssertTrue(waitForValue(tile, ""), "No count while nothing is unread")
        openFixture(app)
        app.buttons["fixtureNotify"].tap()
        app.buttons["fixtureNotify"].tap()
        app.buttons["shellHome"].tap()

        XCTAssertTrue(waitForValue(tile, "2 unread"))
        tile.tap()
        XCTAssertTrue(app.staticTexts["The count is 0."].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts.matching(identifier: "notificationTitle").firstMatch.label, "Unread: Fixture count", "VoiceOver hears the unread state")
        XCTAssertEqual(app.buttons.matching(identifier: "notificationMarkRead").count, 2)
        app.buttons.matching(identifier: "notificationMarkRead").firstMatch.tap()
        XCTAssertTrue(app.buttons["notificationMarkUnread"].waitForExistence(timeout: 5))
        app.buttons["notificationMarkUnread"].tap()
        XCTAssertTrue(app.buttons["notificationMarkUnread"].waitForNonExistence(timeout: 5), "Marking unread again makes both unread")
        XCTAssertEqual(app.buttons.matching(identifier: "notificationMarkRead").count, 2)
        app.buttons.matching(identifier: "notificationMarkRead").firstMatch.tap()
        XCTAssertTrue(app.buttons["notificationMarkUnread"].waitForExistence(timeout: 5))

        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForValue(tile, "1 unread"))

        // History and read state are kept across a relaunch and unlock.
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForValue(app.buttons["shellNotifications"], "1 unread"), "Read state survives a relaunch")
    }

    @MainActor
    func testPermissionsSaysNotAskedWithoutPromptingAndTheFixtureAsksInContext() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openPermissions(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["permissionStatus.notifications"], "Not asked yet"))
        XCTAssertTrue(app.staticTexts["A module will ask when it needs it."].exists)
        XCTAssertFalse(app.buttons["permissionOpenSettings.notifications"].exists)

        app.buttons["shellHome"].tap()
        openFixture(app)
        app.buttons["fixtureAllowAlerts"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureAlertsStatus"], "Alerts: granted"))
        app.buttons["fixtureNotifyWithAlert"].tap()
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForValue(app.buttons["shellNotifications"], "1 unread"), "The in-app entry is made whether or not iOS shows it")

        openPermissions(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["permissionStatus.notifications"], "Allowed"))
    }

    @MainActor
    func testDeniedPermissionPointsToIOSSettingsAndKeepsInAppNotifications() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-notification-permission", "denied"])
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openPermissions(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["permissionStatus.notifications"], "Not allowed"))
        XCTAssertTrue(app.buttons["permissionOpenSettings.notifications"].exists)

        app.buttons["shellHome"].tap()
        openFixture(app)
        app.buttons["fixtureNotifyWithAlert"].tap()
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForValue(app.buttons["shellNotifications"], "1 unread"), "Denied iOS delivery never removes in-app history")
    }

    @MainActor
    func testGrantedPermissionShowsAllowedWithNoHintOrSettingsButton() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-notification-permission", "granted"])
        openPermissions(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["permissionStatus.notifications"], "Allowed"))
        XCTAssertFalse(app.buttons["permissionOpenSettings.notifications"].exists)
        XCTAssertFalse(app.staticTexts["A module will ask when it needs it."].exists)
    }

    @MainActor
    func testATappedNotificationWaitsForThePINThenOpensTheFixtureAtItsDestination() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureNotify"].tap()
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForValue(app.buttons["shellNotifications"], "1 unread"))

        // As if the iOS alert was tapped while the app wasn't running.
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline", "-ui-test-open-latest-notification"]
        app.launch()
        XCTAssertTrue(app.secureTextFields["unlockPINEntry"].waitForExistence(timeout: 10), "The PIN comes first")
        enterUnlockPIN(app, "004286")

        XCTAssertTrue(app.staticTexts["fixtureOpenedFromNotification"].waitForExistence(timeout: 15))
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForValue(app.buttons["shellNotifications"], ""), "Opening it marked it read")
    }

    @MainActor
    func testTappingAnEntryInTheNotificationCenterOpensItsModule() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureNotify"].tap()
        app.buttons["shellHome"].tap()

        app.buttons["shellNotifications"].tap()
        let entry = app.buttons["notificationOpen"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()

        XCTAssertTrue(app.staticTexts["fixtureOpenedFromNotification"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testAnEntryForADisabledModuleStaysInTheCenterWithANote() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureNotify"].tap()
        app.buttons["shellHome"].tap()
        app.buttons["shellSettings"].tap()
        let toggle = app.switches["moduleEnabled.dev.fixture"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.switches.firstMatch.tap()
        app.buttons["shellHome"].tap()

        app.buttons["shellNotifications"].tap()
        let entry = app.buttons["notificationOpen"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()

        XCTAssertTrue(app.staticTexts["notificationsNotice"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["notificationOpen"].exists, "The entry is still there")
    }

    @MainActor
    func testAFailedModuleOffersDiagnosticsAndClearDataOnItsTile() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-fixture-start", "failOnce"])
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Could not start"))
        XCTAssertTrue(app.buttons["moduleRetry.dev.fixture"].exists)
        XCTAssertTrue(app.buttons["moduleClearData.dev.fixture"].exists)
        // ISA-50: the recovery actions name their module, and every control on the failed tile is labeled.
        XCTAssertEqual(app.buttons["moduleRetry.dev.fixture"].label, "Retry Fixture")
        XCTAssertEqual(app.buttons["moduleDiagnostics.dev.fixture"].label, "Fixture diagnostics")
        assertEveryControlIsLabeled(app, on: "Home with a failed module")

        app.buttons["moduleDiagnostics.dev.fixture"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["diagnosticsHealth.dev.fixture"], "failed: startup_failed"))
        XCTAssertTrue(app.staticTexts["dev.fixture: startup_failed"].exists)
        XCTAssertTrue(app.buttons["diagnosticsExport"].waitForExistence(timeout: 5), "The report can be exported")
        let logged = app.staticTexts.matching(identifier: "diagnosticsRecentError").matching(NSPredicate(format: "label == %@", "module: startup_failed")).firstMatch
        for _ in 0..<4 where !logged.exists { app.swipeUp() }
        XCTAssertTrue(logged.waitForExistence(timeout: 5), "The failure was logged as a recent error")

        app.buttons["shellHome"].tap()
        app.buttons["moduleRetry.dev.fixture"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        XCTAssertFalse(app.buttons["moduleDiagnostics.dev.fixture"].exists, "A healthy tile has no recovery actions")
    }

    @MainActor
    func testDiagnosticsFromSettingsShowsTheAccountAndHealthyModules() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        app.buttons["shellSettings"].tap()
        settingsRow(app, "settingsDiagnostics").tap()

        XCTAssertTrue(waitForLabel(app.staticTexts["diagnosticsHealth.dev.fixture"], "ready"))
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "dev.fixture: ")).count, 0, "A healthy workspace lists no problems")
    }

    @MainActor
    func testAFailedShellMigrationShowsRecoveryAndRestoreReturnsToThePIN() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline", "-ui-test-shell-migration-fails"]
        app.launch()
        enterUnlockPIN(app, "004286")

        XCTAssertTrue(waitForLabel(app.staticTexts["setupFailureCode"], "Code: shell_migration_failed"))
        XCTAssertTrue(app.staticTexts["Nothing was deleted."].exists)
        XCTAssertTrue(app.buttons["setupRetry"].exists)
        XCTAssertTrue(app.buttons["setupExport"].waitForExistence(timeout: 5))
        let restore = app.buttons["setupRestore"]
        XCTAssertTrue(restore.exists, "The backup taken before the failed migration can be restored")

        restore.tap()
        let alert = app.alerts["Restore last backup?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Restore"].tap()

        XCTAssertTrue(app.secureTextFields["unlockPINEntry"].waitForExistence(timeout: 10), "Restoring goes back to the PIN, never straight in")
    }

    /// ISA-32: Immediately is the default, and a lock only hides the workspace. The module host keeps its state, so the
    /// fixture's screen is still open after unlock; a stop would have closed it and sent the tile back through Starting.
    @MainActor
    func testAutoLockImmediatelyIsTheDefaultAndUnlockReturnsToTheStillOpenModule() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        app.buttons["shellSettings"].tap()
        let picker = settingsRow(app, "settingsAutoLock")
        XCTAssertTrue(picker.label.contains("Immediately"), "Default: \(picker.label)")
        app.buttons["shellHome"].tap()

        openFixture(app)
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"))

        lockAndReturn(app)
        XCTAssertFalse(app.staticTexts["fixtureCount"].exists, "The gate hides the module")
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"), "The module's screen is still open after unlock")
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
    }

    /// ISA-32: unlocking comes back to the same shell screen and tab, and an alert the shell was showing never stays
    /// above the PIN gate.
    @MainActor
    func testALockKeepsTheShellScreenAndTabButClosesItsAlert() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        app.buttons["shellSettings"].tap()
        tapClearOfTheBar(settingsRow(app, "settingsSignOut"))
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))

        lockAndReturn(app)
        // Found here (ISA-32), older than it: the sign-out alert stayed above the gate, still tappable. A lock now closes it.
        XCTAssertFalse(app.alerts.firstMatch.exists, "No alert over the PIN gate")
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 10), "Settings is still open")

        // ISA-86: the shell's sub-screens are kept too. Before, Settings > Permissions came back as Settings.
        settingsRow(app, "settingsPermissions").tap()
        XCTAssertTrue(screenTitle(app, "Permissions").waitForExistence(timeout: 5))
        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(screenTitle(app, "Permissions").waitForExistence(timeout: 10), "Permissions is still open")
        app.buttons["shellBack"].tap()
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 5), "and Back still leads to Settings")

        app.buttons["shellRecents"].tap()
        XCTAssertTrue(screenTitle(app, "Recents").waitForExistence(timeout: 5))
        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(screenTitle(app, "Recents").waitForExistence(timeout: 10), "Recents is still selected")
    }

    /// ISA-32: a lock doesn't restart modules, so one that failed to start is still failed after unlock (no silent
    /// retry); its tile's Retry still recovers it.
    @MainActor
    func testAFailedModuleStaysFailedAcrossALockAndItsRetryStillWorks() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286", extraArguments: ["-ui-test-fixture-start", "failOnce"])
        let status = app.staticTexts["moduleStatus.dev.fixture"]
        XCTAssertTrue(waitForLabel(status, "Could not start"))

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(status, "Could not start"), "Unlocking didn't start it again")

        app.buttons["moduleRetry.dev.fixture"].tap()
        XCTAssertTrue(waitForLabel(status, "Ready"))
    }

    /// ISA-58: the shell tells a running module each time the app leaves and comes back. The default Immediately
    /// auto-lock puts up the PIN gate on every return, and the module still hears both: the lock only hides it. The counts
    /// belong to this fixture instance, so seeing them climb on the still-open screen also shows nothing restarted it.
    @MainActor
    func testTheFixtureHearsTheAppLeaveAndComeBackEvenBehindTheLock() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        let backgrounds = app.staticTexts["fixtureBackgroundCount"]
        let foregrounds = app.staticTexts["fixtureForegroundCount"]
        XCTAssertTrue(waitForLabel(backgrounds, "Background: 0"))
        XCTAssertTrue(waitForLabel(foregrounds, "Foreground: 0"))

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(backgrounds, "Background: 1"), backgrounds.label)
        XCTAssertTrue(waitForLabel(foregrounds, "Foreground: 1"), foregrounds.label)

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(backgrounds, "Background: 2"), backgrounds.label)
        XCTAssertTrue(waitForLabel(foregrounds, "Foreground: 2"), foregrounds.label)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureMemoryWarningCount"], "Memory: 0"), "No memory warning was sent")
    }

    /// ISA-67: a lock takes the shell off screen, so the module's screen is built again after unlock and any `@State` in it
    /// starts over. The fixture's screen model is held by the module instance, so what was typed and the ping reply are
    /// still there. Before ISA-67 the reply was lost. (The note field is new in ISA-67; a run with the field but the old
    /// model handling lost it too.)
    @MainActor
    func testTheFixturesScreenStateSurvivesALock() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixturePing"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureReply"], "Fixture heard: ping 0"))
        let note = app.textFields["fixtureNote"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        note.typeText("Draft before the lock")

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForValue(note, "Draft before the lock", timeout: 10), "Note after unlock: \(String(describing: note.value))")
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureReply"], "Fixture heard: ping 0"))
    }

    /// ISA-69: a Notes draft survives a lock and is saved. Notes keeps the open note and its draft in the module instance,
    /// so a lock (which builds the screen again) comes back to the editor with the text still there; a relaunch, which
    /// makes a new instance, lists the note. This doesn't tell the background save from the debounced one (either may
    /// write it here); the background save alone is proven by `goingToTheBackgroundSavesTheDraftAtOnce` in the package.
    @MainActor
    func testANotesDraftSurvivesALockAndIsSaved() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        let new = app.buttons["notesNew"]
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        new.tap()
        let editor = app.textViews["notesEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("Shopping list\nmilk")

        lockAndReturn(app)
        XCTAssertFalse(editor.exists, "The gate hides the note")
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForValue(editor, "Shopping list\nmilk", timeout: 10), "Draft after unlock: \(String(describing: editor.value))")

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Shopping list")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "The note was saved before the relaunch")
        saved.tap()
        XCTAssertTrue(waitForValue(app.textViews["notesEditor"], "Shopping list\nmilk", timeout: 10))
    }

    /// ISA-70: an open note names the session in Recents ("Editing: <first line>"), and back at the list the title goes.
    @MainActor
    func testANoteBeingEditedShowsInRecents() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        let new = app.buttons["notesNew"]
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        new.tap()
        let editor = app.textViews["notesEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("  Trip plan\nday one")

        app.buttons["shellRecents"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["recentTitle.core.notes"], "Editing: Trip plan"))
        app.buttons["recentOpen.core.notes"].tap()
        XCTAssertTrue(waitForValue(editor, "  Trip plan\nday one", timeout: 10), "Recents reopens the note")

        app.buttons["shellBack"].tap()
        XCTAssertTrue(screenTitle(app, "Notes").waitForExistence(timeout: 10))
        app.buttons["shellRecents"].tap()
        XCTAssertTrue(app.buttons["recentOpen.core.notes"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["recentTitle.core.notes"].exists, "Back at the list, the title is cleared")
    }

    /// ISA-86: the navigation bar is only a floating window. The editor spans the whole screen and runs behind it, and the
    /// bar rides on top of the keyboard while typing.
    @MainActor
    func testTheNoteEditorSpansTheScreenBehindTheShellBar() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        let new = app.buttons["notesNew"]
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        new.tap()
        let editor = app.textViews["notesEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        let bar = app.otherElements["shellNavigationBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(editor.frame.maxY, app.frame.maxY - 1, "The editor reaches the screen's bottom edge, behind the bar")

        editor.tap()
        editor.typeText("Under the keyboard")
        let keyboard = app.keyboards.firstMatch
        // `xcodebuild test` runs on a cloned simulator with a hardware keyboard connected, which keeps the software
        // keyboard below the screen (seen at y = 1000); the on-screen keyboard is checked by hand.
        XCTAssertTrue(bar.exists, "The bar stays while typing")
        if keyboard.exists, keyboard.frame.minY < app.frame.maxY {
            XCTAssertLessThanOrEqual(bar.frame.maxY, keyboard.frame.minY, "The bar rides on top of the keyboard")
        }
    }

    /// ISA-71: Settings > Notes changes the list. The sort and the preview line are shell-owned settings; the open list
    /// follows a save from Settings, and the list's own sort control writes the same setting, so Settings shows it.
    @MainActor
    func testNotesSettingsChangeTheSortAndPreviewOfTheList() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        addNote(app, "Apple\ncrisp and red")
        addNote(app, "Banana\nlong and yellow")
        let apple = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Apple")).firstMatch
        let banana = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Banana")).firstMatch
        XCTAssertTrue(apple.waitForExistence(timeout: 10))
        XCTAssertTrue(banana.waitForExistence(timeout: 10))
        XCTAssertLessThan(banana.frame.minY, apple.frame.minY, "Last changed first by default")
        XCTAssertTrue(apple.label.contains("crisp and red"), "Previews are on by default: \(apple.label)")

        openNotesSettings(app)
        let sort = app.segmentedControls["notesSettingsSort"]
        XCTAssertTrue(sort.waitForExistence(timeout: 5))
        XCTAssertTrue(sort.buttons["Last changed"].isSelected)
        sort.buttons["Title"].tap()
        XCTAssertTrue(waitForSelected(sort.buttons["Title"]))
        let preview = app.switches["notesSettingsPreview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForValue(preview, "1"))
        preview.switches.firstMatch.tap()
        XCTAssertTrue(waitForValue(preview, "0"))

        app.buttons["shellHome"].tap()
        openNotes(app)
        XCTAssertTrue(apple.waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor(apple) { apple.frame.minY < banana.frame.minY }, "Sorted by title now")
        XCTAssertTrue(waitFor(apple) { !apple.label.contains("crisp and red") }, "No preview now: \(apple.label)")
        XCTAssertTrue(app.buttons["notesSort"].label.contains("Title"), "The list's sort control shows the setting: \(app.buttons["notesSort"].label)")

        // The list's control writes the same setting, so Settings > Notes follows it.
        app.buttons["notesSort"].tap()
        let lastChanged = app.buttons["Last changed"]
        XCTAssertTrue(lastChanged.waitForExistence(timeout: 5))
        lastChanged.tap()
        XCTAssertTrue(waitFor(banana) { banana.frame.minY < apple.frame.minY }, "Last changed first again")
        openNotesSettings(app)
        XCTAssertTrue(sort.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForSelected(sort.buttons["Last changed"]), "Settings shows the list's choice")
        XCTAssertTrue(waitForValue(preview, "0"), "and keeps the preview off")
    }

    /// ISA-73: a leading swipe on a row pins the note: it moves above a newer note and reads as pinned. Unpinning puts
    /// it back in last-changed order.
    @MainActor
    func testPinningANoteMovesItToTheTopAndUnpinningPutsItBack() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        openNotes(app)
        addNote(app, "Older note")
        addNote(app, "Newer note")
        let older = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Older note")).firstMatch
        let newer = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Newer note")).firstMatch
        XCTAssertTrue(older.waitForExistence(timeout: 10))
        XCTAssertTrue(newer.waitForExistence(timeout: 10))
        XCTAssertLessThan(newer.frame.minY, older.frame.minY, "Last changed first before pinning")
        XCTAssertFalse(older.label.contains("Pinned"), older.label)

        older.swipeRight()
        let pin = app.buttons["Pin"]
        XCTAssertTrue(pin.waitForExistence(timeout: 5), "The swipe shows Pin")
        pin.tap()
        XCTAssertTrue(waitFor(older) { older.frame.minY < newer.frame.minY }, "The pinned note moved to the top")
        XCTAssertTrue(waitFor(older) { older.label.contains("Pinned") }, "The row reads as pinned: \(older.label)")

        older.swipeRight()
        let unpin = app.buttons["Unpin"]
        XCTAssertTrue(unpin.waitForExistence(timeout: 5), "A pinned note's swipe shows Unpin")
        unpin.tap()
        XCTAssertTrue(waitFor(newer) { newer.frame.minY < older.frame.minY }, "Back in last-changed order")
        XCTAssertTrue(waitFor(older) { !older.label.contains("Pinned") }, older.label)
    }

    /// ISA-72: the Fixture's "Save to Notes" calls Notes' CreateNote capability through the shell (the Fixture is the
    /// caller, as the Browser's "save page to note" will be; Notes provides it), and the note is in Notes' list with the
    /// source line after the text. The app has no hook to open a module at an arbitrary destination, so `note:<ulid>`
    /// routing is proven in unit tests and in NotesModuleShellTests, which hosts the real Notes view.
    @MainActor
    func testTheFixturesSaveToNotesMakesANoteThatNotesShows() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.notes"], "Ready"))
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        let field = app.textFields["fixtureNote"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        // Return ends editing, so a software keyboard goes away.
        field.typeText("Saved from Fixture\n")
        app.buttons["fixtureSaveToNotes"].tap()

        let saved = app.staticTexts["fixtureSavedNote"]
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "Problem: \(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Notes'")).allElementsBoundByIndex.map(\.label))")
        let prefix = "Saved to Notes: "
        XCTAssertTrue(saved.label.hasPrefix(prefix), saved.label)
        let noteID = String(saved.label.dropFirst(prefix.count))
        XCTAssertEqual(noteID.count, 26, "A ULID: \(noteID)")

        app.buttons["shellHome"].tap()
        openNotes(app)
        let row = app.buttons["notesRow.\(noteID)"]
        XCTAssertTrue(row.waitForExistence(timeout: 10), "The new note is in the list")
        XCTAssertTrue(row.label.contains("Saved from Fixture"), row.label)
        row.tap()
        XCTAssertTrue(waitForValue(app.textViews["notesEditor"], "Saved from Fixture\n\nhttps://example.com/fixture", timeout: 10))
    }

    /// Opens Settings from Home, then Settings > Notes, scrolling to it if the module rows are below the fold.
    @MainActor
    private func openNotesSettings(_ app: XCUIApplication) {
        app.buttons["shellHome"].tap()
        let settings = app.buttons["shellSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let link = app.buttons["moduleSettings.core.notes"]
        var swipes = 0
        while !(link.exists && link.isHittable), swipes < 5 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
    }

    /// Makes a note with `text` from the Notes list and goes back to the list, which saves it.
    @MainActor
    private func addNote(_ app: XCUIApplication, _ text: String) {
        let new = app.buttons["notesNew"]
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        new.tap()
        let editor = app.textViews["notesEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText(text)
        app.buttons["shellBack"].tap()
        // New note is in the bar in the editor too; the list's title says the editor closed.
        XCTAssertTrue(screenTitle(app, "Notes").waitForExistence(timeout: 10))
    }

    @MainActor
    private func waitForSelected(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "selected == true")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// Polls `condition` (a frame or label check no predicate covers) until it holds or `timeout` passes.
    @MainActor
    private func waitFor(_ element: XCUIElement, timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists, condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return element.exists && condition()
    }

    @MainActor
    private func openNotes(_ app: XCUIApplication) {
        let open = app.buttons["moduleOpen.core.notes"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
    }

    // MARK: Browser (ISA-74). Pages come from `LocalPageServer` on 127.0.0.1, so these need no internet.

    @MainActor
    private func openBrowser(_ app: XCUIApplication) {
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.browser"], "Ready"))
        let open = app.buttons["moduleOpen.core.browser"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
        // Tabs is enabled once the tabs are read, so the home screen or the page is on show.
        let tabs = app.buttons["browserTabs"]
        XCTAssertTrue(tabs.waitForExistence(timeout: 10))
        XCTAssertTrue(waitFor(tabs) { tabs.isEnabled }, "The Browser read its tabs")
    }

    /// Opens `url` in the selected tab: from the home screen's search field, else from the "i" sheet's address, cleared
    /// first. Presses Go.
    @MainActor
    private func browse(_ app: XCUIApplication, to url: URL) {
        let search = app.textFields["browserSearch"]
        if search.exists {
            search.tap()
            search.typeText(url.absoluteString + "\n")
            return
        }
        let field = openInfo(app)
        field.tap()
        let clear = app.buttons["browserInfoClear"]
        if clear.waitForExistence(timeout: 2) { clear.tap() }
        field.typeText(url.absoluteString + "\n")
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "Go closes the sheet")
    }

    /// Opens the "i" sheet and returns its address field.
    @MainActor
    private func openInfo(_ app: XCUIApplication) -> XCUIElement {
        let info = app.buttons["browserInfo"]
        XCTAssertTrue(waitFor(info) { info.isEnabled }, "\"i\" is enabled on a page")
        info.tap()
        let field = app.textFields["browserInfoURL"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "The sheet shows")
        return field
    }

    /// The selected tab's address, as the "i" sheet shows it; closes the sheet again.
    @MainActor
    private func assertAddress(_ app: XCUIApplication, _ url: URL, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let field = openInfo(app)
        XCTAssertTrue(waitForValue(field, url.absoluteString), "\(message) shows: \(String(describing: field.value))", file: file, line: line)
        app.buttons["browserInfoDone"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), file: file, line: line)
    }

    @MainActor
    private func webText(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.webViews.staticTexts[text]
    }

    /// ISA-86: a new Browser starts on its home screen, with "i" and Reload dimmed. Back goes a page back, then to the
    /// tab's home screen, then to the shell's Home; a right-edge swipe goes from home back to the page.
    @MainActor
    func testTheBrowserOpensALocalPageAndGoesBackAndForward() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        let search = app.textFields["browserSearch"]
        XCTAssertTrue(search.waitForExistence(timeout: 5), "A new Browser shows its home screen")
        XCTAssertFalse(app.buttons["browserInfo"].isEnabled, "No address to show at home")
        XCTAssertFalse(app.buttons["browserReload"].isEnabled, "Nothing to reload at home")
        XCTAssertFalse(app.textFields["browserAddress"].exists, "No address bar")

        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        XCTAssertTrue(search.waitForNonExistence(timeout: 5), "The page replaces the home screen")
        XCTAssertTrue(waitFor(app.buttons["browserReload"]) { app.buttons["browserReload"].isEnabled })
        let link = app.webViews.links["Go to page two"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15))
        assertAddress(app, server.url("/two"), "\"i\"")

        let back = app.buttons["shellBack"]
        back.tap()
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        back.tap()
        XCTAssertTrue(search.waitForExistence(timeout: 5), "Back from the first page shows the home screen")
        swipeFromEdge(app, left: false)
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15), "Forward from home shows the page again")
        back.tap()
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5), "At home, Back leaves the Browser")
    }

    /// The module instance holds the page (ISA-67's rule), so the lock's rebuild comes back to the same page and history.
    @MainActor
    func testTheBrowserKeepsItsPageAndHistoryAcrossALock() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        app.webViews.links["Go to page two"].tap()
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15))

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15), "The same page after unlock")
        assertAddress(app, server.url("/two"), "\"i\" after unlock")
        app.buttons["shellBack"].tap()
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15), "And the same history")
    }

    @MainActor
    func testTheBrowserShowsAFailureForAClosedPortAndTryAgainLoadsIt() throws {
        let first = try LocalPageServer()
        let port = first.port
        let address = first.url("/one")
        first.stop()
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)

        browse(app, to: address)
        XCTAssertTrue(waitForLabel(app.staticTexts["browserFailure"], "This site couldn't be reached.", timeout: 15))
        assertAddress(app, address, "\"i\" keeps the address that failed")

        // `stop()` returned only once the first listener let go of the port, so it binds again at once.
        let server = try LocalPageServer(port: port)
        defer { server.stop() }
        app.buttons["browserRetry"].tap()
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["browserFailure"].exists)
    }

    /// A module with text input must let the user put the keyboard away (AUTHORING), and the navigation bar rides on top of
    /// a software keyboard rather than leaving (ISA-86). The home screen's search field has Cancel; the "i" sheet's address
    /// has Done, and what was typed there goes when the sheet closes.
    @MainActor
    func testTheBrowserSearchAndInfoKeyboardsCanBeDismissed() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        let search = app.textFields["browserSearch"]
        let home = app.buttons["shellHome"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("not finished")
        let cancel = app.buttons["browserSearchCancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Searching offers Cancel")
        // `xcodebuild test` runs on a cloned simulator with a hardware keyboard connected, which keeps the software
        // keyboard below the screen (see `testTheNoteEditorSpansTheScreenBehindTheShellBar`).
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(home.exists, "The bar stays while typing")
        if keyboard.exists, keyboard.frame.minY < app.frame.maxY {
            XCTAssertLessThanOrEqual(home.frame.maxY, keyboard.frame.minY, "The bar rides on top of the keyboard")
        }

        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), "Cancel ends the search")
        XCTAssertTrue(home.exists, "The bar is still there")
        XCTAssertTrue(waitForValue(search, "Search or enter address"), "Cancel empties the field: \(String(describing: search.value))")

        let server = try LocalPageServer()
        defer { server.stop() }
        let pageOne = server.url("/one")
        browse(app, to: pageOne)
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        let field = openInfo(app)
        field.tap()
        field.typeText("not finished")
        XCTAssertTrue(waitFor(field) { (field.value as? String)?.contains("not finished") == true }, "Typed into the address")
        app.buttons["browserInfoDone"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "Done closes the sheet and its keyboard")
        assertAddress(app, pageOne, "What was typed went with the sheet; \"i\"")
    }

    /// Clear Data removes the account's WebKit store, so a cookie a page set is gone when the Browser runs again.
    @MainActor
    func testClearDataForTheBrowserRemovesItsCookies() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/set-cookie?name=isa74ui&value=before"))
        XCTAssertTrue(webText(app, "Cookie set").waitForExistence(timeout: 15))
        browse(app, to: server.url("/show-cookie"))
        XCTAssertTrue(webText(app, "Cookie: isa74ui=before").waitForExistence(timeout: 15))

        app.buttons["shellHome"].tap()
        app.buttons["shellSettings"].tap()
        let clear = app.buttons["moduleClearData.core.browser"]
        for _ in 0..<5 where !(clear.exists && clear.isHittable) { app.swipeUp() }
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        let alert = app.alerts["Clear Browser data?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Clear data"].tap()
        // The alert's button disables Clear before the alert goes away, and the clear enables it again only once its
        // outcome (a problem or none) is shown. So: alert gone, then Clear enabled, means the clear has finished.
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: clear)], timeout: 30), .completed, "The clear finished")
        XCTAssertFalse(app.staticTexts["settingsProblem"].exists, "The store was removed: no problem reported")

        app.buttons["shellHome"].tap()
        openBrowser(app)
        browse(app, to: server.url("/show-cookie"))
        XCTAssertTrue(webText(app, "Cookie: none").waitForExistence(timeout: 15), "The cookie went with the store")
    }

    // MARK: Browser tabs (ISA-75)

    /// Opens the tabs window and waits for it.
    @MainActor
    private func openTabsWindow(_ app: XCUIApplication) {
        app.buttons["browserTabs"].tap()
        XCTAssertTrue(app.buttons["browserCloseAll"].waitForExistence(timeout: 5), "The tabs window shows")
    }

    @MainActor
    private func waitForLabelPrefix(_ element: XCUIElement, _ prefix: String, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "label BEGINSWITH %@", prefix)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// "+" in the bar: a new tab on the home screen.
    @MainActor
    private func openNewTab(_ app: XCUIApplication) {
        app.buttons["browserNewTab"].tap()
        XCTAssertTrue(app.textFields["browserSearch"].waitForExistence(timeout: 5), "A new tab shows the home screen")
    }

    /// Two tabs: page one in the first, then page two in a new second tab, which is selected.
    @MainActor
    private func openTwoTabs(_ app: XCUIApplication, _ server: LocalPageServer) {
        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        openNewTab(app)
        browse(app, to: server.url("/two"))
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15))
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "2 tabs"))
    }

    /// ISA-86: the tabs window is a Browser screen. Each row is the tab's title and address; a tap goes to that tab, ×
    /// closes it, Back returns to the current tab, the bar holds only "+", and "Close all tabs" asks first, then leaves one
    /// tab on the home screen.
    @MainActor
    func testTheTabsWindowSwitchesClosesAndClosesAllAfterAsking() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "1 tab"))
        openTwoTabs(app, server)

        openTabsWindow(app)
        XCTAssertTrue(waitForLabelPrefix(app.buttons["browserTab.0"], "Page one"))
        XCTAssertTrue(app.buttons["browserTab.0"].label.contains(server.url("/one").absoluteString), "The row shows the address: \(app.buttons["browserTab.0"].label)")
        XCTAssertTrue(waitForLabelPrefix(app.buttons["browserTab.1"], "Page two"))
        XCTAssertTrue(app.buttons["browserTab.1"].isSelected, "The new tab is the selected one")
        XCTAssertTrue(app.buttons["browserNewTab"].exists, "The bar keeps \"+\"")
        XCTAssertFalse(app.buttons["browserInfo"].exists, "and only \"+\"")
        app.buttons["browserTab.0"].tap()
        XCTAssertTrue(app.buttons["browserCloseAll"].waitForNonExistence(timeout: 5), "Choosing a tab closes the window")
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))

        openTabsWindow(app)
        app.buttons["browserTabClose.0"].tap()
        XCTAssertTrue(app.buttons["browserTab.1"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(waitForLabelPrefix(app.buttons["browserTab.0"], "Page two"))
        app.buttons["shellBack"].tap()
        XCTAssertTrue(app.buttons["browserCloseAll"].waitForNonExistence(timeout: 5), "Back closes the window")
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15), "Closing the selected tab shows its neighbor")
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "1 tab"))

        openTabsWindow(app)
        app.buttons["browserTabClose.0"].tap()
        XCTAssertTrue(waitForLabelPrefix(app.buttons["browserTab.0"], "New Tab"), "Closing the last tab leaves one at home")
        app.buttons["shellBack"].tap()
        XCTAssertTrue(app.textFields["browserSearch"].waitForExistence(timeout: 5))

        // Close all: asks first; closing the question with a tap outside it (iOS 26 shows it as a popover with no
        // Cancel button) keeps every tab.
        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        openNewTab(app)
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "2 tabs"))
        openTabsWindow(app)
        app.buttons["browserCloseAll"].tap()
        let confirm = app.buttons.matching(identifier: "browserConfirmCloseAll")
        XCTAssertTrue(confirm.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Close all 2 tabs?"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        XCTAssertTrue(confirm.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["browserTab.1"].exists, "Closing the question keeps the tabs")
        app.buttons["browserCloseAll"].tap()
        XCTAssertTrue(confirm.firstMatch.waitForExistence(timeout: 5))
        // The popover lists the action twice (one copy is hidden); tap the one that takes a tap.
        let hittable = confirm.allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(hittable)
        hittable?.tap()
        XCTAssertTrue(app.textFields["browserSearch"].waitForExistence(timeout: 5), "One tab is left, on the home screen")
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "1 tab"))
    }

    /// ISA-86: the tabs window is the model's, not a sheet, so a lock's rebuild comes back to it.
    @MainActor
    func testTheTabsWindowSurvivesALock() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        openTabsWindow(app)

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")

        XCTAssertTrue(app.buttons["browserCloseAll"].waitForExistence(timeout: 10), "The tabs window is still there")
        app.buttons["shellBack"].tap()
        XCTAssertTrue(app.textFields["browserSearch"].waitForExistence(timeout: 5))
    }

    /// ISA-86: "i" shows the page's full address, copies it, and opens an edited one; a refused address keeps the sheet
    /// open with the reason.
    @MainActor
    func testTheBrowserInfoCopiesAndEditsTheAddress() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))

        let field = openInfo(app)
        XCTAssertTrue(waitForValue(field, server.url("/one").absoluteString))
        let copy = app.buttons["browserInfoCopy"]
        copy.tap()
        XCTAssertTrue(waitForLabel(copy, "Copied"), "Copy says so")

        field.tap()
        let clear = app.buttons["browserInfoClear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        field.typeText("javascript:alert(1)\n")
        XCTAssertTrue(app.staticTexts["browserRefused"].waitForExistence(timeout: 5), "A refused address says why")
        XCTAssertTrue(field.exists, "and keeps the sheet open")
        XCTAssertTrue(waitForValue(field, "javascript:alert(1)"), "with the address, to be fixed")
        if !clear.exists { field.tap() }
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        field.typeText(server.url("/two").absoluteString + "\n")
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "Go closes the sheet")
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15))
        app.buttons["shellBack"].tap()
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15), "The edited address loaded in the same tab")
    }

    /// ISA-86: while the page loads, a progress line sits at the very top of the page and Reload becomes Stop.
    @MainActor
    func testTheProgressLineAndStopShowWhileLoading() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/slow"))

        let progress = app.progressIndicators["browserProgress"]
        let stop = app.buttons["browserStop"]
        XCTAssertTrue(progress.waitForExistence(timeout: 10), "The progress line shows")
        XCTAssertTrue(stop.exists, "Stop replaces Reload")
        let webView = app.webViews.firstMatch
        XCTAssertLessThanOrEqual(abs(progress.frame.minY - webView.frame.minY), 2, "The line is at the page's very top")

        stop.tap()
        XCTAssertTrue(progress.waitForNonExistence(timeout: 10), "Stop ends the load")
        XCTAssertTrue(app.buttons["browserReload"].waitForExistence(timeout: 5))
    }

    /// ISA-86: the navigation bar only floats over the page, so the page's viewport is the whole screen down to its bottom
    /// edge: a fixed footer sits at the bottom of the screen, behind the bar, not on top of it.
    @MainActor
    func testThePageRunsBehindTheNavigationBar() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/tall"))
        XCTAssertTrue(webText(app, "Tall page").waitForExistence(timeout: 15))

        let bar = app.otherElements["shellNavigationBar"]
        let webView = app.webViews.firstMatch
        XCTAssertTrue(bar.exists)
        XCTAssertGreaterThanOrEqual(webView.frame.maxY, app.frame.maxY - 1, "The page reaches the screen's bottom edge")
        let footer = webText(app, "Fixed footer")
        XCTAssertTrue(footer.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(footer.frame.maxY, bar.frame.minY, "The viewport doesn't end at the bar: the footer is behind it")
    }

    /// The module instance holds every tab and its live page, so a lock's rebuild finds them with their history.
    @MainActor
    func testTheBrowserKeepsItsTabsAndPagesAcrossALock() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        app.webViews.links["Go to page two"].tap()
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15))
        openNewTab(app)
        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15), "The selected tab after unlock")
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "2 tabs"))
        openTabsWindow(app)
        app.buttons["browserTab.0"].tap()
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15), "The other tab's page")
        app.buttons["shellBack"].tap()
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15), "And its history")
    }

    /// The tabs are saved: after the app is ended, they come back with the same one selected, which loads its page, and
    /// Recents shows that tab's title.
    @MainActor
    func testTheBrowserRestoresItsTabsAfterARelaunch() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        openTwoTabs(app, server)
        // The trip to the background writes the tabs and the Recents title; the gate on return says it went.
        lockAndReturn(app)

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline"]
        app.launch()
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.browser"], "Ready"))
        app.buttons["shellRecents"].tap()
        let recentTitle = app.staticTexts["recentTitle.core.browser"]
        XCTAssertTrue(waitForLabel(recentTitle, "Page two"), "Recents shows: \(recentTitle.exists ? recentTitle.label : "no title")")
        app.buttons["recentOpen.core.browser"].tap()
        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15), "The selected tab loads its saved page")
        assertAddress(app, server.url("/two"), "\"i\" after a relaunch")
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "2 tabs"))
        openTabsWindow(app)
        XCTAssertTrue(waitForLabelPrefix(app.buttons["browserTab.0"], "Page one"))
        app.buttons["browserTab.0"].tap()
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15), "The other tab loads when shown")
    }

    /// Closing the Browser in Recents frees its pages but keeps its tabs: opening it again shows them.
    @MainActor
    func testClosingTheBrowserInRecentsKeepsItsTabs() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        openTwoTabs(app, server)

        app.buttons["shellRecents"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["recentTitle.core.browser"], "Page two"))
        app.buttons["recentClose.core.browser"].tap()
        XCTAssertTrue(app.staticTexts["recentTitle.core.browser"].waitForNonExistence(timeout: 5))
        app.buttons["shellHome"].tap()
        openBrowser(app)

        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15), "The selected tab, loaded again")
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "2 tabs"))
        openTabsWindow(app)
        XCTAssertTrue(waitForLabelPrefix(app.buttons["browserTab.0"], "Page one"))
    }

    /// ISA-90: a page's sound plays on when the user leaves the Browser for the shell's Home, and when they leave the app
    /// and come back to the PIN gate; Back to the tab's home screen still pauses it. The page's own status line says what
    /// it heard: a pause on the way out would have turned it to "Sound: paused".
    @MainActor
    func testTheBrowserKeepsPlayingAfterLeavingItAndTheAppAndPausesAtTheTabsHome() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/sound"))
        let play = app.webViews.buttons["Play sound"]
        XCTAssertTrue(play.waitForExistence(timeout: 15))
        play.tap()
        let playing = webText(app, "Sound: playing")
        let paused = webText(app, "Sound: paused")
        XCTAssertTrue(playing.waitForExistence(timeout: 10), "The sound started")

        app.buttons["shellHome"].tap()
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5))
        openBrowser(app)
        XCTAssertTrue(playing.waitForExistence(timeout: 10), "Still playing after the shell's Home")
        XCTAssertFalse(paused.waitForExistence(timeout: 3), "Never paused on the way out")

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(playing.waitForExistence(timeout: 15), "Still playing after leaving the app and the PIN gate")
        XCTAssertFalse(paused.waitForExistence(timeout: 3), "Never paused while away")

        app.buttons["shellBack"].tap()
        XCTAssertTrue(app.textFields["browserSearch"].waitForExistence(timeout: 5), "Back from the first page shows the tab's home")
        swipeFromEdge(app, left: false)
        XCTAssertTrue(paused.waitForExistence(timeout: 10), "The tab's home screen paused it")
    }

    /// ISA-57: another module calls the Browser's OpenURL (the Fixture's "Open in Browser"), and the Browser shows itself on
    /// a new tab with that page, over the Fixture. Back goes through the tab's home screen to the shell's Home. (The stack
    /// is already empty here, the Fixture having opened from Home, so this doesn't prove ShellView's `onChange` empties it.)
    @MainActor
    func testAnotherModuleOpensAPageInANewBrowserTabAndTheBrowserShowsIt() throws {
        let server = try LocalPageServer()
        defer { server.stop() }
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        openBrowser(app)
        browse(app, to: server.url("/one"))
        XCTAssertTrue(webText(app, "Page one").waitForExistence(timeout: 15))
        app.buttons["shellHome"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        let field = app.textFields["fixtureNote"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(server.url("/two").absoluteString + "\n")
        app.buttons["fixtureOpenInBrowser"].tap()

        XCTAssertTrue(webText(app, "Page two").waitForExistence(timeout: 15), "The Browser shows the new tab's page")
        XCTAssertTrue(waitForValue(app.buttons["browserTabs"], "2 tabs"), "A new tab, beside the one on page one")
        assertAddress(app, server.url("/two"), "\"i\"")
        let back = app.buttons["shellBack"]
        back.tap()
        XCTAssertTrue(app.textFields["browserSearch"].waitForExistence(timeout: 5), "The new tab has no page before it")
        back.tap()
        XCTAssertTrue(screenTitle(app, "Home").waitForExistence(timeout: 5), "Back ends on the shell's Home")
    }

    /// ISA-76: Settings > Browser picks the search engine, DuckDuckGo by default, and the choice is kept. (Where a search
    /// goes is checked in the Browser's package tests; a real search needs the internet.)
    @MainActor
    func testBrowserSettingsChooseTheSearchEngine() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.browser"], "Ready"))
        app.buttons["shellSettings"].tap()
        let link = app.buttons["moduleSettings.core.browser"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(screenTitle(app, "Browser").waitForExistence(timeout: 5))
        let duckDuckGo = app.buttons["DuckDuckGo"]
        let google = app.buttons["Google"]
        XCTAssertTrue(duckDuckGo.waitForExistence(timeout: 5))
        XCTAssertTrue(waitForSelected(duckDuckGo), "DuckDuckGo by default")

        google.tap()
        XCTAssertTrue(waitForSelected(google))
        app.buttons["shellBack"].tap()
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(waitForSelected(app.buttons["Google"]), "The choice was saved")
        XCTAssertFalse(app.buttons["DuckDuckGo"].isSelected)
    }

    /// With nothing saved the Terminal asks for its server and token, refuses an address that isn't a WebSocket's, and
    /// keeps what was typed across a lock. No server runs here, so a save only shows that it tries to connect.
    @MainActor
    func testTheTerminalAsksForItsServerAndTokenThenConnects() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.core.terminal"], "Ready"))
        app.buttons["moduleOpen.core.terminal"].tap()
        let address = app.textFields["terminalServerURL"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        address.tap()
        address.typeText("http://127.0.0.1:1")
        app.buttons["terminalSave"].tap()
        XCTAssertTrue(app.staticTexts["terminalProblem"].waitForExistence(timeout: 5))

        lockAndReturn(app)
        enterUnlockPIN(app, "004286")
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertEqual(address.value as? String, "http://127.0.0.1:1")
        XCTAssertTrue(app.staticTexts["terminalNotSaved"].exists, "What is only typed doesn't pass for what is saved")

        address.tap()
        address.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 18) + "ws://127.0.0.1:1/v1/terminal")
        let token = app.secureTextFields["terminalToken"]
        token.tap()
        token.typeText("test-token")
        app.buttons["terminalSave"].tap()
        XCTAssertTrue(app.staticTexts["terminalStatus"].waitForExistence(timeout: 10), "The form gives way to the terminal")
        let grid = app.descendants(matching: .any)["terminalView"]
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(grid.frame.maxY, app.otherElements["shellNavigationBar"].frame.minY, "The last rows, where the prompt is, are above the bar")
        XCTAssertTrue(app.buttons["terminalReconnect"].waitForExistence(timeout: 20), "Nothing listens there, and the user can try again")

        let savePassword = app.buttons["Not Now"]
        XCTAssertFalse(savePassword.waitForExistence(timeout: 4), "iOS's Save Password? must not come: the token stays out of Passwords")
        app.buttons["shellHome"].tap()
        app.buttons["shellSettings"].tap()
        settingsRow(app, "moduleSettings.core.terminal").tap()
        XCTAssertTrue(address.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["terminalDiscard"].exists)
        address.tap()
        address.typeText("/abandoned")
        XCTAssertTrue(app.staticTexts["terminalNotSaved"].waitForExistence(timeout: 5))
        app.buttons["terminalDiscard"].tap()
        XCTAssertTrue(app.staticTexts["terminalNotSaved"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(address.value as? String, "ws://127.0.0.1:1/v1/terminal")

        token.tap()
        token.typeText("another-token")
        XCTAssertTrue(app.staticTexts["terminalTokenNotSaved"].waitForExistence(timeout: 5))
        app.buttons["shellBack"].tap()
        XCTAssertFalse(savePassword.waitForExistence(timeout: 4), "Nor for one that is only typed")
        settingsRow(app, "moduleSettings.core.terminal").tap()
        XCTAssertTrue(token.waitForExistence(timeout: 5))
        XCTAssertEqual((token.value as? String)?.count, "another-token".count, "What was typed is still there, as dots")
    }

    /// Leaves the app and comes back with the default Immediately auto-lock, so the PIN gate shows.
    @MainActor
    private func lockAndReturn(_ app: XCUIApplication) {
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.secureTextFields["unlockPINEntry"].waitForExistence(timeout: 10), "Leaving the app locked it")
    }

    @MainActor
    func testSigningOutAndKeepingDataThenSigningInAgainAsksForTheSamePINAndKeepsTheData() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"))
        app.buttons["shellHome"].tap()

        signOut(app, keep: true)
        let account = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accountOpen.")).firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 10), "The account is remembered")
        XCTAssertTrue(account.label.contains("fixture@example.com"), "The picker names the account by its email: \(account.label)")
        account.tap()

        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"), "The data was kept")
    }

    /// ISA-42: a session ended for good, found by Home's session check, returns to sign-in keeping the data. The first
    /// launch leaves a count in the fixture; the second (with the seam) restores the saved session, so the check is the
    /// first bootstrap and is refused.
    @MainActor
    func testAnEndedSessionReturnsToSignInAndTheSameAccountUnlocksWithItsPINAndData() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        app.buttons["fixtureIncrement"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"))

        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-session-rejected"]
        app.launch()
        enterUnlockPIN(app, "004286")

        let notice = app.staticTexts["sessionEndedNotice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10), "Home's session check ended the session")
        XCTAssertEqual(notice.label, "Your session ended. Sign in again.")
        // ISA-59: nobody asked for this screen, so VoiceOver hears why it appeared.
        XCTAssertTrue(waitForLabel(app.staticTexts["uiTestAnnouncements"], "1: Your session ended. Sign in again."))
        app.buttons["Sign in"].tap()

        enterUnlockPIN(app, "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        openFixture(app)
        XCTAssertTrue(waitForLabel(app.staticTexts["fixtureCount"], "Count: 1"), "The data was kept")
    }

    @MainActor
    func testErasingAnAccountFromThePickerStartsOverWithANewPIN() throws {
        let app = XCUIApplication()
        createFirstPIN(app, pin: "004286")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        signOut(app, keep: true)

        let erase = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accountErase.")).firstMatch
        XCTAssertTrue(erase.waitForExistence(timeout: 10))
        erase.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.label.hasPrefix("Erase fixture@example.com"), alert.label)
        alert.buttons["Erase"].tap()

        let signIn = app.buttons["Sign in or create account"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 10), "No remembered accounts are left")
        signIn.tap()
        XCTAssertTrue(app.secureTextFields["pinEntry"].waitForExistence(timeout: 10), "A new PIN is created for the fresh account")
    }

    /// Taps a full-width row near its top-leading corner. Scrolling can leave a row at the bottom partly under the floating
    /// navigation bar, which then takes a tap at the row's middle (seen with Sign out once Settings gained the Browser's
    /// row: the row at y 759–811, the bar's Home at y 788); the bar is centered and starts lower, so this corner is clear.
    @MainActor
    private func tapClearOfTheBar(_ row: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.2)).tap()
    }

    @MainActor
    private func signOut(_ app: XCUIApplication, keep: Bool) {
        app.buttons["shellSettings"].tap()
        tapClearOfTheBar(settingsRow(app, "settingsSignOut"))
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons[keep ? "Sign out, keep data on this iPhone" : "Sign out and erase this account's data…"].tap()
    }

    /// A row of Settings, scrolled into view: the module list alone fills the first screen, and a row that is off screen
    /// doesn't exist yet.
    @MainActor
    private func settingsRow(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        XCTAssertTrue(app.buttons["shellBack"].waitForExistence(timeout: 5))
        let row = app.buttons[identifier]
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Settings has no \(identifier)")
        return row
    }

    @MainActor
    private func openPermissions(_ app: XCUIApplication) {
        app.buttons["shellSettings"].tap()
        settingsRow(app, "settingsPermissions").tap()
    }

    @MainActor
    private func setFixtureCountByTen(_ app: XCUIApplication) {
        app.buttons["shellSettings"].tap()
        let link = app.buttons["moduleSettings.dev.fixture"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let toggle = app.switches["fixtureCountByTen"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(waitForValue(toggle, "1"))
        app.buttons["shellHome"].tap()
    }

    @MainActor
    private func waitForValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor
    private func openFixture(_ app: XCUIApplication) {
        let open = app.buttons["moduleOpen.dev.fixture"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.tap()
    }

    /// Waits until `element` is on screen and can take a tap, for a control that moves or comes back with an animation.
    @MainActor
    private func waitForHittable(_ element: XCUIElement, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "hittable == true")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    @MainActor
    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    /// ISA-50: every shell screen is usable with VoiceOver. On each one, every button, text field and secure field that
    /// can be touched has a label, and the PIN fields say how many digits are typed, never which.
    @MainActor
    func testEveryShellScreenLabelsItsControlsAndPINFieldsCountDigits() throws {
        // Report every unlabeled control in one run, not just the first.
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-reset"]
        app.launch()

        // Sign-in, then PIN creation and confirmation.
        XCTAssertTrue(app.buttons["Sign in or create account"].waitForExistence(timeout: 10))
        assertEveryControlIsLabeled(app, on: "sign-in")
        app.buttons["Sign in or create account"].tap()
        let entry = app.secureTextFields["pinEntry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        entry.typeText("00428")
        assertPINValue(entry, typed: "00428", count: 5)
        assertEveryControlIsLabeled(app, on: "create PIN")
        entry.typeText("6")
        app.buttons["pinSubmit"].tap()
        XCTAssertTrue(app.staticTexts["Confirm your app PIN"].waitForExistence(timeout: 5))
        assertPINValue(entry, typed: "", count: 0)
        assertEveryControlIsLabeled(app, on: "confirm PIN")
        entry.tap()
        entry.typeText("004286")
        app.buttons["pinSubmit"].tap()

        // Home: the tiles read as what they open, without their icon names.
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))
        assertEveryControlIsLabeled(app, on: "Home")
        XCTAssertEqual(app.buttons["shellSettings"].label, "Settings")
        XCTAssertEqual(app.buttons["shellNotifications"].label, "Notifications")
        XCTAssertEqual(app.buttons["shellHome"].label, "Home")
        XCTAssertEqual(app.buttons["shellRecents"].label, "Recents")
        XCTAssertEqual(app.buttons["shellBack"].label, "Back")
        XCTAssertEqual(app.buttons["moduleOpen.dev.fixture"].label, "Open Fixture")
        XCTAssertTrue(app.buttons["shellHome"].isSelected, "VoiceOver hears which tab shows")
        XCTAssertFalse(app.buttons["shellRecents"].isSelected)

        // Settings, a module's own settings, Permissions and Diagnostics.
        app.buttons["shellSettings"].tap()
        XCTAssertTrue(screenTitle(app, "Settings").waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Settings")
        app.swipeUp()
        assertEveryControlIsLabeled(app, on: "Settings, scrolled")
        app.swipeDown()
        app.buttons["moduleSettings.dev.fixture"].tap()
        XCTAssertTrue(app.switches["fixtureCountByTen"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Fixture settings")
        app.buttons["shellBack"].tap()
        settingsRow(app, "settingsPermissions").tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["permissionStatus.notifications"], "Not asked yet"))
        assertEveryControlIsLabeled(app, on: "Permissions")
        app.buttons["shellBack"].tap()
        settingsRow(app, "settingsDiagnostics").tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["diagnosticsHealth.dev.fixture"], "ready"))
        XCTAssertTrue(app.buttons["diagnosticsExport"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Diagnostics")
        app.buttons["shellHome"].tap()

        // The Notification Center, empty and with an entry.
        app.buttons["shellNotifications"].tap()
        XCTAssertTrue(app.staticTexts["No notifications yet"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Notifications, empty")
        app.buttons["shellHome"].tap()
        openFixture(app)
        app.buttons["fixtureNotify"].tap()
        app.buttons["shellHome"].tap()
        app.buttons["shellNotifications"].tap()
        XCTAssertTrue(app.buttons["notificationMarkRead"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Notifications")
        XCTAssertEqual(app.buttons["notificationMarkRead"].label, "Mark Fixture count as read")

        // Recents, with the fixture's session.
        app.buttons["shellRecents"].tap()
        XCTAssertTrue(app.buttons["recentOpen.dev.fixture"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Recents")
        XCTAssertEqual(app.buttons["recentClose.dev.fixture"].label, "Close Fixture")
        // This row has no label of its own; it reads its texts, so its icon must stay out of them.
        let recentLabel = app.buttons["recentOpen.dev.fixture"].label
        XCTAssertTrue(recentLabel.hasPrefix("Fixture"), recentLabel)
        XCTAssertFalse(recentLabel.localizedCaseInsensitiveContains("test tube"), "The icon is decoration: \(recentLabel)")
        XCTAssertTrue(app.buttons["shellRecents"].isSelected)
        XCTAssertFalse(app.buttons["shellHome"].isSelected)
        app.buttons["shellHome"].tap()

        // The PIN gate, then its lockout.
        lockAndReturn(app)
        let unlock = app.secureTextFields["unlockPINEntry"]
        unlock.tap()
        unlock.typeText("924")
        assertPINValue(unlock, typed: "924", count: 3)
        assertEveryControlIsLabeled(app, on: "PIN gate")
        unlock.typeText("999")
        app.buttons["unlockSubmit"].tap()
        for _ in 1...4 { enterUnlockPIN(app, "999999") }
        XCTAssertTrue(app.staticTexts["Too many attempts. Try again in 30 seconds."].waitForExistence(timeout: 10))
        assertEveryControlIsLabeled(app, on: "PIN lockout")

        // Forgot PIN, every step.
        app.buttons["forgotPIN"].tap()
        XCTAssertTrue(app.buttons["pinRecoveryConfirmSend"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Forgot PIN, confirm")
        app.buttons["pinRecoveryConfirmSend"].tap()
        let code = app.textFields["recoveryCodeEntry"]
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        assertEveryControlIsLabeled(app, on: "Forgot PIN, code")
        code.tap()
        code.typeText("123456")
        app.buttons["recoveryCodeSubmit"].tap()
        let newPIN = app.secureTextFields["recoveryPINEntry"]
        XCTAssertTrue(newPIN.waitForExistence(timeout: 10))
        newPIN.tap()
        newPIN.typeText("5511")
        assertPINValue(newPIN, typed: "5511", count: 4)
        assertEveryControlIsLabeled(app, on: "Forgot PIN, new PIN")
        newPIN.typeText("77")
        app.buttons["recoveryPINSubmit"].tap()
        XCTAssertTrue(app.staticTexts["Confirm your new app PIN"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "Forgot PIN, confirm PIN")
        XCTAssertEqual(newPIN.label, "Confirm new six-digit PIN")
        newPIN.tap()
        newPIN.typeText("551177")
        app.buttons["recoveryPINSubmit"].tap()
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))

        // The shell recovery screen, left through its restore.
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-offline", "-ui-test-shell-migration-fails"]
        app.launch()
        enterUnlockPIN(app, "551177")
        XCTAssertTrue(waitForLabel(app.staticTexts["setupFailureCode"], "Code: shell_migration_failed"))
        XCTAssertTrue(app.buttons["setupExport"].waitForExistence(timeout: 5))
        assertEveryControlIsLabeled(app, on: "shell recovery")
        app.buttons["setupRestore"].tap()
        app.alerts["Restore last backup?"].buttons["Restore"].tap()
        XCTAssertTrue(app.secureTextFields["unlockPINEntry"].waitForExistence(timeout: 10))

        // The session-ended screen.
        app.terminate()
        app.launchArguments = ["-ui-test-pin-flow", "-ui-test-session-rejected"]
        app.launch()
        enterUnlockPIN(app, "551177")
        XCTAssertTrue(app.staticTexts["sessionEndedNotice"].waitForExistence(timeout: 10))
        assertEveryControlIsLabeled(app, on: "session ended")
        app.buttons["Sign in"].tap()
        enterUnlockPIN(app, "551177")
        XCTAssertTrue(waitForLabel(app.staticTexts["moduleStatus.dev.fixture"], "Ready"))

        // The account picker with a remembered account.
        signOut(app, keep: true)
        let account = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accountOpen.")).firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 10))
        assertEveryControlIsLabeled(app, on: "account picker")
        let erase = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "accountErase.")).firstMatch
        XCTAssertEqual(erase.label, "Remove fixture@example.com from this iPhone")
    }

    /// Fails for every button, text field or secure field the user can touch that has no accessibility label.
    @MainActor
    private func assertEveryControlIsLabeled(_ app: XCUIApplication, on screen: String, file: StaticString = #filePath, line: UInt = #line) {
        var checked = 0
        for type in [XCUIElement.ElementType.button, .textField, .secureTextField] {
            for element in app.descendants(matching: type).allElementsBoundByIndex where element.exists && element.isHittable {
                checked += 1
                XCTAssertFalse(
                    element.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "\(screen): a control with identifier '\(element.identifier)' has no accessibility label",
                    file: file, line: line
                )
            }
        }
        XCTAssertGreaterThan(checked, 0, "\(screen): found no controls to check", file: file, line: line)
    }

    /// The PIN field says how many digits are typed and never the digits themselves.
    @MainActor
    private func assertPINValue(_ field: XCUIElement, typed: String, count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let value = field.value as? String ?? ""
        XCTAssertEqual(value, "\(count) of 6 digits entered", file: file, line: line)
        if !typed.isEmpty { XCTAssertFalse(value.contains(typed), "The value repeats the digits: \(value)", file: file, line: line) }
        XCTAssertFalse(field.label.isEmpty, "The PIN field has no label", file: file, line: line)
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
