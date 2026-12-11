import XCTest

// Dial cards clamp to exactly 44pt; XCUI frames carry sub-pixel float noise (43.99999999999997).
let minimumDialTargetSide: CGFloat = 44 - 0.001

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

extension XCTestCase {
    @discardableResult
    func launchDemoApp(
        teardownCaptureName: String? = nil,
        launchEnvironment: [String: String] = [:]
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launchEnvironment["SHH_DEMO_MODE"] = "1"
        launchEnvironment.forEach { app.launchEnvironment[$0.key] = $0.value }
        if let teardownCaptureName {
            addTeardownBlock { [weak self] in
                guard let self, app.state != .notRunning else { return }
                self.capture(app, named: teardownCaptureName)
            }
        }
        app.launch()
        return app
    }

    func capture(_ app: XCUIApplication, named name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "\(name)-screenshot"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        let hierarchy = XCTAttachment(string: app.debugDescription)
        hierarchy.name = "\(name)-hierarchy"
        hierarchy.lifetime = .keepAlways
        add(hierarchy)
    }

    @discardableResult
    func requireElement(
        _ element: XCUIElement,
        in app: XCUIApplication,
        named name: String,
        timeout: TimeInterval = 20,
        requireHittable: Bool = true,
        requireInsideWindow: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        XCTAssertTrue(
            element.waitForExistence(timeout: timeout),
            "Missing \(name)\n\(app.debugDescription)",
            file: file,
            line: line
        )
        if requireHittable {
            XCTAssertTrue(
                element.isHittable,
                "Not hittable: \(name)\n\(app.debugDescription)",
                file: file,
                line: line
            )
        }
        let frame = element.frame
        XCTAssertFalse(frame.isEmpty, "No accessibility frame: \(name)", file: file, line: line)
        if requireInsideWindow {
            let appFrame = app.windows.firstMatch.frame
            let roundingTolerance: CGFloat = 1
            XCTAssertGreaterThanOrEqual(
                frame.minX,
                appFrame.minX - roundingTolerance,
                "Target extends left of app window: \(name)",
                file: file,
                line: line
            )
            XCTAssertGreaterThanOrEqual(
                frame.minY,
                appFrame.minY - roundingTolerance,
                "Target extends above app window: \(name)",
                file: file,
                line: line
            )
            XCTAssertLessThanOrEqual(
                frame.maxX,
                appFrame.maxX + roundingTolerance,
                "Target extends right of app window: \(name)",
                file: file,
                line: line
            )
            XCTAssertLessThanOrEqual(
                frame.maxY,
                appFrame.maxY + roundingTolerance,
                "Target extends below app window: \(name)",
                file: file,
                line: line
            )
        }
        return element
    }

    @discardableResult
    func requireDialTarget(
        _ element: XCUIElement,
        in app: XCUIApplication,
        named name: String,
        timeout: TimeInterval = 20,
        requireEnabled: Bool = true,
        requireInsideWindow: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let target = requireElement(
            element,
            in: app,
            named: name,
            timeout: timeout,
            requireInsideWindow: requireInsideWindow,
            file: file,
            line: line
        )
        if requireEnabled {
            XCTAssertTrue(
                target.isEnabled,
                "Dial target is disabled: \(name)",
                file: file,
                line: line
            )
        }
        XCTAssertGreaterThanOrEqual(
            target.frame.width,
            minimumDialTargetSide,
            "Target is narrower than 44 points: \(name)",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            target.frame.height,
            minimumDialTargetSide,
            "Target is shorter than 44 points: \(name)",
            file: file,
            line: line
        )
        return target
    }

    @discardableResult
    func waitUntil(
        timeout: TimeInterval = 20,
        message: @autoclosure () -> String = "Condition was not met before timeout",
        failOnTimeout: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line,
        predicate: @escaping () -> Bool
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in predicate() },
            object: nil
        )
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        if result != .completed, failOnTimeout {
            XCTFail(message(), file: file, line: line)
        }
        return result == .completed
    }

    @discardableResult
    func waitForStableFrame(
        of element: XCUIElement,
        named name: String,
        in app: XCUIApplication? = nil,
        timeout: TimeInterval = 20,
        extraCondition: ((CGRect) -> Bool)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> CGRect {
        var previousFrame: CGRect?
        var stableSamples = 0
        let stabilized = waitUntil(
            timeout: timeout,
            message:
                "Frame did not stabilize for \(name)\(app.map { "\n\($0.debugDescription)" } ?? "")",
            file: file,
            line: line
        ) {
            let frame = element.frame
            guard element.exists, !frame.isEmpty, frame.width > 0, frame.height > 0,
                extraCondition?(frame) ?? true
            else {
                return false
            }
            if previousFrame == frame {
                stableSamples += 1
            } else {
                previousFrame = frame
                stableSamples = 0
            }
            return stableSamples >= 2
        }
        let frame = element.frame
        if stabilized {
            XCTAssertGreaterThan(frame.width, 0, name, file: file, line: line)
            XCTAssertGreaterThan(frame.height, 0, name, file: file, line: line)
        }
        return frame
    }

    func assertFrame(
        _ actual: CGRect,
        equals expected: CGRect,
        accuracy: CGFloat = 1,
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            actual.minX, expected.minX, accuracy: accuracy, "\(name) minX", file: file, line: line)
        XCTAssertEqual(
            actual.minY, expected.minY, accuracy: accuracy, "\(name) minY", file: file, line: line)
        XCTAssertEqual(
            actual.width, expected.width, accuracy: accuracy, "\(name) width", file: file,
            line: line)
        XCTAssertEqual(
            actual.height, expected.height, accuracy: accuracy, "\(name) height", file: file,
            line: line)
    }

    @discardableResult
    func revealElement(
        _ element: XCUIElement,
        in collection: XCUIElement,
        app: XCUIApplication,
        named name: String,
        maxSwipes: Int = 8,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable {
                return element
            }
            if collection.exists && collection.isHittable {
                collection.swipeUp()
            } else {
                break
            }
        }
        XCTAssertTrue(
            element.exists,
            "Missing \(name)\n\(app.debugDescription)",
            file: file,
            line: line
        )
        XCTAssertTrue(
            element.isHittable,
            "Not hittable: \(name)\n\(app.debugDescription)",
            file: file,
            line: line
        )
        return element
    }
}
