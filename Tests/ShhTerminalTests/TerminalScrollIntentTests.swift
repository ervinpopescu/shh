import XCTest

@testable import ShhTerminal

private final class TerminalOutputSink {
    var data = Data()
    var expectation: XCTestExpectation?

    func receive(_ data: Data) {
        self.data.append(data)
        expectation?.fulfill()
    }
}

final class TerminalScrollIntentTests: XCTestCase {
    func testPrimaryScrollbackNeverProducesPTYIntent() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(surface: .primary, mouseReporting: false)

        XCTAssertEqual(
            reducer.reduce(.init(phase: .began), context: context, state: &state), [.native])
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: -500), context: context, state: &state),
            [.native])
    }

    func testPrimaryMultiplexerWithMouseReportingEmitsWheelIntents() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .primary,
            mouseReporting: true
        )

        XCTAssertEqual(reducer.reduce(.init(phase: .began), context: context, state: &state), [])
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: -30), context: context, state: &state),
            [.mouseWheel(.up)]
        )
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: 30), context: context, state: &state),
            [.mouseWheel(.down)]
        )
    }

    func testPrimaryMultiplexerWithoutMouseReportingFallsBackToNativeScrollback() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .primary,
            mouseReporting: false
        )

        XCTAssertEqual(
            reducer.reduce(.init(phase: .began), context: context, state: &state), [.native])
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: -80), context: context, state: &state),
            [.native]
        )
    }

    func testAlternateScreenQuantizesRowsAndBoundsOutput() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .alternate, mouseReporting: false, rowHeight: 20, rowCount: 24)

        _ = reducer.reduce(.init(phase: .began), context: context, state: &state)
        let intents = reducer.reduce(
            .init(phase: .changed, translationY: -85), context: context, state: &state)
        XCTAssertEqual(intents, [.key(.up), .key(.up), .key(.up), .key(.up)])
        XCTAssertLessThanOrEqual(intents.count, 4)
    }

    func testMouseModeUsesWheelButtonsAndCancellationDoesNotLeakInput() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(surface: .alternate, mouseReporting: true)

        _ = reducer.reduce(.init(phase: .began), context: context, state: &state)
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: -30), context: context, state: &state),
            [.mouseWheel(.up)]
        )
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: 30), context: context, state: &state),
            [.mouseWheel(.down)]
        )
        XCTAssertTrue(
            reducer.reduce(.init(phase: .cancelled), context: context, state: &state).isEmpty)
        XCTAssertTrue(
            reducer.reduce(
                .init(phase: .changed, translationY: 100), context: context, state: &state
            ).isEmpty)
    }

    func testMouseModeBatchesWheelTicksWithinReducerLimit() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .alternate, mouseReporting: true, rowHeight: 20)

        _ = reducer.reduce(.init(phase: .began), context: context, state: &state)
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: -100), context: context, state: &state),
            Array(repeating: .mouseWheel(.up), count: 4),
            "Large movement remains batched but bounded to four wheel ticks"
        )
    }

    func testVelocityIsBoundedAndCanRequestPageIntent() {
        var reducer = TerminalScrollIntentReducer(maximumIntentsPerUpdate: 8)
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .alternate, mouseReporting: false, rowHeight: 20, rowCount: 24)

        _ = reducer.reduce(.init(phase: .began), context: context, state: &state)
        let intents = reducer.reduce(
            .init(phase: .changed, translationY: -100, velocityY: -10_000), context: context,
            state: &state)
        XCTAssertEqual(intents.first, .key(.pageUp))
        XCTAssertLessThanOrEqual(intents.count, 1)
    }

    func testFallbackSuppressesKeyIntentsAcrossGesture() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .alternate,
            mouseReporting: false,
            copyModeFallbackAvailable: true
        )
        XCTAssertEqual(
            reducer.reduce(.init(phase: .began), context: context, state: &state),
            [.copyModeFallback]
        )
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: -80, velocityY: -2_000), context: context,
                state: &state),
            []
        )
        XCTAssertEqual(
            reducer.reduce(
                .init(phase: .changed, translationY: 80, velocityY: 2_000), context: context,
                state: &state),
            []
        )
        XCTAssertEqual(
            reducer.reduce(.init(phase: .ended), context: context, state: &state),
            []
        )
    }

    func testAlternateScreenEmitsNavigationKeysWhenCopyModeFallbackUnavailable() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .alternate,
            mouseReporting: false,
            rowHeight: 20,
            rowCount: 24,
            copyModeFallbackAvailable: false
        )

        // Began phase must not emit copyModeFallback
        XCTAssertEqual(reducer.reduce(.init(phase: .began), context: context, state: &state), [])

        // Changed phase must emit navigation keys rather than being swallowed
        let upIntents = reducer.reduce(
            .init(phase: .changed, translationY: -85), context: context, state: &state)
        XCTAssertFalse(
            upIntents.isEmpty,
            "Alternate screen touches must not be swallowed when copyModeFallback is unavailable")
        XCTAssertEqual(upIntents, [.key(.up), .key(.up), .key(.up), .key(.up)])

        let downIntents = reducer.reduce(
            .init(phase: .changed, translationY: 50), context: context, state: &state)
        XCTAssertFalse(downIntents.isEmpty)
        XCTAssertEqual(downIntents, [.key(.down), .key(.down)])
    }

    func testFallbackStateResetsAfterModeExit() {
        var reducer = TerminalScrollIntentReducer()
        var state = TerminalScrollIntentReducer.State()
        let context = TerminalScrollContext(
            surface: .alternate,
            mouseReporting: false,
            copyModeFallbackAvailable: true
        )

        XCTAssertEqual(
            reducer.reduce(.init(phase: .began), context: context, state: &state),
            [.copyModeFallback])
        XCTAssertEqual(reducer.reduce(.init(phase: .ended), context: context, state: &state), [])
        XCTAssertEqual(
            reducer.reduce(.init(phase: .began), context: context, state: &state),
            [.copyModeFallback])

        XCTAssertEqual(
            reducer.reduce(.init(phase: .cancelled), context: context, state: &state), [])
        XCTAssertEqual(
            reducer.reduce(.init(phase: .began), context: context, state: &state),
            [.copyModeFallback])
    }

    @MainActor
    func testTerminalControllerCopyModeFallbackAvailabilityGating() {
        let controller = ShhTerminalController()

        // 1. Both disabled
        XCTAssertFalse(controller.copyModeFallbackEnabled)
        XCTAssertNil(controller.onCopyModeFallbackRequested)
        XCTAssertFalse(controller.isCopyModeFallbackAvailable)

        // 2. Enabled by session layer, but no handler registered (production state)
        controller.copyModeFallbackEnabled = true
        XCTAssertFalse(controller.isCopyModeFallbackAvailable)

        var requested = false
        controller.requestCopyModeFallback()
        XCTAssertFalse(requested, "Requesting copy mode fallback when unavailable must be a no-op")

        // 3. Enabled and handler registered
        controller.onCopyModeFallbackRequested = { requested = true }
        XCTAssertTrue(controller.isCopyModeFallbackAvailable)

        controller.requestCopyModeFallback()
        XCTAssertTrue(requested)

        // 4. Handler registered, but session layer disables fallback
        requested = false
        controller.copyModeFallbackEnabled = false
        XCTAssertFalse(controller.isCopyModeFallbackAvailable)

        controller.requestCopyModeFallback()
        XCTAssertFalse(requested)
    }
}

#if canImport(UIKit)
import UIKit
import SwiftTerm

extension TerminalScrollIntentTests {
    private struct MountedHostView {
        let controller: ShhTerminalController
        let hostView: ShhInternalTerminalHostView
        let coordinator: ShhTerminalView.Coordinator
        let window: UIWindow
    }

    @MainActor
    private func makeMountedHostView() -> MountedHostView {
        let controller = ShhTerminalController()
        let hostView = ShhInternalTerminalHostView(
            frame: CGRect(x: 0, y: 0, width: 393, height: 852),
            options: .default,
            controller: controller
        )
        let coordinator = ShhTerminalView.Coordinator(controller: controller)
        hostView.terminalDelegate = coordinator
        controller.attachEngine(hostView, firstResponder: hostView)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let vc = UIViewController()
        vc.view = hostView
        window.rootViewController = vc
        window.makeKeyAndVisible()
        hostView.layoutIfNeeded()
        return MountedHostView(
            controller: controller,
            hostView: hostView,
            coordinator: coordinator,
            window: window
        )
    }

    @MainActor
    func testHostViewPrimaryScreenScrollbackNeverInterceptsTouches() {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let controller = mounted.controller
        let hostView = mounted.hostView

        hostView.feed(text: "shh-terminal: primary buffer\r\nline 1\r\nline 2\r\nline 3\r\n")

        var ptyOutput = Data()
        controller.onOutput = { ptyOutput.append($0) }
        var fallbackRequested = false
        controller.onCopyModeFallbackRequested = { fallbackRequested = true }

        // Primary buffer, mouse reporting off
        XCTAssertFalse(hostView.gestureRecognizerShouldBegin(hostView.scrollGesture))

        // Even if gesture events are processed, native scroll produces 0 PTY bytes
        hostView.processScrollGesture(phase: .began, translationY: 0)
        hostView.processScrollGesture(phase: .changed, translationY: -100)
        hostView.processScrollGesture(phase: .ended, translationY: 0)

        XCTAssertTrue(ptyOutput.isEmpty, "Primary scrollback must never inject bytes into PTY")
        XCTAssertFalse(fallbackRequested)
    }

    @MainActor
    func testHostViewBridgeReadsCopiedSwiftTermState() {
        let controller = ShhTerminalController()
        let hostView = ShhInternalTerminalHostView(
            frame: .zero,
            options: .default,
            controller: controller
        )
        hostView.terminalDelegate = ShhTerminalView.Coordinator(controller: controller)
        controller.attachEngine(hostView, firstResponder: hostView)

        XCTAssertEqual(hostView.currentSize.columns, 80)
        XCTAssertEqual(hostView.currentSize.rows, 24)
        XCTAssertFalse(hostView.bracketedPasteMode)
        XCTAssertFalse(hostView.isAlternateScreenActive)

        hostView.feed(text: "\u{1b}[?2004h\u{1b}[?1049h")

        XCTAssertTrue(hostView.bracketedPasteMode)
        XCTAssertTrue(hostView.isAlternateScreenActive)

        hostView.feed(text: "\u{1b}[?1049l")
        XCTAssertFalse(hostView.isAlternateScreenActive)
    }

    @MainActor
    func testHostViewMouseModeTranslatesSwipesToWheelEvents() async {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let controller = mounted.controller
        let hostView = mounted.hostView

        // Turn on SGR mouse tracking: 1000h (mouse tracking), 1006h (SGR mode)
        hostView.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        hostView.feed(text: "htop - mouse reporting enabled\r\nTasks: 42, 110 thr; 1 running\r\n")

        XCTAssertTrue(hostView.gestureRecognizerShouldBegin(hostView.scrollGesture))

        let output = TerminalOutputSink()
        controller.onOutput = { output.receive($0) }

        // A physical upward swipe has negative translation and reports wheel-up.
        hostView.processScrollGesture(
            phase: .began,
            translationY: 0,
            location: CGPoint(x: 100, y: 100)
        )
        let wheelUp = expectation(description: "wheel-up output")
        output.expectation = wheelUp
        hostView.processScrollGesture(
            phase: .changed,
            translationY: -50,
            location: CGPoint(x: 100, y: 100)
        )
        await fulfillment(of: [wheelUp], timeout: 1)
        output.expectation = nil

        let dimensions = hostView.terminalDimensions
        let columnWidth = max(1, hostView.bounds.width / CGFloat(max(1, dimensions.cols)))
        let rowHeight = max(1, hostView.bounds.height / CGFloat(max(1, dimensions.rows)))
        let column = Int(floor(100 / columnWidth)) + 1
        let row = Int(floor(100 / rowHeight)) + 1
        XCTAssertEqual(
            Array(output.data),
            Array("\u{1b}[<64;\(column);\(row)M".utf8),
            "One touch update must emit exactly one SGR wheel-up event"
        )

        output.data.removeAll()
        hostView.processScrollGesture(phase: .ended, translationY: 0)

        // A separate physical downward swipe reports one wheel-down event.
        hostView.processScrollGesture(
            phase: .began, translationY: 0, location: CGPoint(x: 100, y: 100))
        let wheelDown = expectation(description: "wheel-down output")
        output.expectation = wheelDown
        hostView.processScrollGesture(
            phase: .changed,
            translationY: 50,
            location: CGPoint(x: 100, y: 100)
        )
        await fulfillment(of: [wheelDown], timeout: 1)
        output.expectation = nil
        XCTAssertEqual(
            Array(output.data),
            Array("\u{1b}[<65;\(column);\(row)M".utf8),
            "One touch update must emit exactly one SGR wheel-down event"
        )

        hostView.processScrollGesture(phase: .ended, translationY: 0)
    }

    @MainActor
    func testHostViewPrimaryTmuxMouseReportingRoutesWheelEvents() async {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let controller = mounted.controller
        let hostView = mounted.hostView

        controller.copyModeFallbackEnabled = true
        hostView.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        hostView.feed(text: "tmux: primary scrollback\r\nolder output\r\n")

        XCTAssertTrue(controller.copyModeFallbackEnabled)
        XCTAssertTrue(
            hostView.gestureRecognizerShouldBegin(hostView.scrollGesture),
            "Primary tmux scrolling must route through its enabled mouse protocol"
        )
        XCTAssertTrue(
            hostView.allowMouseReporting,
            "Mouse reporting stays enabled until the wheel gesture begins")

        let output = TerminalOutputSink()
        var fallbackRequested = false
        controller.onOutput = { output.receive($0) }
        controller.onCopyModeFallbackRequested = { fallbackRequested = true }

        hostView.processScrollGesture(phase: .began, translationY: 0, location: CGPoint(x: 0, y: 0))
        XCTAssertFalse(
            hostView.allowMouseReporting,
            "SwiftTerm's drag reporter must be suppressed during touch-wheel routing")
        let wheelUp = expectation(description: "tmux wheel-up output")
        output.expectation = wheelUp
        hostView.processScrollGesture(
            phase: .changed, translationY: -50, location: CGPoint(x: 0, y: 0))
        await fulfillment(of: [wheelUp], timeout: 1)
        output.expectation = nil
        let upOutput = String(decoding: output.data, as: UTF8.self)
        XCTAssertTrue(
            upOutput.contains("\u{1b}[<64;1;1M"), "Expected tmux wheel-up event: \(upOutput)")

        output.data.removeAll()
        let wheelDown = expectation(description: "tmux wheel-down output")
        output.expectation = wheelDown
        hostView.processScrollGesture(
            phase: .changed, translationY: 50, location: CGPoint(x: 0, y: 0))
        await fulfillment(of: [wheelDown], timeout: 1)
        output.expectation = nil
        let downOutput = String(decoding: output.data, as: UTF8.self)
        XCTAssertTrue(
            downOutput.contains("\u{1b}[<65;1;1M"), "Expected tmux wheel-down event: \(downOutput)")

        hostView.processScrollGesture(phase: .ended, translationY: 0)
        XCTAssertTrue(hostView.allowMouseReporting)
        XCTAssertTrue(output.data.count > 0)
        XCTAssertFalse(fallbackRequested, "Primary tmux scrolling must not enter copy mode")

        controller.copyModeFallbackEnabled = false
        hostView.setNeedsLayout()
        hostView.layoutIfNeeded()
        XCTAssertTrue(
            hostView.allowMouseReporting, "Leaving tmux mode must restore mouse reporting")
    }

    @MainActor
    func testHostViewPrimaryTmuxLegacyMouseReportingUsesLegacyWheelEncoding() async {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let controller = mounted.controller
        let hostView = mounted.hostView

        // Keep tracking enabled but explicitly select the legacy X10 protocol.
        hostView.feed(text: "\u{1b}[?1000h\u{1b}[?1006l")
        let output = TerminalOutputSink()
        controller.onOutput = { output.receive($0) }

        hostView.processScrollGesture(
            phase: .began,
            translationY: 0,
            location: CGPoint(x: 0, y: 0)
        )
        let wheelUp = expectation(description: "legacy wheel-up output")
        output.expectation = wheelUp
        hostView.processScrollGesture(
            phase: .changed,
            translationY: -50,
            location: CGPoint(x: 0, y: 0)
        )
        await fulfillment(of: [wheelUp], timeout: 1)
        output.expectation = nil

        XCTAssertEqual(
            Array(output.data),
            [0x1b, 0x5b, 0x4d, 0x60, 0x21, 0x21],
            "Legacy wheel-up must use button 4 and 1-based coordinates"
        )
        hostView.processScrollGesture(phase: .ended, translationY: 0)
    }

    @MainActor
    func testHostViewAlternateScreenQuantizesNavigationKeys() async {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let controller = mounted.controller
        let hostView = mounted.hostView

        // Enter alternate screen buffer
        hostView.feed(text: "\u{1b}[?1049h")
        hostView.feed(text: "less README.md (alternate screen, no mouse)\r\nline 1\r\nline 2\r\n")

        XCTAssertTrue(hostView.gestureRecognizerShouldBegin(hostView.scrollGesture))

        let output = TerminalOutputSink()
        controller.onOutput = { output.receive($0) }

        // Physical swipe up in alternate buffer -> arrow up
        hostView.processScrollGesture(phase: .began, translationY: 0)
        let arrowUp = expectation(description: "alternate-screen arrow-up output")
        output.expectation = arrowUp
        hostView.processScrollGesture(phase: .changed, translationY: -30)
        await fulfillment(of: [arrowUp], timeout: 1)
        output.expectation = nil

        let receivedUp = String(decoding: output.data, as: UTF8.self)
        XCTAssertTrue(
            receivedUp.contains("\u{1b}[A") || receivedUp.contains("\u{1b}OA"),
            "Expected arrow up sequence: \(receivedUp)")

        output.data.removeAll()
        // High velocity physical swipe up -> page up
        let pageUp = expectation(description: "alternate-screen page-up output")
        output.expectation = pageUp
        hostView.processScrollGesture(phase: .changed, translationY: -100, velocityY: -3000)
        await fulfillment(of: [pageUp], timeout: 1)
        output.expectation = nil
        let receivedPageDown = String(decoding: output.data, as: UTF8.self)
        XCTAssertTrue(
            receivedPageDown.contains("\u{1b}[5~"), "Expected page up sequence: \(receivedPageDown)"
        )

        hostView.processScrollGesture(phase: .ended, translationY: 0)
    }

    @MainActor
    func testHostViewTmuxFallbackSuppressesKeyInjectionAcrossFullGesture() {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let controller = mounted.controller
        let hostView = mounted.hostView

        // Enable tmux fallback mode and alternate buffer
        controller.copyModeFallbackEnabled = true
        hostView.feed(text: "\u{1b}[?1049h")
        hostView.feed(text: "[tmux 0:bash*] dev@server:~$\r\n")

        var fallbackCount = 0
        controller.onCopyModeFallbackRequested = { fallbackCount += 1 }

        var ptyOutput = Data()
        controller.onOutput = { ptyOutput.append($0) }

        // 1. Began phase emits fallback request
        hostView.processScrollGesture(phase: .began, translationY: 0)
        XCTAssertEqual(fallbackCount, 1, "Fallback callback must be invoked on began phase")
        XCTAssertTrue(ptyOutput.isEmpty, "Began phase must send 0 bytes to PTY")

        // 2. Changed phases with small, medium, and high velocity
        hostView.processScrollGesture(phase: .changed, translationY: -50, velocityY: -500)
        hostView.processScrollGesture(phase: .changed, translationY: 100, velocityY: 2000)
        hostView.processScrollGesture(phase: .changed, translationY: -200, velocityY: -5000)
        XCTAssertTrue(ptyOutput.isEmpty, "Changed phases must NEVER inject keys during fallback")

        // 3. Ended phase
        hostView.processScrollGesture(phase: .ended, translationY: 0)
        XCTAssertTrue(ptyOutput.isEmpty, "Ended phase must not send bytes to PTY")
        XCTAssertEqual(
            fallbackCount, 1, "Fallback callback should only be requested once per gesture")
    }

    @MainActor
    func
        testHostViewTmuxFallbackWithoutRegisteredHandlerEmitsNavigationKeysAndNeverSwallowsScrolling()
        async
    {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let controller = mounted.controller
        let hostView = mounted.hostView

        // Enable tmux fallback mode, but keep onCopyModeFallbackRequested nil (production state)
        controller.copyModeFallbackEnabled = true
        XCTAssertNil(controller.onCopyModeFallbackRequested)
        XCTAssertFalse(controller.isCopyModeFallbackAvailable)

        hostView.feed(text: "\u{1b}[?1049h")
        hostView.feed(text: "[tmux 0:bash*] dev@server:~$\r\n")

        let output = TerminalOutputSink()
        controller.onOutput = { output.receive($0) }

        // 1. Began phase
        hostView.processScrollGesture(phase: .began, translationY: 0)
        XCTAssertTrue(output.data.isEmpty, "Began phase must not send bytes to PTY")

        // 2. Changed phase with physical swipe up -> arrow up
        let arrowUp = expectation(description: "fallback arrow-up output")
        output.expectation = arrowUp
        hostView.processScrollGesture(phase: .changed, translationY: -30)
        await fulfillment(of: [arrowUp], timeout: 1)
        output.expectation = nil
        let receivedUp = String(decoding: output.data, as: UTF8.self)
        XCTAssertFalse(
            receivedUp.isEmpty,
            "Touch scrolling must never be swallowed when copy mode fallback handler is unwired")
        XCTAssertTrue(
            receivedUp.contains("\u{1b}[A") || receivedUp.contains("\u{1b}OA"),
            "Expected arrow up sequence: \(receivedUp)")

        output.data.removeAll()
        // 3. Changed phase with high velocity physical swipe up -> page up
        let pageUp = expectation(description: "fallback page-up output")
        output.expectation = pageUp
        hostView.processScrollGesture(phase: .changed, translationY: -100, velocityY: -3000)
        await fulfillment(of: [pageUp], timeout: 1)
        output.expectation = nil
        let receivedPageDown = String(decoding: output.data, as: UTF8.self)
        XCTAssertFalse(receivedPageDown.isEmpty, "Touch scrolling must emit page navigation keys")
        XCTAssertTrue(
            receivedPageDown.contains("\u{1b}[5~"), "Expected page up sequence: \(receivedPageDown)"
        )

        hostView.processScrollGesture(phase: .ended, translationY: 0)
    }

    @MainActor
    func testHostViewGestureExclusivityAndSelectionProtection() {
        let controller = ShhTerminalController()
        let hostView = ShhInternalTerminalHostView(
            frame: CGRect(x: 0, y: 0, width: 393, height: 852),
            options: .default,
            controller: controller
        )

        // Alternate screen active
        hostView.feed(text: "\u{1b}[?1049h")
        XCTAssertTrue(hostView.gestureRecognizerShouldBegin(hostView.scrollGesture))

        // Select text
        hostView.feed(text: "Some selectable text")
        hostView.setSelectionRange(start: Position(col: 0, row: 0), end: Position(col: 5, row: 0))
        XCTAssertFalse(
            hostView.gestureRecognizerShouldBegin(hostView.scrollGesture),
            "Gesture must not begin when active selection exists")
        hostView.selectNone()
        XCTAssertTrue(
            hostView.gestureRecognizerShouldBegin(hostView.scrollGesture),
            "Clearing selection must restore scrolling")

        // Gesture simultaneous recognition:
        // Pinch zoom should recognize simultaneously
        let pinch = UIPinchGestureRecognizer()
        XCTAssertTrue(
            hostView.gestureRecognizer(
                hostView.scrollGesture, shouldRecognizeSimultaneouslyWith: pinch))

        // Other pan gesture (e.g. SwiftTerm mouse drag) should NOT recognize simultaneously
        let pan = UIPanGestureRecognizer()
        XCTAssertFalse(
            hostView.gestureRecognizer(
                hostView.scrollGesture, shouldRecognizeSimultaneouslyWith: pan))
    }

    @MainActor
    func testHostViewDoesNotShadowSwiftTermTapRecognizersAndForwardsMouseTap() async {
        let mounted = makeMountedHostView()
        defer { _ = mounted }
        let hostView = mounted.hostView
        let controller = mounted.controller

        let singleTapRecognizers = (hostView.gestureRecognizers ?? []).compactMap {
            $0 as? UITapGestureRecognizer
        }.filter { $0.numberOfTapsRequired == 1 }
        XCTAssertEqual(
            singleTapRecognizers.count,
            1,
            "Host view must not add a competing single-tap recognizer that cancels SwiftTerm taps")

        let output = TerminalOutputSink()
        let clickReceived = expectation(description: "SGR mouse press and release forwarded")
        var fulfilled = false
        controller.onOutput = { data in
            output.receive(data)
            let text = String(decoding: output.data, as: UTF8.self)
            if !fulfilled && text.contains("\u{1b}[<0;") && text.contains("M")
                && text.contains("m")
            {
                fulfilled = true
                clickReceived.fulfill()
            }
        }

        // Enable VT200 + SGR mouse reporting (used by Herdr, tmux, and interactive TUIs).
        hostView.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")

        XCTAssertTrue(hostView.forwardTap(at: CGPoint(x: 24, y: 40)))
        await fulfillment(of: [clickReceived], timeout: 1)

        let received = String(decoding: output.data, as: UTF8.self)
        XCTAssertTrue(
            received.contains("\u{1b}[<0;") && received.contains("M"),
            "Expected SGR press: \(received)")
        XCTAssertTrue(received.contains("m"), "Expected SGR release: \(received)")

        // Disabling mouse reporting stops tap forwarding.
        output.data.removeAll()
        hostView.feed(text: "\u{1b}[?1000l")
        XCTAssertFalse(hostView.forwardTap(at: CGPoint(x: 24, y: 40)))
        XCTAssertTrue(output.data.isEmpty)
    }
}
#endif
