import XCTest

final class CommandDialPullUITests: XCTestCase {
    private let timeout: TimeInterval = 20

    private static let rootIdentifiers = [
        "command-dial-node-root-input",
        "command-dial-node-root-session",
        "command-dial-node-root-saved",
        "command-dial-node-root-share",
    ]

    private static let inputChildIdentifiers = [
        "command-dial-node-input-navigate",
        "command-dial-node-input-keyboard",
        "command-dial-node-input-dictate",
    ]

    /// Scenario 1: Continuous press-and-drag from the closed trigger through `root.share`
    /// onto its `share.image` leaf commits the action, closes the dial, and keeps it closed.
    func testCommandDialContinuousPullFromTriggerCommitsLeafAndStaysClosed() throws {
        let app = launchDemoApp(teardownCaptureName: "pull-leaf-teardown")
        let trigger = openDemoSession(app)

        // Measure the production root and Share -> Image geometry, then close back to the trigger.
        trigger.tap()
        let hub = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "measure-root-hub",
            requireInsideWindow: true)
        let saved = requireDialTarget(
            app.buttons["command-dial-node-root-saved"], in: app, named: "measure-root-saved",
            requireInsideWindow: true)
        let share = requireDialTarget(
            app.buttons["command-dial-node-root-share"], in: app, named: "measure-root-share",
            requireInsideWindow: true)
        let rootCenter = hub.frame.center
        let savedCenter = saved.frame.center
        let shareCenter = share.frame.center
        let shareSize = share.frame.size
        share.tap()

        let imageNode = requireDialTarget(
            app.buttons["command-dial-node-share-image"], in: app, named: "measure-share-image",
            requireInsideWindow: true)
        let imageCenter = imageNode.frame.center
        tapHome(in: app, named: "close-after-measure-child")
        tapHome(in: app, named: "close-after-measure-root")
        let surface = app.otherElements["command-dial-surface"]
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)

        let closedTrigger = requireDialTarget(
            app.buttons["command-dial-trigger"], in: app, named: "closed-trigger-before-pull",
            requireEnabled: false, requireInsideWindow: true)

        // Aim from the closed trigger across root.share's outer edge (biased toward the
        // root.saved/root.share bisector where share.image sits) and stop just past entry
        // so the single straight drag enters root.share and lands inside share.image's sector.
        let triggerCenter = closedTrigger.frame.center
        let orbitRadius = hypot(shareCenter.x - rootCenter.x, shareCenter.y - rootCenter.y)
        let outerInset = max(18, min(35 * 1.15, min(shareSize.width, shareSize.height) * 0.48))
        let enterRadius = orbitRadius + outerInset
        let savedAngle = atan2(savedCenter.y - rootCenter.y, savedCenter.x - rootCenter.x)
        let shareAngle = atan2(shareCenter.y - rootCenter.y, shareCenter.x - rootCenter.x)
        let sectorSpan = atan2(sin(shareAngle - savedAngle), cos(shareAngle - savedAngle))
        let entryAngle = savedAngle + sectorSpan * 0.62
        let entryPoint = CGPoint(
            x: rootCenter.x + cos(entryAngle) * enterRadius,
            y: rootCenter.y + sin(entryAngle) * enterRadius)
        let ray = CGVector(
            dx: entryPoint.x - triggerCenter.x,
            dy: entryPoint.y - triggerCenter.y)
        let rayLength = hypot(ray.dx, ray.dy)
        let targetPoint = CGPoint(
            x: entryPoint.x + (ray.dx / rayLength) * 12,
            y: entryPoint.y + (ray.dy / rayLength) * 12)

        let window = requireElement(app.windows.firstMatch, in: app, named: "app-window")
        XCTAssertTrue(
            window.frame.contains(targetPoint),
            "Computed pull target \(targetPoint) outside window \(window.frame)")
        let imageAngle = atan2(imageCenter.y - shareCenter.y, imageCenter.x - shareCenter.x)
        let targetAngle = atan2(targetPoint.y - shareCenter.y, targetPoint.x - shareCenter.x)
        let targetSectorDelta = abs(
            atan2(sin(targetAngle - imageAngle), cos(targetAngle - imageAngle)))
        XCTAssertLessThan(
            targetSectorDelta, 0.65,
            "Computed pull target \(targetPoint) outside share.image sector around \(shareCenter)")

        let startCoord = closedTrigger.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let targetCoord = screenCoordinate(targetPoint, in: app)
        startCoord.press(
            forDuration: 0.25,
            thenDragTo: targetCoord,
            withVelocity: XCUIGestureVelocity(150),
            thenHoldForDuration: 0.15)

        // Observable leaf effect: Send Image sheet is presented.
        let sendImageNavBar = requireElement(
            app.navigationBars["Send Image"], in: app, named: "send-image-sheet-nav-bar")
        _ = requireElement(
            app.buttons["send-image-clipboard-button"], in: app,
            named: "send-image-clipboard-button")
        capture(app, named: "pull-leaf-committed-sheet")

        // Dismiss the sheet so any unintended CommandDialTrigger reopen underneath is exposed.
        requireElement(
            sendImageNavBar.buttons["Done"], in: app, named: "send-image-done",
            requireInsideWindow: true
        ).tap()
        waitUntil(
            timeout: timeout,
            message: "Send Image sheet did not dismiss\n\(app.debugDescription)"
        ) {
            !app.navigationBars["Send Image"].exists
        }

        XCTAssertFalse(
            surface.exists,
            "Dial should be closed after leaf commit\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(
            surface.exists,
            "Dial reopened after continuous pull release\n\(app.debugDescription)")
        _ = requireDialTarget(
            app.buttons["command-dial-trigger"], in: app, named: "trigger-after-leaf-commit",
            requireEnabled: false, requireInsideWindow: true)
        capture(app, named: "pull-leaf-closed-settled")
    }

    /// Scenario 2: Dragging out onto a spoke and back onto the hub cancels the pending
    /// selection without committing or navigating, leaving the dial in its open root state.
    func testCommandDialCancelPullToHubLeavesDialAtRootWithoutCommit() throws {
        let app = launchDemoApp(teardownCaptureName: "cancel-pull-teardown")
        let trigger = openDemoSession(app)

        trigger.tap()
        let surface = requireElement(
            app.otherElements["command-dial-surface"], in: app, named: "dial-surface-open",
            requireInsideWindow: true)
        let breadcrumb = requireElement(
            app.staticTexts["command-dial-breadcrumb"], in: app, named: "root-breadcrumb")
        XCTAssertTrue(breadcrumb.label.contains("Commands, Connected, 4 actions"), breadcrumb.label)

        let home = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "root-home",
            requireInsideWindow: true)
        let inputNode = requireDialTarget(
            app.buttons["command-dial-node-root-input"], in: app, named: "root-input",
            requireInsideWindow: true)

        let inputCoord = inputNode.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let homeCoord = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        inputCoord.press(forDuration: 0.2, thenDragTo: homeCoord)

        XCTAssertTrue(
            surface.exists,
            "Cancel pull should leave dial open at root\n\(app.debugDescription)")
        XCTAssertTrue(
            breadcrumb.label.contains("Commands, Connected, 4 actions"),
            "Cancel pull must not navigate into Input: \(breadcrumb.label)")
        XCTAssertFalse(
            app.buttons["command-dial-node-input-keyboard"].exists,
            "Input children must not appear after cancel pull")
        XCTAssertFalse(app.navigationBars["Voice Command"].exists)
        XCTAssertFalse(app.navigationBars["Send Image"].exists)
        XCTAssertFalse(app.navigationBars["Remote Multiplexer"].exists)
        for identifier in Self.rootIdentifiers {
            _ = requireDialTarget(
                app.buttons[identifier], in: app, named: "root-after-cancel-\(identifier)",
                requireEnabled: false, requireInsideWindow: true)
        }
        capture(app, named: "cancel-pull-root")

        // Also verify pulling back from a child leaf onto its hub backs up to root without commit.
        inputNode.tap()
        let inputBreadcrumb = requireElement(
            app.staticTexts["command-dial-breadcrumb"], in: app, named: "input-breadcrumb")
        XCTAssertTrue(
            inputBreadcrumb.label.contains("Commands / Input, Connected, 3 actions"),
            inputBreadcrumb.label)
        let voiceNode = requireDialTarget(
            app.buttons["command-dial-node-input-dictate"], in: app, named: "input-voice",
            requireInsideWindow: true)
        let inputHome = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "input-home",
            requireInsideWindow: true)
        voiceNode.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(
                forDuration: 0.2,
                thenDragTo: inputHome.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            )

        XCTAssertTrue(surface.exists, app.debugDescription)
        XCTAssertTrue(
            breadcrumb.label.contains("Commands, Connected, 4 actions"),
            "Pulling child back onto hub must back up to root without committing Voice: \(breadcrumb.label)"
        )
        XCTAssertFalse(app.navigationBars["Voice Command"].exists)
        capture(app, named: "cancel-pull-submenu-backed")

        tapHome(in: app, named: "close-after-cancel-pull")
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)
    }

    /// Scenario 3: Pulling from the closed trigger past a group's outer edge navigates
    /// into that group and stays open without committing or closing on release.
    func testCommandDialPullIntoGroupNavigatesWithoutCommittingOrClosing() throws {
        let app = launchDemoApp(teardownCaptureName: "pull-group-teardown")
        let trigger = openDemoSession(app)

        // Measure root.input and hub centers, then close back to the trigger.
        trigger.tap()
        let hub = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "measure-group-hub",
            requireInsideWindow: true)
        let inputNode = requireDialTarget(
            app.buttons["command-dial-node-root-input"], in: app, named: "measure-root-input",
            requireInsideWindow: true)
        let hubCenter = hub.frame.center
        let inputCenter = inputNode.frame.center
        tapHome(in: app, named: "close-before-group-pull")
        let surface = app.otherElements["command-dial-surface"]
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)

        let closedTrigger = requireDialTarget(
            app.buttons["command-dial-trigger"], in: app, named: "trigger-before-group-pull",
            requireEnabled: false, requireInsideWindow: true)

        // Step just past root.input's outer edge (enterRadius ~ orbitRadius + 30.7pt) while
        // staying inside the new Input hub's deadzone (< 40.25pt from inputCenter).
        let dx = inputCenter.x - hubCenter.x
        let dy = inputCenter.y - hubCenter.y
        let distance = hypot(dx, dy)
        let outerEntryPoint = CGPoint(
            x: inputCenter.x + (dx / distance) * 35,
            y: inputCenter.y + (dy / distance) * 35)

        let window = requireElement(app.windows.firstMatch, in: app, named: "app-window")
        XCTAssertTrue(
            window.frame.contains(outerEntryPoint),
            "Group outer-entry point \(outerEntryPoint) outside window \(window.frame)")

        closedTrigger.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.25, thenDragTo: screenCoordinate(outerEntryPoint, in: app))

        _ = requireElement(
            surface, in: app, named: "surface-after-group-pull", requireInsideWindow: true)
        let breadcrumb = requireElement(
            app.staticTexts["command-dial-breadcrumb"], in: app, named: "group-pull-breadcrumb")
        XCTAssertTrue(
            breadcrumb.label.contains("Commands / Input, Connected, 3 actions"),
            "Expected Input submenu after outer-edge group pull, got: \(breadcrumb.label)")
        for identifier in Self.inputChildIdentifiers {
            _ = requireDialTarget(
                app.buttons[identifier], in: app, named: "input-child-\(identifier)",
                requireInsideWindow: true)
        }
        let backHub = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "input-back-hub",
            requireInsideWindow: true)
        XCTAssertEqual(backHub.label, "Back one level", app.debugDescription)
        XCTAssertFalse(app.navigationBars["Voice Command"].exists)

        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(
            surface.exists,
            "Dial unexpectedly closed after releasing inside group\n\(app.debugDescription)")
        XCTAssertTrue(
            breadcrumb.label.contains("Commands / Input, Connected, 3 actions"),
            breadcrumb.label)
        capture(app, named: "pull-group-open")

        tapHome(in: app, named: "back-to-root-after-group-pull")
        tapHome(in: app, named: "close-after-group-pull")
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)
    }

    /// Scenario 5: A short pull (>10pt so DragGesture activates) released while still
    /// inside the trigger/hub hit region keeps the dial open at root without committing
    /// and without the trigger Button's tap action toggling it closed on release.
    func testCommandDialShortPullReleasedOnTriggerDoesNotToggleViaButton() throws {
        let app = launchDemoApp(teardownCaptureName: "short-pull-teardown")
        let trigger = openDemoSession(app)

        // Measure the root hub center, then close back to the trigger.
        trigger.tap()
        let hub = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "measure-short-pull-hub",
            requireInsideWindow: true)
        let hubCenter = hub.frame.center
        tapHome(in: app, named: "close-before-short-pull")
        let surface = app.otherElements["command-dial-surface"]
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)

        let closedTrigger = requireDialTarget(
            app.buttons["command-dial-trigger"], in: app, named: "trigger-before-short-pull",
            requireEnabled: false, requireInsideWindow: true)
        let triggerCenter = closedTrigger.frame.center
        let window = requireElement(app.windows.firstMatch, in: app, named: "app-window")
        let anchor =
            hypot(hubCenter.x - triggerCenter.x, hubCenter.y - triggerCenter.y) >= 1
            ? hubCenter : window.frame.center
        let dx = anchor.x - triggerCenter.x
        let dy = anchor.y - triggerCenter.y
        let distance = hypot(dx, dy)
        let pullDistance: CGFloat = 18
        let targetPoint = CGPoint(
            x: triggerCenter.x + (dx / distance) * pullDistance,
            y: triggerCenter.y + (dy / distance) * pullDistance)
        XCTAssertTrue(
            closedTrigger.frame.contains(targetPoint),
            "Short pull target \(targetPoint) outside trigger frame \(closedTrigger.frame)")

        closedTrigger.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.25, thenDragTo: screenCoordinate(targetPoint, in: app))

        _ = requireElement(
            surface, in: app, named: "surface-after-short-pull", requireInsideWindow: true)
        let breadcrumb = requireElement(
            app.staticTexts["command-dial-breadcrumb"], in: app, named: "short-pull-breadcrumb")
        XCTAssertTrue(
            breadcrumb.label.contains("Commands, Connected, 4 actions"),
            "Short pull released on trigger/hub must stay at root: \(breadcrumb.label)")
        for identifier in Self.rootIdentifiers {
            _ = requireDialTarget(
                app.buttons[identifier], in: app, named: "short-pull-\(identifier)",
                requireEnabled: false, requireInsideWindow: true)
        }
        let openHome = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "short-pull-home",
            requireInsideWindow: true)
        XCTAssertEqual(openHome.label, "Close command dial", app.debugDescription)
        XCTAssertFalse(app.navigationBars["Voice Command"].exists)
        XCTAssertFalse(app.navigationBars["Send Image"].exists)
        XCTAssertFalse(app.navigationBars["Remote Multiplexer"].exists)

        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(
            surface.exists,
            "Dial unexpectedly toggled closed after short pull release\n\(app.debugDescription)")
        XCTAssertTrue(
            breadcrumb.label.contains("Commands, Connected, 4 actions"),
            breadcrumb.label)
        capture(app, named: "short-pull-open")

        tapHome(in: app, named: "close-after-short-pull")
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)

        // Post-drag tap recovery: a plain tap on the trigger reopens the dial.
        let reopenedTrigger = requireDialTarget(
            app.buttons["command-dial-trigger"], in: app, named: "trigger-after-short-pull",
            requireEnabled: false, requireInsideWindow: true)
        reopenedTrigger.tap()
        _ = requireElement(
            surface, in: app, named: "surface-reopened-by-tap", requireInsideWindow: true)
        tapHome(in: app, named: "close-after-tap-reopen")
        XCTAssertFalse(surface.waitForExistence(timeout: 2), app.debugDescription)
    }

    /// Scenario 4: Plain tapping the trigger opens the dial and plain tapping the hub closes it.
    func testCommandDialPlainTapTogglesOpenAndClosed() throws {
        let app = launchDemoApp(teardownCaptureName: "plain-tap-teardown")
        let trigger = openDemoSession(app)

        let surface = app.otherElements["command-dial-surface"]
        XCTAssertFalse(surface.exists, app.debugDescription)

        trigger.tap()
        _ = requireElement(surface, in: app, named: "surface-opened", requireInsideWindow: true)
        let breadcrumb = requireElement(
            app.staticTexts["command-dial-breadcrumb"], in: app, named: "opened-breadcrumb")
        XCTAssertTrue(breadcrumb.label.contains("Commands, Connected, 4 actions"), breadcrumb.label)
        for identifier in Self.rootIdentifiers {
            _ = requireDialTarget(
                app.buttons[identifier], in: app, named: "opened-\(identifier)",
                requireEnabled: false, requireInsideWindow: true)
        }
        let home = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "opened-home",
            requireInsideWindow: true)
        XCTAssertEqual(home.label, "Close command dial", app.debugDescription)
        capture(app, named: "plain-tap-open")

        home.tap()
        XCTAssertFalse(
            surface.waitForExistence(timeout: 2),
            "Dial did not close after tapping home\n\(app.debugDescription)")
        _ = requireDialTarget(
            app.buttons["command-dial-trigger"], in: app, named: "trigger-after-close",
            requireEnabled: false, requireInsideWindow: true)
        capture(app, named: "plain-tap-closed")
    }

    @discardableResult
    private func openDemoSession(_ app: XCUIApplication) -> XCUIElement {
        let demoHost = app.staticTexts["Demo Workbox"]
        _ = waitForStableFrame(of: demoHost, named: "Demo Workbox", in: app, timeout: timeout)
        XCTAssertTrue(demoHost.isHittable, app.debugDescription)
        demoHost.tap()

        requireElement(app.buttons["Connect"], in: app, named: "Connect").tap()

        let trustAlert = app.alerts["Approve Host Key?"]
        XCTAssertTrue(trustAlert.waitForExistence(timeout: timeout), app.debugDescription)
        requireElement(trustAlert.buttons["Trust Once"], in: app, named: "Trust Once").tap()

        let openSession = requireDialTarget(
            app.buttons["Open session"], in: app, named: "Open session", requireInsideWindow: true)
        openSession.tap()

        return requireDialTarget(
            app.buttons["command-dial-trigger"], in: app, named: "command-dial-trigger",
            requireEnabled: false, requireInsideWindow: true)
    }

    private func tapHome(in app: XCUIApplication, named name: String) {
        let home = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: name, requireInsideWindow: true)
        home.tap()
    }

    private func screenCoordinate(_ point: CGPoint, in app: XCUIApplication) -> XCUICoordinate {
        let window = app.windows.firstMatch
        let windowOrigin = window.frame.origin
        return window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x - windowOrigin.x, dy: point.y - windowOrigin.y))
    }
}
