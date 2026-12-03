import XCTest

extension CommandDialKeyboardUITests {
    @objc func testCommandDialBackgroundResumePreservesCursorNavigation() throws {
        let app = launchDemoApp()
        completeDemoSessionSetup(app)
        let cursor = prepareInterruptionCursor(app)
        let resumedHubPoint = backgroundAndResume(app, cursor: cursor)
        verifyInterruptionParentRoundTrip(app, cursor: cursor, resumedHubPoint: resumedHubPoint)
    }

    private struct CursorSnapshot {
        let ids: [String]
        let window: CGRect
        let surface: CGRect
        let path: String
        let targetFrames: [String: CGRect]
        let hubPoint: CGPoint
    }

    private func prepareInterruptionCursor(_ app: XCUIApplication) -> CursorSnapshot {
        let initial = openRotationCursor(app)
        let savedSurface = requireElement(
            app.otherElements["command-dial-surface"], in: app, named: "initial surface"
        ).frame
        let savedPath = initial.path
        XCTAssertEqual(
            savedPath,
            "Demo Workbox, Primary terminal, Commands / Input / Navigate / Cursor, Connected, 4 actions",
            app.debugDescription)
        XCTAssertEqual(
            requireElement(
                app.staticTexts["command-dial-breadcrumb"], in: app, named: "initial breadcrumb"
            ).label,
            savedPath)
        let cursorFrames = requireInterruptionTargets(
            app, identifiers: initial.cursorIDs, named: "before background")
        let cursorHub = requireElement(
            app.buttons["command-dial-home"], in: app, named: "initial Cursor Back")
        let cursorHubPoint = cursorHub.frame.center
        XCTAssertEqual(cursorHubPoint.x, initial.cursorAnchor.x, accuracy: 1)
        XCTAssertEqual(cursorHubPoint.y, initial.cursorAnchor.y, accuracy: 1)
        assertFrame(
            requireElement(app.windows.firstMatch, in: app, named: "initial window").frame,
            equals: initial.window, named: "initial window")
        capture(app, named: "background-preservation-before")
        print(
            "background-preservation before state=\(app.state.rawValue) window=\(initial.window) "
                + "surface=\(savedSurface) path=\(savedPath) hub=\(cursorHubPoint) "
                + "targets=\(cursorFrames)")
        return CursorSnapshot(
            ids: initial.cursorIDs, window: initial.window, surface: savedSurface, path: savedPath,
            targetFrames: cursorFrames, hubPoint: cursorHubPoint)
    }

    private func backgroundAndResume(_ app: XCUIApplication, cursor: CursorSnapshot) -> CGPoint {
        XCUIDevice.shared.press(.home)
        waitUntil {
            app.state == .runningBackground || app.state == .runningBackgroundSuspended
        }
        XCTAssertTrue(
            app.state == .runningBackground || app.state == .runningBackgroundSuspended,
            "App did not reach a genuine background state: \(app.state.rawValue)")
        print("background-preservation observed background state=\(app.state.rawValue)")
        captureBackgroundEvidence(app)

        app.activate()
        waitUntil { app.state == .runningForeground }
        XCTAssertEqual(app.state, .runningForeground, "App did not return to foreground")
        let resumedWindow = requireElement(
            app.windows.firstMatch, in: app, named: "resumed window"
        ).frame
        assertFrame(resumedWindow, equals: cursor.window, named: "resumed window")
        let resumedSurface = requireElement(
            app.otherElements["command-dial-surface"], in: app, named: "resumed surface"
        ).frame
        assertFrame(resumedSurface, equals: cursor.surface, named: "resumed surface")
        let resumedPath = requireElement(
            app.staticTexts["command-dial-breadcrumb"], in: app, named: "resumed breadcrumb"
        ).label
        XCTAssertEqual(resumedPath, cursor.path, app.debugDescription)
        let resumedFrames = requireInterruptionTargets(
            app, identifiers: cursor.ids, named: "after resume")
        for identifier in cursor.ids {
            assertFrame(
                resumedFrames[identifier]!, equals: cursor.targetFrames[identifier]!,
                named: identifier)
        }
        let resumedHub = requireElement(
            app.buttons["command-dial-home"], in: app, named: "resumed Cursor Back")
        XCTAssertEqual(resumedHub.frame.center.x, cursor.hubPoint.x, accuracy: 1)
        XCTAssertEqual(resumedHub.frame.center.y, cursor.hubPoint.y, accuracy: 1)
        print(
            "background-preservation resumed state=\(app.state.rawValue) window=\(resumedWindow) "
                + "surface=\(resumedSurface) path=\(resumedPath) "
                + "hub=\(resumedHub.frame.center) targets=\(resumedFrames)")
        capture(app, named: "background-preservation-resumed-cursor")
        return resumedHub.frame.center
    }

    private func verifyInterruptionParentRoundTrip(
        _ app: XCUIApplication, cursor: CursorSnapshot, resumedHubPoint: CGPoint
    ) {
        app.buttons["command-dial-home"].tap()
        let navigatePath =
            "Demo Workbox, Primary terminal, Commands / Input / Navigate, Connected, 3 actions"
        XCTAssertEqual(
            requireElement(
                app.staticTexts["command-dial-breadcrumb"], in: app, named: "Navigate breadcrumb"
            ).label,
            navigatePath, app.debugDescription)
        for identifier in cursor.ids {
            XCTAssertFalse(
                app.buttons[identifier].exists, "Cursor leaf remained after Back: \(identifier)")
        }
        let returnedCursor = requireDialTarget(
            app.buttons["command-dial-node-input-navigate-cursor"], in: app,
            named: "returned Cursor card")
        XCTAssertEqual(returnedCursor.frame.center.x, resumedHubPoint.x, accuracy: 1)
        XCTAssertEqual(returnedCursor.frame.center.y, resumedHubPoint.y, accuracy: 1)
        let navigateWindow = requireElement(
            app.windows.firstMatch, in: app, named: "Navigate window"
        ).frame
        let navigateSurface = requireElement(
            app.otherElements["command-dial-surface"], in: app, named: "Navigate surface"
        ).frame
        let navigateBack = requireElement(
            app.buttons["command-dial-home"], in: app, named: "Navigate Back")
        let cursorCardPoint = returnedCursor.frame.center
        print(
            "background-preservation parent-round-trip path=\(navigatePath) "
                + "window=\(navigateWindow) surface=\(navigateSurface) "
                + "cursorCard=\(returnedCursor.frame) back=\(navigateBack.frame)")
        capture(app, named: "background-preservation-navigate-parent")

        let cursorCard = requireElement(
            app.buttons["command-dial-node-input-navigate-cursor"],
            in: app,
            named: "Cursor card before activation")
        XCTAssertEqual(cursorCard.frame.center.x, cursorCardPoint.x, accuracy: 1)
        XCTAssertEqual(cursorCard.frame.center.y, cursorCardPoint.y, accuracy: 1)
        cursorCard.tap()
        XCTAssertEqual(
            requireElement(
                app.staticTexts["command-dial-breadcrumb"], in: app,
                named: "restored Cursor breadcrumb"
            ).label,
            cursor.path, app.debugDescription)
        _ = requireInterruptionTargets(
            app, identifiers: cursor.ids, named: "after parent round trip")
        let finalBack = requireElement(
            app.buttons["command-dial-home"], in: app, named: "restored Cursor Back")
        XCTAssertEqual(finalBack.frame.center.x, cursorCardPoint.x, accuracy: 1)
        XCTAssertEqual(finalBack.frame.center.y, cursorCardPoint.y, accuracy: 1)
        assertFrame(
            requireElement(app.windows.firstMatch, in: app, named: "final window").frame,
            equals: navigateWindow, named: "round-trip window")
        assertFrame(
            requireElement(
                app.otherElements["command-dial-surface"], in: app, named: "final surface"
            ).frame,
            equals: navigateSurface, named: "round-trip surface")
        print(
            "background-preservation parent-restored path=\(cursor.path) "
                + "back=\(finalBack.frame.center)")
        capture(app, named: "background-preservation-parent-restored")
    }

    private func captureBackgroundEvidence(_ app: XCUIApplication) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "background-preservation-background-screenshot"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let state = XCTAttachment(string: "XCUIApplication.state.rawValue=\(app.state.rawValue)")
        state.name = "background-preservation-app-state"
        state.lifetime = .keepAlways
        add(state)
    }

    private func requireInterruptionTargets(
        _ app: XCUIApplication, identifiers: [String], named name: String,
        file: StaticString = #filePath, line: UInt = #line
    ) -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        for identifier in identifiers {
            let target = requireDialTarget(
                app.buttons[identifier], in: app, named: "\(name) \(identifier)",
                file: file, line: line)
            frames[identifier] = target.frame
        }
        XCTAssertEqual(frames.count, 4, file: file, line: line)
        _ = requireDialTarget(
            app.buttons["command-dial-home"], in: app, named: "\(name) Back",
            file: file, line: line)
        return frames
    }
}
