import XCTest

final class CommandDialSystemUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    func testCommandDialProductionAccessibilityPath() throws {
        let app = launchDemoApp(teardownCaptureName: "teardown")
        capture(app, named: "hosts")

        openDemoSession(app)

        let trigger = app.buttons["command-dial-trigger"]
        _ = requireDialTarget(
            trigger, in: app, named: "command-dial-trigger", requireEnabled: false,
            requireInsideWindow: true)
        capture(app, named: "session-trigger")
        trigger.tap()

        let surface = app.otherElements["command-dial-surface"]
        _ = requireElement(
            surface, in: app, named: "command-dial-surface", requireInsideWindow: true)
        capture(app, named: "dial-root")

        requireDialTarget(
            app.buttons["command-dial-node-root-input"], in: app,
            named: "command-dial-node-root-input", requireEnabled: false, requireInsideWindow: true
        ).tap()
        capture(app, named: "dial-input")

        requireDialTarget(
            app.buttons["command-dial-node-input-navigate"], in: app,
            named: "command-dial-node-input-navigate", requireEnabled: false,
            requireInsideWindow: true
        ).tap()
        capture(app, named: "dial-navigate")

        let cursor = requireDialTarget(
            app.buttons["command-dial-node-input-navigate-cursor"],
            in: app,
            named: "command-dial-node-input-navigate-cursor",
            requireEnabled: false,
            requireInsideWindow: true)
        capture(app, named: "dial-cursor")
        cursor.tap()
        let expectedCursorChildren = [
            "command-dial-node-key-arrow-up",
            "command-dial-node-key-arrow-right",
            "command-dial-node-key-arrow-down",
            "command-dial-node-key-arrow-left",
        ]
        for identifier in expectedCursorChildren {
            _ = requireDialTarget(
                app.buttons[identifier], in: app, named: "cursor-child-\(identifier)",
                requireEnabled: false, requireInsideWindow: true)
        }
        XCTAssertTrue(surface.exists, "Cursor activation must leave the dial rendered")
        capture(app, named: "dial-cursor-children")

        tapHome(in: app, named: "command-dial-home-back")
        _ = requireDialTarget(
            app.buttons["command-dial-node-input-navigate-cursor"],
            in: app,
            named: "command-dial-node-input-navigate-cursor-after-back",
            requireEnabled: false,
            requireInsideWindow: true)
        tapHome(in: app, named: "command-dial-home-navigate")
        _ = requireDialTarget(
            app.buttons["command-dial-node-input-navigate"],
            in: app,
            named: "command-dial-node-input-navigate-after-back",
            requireEnabled: false,
            requireInsideWindow: true)
        tapHome(in: app, named: "command-dial-home-input")
        _ = requireDialTarget(
            app.buttons["command-dial-node-root-input"],
            in: app,
            named: "command-dial-node-root-input-after-back",
            requireEnabled: false,
            requireInsideWindow: true)
        tapHome(in: app, named: "command-dial-home-root-close")
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)
        capture(app, named: "dial-closed")

        requireDialTarget(
            trigger, in: app, named: "command-dial-trigger-reopened", requireEnabled: false,
            requireInsideWindow: true
        ).tap()
        _ = requireElement(
            surface, in: app, named: "command-dial-surface-reopened", requireInsideWindow: true)
        _ = requireDialTarget(
            app.buttons["command-dial-node-root-input"], in: app,
            named: "command-dial-node-root-input-reopened",
            requireEnabled: false, requireInsideWindow: true)
        capture(app, named: "dial-reopened")
        tapHome(in: app, named: "command-dial-home-final-close")
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)
    }

    private func openDemoSession(_ app: XCUIApplication) {
        let demoHost = app.staticTexts["Demo Workbox"]
        XCTAssertTrue(demoHost.waitForExistence(timeout: timeout), app.debugDescription)
        XCTAssertTrue(demoHost.isHittable)
        demoHost.tap()

        requireElement(app.buttons["Connect"], in: app, named: "Connect", requireInsideWindow: true)
            .tap()

        let trustAlert = app.alerts["Approve Host Key?"]
        XCTAssertTrue(trustAlert.waitForExistence(timeout: timeout), app.debugDescription)
        capture(app, named: "trust-alert")
        requireElement(
            trustAlert.buttons["Trust Once"], in: app, named: "Trust Once",
            requireInsideWindow: true
        ).tap()

        let openSession = app.buttons["Open session"]
        let openSessionTarget = requireElement(
            openSession, in: app, named: "Open session", requireInsideWindow: true)
        verifyHostDetailActionRow(app, footer: openSessionTarget)

        let openSessionFrame = openSessionTarget.frame
        XCTAssertGreaterThanOrEqual(
            openSessionFrame.width, 44,
            "Open session target is narrower than 44 points: actual frame \(openSessionFrame)")
        XCTAssertGreaterThanOrEqual(
            openSessionFrame.height, 44,
            "Open session target is shorter than 44 points: actual frame \(openSessionFrame)")
        let edgeInset: CGFloat = 2.5
        let nearBottomEdge = openSessionTarget.coordinate(
            withNormalizedOffset: CGVector(
                dx: 0.5,
                dy: max(0, 1 - edgeInset / openSessionFrame.height)))
        nearBottomEdge.tap()
    }

    private func verifyHostDetailActionRow(_ app: XCUIApplication, footer: XCUIElement) {
        let collection = app.collectionViews.firstMatch
        XCTAssertTrue(collection.waitForExistence(timeout: timeout), app.debugDescription)
        let edit = app.buttons["Edit"]
        var actionRowRevealed = false
        for _ in 0..<8 {
            if edit.exists {
                let editFrame = edit.frame
                let footerFrame = footer.frame
                if edit.isEnabled && edit.isHittable && !editFrame.isEmpty
                    && editFrame.maxY <= footerFrame.minY
                {
                    actionRowRevealed = true
                    break
                }
            }
            collection.swipeUp()
        }
        XCTAssertTrue(edit.waitForExistence(timeout: timeout), app.debugDescription)
        XCTAssertFalse(edit.frame.isEmpty, "No accessibility frame: Edit")
        capture(app, named: "host-detail-open-session-before-tap")
        XCTAssertTrue(
            actionRowRevealed,
            "Edit action row was not fully revealed above the fixed footer: "
                + "edit=\(edit.frame), footer=\(footer.frame)")
        XCTAssertTrue(edit.isEnabled, "Edit action is disabled")
        XCTAssertTrue(edit.isHittable, "Edit action is not hittable after bounded scrolling")
        let revealedEditFrame = edit.frame
        let revealedFooterFrame = footer.frame
        XCTAssertLessThanOrEqual(
            revealedEditFrame.maxY, revealedFooterFrame.minY,
            "Edit action overlaps the Open session footer: "
                + "edit=\(revealedEditFrame), footer=\(revealedFooterFrame)")
        capture(app, named: "host-detail-action-row-revealed")
    }

    private func tapHome(in app: XCUIApplication, named name: String) {
        let home = app.buttons["command-dial-home"]
        requireDialTarget(
            home, in: app, named: name, requireEnabled: false, requireInsideWindow: true
        ).tap()
        capture(app, named: name)
    }
}
