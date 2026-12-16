import Vision
import XCTest

@MainActor
final class AppAgentPermissionUITests: XCTestCase {
    func testAlwaysAllowSurvivesRestartAndRevocationRestoresPrompt() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-permission-ui-test"]
        app.launchEnvironment["APPAGENT_PERMISSION_TEST_RUN"] = UUID().uuidString
        app.launch()

        let confirmation = app.buttons["appagent.decision.confirm"]
        let input = app.textViews["appagent.input.text"]
        let prompt = app.staticTexts["允许「file:delete」？"]

        send("todo", using: input, in: app)
        waitForReceipt("TODO UPDATED", in: app)
        XCTAssertFalse(confirmation.exists)
        capture("01-ordinary-operation", in: app)

        send("first", using: input, in: app)
        XCTAssertTrue(prompt.waitForExistence(timeout: 15))
        XCTAssertFalse(receipt("FIRST FILE DELETED", in: app).exists)
        capture("02-first-authorization", in: app)
        choose("始终允许", in: app, confirmation: confirmation)
        waitForReceipt("FIRST FILE DELETED", in: app)

        app.terminate()
        XCTAssertEqual(app.state, .notRunning)
        app.launch()
        send("restart", using: input, in: app)
        waitForReceipt("RESTART FILE DELETED", in: app)
        XCTAssertFalse(confirmation.exists)
        capture("03-restarted-with-grant", in: app)

        // The fixture opens the full panel. Its header menu grows down one row to Session Settings.
        let collapse = app.buttons["收起对话面板"]
        XCTAssertTrue(collapse.waitForExistence(timeout: 10))
        let anchor = collapse.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let settings = anchor.withOffset(CGVector(dx: -40, dy: 56))
        anchor.press(forDuration: 1, thenDragTo: settings)

        let permission = app.tables.cells.containing(.staticText, identifier: "file:delete").firstMatch
        XCTAssertTrue(permission.waitForExistence(timeout: 10))
        XCTAssertTrue(permission.staticTexts["始终允许"].exists)
        capture("04-stored-grant", in: app)
        permission.tap()
        let revoke = app.buttons["每次询问"]
        XCTAssertTrue(revoke.waitForExistence(timeout: 10))
        revoke.tap()
        XCTAssertTrue(app.staticTexts["没有已登记或记住的权限"].waitForExistence(timeout: 10))
        app.buttons["appagent.permissions.done"].tap()

        send("revoked", using: input, in: app)
        XCTAssertTrue(prompt.waitForExistence(timeout: 15))
        XCTAssertFalse(receipt("REVOKED FILE DELETED", in: app).exists)
        capture("05-prompt-after-revocation", in: app)
        choose("拒绝", in: app, confirmation: confirmation)
        waitForReceipt("REVOKED FILE RETAINED", in: app)
    }

    private func send(_ text: String, using input: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(input.waitForExistence(timeout: 25))
        // The text view lives in the overlay window. Dispatch the touch at its
        // frame so UIKit can route it through the input bar's hit testing.
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        input.typeText(text)
        let send = app.keyboards.keys["Send"]
        if send.waitForExistence(timeout: 3) {
            send.tap()
        } else {
            input.typeText("\n")
        }
    }

    private func choose(_ label: String, in app: XCUIApplication, confirmation: XCUIElement) {
        let option = app.staticTexts[label].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 10))
        option.tap()
        XCTAssertTrue(confirmation.isEnabled)
        confirmation.tap()
    }

    private func receipt(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
    }

    private func waitForReceipt(_ text: String, in app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(15)
        repeat {
            if receipt(text, in: app).exists || screenshotContains(text, in: app) {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        } while Date() < deadline
        capture("missing-receipt-\(text)", in: app)
        XCTFail("Expected receipt \(text)\n\(app.debugDescription)")
    }

    private func screenshotContains(_ text: String, in app: XCUIApplication) -> Bool {
        // A newly rendered streaming footer can still have a stale AX snapshot.
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(data: app.screenshot().pngRepresentation).perform([request])
        } catch {
            return false
        }
        return request.results?.contains {
            $0.topCandidates(1).first?.string.uppercased().contains(text) == true
        } == true
    }

    private func capture(_ name: String, in app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
