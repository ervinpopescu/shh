import XCTest

final class HerdrWorkspaceUITests: XCTestCase {
    func testProductionHerdrScreenLinksPiAndSubmitsQuestionCard() {
        let app = launchDemoApp()
        requireElement(app.staticTexts["Demo Workbox"], in: app, named: "Demo Workbox").tap()
        requireElement(app.buttons["Connect"], in: app, named: "Connect").tap()
        let trust = app.alerts["Approve Host Key?"]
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
        selector.tap()
        requireElement(
            app.buttons["herdr-session-default-option"], in: app, named: "Default session"
        ).tap()
        let workspace = requireElement(
            app.buttons["select-herdr-workspace-ws-main"], in: app, named: "Herdr workspace")
        workspace.tap()
        let link = app.buttons.matching(
            NSPredicate(format: "label == 'Link Pi' OR label == 'Relink Pi'")
        )
        .firstMatch
        let form = app.collectionViews.firstMatch
        for _ in 0..<5 where !link.isHittable {
            form.swipeUp()
        }
        let linkButton = requireElement(link, in: app, named: "Link Pi pane action")
        XCTAssertGreaterThanOrEqual(linkButton.frame.width, minimumDialTargetSide)
        XCTAssertGreaterThanOrEqual(linkButton.frame.height, minimumDialTargetSide)
        linkButton.tap()
        let alert = app.alerts["Link Pi instance"]
        let field = requireElement(alert.textFields.firstMatch, in: app, named: "Pi instance ID")
        field.tap()
        field.typeText("ShhDemoPiInstance001")
        requireElement(alert.buttons["Link"], in: app, named: "Link Pi confirm").tap()

        let question = app.staticTexts["Which demo answer should reach Pi?"]
        XCTAssertTrue(question.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(question.frame.isEmpty)
        let shortOption = requireElement(app.buttons["A"], in: app, named: "Pi short option")
        XCTAssertGreaterThanOrEqual(shortOption.frame.width, minimumDialTargetSide)
        XCTAssertGreaterThanOrEqual(shortOption.frame.height, minimumDialTargetSide)
        let option = requireElement(
            app.buttons["Second choice"], in: app, named: "Pi question option")
        XCTAssertGreaterThanOrEqual(option.frame.width, minimumDialTargetSide)
        XCTAssertGreaterThanOrEqual(option.frame.height, minimumDialTargetSide)
        shortOption.tap()
        let removed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"), object: question)
        XCTAssertEqual(
            XCTWaiter.wait(for: [removed], timeout: 10), .completed, app.debugDescription)
    }

    func testWorkspaceRowOpensInSelectedHerdrSession() {
        let app = launchDemoApp()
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
    }
}
