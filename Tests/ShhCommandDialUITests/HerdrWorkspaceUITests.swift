import XCTest

final class HerdrWorkspaceUITests: XCTestCase {
    func testHerdrInboxRoutesAcrossTwoDemoRuntimesFromBothEntryPoints() {
        let app = launchDemoApp()
        connectToDemoHost(app)
        let firstSessionTab = requireElement(
            app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "session-tab-")
            ).firstMatch,
            in: app,
            named: "first demo session tab"
        )
        let firstSessionID = String(firstSessionTab.identifier.dropFirst("session-tab-".count))
        openHerdrMultiplexer(app)
        requireElement(
            app.buttons["multiplexer-done-button"], in: app, named: "Close first Herdr sheet"
        ).tap()

        requireElement(
            app.buttons["session-switcher-add-button"], in: app, named: "Add second session"
        ).tap()
        let demoHost = requireElement(
            app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "new-session-host-")
            ).firstMatch,
            in: app,
            named: "Demo Workbox in new session picker"
        )
        demoHost.tap()
        XCTAssertTrue(
            app.buttons["command-dial-trigger"].waitForExistence(timeout: 20), app.debugDescription)
        let sessionTabs = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "session-tab-")
        )
        XCTAssertEqual(sessionTabs.count, 2, app.debugDescription)
        openHerdrMultiplexer(app)
        requireElement(
            app.buttons["multiplexer-done-button"], in: app, named: "Close second Herdr sheet"
        ).tap()

        let switcherInbox = requireElement(
            app.buttons["herdr-inbox-switcher-button"], in: app, named: "Switcher inbox button"
        )
        switcherInbox.tap()
        let inboxRows = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "herdr-inbox-row-herdr.")
        )
        XCTAssertEqual(inboxRows.count, 4, app.debugDescription)
        XCTAssertTrue(app.staticTexts["Needs attention"].exists, app.debugDescription)
        XCTAssertTrue(app.staticTexts["Finished"].exists, app.debugDescription)
        let firstRuntimeRow = inboxRows.matching(
            NSPredicate(format: "label CONTAINS %@", "host Demo Workbox #1")
        ).firstMatch
        let secondRuntimeRow = inboxRows.matching(
            NSPredicate(format: "label CONTAINS %@", "host Demo Workbox #2")
        ).firstMatch
        XCTAssertTrue(firstRuntimeRow.exists, app.debugDescription)
        XCTAssertTrue(secondRuntimeRow.exists, app.debugDescription)
        XCTAssertNotEqual(firstRuntimeRow.label, secondRuntimeRow.label)
        requireElement(app.buttons["Done"], in: app, named: "Close switcher inbox").tap()

        let badge = requireElement(
            app.buttons["herdr-attention-indicator"], in: app, named: "Terminal inbox badge"
        )
        badge.tap()
        XCTAssertEqual(inboxRows.count, 4, app.debugDescription)
        let firstRuntimeRowFromBadge = requireElement(
            inboxRows.matching(
                NSPredicate(
                    format: "label CONTAINS %@ AND label BEGINSWITH %@",
                    "host Demo Workbox #1",
                    "Needs attention"
                )
            ).firstMatch,
            in: app,
            named: "blocked row from first runtime"
        )
        firstRuntimeRowFromBadge.tap()

        let herdrSheet = requireElement(
            app.buttons["herdr-session-selector"], in: app, named: "Routed Herdr sheet",
            timeout: 20
        )
        XCTAssertTrue(herdrSheet.isHittable, app.debugDescription)
        let firstSessionAfterRouting = app.buttons["session-tab-\(firstSessionID)"]
        XCTAssertTrue(firstSessionAfterRouting.isSelected, app.debugDescription)
        let form = app.collectionViews.firstMatch
        let workspaceScroll = form.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)
        )
        workspaceScroll.press(
            forDuration: 0.1,
            thenDragTo: workspaceScroll.withOffset(CGVector(dx: 0, dy: -100))
        )
        let activeWorkspace = requireElement(
            app.buttons["select-herdr-workspace-ws-main"], in: app,
            named: "Routed workspace"
        )
        XCTAssertEqual(activeWorkspace.value as? String, "Active", app.debugDescription)
        let paneScroll = form.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)
        )
        paneScroll.press(
            forDuration: 0.1,
            thenDragTo: paneScroll.withOffset(CGVector(dx: 0, dy: -140))
        )
        let paneCard = app.otherElements["herdr-agent-card-pane-blocked"]
        XCTAssertTrue(paneCard.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(paneCard.value as? String, "Focused", app.debugDescription)
    }

    func testDoneDismissalCancelsPendingInboxRoute() {
        let app = launchDemoApp(launchEnvironment: ["SHH_DEMO_INBOX_ROUTE_DELAY": "1"])
        connectToDemoHost(app)
        openHerdrMultiplexer(app)
        requireElement(
            app.buttons["multiplexer-done-button"], in: app, named: "Close Herdr workspace view"
        ).tap()

        let tab = requireElement(
            app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "session-tab-")
            ).firstMatch,
            in: app,
            named: "Original SSH tab"
        )
        let sessionID = String(tab.identifier.dropFirst("session-tab-".count))
        requireElement(
            app.buttons["herdr-attention-indicator"], in: app, named: "Terminal inbox badge",
            timeout: 20
        ).tap()
        requireElement(
            app.buttons.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Needs attention")
            ).firstMatch,
            in: app,
            named: "Blocked pane"
        ).tap()
        requireElement(app.buttons["Done"], in: app, named: "Dismiss while route is held").tap()

        XCTAssertFalse(app.navigationBars["Herdr Inbox"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["session-tab-\(sessionID)"].isSelected, app.debugDescription)
        XCTAssertFalse(app.buttons["herdr-session-selector"].exists, app.debugDescription)
    }

    func testTerminalBadgeInboxStaysOpenWhenLastPaneDisappears() {
        let app = launchDemoApp(
            launchEnvironment: ["SHH_DEMO_INBOX_TARGET_DISAPPEARS": "1"])
        connectToDemoHost(app)
        openHerdrMultiplexer(app)
        requireElement(
            app.buttons["multiplexer-done-button"], in: app, named: "Close Herdr workspace view"
        ).tap()

        let tab = requireElement(
            app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH %@", "session-tab-")
            ).firstMatch,
            in: app,
            named: "Original SSH tab"
        )
        let sessionID = String(tab.identifier.dropFirst("session-tab-".count))
        let badge = requireElement(
            app.buttons["herdr-attention-indicator"], in: app, named: "Terminal inbox badge",
            timeout: 20
        )
        badge.tap()
        let row = requireElement(
            app.buttons.matching(
                NSPredicate(format: "label BEGINSWITH %@", "Needs attention")
            ).firstMatch,
            in: app,
            named: "Last blocked pane"
        )
        row.tap()

        let alert = app.alerts["Unable to open agent"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Herdr Inbox"].exists, app.debugDescription)
        XCTAssertTrue(app.staticTexts["No agent activity"].exists, app.debugDescription)
        XCTAssertTrue(app.buttons["session-tab-\(sessionID)"].isSelected, app.debugDescription)
    }

    private func connectToDemoHost(_ app: XCUIApplication) {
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
    }

    private func openHerdrMultiplexer(_ app: XCUIApplication) {
        requireElement(app.buttons["command-dial-trigger"], in: app, named: "Command Dial").tap()
        requireElement(app.buttons["command-dial-node-root-session"], in: app, named: "Session")
            .tap()
        requireElement(
            app.buttons["command-dial-node-session-browser"], in: app, named: "Browse Sessions"
        ).tap()
        requireElement(app.segmentedControls.buttons["Herdr"], in: app, named: "Herdr tab").tap()
        requireElement(
            app.buttons["herdr-session-selector"], in: app, named: "Herdr session selector"
        )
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
