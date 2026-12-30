import XCTest

/// Drives the app against a real computer. Set `TEST_RUNNER_MGLIFF_ADDRESS` to
/// `user@host` of one that runs Gliff and knows this device's key, or these
/// are skipped. What reaches the computer has to be checked over there.
@MainActor
final class SessionTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        let address = ProcessInfo.processInfo.environment["MGLIFF_ADDRESS"]
        try XCTSkipIf(address == nil, "no computer to test with")
        app = XCUIApplication()
        app.launchArguments = ["-connect", address!, "-trust", "YES", "-use", "control"]
    }

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    func testDriveAComputer() throws {
        app.launch()
        let controls = app.buttons["Show controls"]
        XCTAssertTrue(controls.waitForExistence(timeout: 10))
        // The panel over the picture goes away once there is one.
        XCTAssertTrue(app.buttons["Cancel"].waitForNonExistence(timeout: 20))
        let screen = app.descendants(matching: .any)["screen"]
        sleep(1)
        at(0.5, 0.5).tap()
        at(0.25, 0.75).doubleTap()
        at(0.5, 0.4).press(forDuration: 0.6, thenDragTo: at(0.7, 0.4))
        at(0.5, 0.7).press(forDuration: 0.01, thenDragTo: at(0.5, 0.5))
        screen.twoFingerTap()
        sleep(1)
        controls.tap()
        app.buttons["Statistics"].tap()
        app.buttons["Keyboard"].tap()
        sleep(1)
        keep("controls")
        app.typeText("Ñandú 5/8 ¿ok?\n")
        sleep(1)
        app.buttons["Hide controls"].tap()
        screen.pinch(withScale: 2.5, velocity: 2)
        sleep(1)
        keep("zoomed")
    }

    func testTheKeyboardDoesNotHideWhereOneTypes() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        XCTAssertTrue(app.buttons["Show controls"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Cancel"].waitForNonExistence(timeout: 20))
        sleep(1)
        at(0.5, 0.85).tap()
        app.buttons["Show controls"].tap()
        app.buttons["Keyboard"].tap()
        sleep(2)
        keep("landscape")
        let hide = app.keyboards.buttons["Hide keyboard"].firstMatch
        XCTAssertTrue(hide.exists)
        hide.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["esc"].exists)
    }
}

/// The screens that need no computer.
@MainActor
final class ListTests: XCTestCase {
    func testAddAComputer() {
        let app = XCUIApplication()
        app.launchArguments = ["-machines", "nothing"]
        app.launch()
        let list = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        list.name = "empty"
        list.lifetime = .keepAlways
        add(list)
        app.buttons["Add computer"].firstMatch.tap()
        let save = app.buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        app.textFields.firstMatch.tap()
        app.typeText("me@192.0.2.1")
        XCTAssertTrue(save.isEnabled)
        let editor = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        editor.name = "editor"
        editor.lifetime = .keepAlways
        add(editor)
        save.tap()
        XCTAssertTrue(app.buttons["Control"].waitForExistence(timeout: 5))
        sleep(1)
        let card = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        card.name = "card"
        card.lifetime = .keepAlways
        add(card)
    }
}
