import ShhCore
import XCTest

@testable import ShhTerminal

#if canImport(UIKit) && canImport(SwiftUI)
import UIKit
import SwiftUI
#endif

@MainActor
final class ShhTerminalControllerTests: XCTestCase {
    private final class StubTerminalEngine: TerminalEngineBridge {
        var bracketedPasteMode = false
        var isAlternateScreenActive = false
        var currentSize: TerminalSize
        var appliedFontSize: Double?
        var appliedTheme: TerminalThemePreset?
        var recalculationCount = 0
        var matchSummary: (index: Int, total: Int)
        var selection: String?
        var transcript: String

        init(
            currentSize: TerminalSize = TerminalSize(columns: 80, rows: 24),
            matchSummary: (index: Int, total: Int) = (0, 0),
            selection: String? = nil,
            transcript: String = ""
        ) {
            self.currentSize = currentSize
            self.matchSummary = matchSummary
            self.selection = selection
            self.transcript = transcript
        }

        func feed(data: Data) {}
        func feed(text: String) {}
        func resize(size: TerminalSize) { currentSize = size }
        func setFontSize(_ pointSize: Double) { appliedFontSize = pointSize }
        func setTheme(_ theme: TerminalThemePreset) { appliedTheme = theme }
        func recalculateSize() { recalculationCount += 1 }
        func changeScrollback(_ limit: Int) {}
        func findNext(_ term: String) -> Bool { true }
        func findPrevious(_ term: String) -> Bool { true }
        func searchMatchSummary(_ term: String) -> (index: Int, total: Int) { matchSummary }
        func clearSearch() {}
        func selectAll() {}
        func selectNone() {}
        func getSelection() -> String? { selection }
        func currentTranscript(limit: Int) -> String { transcript }
    }

    private final class MemoryFontSizeStore: TerminalFontSizeStore {
        var value: Double?
        func load() -> Double? { value }
        func save(_ pointSize: Double) { value = pointSize }
    }

    func testDefaultConfigurationAndRenderingEngine() {
        let controller = ShhTerminalController()

        XCTAssertEqual(controller.configuration.scrollbackLimit, 5000)
        XCTAssertEqual(controller.configuration.resizeDebounceInterval, 0.150, accuracy: 0.001)
        XCTAssertEqual(controller.configuration.initialSize, TerminalSize(columns: 80, rows: 24))
        XCTAssertEqual(controller.size, TerminalSize(columns: 80, rows: 24))
        XCTAssertFalse(
            controller.isMetalEnabled,
            "CoreGraphics/CoreText rendering should be used by default (Metal disabled)")
        XCTAssertFalse(controller.bracketedPasteMode)
    }

    func testInboundFeedingAndHeadlessEcho() {
        let controller = ShhTerminalController()

        let inbound = Data("Welcome to Shh Terminal\r\n".utf8)
        controller.feed(inbound)

        guard let headless = controller.internalHeadlessTerminal else {
            XCTFail("Headless terminal should be initialized")
            return
        }

        XCTAssertEqual(headless.getCharacter(col: 0, row: 0), "W")
        XCTAssertEqual(headless.getCharacter(col: 1, row: 0), "e")
    }

    func testOutboundCallbacksOnSend() {
        let controller = ShhTerminalController()

        var received: [Data] = []
        controller.onOutput = { data in
            received.append(data)
        }

        controller.send(key: .escape)
        controller.send(key: .ctrlC)
        controller.send(text: "ls\n")

        XCTAssertEqual(received.count, 3)
        XCTAssertEqual(received[0], Data([0x1B]))
        XCTAssertEqual(received[1], Data([0x03]))
        XCTAssertEqual(received[2], Data("ls\n".utf8))
    }

    func testDebouncedResizeCallback() {
        let config = ShhTerminalConfiguration(
            resizeDebounceInterval: 0.040,
            initialSize: TerminalSize(columns: 80, rows: 24)
        )
        let controller = ShhTerminalController(configuration: config)

        let exp = expectation(description: "Debounced resize called")
        var deliveredSizes: [TerminalSize] = []
        controller.onResize = { size in
            deliveredSizes.append(size)
            exp.fulfill()
        }

        // Rapid resizes
        controller.handleResize(columns: 90, rows: 25)
        controller.handleResize(columns: 100, rows: 30)
        controller.handleResize(columns: 110, rows: 35)

        waitForExpectations(timeout: 1.0)
        XCTAssertEqual(deliveredSizes.count, 1)
        XCTAssertEqual(deliveredSizes.first, TerminalSize(columns: 110, rows: 35))
        XCTAssertEqual(controller.size, TerminalSize(columns: 110, rows: 35))
    }

    func testMeasuredViewportReflowsAttachedEngineAfterReset() {
        let controller = ShhTerminalController()
        controller.handleResize(columns: 42, rows: 18)
        controller.reset()

        let engine = StubTerminalEngine()
        controller.attachEngine(engine, firstResponder: nil)
        XCTAssertEqual(engine.currentSize, TerminalSize(columns: 42, rows: 18))
    }

    func testFlushResizeImmediatelyInvokesCallback() {
        let config = ShhTerminalConfiguration(
            resizeDebounceInterval: 1.0,
            initialSize: TerminalSize(columns: 80, rows: 24)
        )
        let controller = ShhTerminalController(configuration: config)

        var deliveredSizes: [TerminalSize] = []
        controller.onResize = { size in
            deliveredSizes.append(size)
        }

        controller.handleResize(columns: 120, rows: 40)
        XCTAssertTrue(deliveredSizes.isEmpty)

        controller.flushResize()
        // Allow MainActor task to complete
        let exp = expectation(description: "Flush delivered")
        DispatchQueue.main.async {
            exp.fulfill()
        }
        waitForExpectations(timeout: 1.0)

        XCTAssertEqual(deliveredSizes.count, 1)
        XCTAssertEqual(deliveredSizes.first, TerminalSize(columns: 120, rows: 40))
    }

    func testPasteRespectsBracketedPasteMode() {
        let controller = ShhTerminalController()

        var sentData: [Data] = []
        controller.onOutput = { sentData.append($0) }

        // Paste while bracketed paste is disabled
        controller.paste("echo unbracketed")
        XCTAssertEqual(sentData.last, Data("echo unbracketed".utf8))

        // Enable bracketed paste via inbound feed
        controller.feed("\u{1b}[?2004h")
        XCTAssertTrue(controller.bracketedPasteMode)

        // Paste while bracketed paste is enabled
        controller.paste("echo bracketed")
        let expectedStart = Data([0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E])
        let expectedEnd = Data([0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E])
        let expectedPayload = expectedStart + Data("echo bracketed".utf8) + expectedEnd
        XCTAssertEqual(sentData.last, expectedPayload)
    }

    func testTitleAndBellCallbacks() {
        let controller = ShhTerminalController()

        var reportedTitle: String?
        controller.onTitleChanged = { reportedTitle = $0 }

        var bellRang = false
        controller.onBell = { bellRang = true }

        // OSC 0/2 to set title: ESC ] 0 ; NewTitle BEL
        controller.feed("\u{1b}]0;RemoteServer\u{07}")
        controller.feed("\u{07}")  // BEL

        let exp = expectation(description: "Title and bell delivered")
        DispatchQueue.main.async {
            exp.fulfill()
        }
        waitForExpectations(timeout: 1.0)

        XCTAssertEqual(controller.title, "RemoteServer")
        XCTAssertEqual(reportedTitle, "RemoteServer")
        XCTAssertTrue(bellRang)
    }

    func testAlternateScreenBufferThroughController() {
        let controller = ShhTerminalController()

        XCTAssertFalse(controller.isAlternateScreenActive)

        controller.feed("\u{1b}[?1049h")
        XCTAssertTrue(controller.isAlternateScreenActive)

        controller.feed("\u{1b}[?1049l")
        XCTAssertFalse(controller.isAlternateScreenActive)
    }

    func testFirstResponderHooks() {
        let controller = ShhTerminalController()

        final class MockResponder: TerminalFirstResponderBridge {
            var active = false
            var isFirstResponder: Bool { active }
            func requestFirstResponder() -> Bool {
                active = true
                return true
            }
            func resignFirstResponder() -> Bool {
                active = false
                return true
            }
        }

        var responderChanges: [Bool] = []
        controller.onFirstResponderChange = { responderChanges.append($0) }

        // Request before view attached queues request
        controller.requestFirstResponder()
        XCTAssertTrue(controller.hasPendingFirstResponderRequest)
        XCTAssertFalse(controller.isFirstResponder)

        // Attach view
        let mockEngine = StubTerminalEngine(
            matchSummary: (1, 1),
            selection: "mock selection",
            transcript: "mock transcript"
        )
        let mockResponder = MockResponder()
        controller.attachEngine(mockEngine, firstResponder: mockResponder)

        // Pending request should have been consumed
        XCTAssertFalse(controller.hasPendingFirstResponderRequest)
        XCTAssertTrue(controller.isFirstResponder)
        XCTAssertEqual(responderChanges, [true])

        // Resign
        controller.resignFirstResponder()
        XCTAssertFalse(controller.isFirstResponder)
        XCTAssertEqual(responderChanges, [true, false])

        // Recover
        controller.recoverFirstResponder()
        XCTAssertTrue(controller.isFirstResponder)
        XCTAssertEqual(responderChanges, [true, false, true])
    }

    func testRiskyUnbracketedPasteDetection() {
        let controller = ShhTerminalController()

        // 1. Unbracketed mode (default)
        XCTAssertFalse(controller.bracketedPasteMode)

        // Single line commands: not risky
        XCTAssertFalse(controller.isRiskyUnbracketedPaste("echo hello"))
        XCTAssertFalse(controller.isRiskyUnbracketedPaste("ls -la"))
        XCTAssertFalse(controller.isRiskyUnbracketedPaste(""))
        XCTAssertFalse(controller.isRiskyUnbracketedPaste("   "))

        // Multi-line commands: risky because newlines execute commands without user review
        XCTAssertTrue(controller.isRiskyUnbracketedPaste("echo hello\necho world"))
        XCTAssertTrue(controller.isRiskyUnbracketedPaste("git pull\r\nrm -rf /"))
        XCTAssertTrue(controller.isRiskyUnbracketedPaste("first line\nsecond line\nthird line"))

        // 2. Bracketed paste mode enabled: ESC [ ? 2004 h
        controller.feed("\u{1b}[?2004h")
        XCTAssertTrue(controller.bracketedPasteMode)

        // Multi-line commands in bracketed paste mode are safe because shell frames with escape sequences
        XCTAssertFalse(controller.isRiskyUnbracketedPaste("echo hello\necho world"))
        XCTAssertFalse(controller.isRiskyUnbracketedPaste("git pull\r\nrm -rf /"))
    }

    func testHeadlessTranscriptAndSearchAffordances() {
        let controller = ShhTerminalController()

        controller.feed("first line match\r\nsecond line other\r\nthird line match\r\n")

        let transcript = controller.currentTranscript(limit: 10)
        XCTAssertTrue(transcript.contains("first line match"))
        XCTAssertTrue(transcript.contains("second line other"))
        XCTAssertTrue(transcript.contains("third line match"))

        // Search: match query
        let foundFirst = controller.findNext("match")
        XCTAssertTrue(foundFirst)

        let summary = controller.searchMatchSummary("match")
        XCTAssertEqual(summary.total, 2)
        XCTAssertEqual(summary.index, 1)

        let foundNext = controller.findNext("match")
        XCTAssertTrue(foundNext)
        let summary2 = controller.searchMatchSummary("match")
        XCTAssertEqual(summary2.index, 2)

        let foundPrev = controller.findPrevious("match")
        XCTAssertTrue(foundPrev)

        // Non-existent search
        let notFound = controller.findNext("nonexistent_term")
        XCTAssertFalse(notFound)
        let emptySummary = controller.searchMatchSummary("nonexistent_term")
        XCTAssertEqual(emptySummary.total, 0)

        // Clear search
        controller.clearSearch()
        let clearedSummary = controller.searchMatchSummary("match")
        XCTAssertEqual(clearedSummary.index, 0)
    }

    func testHeadlessSelectionAndResetAffordances() {
        let controller = ShhTerminalController()

        controller.feed("sample buffer line\r\n")

        XCTAssertNil(controller.getSelection())
        controller.selectAll()
        XCTAssertNotNil(controller.getSelection())
        XCTAssertTrue(controller.getSelection()?.contains("sample buffer line") == true)

        controller.selectNone()
        XCTAssertNil(controller.getSelection())

        // Reset
        controller.selectAll()
        controller.reset()
        XCTAssertNil(controller.getSelection())
        XCTAssertEqual(controller.title, "")
    }

    func testHandlePasteRequest_SafeVersusRisky() {
        let controller = ShhTerminalController()

        var outbound: [Data] = []
        controller.onOutput = { outbound.append($0) }

        var requestedRisky: [String] = []
        controller.onRiskyPasteRequested = { requestedRisky.append($0) }

        // 1. Single-line: not risky, immediately dispatched
        controller.handlePasteRequest("echo safe")
        XCTAssertEqual(requestedRisky.count, 0)
        XCTAssertEqual(outbound.count, 1)
        XCTAssertEqual(outbound.last, Data("echo safe".utf8))

        // 2. Multi-line unbracketed: risky, requests confirmation and does NOT dispatch to output
        controller.handlePasteRequest("git status\nrm -rf /")
        XCTAssertEqual(requestedRisky.count, 1)
        XCTAssertEqual(requestedRisky.last, "git status\nrm -rf /")
        XCTAssertEqual(
            outbound.count, 1, "Risky unbracketed paste must not be sent directly to onOutput")

        // 3. Multi-line bracketed: safe, immediately dispatched wrapped in bracketed paste markers
        controller.feed("\u{1b}[?2004h")
        XCTAssertTrue(controller.bracketedPasteMode)
        controller.handlePasteRequest("echo line 1\necho line 2")
        XCTAssertEqual(requestedRisky.count, 1)
        XCTAssertEqual(outbound.count, 2)
        XCTAssertEqual(outbound.last, Data("\u{1b}[200~echo line 1\necho line 2\u{1b}[201~".utf8))
    }

    func testResetCancelsDebouncedResize() {
        let config = ShhTerminalConfiguration(
            resizeDebounceInterval: 0.050,
            initialSize: TerminalSize(columns: 80, rows: 24)
        )
        let controller = ShhTerminalController(configuration: config)

        var resizeCalled = false
        controller.onResize = { _ in
            resizeCalled = true
        }

        controller.handleResize(columns: 100, rows: 40)
        // Reset immediately cancels debounced timer
        controller.reset()

        let exp = expectation(description: "Wait after reset")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.080) {
            exp.fulfill()
        }
        waitForExpectations(timeout: 1.0)

        XCTAssertFalse(resizeCalled, "Pending resize must be cancelled on reset")
    }

    func testUpdateFirstResponderClearsPendingRequest() {
        let controller = ShhTerminalController()

        controller.requestFirstResponder()
        XCTAssertTrue(controller.hasPendingFirstResponderRequest)
        XCTAssertFalse(controller.isFirstResponder)

        controller.updateFirstResponder(true)
        XCTAssertFalse(
            controller.hasPendingFirstResponderRequest,
            "Acquiring first responder must clear pending request")
        XCTAssertTrue(controller.isFirstResponder)
    }

    func testTerminalFontSizeUsesExplicitZoomAtDefaultAndAccessibilitySizes() {
        let defaultSize = TerminalFontSize.renderedPointSize(
            for: TerminalFontSize.defaultPointSize
        )
        let accessibilitySize = TerminalFontSize.renderedPointSize(
            for: TerminalFontSize.defaultPointSize
        )
        let zoomedSize = TerminalFontSize.renderedPointSize(for: 18)

        XCTAssertEqual(defaultSize, 14, accuracy: 0.01)
        XCTAssertEqual(accessibilitySize, defaultSize, accuracy: 0.01)
        XCTAssertEqual(zoomedSize, 18, accuracy: 0.01)
    }

    func testTerminalFontSizeClampsAndResets() {
        XCTAssertEqual(TerminalFontSize.minimumPointSize, 5.0)
        XCTAssertEqual(TerminalFontSize.presets, [6, 8, 10, 12, 14, 16, 18])
        XCTAssertEqual(TerminalFontSize.clamped(5.0), 5.0)
        XCTAssertEqual(TerminalFontSize.clamped(4.0), 5.0)
        XCTAssertEqual(TerminalFontSize.clamped(0.0), 5.0)
        XCTAssertEqual(TerminalFontSize.percentage(for: 5.0), 36)
        XCTAssertEqual(TerminalFontSize.percentage(for: 6.0), 43)
        XCTAssertEqual(TerminalFontSize.percentage(for: 8.0), 57)
        XCTAssertEqual(TerminalFontSize.percentage(for: 14.0), 100)

        let store = MemoryFontSizeStore()
        let controller = ShhTerminalController(fontSizeStore: store)

        controller.setTerminalFontSize(100)
        XCTAssertEqual(controller.terminalFontSize, TerminalFontSize.maximumPointSize)
        controller.setTerminalFontSize(1)
        XCTAssertEqual(controller.terminalFontSize, TerminalFontSize.minimumPointSize)
        XCTAssertEqual(controller.terminalFontSize, 5.0)
        XCTAssertEqual(controller.terminalFontSizePercentage, 36)
        controller.setTerminalFontSize(5.0)
        XCTAssertEqual(controller.terminalFontSize, 5.0)
        XCTAssertEqual(controller.terminalFontSizePercentage, 36)
        controller.resetTerminalFontSize()
        XCTAssertEqual(controller.terminalFontSize, TerminalFontSize.defaultPointSize)
        XCTAssertEqual(controller.terminalFontSizePercentage, 100)
    }

    func testTerminalFontSizePersistenceAndShortcuts() {
        let store = MemoryFontSizeStore()
        let first = ShhTerminalController(fontSizeStore: store)
        first.handleZoomShortcut(.increase)
        XCTAssertEqual(store.value, TerminalFontSize.defaultPointSize + 1)

        let restored = ShhTerminalController(fontSizeStore: store)
        XCTAssertEqual(restored.terminalFontSize, 15)
        _ = restored.handleZoomShortcut(.decrease)
        XCTAssertEqual(restored.terminalFontSize, 14)
        _ = restored.handleZoomShortcut(.reset)
        XCTAssertEqual(restored.terminalFontSize, 14)
    }

    func testPinchScalingUsesGestureBaselineAndClamps() {
        let controller = ShhTerminalController(
            configuration: ShhTerminalConfiguration(initialFontSize: 14),
            fontSizeStore: MemoryFontSizeStore()
        )

        controller.applyPinch(scale: 1.5, basePointSize: 14)
        XCTAssertEqual(controller.terminalFontSize, 21)
        controller.applyPinch(scale: 10, basePointSize: 14)
        XCTAssertEqual(controller.terminalFontSize, TerminalFontSize.maximumPointSize)
        controller.applyPinch(scale: 0, basePointSize: 14)
        XCTAssertEqual(controller.terminalFontSize, TerminalFontSize.maximumPointSize)
    }

    func testFontChangeRecalculatesGeometryAndDeliversResize() {
        let config = ShhTerminalConfiguration(resizeDebounceInterval: 0.01)
        let controller = ShhTerminalController(
            configuration: config,
            fontSizeStore: MemoryFontSizeStore()
        )
        let engine = StubTerminalEngine(currentSize: TerminalSize(columns: 100, rows: 30))
        controller.attachEngine(engine, firstResponder: nil)

        let exp = expectation(description: "font resize delivered")
        var delivered: TerminalSize?
        controller.onResize = { size in
            delivered = size
            exp.fulfill()
        }
        controller.setTerminalFontSize(18)
        waitForExpectations(timeout: 1)

        XCTAssertEqual(engine.appliedFontSize, 18)
        XCTAssertEqual(engine.recalculationCount, 1)
        XCTAssertEqual(delivered, engine.currentSize)
    }

    func testThemePreferencePersistsAcrossControllers() {
        let defaults = UserDefaults(suiteName: "ShhTerminalTests.theme")!
        defaults.removePersistentDomain(forName: "ShhTerminalTests.theme")
        let store = UserDefaultsTerminalThemeStore(userDefaults: defaults)
        let first = ShhTerminalController(themeStore: store)
        first.setTerminalTheme(.dracula)
        let restored = ShhTerminalController(themeStore: store)
        XCTAssertEqual(restored.terminalTheme, .dracula)
        defaults.removePersistentDomain(forName: "ShhTerminalTests.theme")
    }

    func testThemeApplicationUpdatesControllerWithoutResettingSize() {
        let controller = ShhTerminalController()
        let engine = StubTerminalEngine()
        controller.attachEngine(engine, firstResponder: nil)
        controller.setTerminalTheme(.nord)

        XCTAssertEqual(controller.terminalTheme, .nord)
        XCTAssertEqual(engine.appliedTheme, .nord)
        XCTAssertEqual(controller.size, TerminalSize(columns: 80, rows: 24))
    }

    func testExplicitInitialThemeOverridesPersistedThemeStore() {
        let defaults = UserDefaults(suiteName: "ShhTerminalTests.explicitInitialTheme")!
        defaults.removePersistentDomain(forName: "ShhTerminalTests.explicitInitialTheme")
        defer {
            defaults.removePersistentDomain(forName: "ShhTerminalTests.explicitInitialTheme")
        }

        let store = UserDefaultsTerminalThemeStore(userDefaults: defaults)
        store.save(.dracula)

        let implicit = ShhTerminalController(themeStore: store)
        XCTAssertEqual(implicit.terminalTheme, .dracula)

        let explicitLight = ShhTerminalController(
            configuration: ShhTerminalConfiguration(initialTheme: .catppuccinLatte),
            themeStore: store
        )
        XCTAssertEqual(explicitLight.terminalTheme, .catppuccinLatte)

        let explicitDefault = ShhTerminalController(
            configuration: ShhTerminalConfiguration(initialTheme: .catppuccinMocha),
            themeStore: store
        )
        XCTAssertEqual(explicitDefault.terminalTheme, .catppuccinMocha)
    }

    func testDetachEngineIdentityProtection() {
        let controller = ShhTerminalController()
        let engine1 = StubTerminalEngine()
        let engine2 = StubTerminalEngine()

        controller.attachEngine(engine1, firstResponder: nil)
        XCTAssertTrue(controller.attachedBridge === engine1)

        // Detaching a different engine must NOT sever the current attached engine
        controller.detachEngine(engine2)
        XCTAssertTrue(
            controller.attachedBridge === engine1,
            "Detaching non-matching bridge must not nil active bridge")

        // Detaching the active engine severs it
        controller.detachEngine(engine1)
        XCTAssertNil(controller.attachedBridge)
    }

    #if canImport(UIKit) && canImport(SwiftUI)
    func testResetWhileMountedFollowedByUpdateReattachAndVisibleByteDelivery() async {
        let controller = ShhTerminalController()
        let representable = ShhTerminalView(controller: controller)
        let coordinator = representable.makeCoordinator()

        // 1. Initial makeUIView attaches host view to controller
        let hostView = representable.makeUIView(coordinator: coordinator)
        representable.updateUIView(hostView, coordinator: coordinator)

        XCTAssertTrue(controller.persistentHostView === hostView)
        XCTAssertTrue(controller.attachedBridge === hostView)
        XCTAssertTrue(hostView.controller === controller)
        XCTAssertNil(
            hostView.inputAccessoryView,
            "hostView inputAccessoryView must be nil to prevent SwiftTerm accessory view")

        // 2. Initial visible byte delivery
        controller.feed(Data("Initial visible output\r\n".utf8))
        let initialTranscript = hostView.currentTranscript(limit: 10)
        XCTAssertTrue(initialTranscript.contains("Initial visible output"))

        // 3. Controller reset while mounted severs persistentHostView and attachedBridge
        controller.reset()
        XCTAssertNil(controller.persistentHostView)
        XCTAssertNil(controller.attachedBridge)

        // While detached, feeds only hit headless terminal, visible view does not receive bytes
        controller.feed(Data("Detached mid-stream\r\n".utf8))
        let detachedTranscript = hostView.currentTranscript(limit: 10)
        XCTAssertFalse(detachedTranscript.contains("Detached mid-stream"))

        // 4. SwiftUI updateUIView while view remains mounted must identity-aware reattach hostView
        representable.updateUIView(hostView, coordinator: coordinator)

        XCTAssertTrue(
            controller.persistentHostView === hostView,
            "updateUIView must reattach persistentHostView")
        XCTAssertTrue(
            controller.attachedBridge === hostView, "updateUIView must reattach active UI bridge")
        XCTAssertTrue(hostView.controller === controller)
        XCTAssertTrue(hostView.terminalDelegate === coordinator)

        // 5. Subsequent visible-byte delivery must now reach the visible terminal view
        controller.feed(Data("Visible bytes restored\r\n".utf8))
        let restoredTranscript = hostView.currentTranscript(limit: 10)
        XCTAssertTrue(
            restoredTranscript.contains("Visible bytes restored"),
            "Subsequent bytes must feed the visible terminal")

        // 6. Ordinary navigation dismantle must NOT sever host view or active engine
        ShhTerminalView.dismantleUIView(hostView, coordinator: coordinator)
        XCTAssertTrue(
            controller.persistentHostView === hostView,
            "Ordinary navigation dismantle must preserve persistentHostView")
        XCTAssertTrue(
            controller.attachedBridge === hostView,
            "Ordinary navigation dismantle must preserve attachedBridge for buffer streaming")

        controller.feed(Data("Streamed during background dismantle\r\n".utf8))
        let backgroundTranscript = hostView.currentTranscript(limit: 10)
        XCTAssertTrue(backgroundTranscript.contains("Streamed during background dismantle"))

        // Returning to view via makeUIView re-uses persistentHostView
        let returnedView = representable.makeUIView(coordinator: coordinator)
        XCTAssertTrue(returnedView === hostView)

        // Ordinary updateUIView when already attached remains stable
        representable.updateUIView(returnedView, coordinator: coordinator)
        XCTAssertTrue(controller.persistentHostView === hostView)
        XCTAssertTrue(controller.attachedBridge === hostView)

        // 7. Preserve paste interception through controller
        var outboundSent: [Data] = []
        controller.onOutput = { outboundSent.append($0) }
        var riskyPaste: String?
        controller.onRiskyPasteRequested = { riskyPaste = $0 }

        UIPasteboard.general.string = "safe paste command"
        hostView.paste(nil)
        XCTAssertEqual(outboundSent.last, Data("safe paste command".utf8))

        UIPasteboard.general.string = "risky\nmultiline"
        hostView.paste(nil)
        XCTAssertEqual(riskyPaste, "risky\nmultiline")

        // 8. Preserve VoiceOver transcript equivalence
        let fullTranscript = controller.currentTranscript(limit: 20)
        let viewTranscript = hostView.currentTranscript(limit: 20)
        XCTAssertEqual(
            fullTranscript, viewTranscript,
            "VoiceOver transcript through controller must match visible host view transcript")

        // 9. Preserve first responder behavior
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        window.addSubview(hostView)
        window.makeKeyAndVisible()

        controller.requestFirstResponder()
        hostView.didMoveToWindow()
        _ = hostView.becomeFirstResponder()
        XCTAssertTrue(controller.isFirstResponder)

        _ = hostView.resignFirstResponder()
        XCTAssertFalse(controller.isFirstResponder)
        hostView.removeFromSuperview()

        // 10. Preserve resize callbacks
        var reportedResize: TerminalSize?
        let resizeExp = expectation(description: "Resize delivered")
        controller.onResize = { size in
            reportedResize = size
            resizeExp.fulfill()
        }
        coordinator.sizeChanged(source: hostView, newCols: 132, newRows: 43)
        await Task.yield()
        XCTAssertEqual(
            controller.size,
            TerminalSize(columns: 132, rows: 43),
            "Viewport callback must update the controller on MainActor"
        )
        DispatchQueue.main.async {
            controller.flushResize()
        }

        await fulfillment(of: [resizeExp], timeout: 1.0)
        XCTAssertEqual(reportedResize, TerminalSize(columns: 132, rows: 43))
    }

    func testResizeCallbackFromMainThreadUsesMainActorHop() async {
        let configuration = ShhTerminalConfiguration(resizeDebounceInterval: 0)
        let controller = ShhTerminalController(configuration: configuration)
        let representable = ShhTerminalView(controller: controller)
        let coordinator = representable.makeCoordinator()
        let initialResizeExpectation = expectation(
            description: "Initial attachment resize delivered"
        )
        var initialSize: TerminalSize?
        controller.onResize = { size in
            initialSize = size
            initialResizeExpectation.fulfill()
        }

        let hostView = representable.makeUIView(coordinator: coordinator)
        await fulfillment(of: [initialResizeExpectation], timeout: 1.0)
        XCTAssertEqual(initialSize, TerminalSize(columns: 80, rows: 24))

        let resizeExpectation = expectation(description: "Main-thread callback delivered")
        controller.onResize = { size in
            XCTAssertEqual(size, TerminalSize(columns: 132, rows: 43))
            resizeExpectation.fulfill()
        }

        // DispatchQueue.main does not establish MainActor isolation for the
        // callback. The coordinator must hop through MainActor explicitly.
        DispatchQueue.main.async {
            coordinator.sizeChanged(source: hostView, newCols: 132, newRows: 43)
        }

        await fulfillment(of: [resizeExpectation], timeout: 1.0)
        XCTAssertEqual(controller.size, TerminalSize(columns: 132, rows: 43))
    }

    func testSynchronizeViewportMeasurementPublishesMountedGrid() {
        let controller = ShhTerminalController()
        let representable = ShhTerminalView(controller: controller)
        let hostingController = UIHostingController(rootView: representable)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        hostingController.view.layoutIfNeeded()

        guard let hostView = controller.persistentHostView else {
            XCTFail("persistentHostView should be populated after hostingController layout")
            return
        }
        let measuredSize = hostView.currentSize
        XCTAssertFalse(controller.hasMeasuredViewport)

        controller.synchronizeViewportMeasurement()

        XCTAssertTrue(controller.hasMeasuredViewport)
        XCTAssertEqual(controller.size, measuredSize)

        controller.synchronizeViewportMeasurement()
        XCTAssertEqual(controller.size, measuredSize)
        window.rootViewController = nil
    }

    func testShhTerminalViewHostingControllerResetAndReattach() {
        let controller = ShhTerminalController()
        let representable = ShhTerminalView(controller: controller)
        let hostingController = UIHostingController(rootView: representable)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        hostingController.view.layoutIfNeeded()

        guard let hostView = controller.persistentHostView else {
            XCTFail("persistentHostView should be populated after hostingController layout")
            return
        }
        XCTAssertTrue(controller.attachedBridge === hostView)

        // Reset while mounted
        controller.reset()
        XCTAssertNil(controller.persistentHostView)
        XCTAssertNil(controller.attachedBridge)

        // SwiftUI updateUIView triggered via hostingController update
        hostingController.rootView = ShhTerminalView(controller: controller)
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()

        XCTAssertTrue(
            controller.persistentHostView === hostView,
            "Hosting controller update must reattach host view")
        XCTAssertTrue(
            controller.attachedBridge === hostView,
            "Hosting controller update must reattach attachedBridge")

        controller.feed(Data("Hosting Visible Bytes\r\n".utf8))
        XCTAssertTrue(hostView.currentTranscript(limit: 10).contains("Hosting Visible Bytes"))
    }

    func testSetThemeUpdatesUIKitStyleAndIndicatorsForLightAndDarkThemes() {
        let defaults = UserDefaults(suiteName: "ShhTerminalTests.uikitTheme")!
        defaults.removePersistentDomain(forName: "ShhTerminalTests.uikitTheme")
        defer {
            defaults.removePersistentDomain(forName: "ShhTerminalTests.uikitTheme")
        }

        let store = UserDefaultsTerminalThemeStore(userDefaults: defaults)
        let controller = ShhTerminalController(
            configuration: ShhTerminalConfiguration(initialTheme: .catppuccinMocha),
            themeStore: store
        )
        let representable = ShhTerminalView(controller: controller)
        let coordinator = representable.makeCoordinator()
        let hostView = representable.makeUIView(coordinator: coordinator)

        XCTAssertEqual(hostView.appliedTheme, .catppuccinMocha)
        XCTAssertFalse(hostView.isOpaque)
        XCTAssertEqual(hostView.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(hostView.indicatorStyle, .white)
        XCTAssertEqual(hostView.keyboardAppearance, .dark)
        assertColorMatches(hostView.nativeBackgroundColor, TerminalThemePreset.catppuccinMocha.palette.background)
        if let layerBackground = hostView.layer.backgroundColor {
            assertColorMatches(UIColor(cgColor: layerBackground), TerminalThemePreset.catppuccinMocha.palette.background)
        } else {
            XCTFail("Expected layer.backgroundColor to reflect nativeBackgroundColor")
        }

        controller.setTerminalTheme(.catppuccinLatte)
        XCTAssertEqual(hostView.appliedTheme, .catppuccinLatte)
        XCTAssertFalse(hostView.isOpaque)
        XCTAssertEqual(hostView.overrideUserInterfaceStyle, .light)
        XCTAssertEqual(hostView.indicatorStyle, .black)
        XCTAssertEqual(hostView.keyboardAppearance, .light)
        assertColorMatches(hostView.nativeBackgroundColor, TerminalThemePreset.catppuccinLatte.palette.background)
        if let layerBackground = hostView.layer.backgroundColor {
            assertColorMatches(UIColor(cgColor: layerBackground), TerminalThemePreset.catppuccinLatte.palette.background)
        } else {
            XCTFail("Expected layer.backgroundColor to reflect nativeBackgroundColor")
        }

        controller.setTerminalTheme(.solarizedLight)
        XCTAssertEqual(hostView.appliedTheme, .solarizedLight)
        XCTAssertEqual(hostView.overrideUserInterfaceStyle, .light)
        XCTAssertEqual(hostView.indicatorStyle, .black)
        XCTAssertEqual(hostView.keyboardAppearance, .light)

        controller.setTerminalTheme(.dracula)
        XCTAssertEqual(hostView.appliedTheme, .dracula)
        XCTAssertEqual(hostView.overrideUserInterfaceStyle, .dark)
        XCTAssertEqual(hostView.indicatorStyle, .white)
        XCTAssertEqual(hostView.keyboardAppearance, .dark)
    }

    func testUpdateUIViewPropagatesThemeChangesOnAlreadyAttachedHostView() {
        let defaults = UserDefaults(suiteName: "ShhTerminalTests.updateUIViewTheme")!
        defaults.removePersistentDomain(forName: "ShhTerminalTests.updateUIViewTheme")
        defer {
            defaults.removePersistentDomain(forName: "ShhTerminalTests.updateUIViewTheme")
        }

        let store = UserDefaultsTerminalThemeStore(userDefaults: defaults)
        let controller = ShhTerminalController(
            configuration: ShhTerminalConfiguration(initialTheme: .catppuccinMocha),
            themeStore: store
        )
        let representable = ShhTerminalView(controller: controller)
        let coordinator = representable.makeCoordinator()
        let hostView = representable.makeUIView(coordinator: coordinator)
        XCTAssertEqual(hostView.appliedTheme, .catppuccinMocha)

        // Simulate stale theme on attached view, then verify updateUIView syncs it
        hostView.setTheme(.nord)
        XCTAssertEqual(hostView.appliedTheme, .nord)

        controller.setTerminalTheme(.catppuccinLatte)
        // Re-set stale theme directly on view without going through controller to test updateUIView path
        hostView.setTheme(.nord)
        XCTAssertEqual(hostView.appliedTheme, .nord)

        representable.updateUIView(hostView, coordinator: coordinator)
        XCTAssertEqual(hostView.appliedTheme, .catppuccinLatte)
        XCTAssertEqual(hostView.overrideUserInterfaceStyle, .light)
        XCTAssertEqual(hostView.indicatorStyle, .black)
        XCTAssertEqual(hostView.keyboardAppearance, .light)

        // Idempotent second pass keeps appliedTheme unchanged
        representable.updateUIView(hostView, coordinator: coordinator)
        XCTAssertEqual(hostView.appliedTheme, .catppuccinLatte)
    }

    private func assertColorMatches(
        _ color: UIColor,
        _ expected: TerminalColor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        XCTAssertTrue(color.getRed(&red, green: &green, blue: &blue, alpha: &alpha), file: file, line: line)
        XCTAssertEqual(red, CGFloat(expected.red) / 255.0, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(green, CGFloat(expected.green) / 255.0, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(blue, CGFloat(expected.blue) / 255.0, accuracy: 0.01, file: file, line: line)
        XCTAssertEqual(alpha, 1.0, accuracy: 0.01, file: file, line: line)
    }
    #endif
}
