import XCTest

final class HostRouteEditorUITests: XCTestCase {
    func testFallbackRouteReorderingPersistsAfterSave() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo"]
        app.launchEnvironment["SHH_DEMO_MODE"] = "1"
        app.launch()

        let demoHost = app.staticTexts["Demo Workbox"]
        XCTAssertTrue(demoHost.waitForExistence(timeout: 20), app.debugDescription)
        demoHost.tap()
        app.buttons["Edit"].tap()

        let addRoute = app.buttons["Add fallback route"]
        XCTAssertTrue(addRoute.waitForExistence(timeout: 10), app.debugDescription)
        addRoute.tap()
        addRoute.tap()

        let firstRoute = app.textFields["host-editor-fallback-route-hostname-0"]
        let secondRoute = app.textFields["host-editor-fallback-route-hostname-1"]
        XCTAssertTrue(firstRoute.waitForExistence(timeout: 10), app.debugDescription)
        firstRoute.tap()
        firstRoute.typeText("route-a.example.com")
        secondRoute.tap()
        secondRoute.typeText("route-b.example.com")

        app.buttons["host-editor-fallback-route-down-0"].tap()
        app.buttons["host-editor-save-button"].tap()

        app.buttons["Edit"].tap()
        let savedFirstRoute = app.textFields["host-editor-fallback-route-hostname-0"]
        let savedSecondRoute = app.textFields["host-editor-fallback-route-hostname-1"]
        XCTAssertTrue(savedFirstRoute.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(savedFirstRoute.value as? String, "route-b.example.com")
        XCTAssertEqual(savedSecondRoute.value as? String, "route-a.example.com")
    }
}
