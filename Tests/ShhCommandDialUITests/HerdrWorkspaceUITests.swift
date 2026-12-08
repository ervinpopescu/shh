import XCTest

final class HerdrWorkspaceUITests: XCTestCase {
    func testWorkspaceRowOpensInSelectedHerdrSession() {
        let app = launchDemoApp(teardownCaptureName: "herdr-workspace")
        requireElement(app.staticTexts["Demo Workbox"], in: app, named: "Demo Workbox").tap()
        requireElement(app.buttons["Connect"], in: app, named: "Connect").tap()
        let trust = app.alerts["Approve Host Key?"]
        // Save only the demo key on the disposable simulator; this is not a TOFU test.
        let fingerprint = trust.staticTexts.containing(
            NSPredicate(format: "label CONTAINS %@", "SHA256:demo-fingerprint")
        ).firstMatch
        guard fingerprint.waitForExistence(timeout: 10) else {
            XCTFail("Expected the demo host key")
            return
        }
        requireElement(trust.buttons["Always Trust"], in: app, named: "Always Trust").tap()
        requireElement(app.buttons["Open session"], in: app, named: "Open session").tap()

        requireElement(app.buttons["command-dial-trigger"], in: app, named: "Command Dial").tap()
        requireElement(app.buttons["command-dial-node-root-session"], in: app, named: "Session")
            .tap()
        requireElement(
            app.buttons["command-dial-node-session-browser"], in: app, named: "Browse Sessions"
        ).tap()
        requireElement(app.segmentedControls.buttons["Herdr"], in: app, named: "Herdr tab").tap()

        let grabber = requireElement(
            app.buttons["Sheet Grabber"], in: app, named: "Multiplexer sheet grabber")
        let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let dy = app.windows.firstMatch.frame.minY + 120 - grabber.frame.midY
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)))

        let selector = requireElement(
            app.buttons["herdr-session-selector"], in: app, named: "Herdr session selector")
        XCTAssertTrue(selector.label.contains("Default session"), selector.label)
        selector.tap()
        requireElement(
            app.buttons["herdr-session-default-option"], in: app, named: "Default session"
        ).tap()

        let workspace = app.buttons["select-herdr-workspace-ws-main"]
        let form = requireElement(
            app.collectionViews.firstMatch, in: app, named: "Herdr workspaces form")
        let upper = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        let lower = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.70))
        for _ in 0..<8 {
            let visible = form.frame.insetBy(dx: 0, dy: 8)
            if workspace.exists && workspace.isHittable && visible.contains(workspace.frame) {
                break
            }
            let above = workspace.exists && workspace.frame.minY < visible.minY
            (above ? upper : lower).press(
                forDuration: 0.1, thenDragTo: above ? lower : upper,
                withVelocity: .slow, thenHoldForDuration: 0)
        }
        let row = requireElement(workspace, in: app, named: "Herdr workspace")
        XCTAssertGreaterThanOrEqual(row.frame.height, 44)
        guard form.frame.insetBy(dx: 0, dy: 8).contains(row.frame) else {
            XCTFail("Workspace row \(row.frame) is clipped by the sheet: \(form.frame)")
            return
        }
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        let active = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == 'Active'"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [active], timeout: 10), .completed, app.debugDescription)
        capture(app, named: "herdr-workspace-active")
    }
}
