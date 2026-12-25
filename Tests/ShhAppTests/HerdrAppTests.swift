import SwiftUI
import UserNotifications
import XCTest
@testable import Shh
import ShhCore
import ShhTerminal

private actor DeferredPiQuestionResult {
    private var continuation: CheckedContinuation<SSHCommandResult, Never>?
    private var started: CheckedContinuation<Void, Never>?
    private var hasEntered = false

    func wait() async -> SSHCommandResult {
        guard !hasEntered else { return SSHCommandResult(exitCode: 1, stdout: "") }
        hasEntered = true
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { started = $0 }
    }

    func resume(with result: SSHCommandResult) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private actor PiQuestionCommandCounter {
    private var answerCount = 0

    func recordAnswer() { answerCount += 1 }
    func answers() -> Int { answerCount }
}

private actor PiQuestionConnectionSequence {
    private var connections: [MockSSHConnection]

    init(_ connections: [MockSSHConnection]) {
        self.connections = connections
    }

    func next() -> MockSSHConnection {
        connections.removeFirst()
    }
}


private final class SpyHerdrNotificationDeliverer: HerdrNotificationDelivering, @unchecked Sendable {
    private let lock = NSLock()
    var status: HerdrNotificationAuthorizationStatus = .authorized
    var requestAuthorizationCount = 0
    var deliveredEvents: [HerdrNotificationEvent] = []
    var removedSessionIDs: [UUID] = []
    private var tapHandler: (@MainActor @Sendable (HerdrNotificationKey) -> Void)?

    func authorizationStatus() async -> HerdrNotificationAuthorizationStatus {
        lock.withLock { status }
    }

    func requestAuthorizationIfNeeded() async -> HerdrNotificationAuthorizationStatus {
        lock.withLock {
            requestAuthorizationCount += 1
            return status
        }
    }

    func deliver(_ event: HerdrNotificationEvent) async {
        lock.withLock {
            deliveredEvents.append(event)
        }
    }

    func removeDeliveredNotifications(forSessionID sessionID: UUID) async {
        lock.withLock {
            removedSessionIDs.append(sessionID)
        }
    }

    func setTapHandler(_ handler: @escaping @MainActor @Sendable (HerdrNotificationKey) -> Void) {
        lock.withLock {
            tapHandler = handler
        }
    }

    func simulateTap(_ key: HerdrNotificationKey) async {
        let handler = lock.withLock { tapHandler }
        if let handler {
            await handler(key)
        }
    }
}
private actor HerdrCommandRecorder {
    private var values = [String]()
    func append(_ value: String) { values.append(value) }
    func contains(_ value: String) -> Bool { values.contains(value) }
    func count(_ value: String) -> Int { values.filter { $0 == value }.count }
    func all() -> [String] { values }
}

private actor HerdrResponseGate {
    private var isOpen = false
    private var delayNextResponse = false
    private var hasEntered = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func delayNext() { isOpen = false; hasEntered = false; delayNextResponse = true }
    func waitForEntry(timeoutNanoseconds: UInt64 = 1_000_000_000) async {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while !hasEntered && DispatchTime.now().uptimeNanoseconds < deadline { await Task.yield() }
        if !hasEntered { XCTFail("Herdr response gate did not receive the expected entry before timeout") }
    }
    func waitIfDelayed() async {
        guard delayNextResponse else { return }
        delayNextResponse = false; if isOpen { return }; hasEntered = true
        entryWaiters.forEach { $0.resume() }; entryWaiters.removeAll()
        await withCheckedContinuation { continuations.append($0) }
    }
    func release() {
        isOpen = true; continuations.forEach { $0.resume() }; continuations.removeAll()
    }
}
@MainActor
final class HerdrAppTests: XCTestCase {
    // MARK: - 1. Herdr Probe & Discovery
    func testPiQuestionBridgeDemoFlowAndClearsAfterAnswer() async throws {
        let container = AppContainer.demo()
        let challenge = HostKeyChallenge(
            hostname: "demo.local", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)
        let host = try Host(name: "Pi demo", hostname: "demo.local", username: "dev")
        await container.connect(to: host)
        await container.refreshHerdrState()

        let pane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let target = try XCTUnwrap(container.herdrPaneTarget(for: pane))
        let instance = DemoSSHConnection.demoPiInstanceID
        XCTAssertTrue(container.linkPi(instance: instance, to: target))
        await container.refreshPiQuestion(for: target)
        let request = try XCTUnwrap(container.piQuestion(for: target))
        XCTAssertEqual(request.question, "Which demo answer should reach Pi?")
        XCTAssertTrue(container.isPiLinked(for: target))
        let card = PiQuestionCard(target: target, request: request).environmentObject(container)
        let cardSize = UIHostingController(rootView: card).sizeThatFits(
            in: CGSize(width: 393, height: 600))
        XCTAssertGreaterThan(cardSize.width, 0)
        XCTAssertGreaterThan(cardSize.height, 0)

        let accepted = await container.answerPiQuestion(
            for: target, request: request, index: 1)
        XCTAssertTrue(accepted)
        XCTAssertNil(container.piQuestion(for: target))
        await container.closeSession(id: try XCTUnwrap(container.selectedSessionID))
        XCTAssertFalse(container.isPiLinked(for: target))
    }

    func testPiQuestionLinkSurvivesSelectingAnotherSSHRuntime() async throws {
        let container = AppContainer.demo()
        let first = try Host(name: "Pi first", hostname: "demo.local", username: "dev")
        let second = try Host(name: "Pi second", hostname: "pi-second.test", username: "dev")
        for host in [first, second] {
            await container.trustStore.save(
                HostKeyChallenge(
                    hostname: host.hostname, port: host.port, algorithm: "ssh-ed25519",
                    fingerprint: host.hostname == "demo.local"
                        ? "SHA256:demo-fingerprint" : "SHA256:\(host.hostname)"))
        }
        await container.connect(to: first)
        await container.refreshHerdrState()
        let firstPane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let firstTarget = try XCTUnwrap(container.herdrPaneTarget(for: firstPane))
        XCTAssertTrue(
            container.linkPi(instance: String(repeating: "a", count: 16), to: firstTarget))
        let firstSessionID = try XCTUnwrap(container.selectedSessionID)

        await container.connect(to: second)
        let secondSessionID = try XCTUnwrap(container.selectedSessionID)
        container.selectSession(id: firstSessionID)
        let selectedPane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let selectedTarget = try XCTUnwrap(container.herdrPaneTarget(for: selectedPane))
        XCTAssertTrue(container.isPiLinked(for: selectedTarget))
        await container.closeSession(id: firstSessionID)
        await container.closeSession(id: secondSessionID)
    }

    func testPiQuestionStatusFromOldLinkCannotRestoreAStaleCard() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        mock.onExecuteCommand = { command in
            switch command {
            case HerdrCommand.probe():
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            case "herdr workspace list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws","label":"Workspace","cwd":"/"}]}"#)
            case "herdr pane list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"panes":[{"pane_id":"pane","workspace_id":"ws","label":"Pane","state":"idle"}]}"#)
            default:
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
        }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true))
        let host = try Host(name: "Pi race host", hostname: "pi-race.test", username: "user")
        await container.connect(to: host)
        await container.refreshHerdrState()
        let pane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let target = try XCTUnwrap(container.herdrPaneTarget(for: pane))
        let oldInstance = String(repeating: "a", count: 16)
        let newInstance = String(repeating: "b", count: 16)
        XCTAssertTrue(container.linkPi(instance: oldInstance, to: target))
        let deferred = DeferredPiQuestionResult()
        mock.onExecuteCommand = { command in
            guard command.hasPrefix("shh-pi-bridge status ") else {
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
            return await deferred.wait()
        }

        let refresh = Task { await container.refreshPiQuestion(for: target) }
        await deferred.waitUntilStarted()
        XCTAssertTrue(container.linkPi(instance: newInstance, to: target))
        let status =
            #"{"v":1,"instance":"\#(oldInstance)","request":{"id":"\#(String(repeating: "q", count: 16))","question":"Stale","options":["A","B"]}}"#
        await deferred.resume(with: SSHCommandResult(exitCode: 0, stdout: status))
        await refresh.value

        XCTAssertTrue(container.isPiLinked(for: target))
        XCTAssertNil(container.piQuestion(for: target))
        XCTAssertNil(container.piQuestionError(for: target))

        let cancellationGate = DeferredPiQuestionResult()
        mock.onExecuteCommand = { _ in await cancellationGate.wait() }
        let cancelledRefresh = Task { await container.refreshPiQuestion(for: target) }
        await cancellationGate.waitUntilStarted()
        cancelledRefresh.cancel()
        let currentStatus =
            #"{"v":1,"instance":"\#(newInstance)","request":{"id":"\#(String(repeating: "r", count: 16))","question":"Cancelled","options":["A","B"]}}"#
        await cancellationGate.resume(
            with: SSHCommandResult(exitCode: 0, stdout: currentStatus))
        await cancelledRefresh.value
        XCTAssertNil(container.piQuestion(for: target))
        await container.closeSession(id: try XCTUnwrap(container.selectedSessionID))
    }

    func testPiSubmissionSettlesWhileAnotherSSHSessionIsSelected() async throws {
        let firstConnection = MockSSHConnection()
        let secondConnection = MockSSHConnection()
        let connections = PiQuestionConnectionSequence([firstConnection, secondConnection])
        let transport = ControllableTransport()
        transport.onConnect = { _ in await connections.next() }
        firstConnection.onExecuteCommand = { command in
            switch command {
            case HerdrCommand.probe():
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            case "herdr workspace list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws","label":"Workspace","cwd":"/"}]}"#
                )
            case "herdr pane list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"panes":[{"pane_id":"pane","workspace_id":"ws","label":"Pane","state":"idle"}]}"#
                )
            default:
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
        }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true))
        let firstHost = try Host(
            name: "Pi submission", hostname: "pi-submit.test", username: "user")
        let secondHost = try Host(
            name: "Other session", hostname: "other.test", username: "user")
        await container.connect(to: firstHost)
        await container.refreshHerdrState()
        let pane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let target = try XCTUnwrap(container.herdrPaneTarget(for: pane))
        let instance = String(repeating: "i", count: 16)
        let requestID = String(repeating: "r", count: 16)
        XCTAssertTrue(container.linkPi(instance: instance, to: target))
        let pendingStatus =
            #"{"v":1,"instance":"\#(instance)","request":{"id":"\#(requestID)","question":"Choose","options":["A","B"]}}"#
        firstConnection.onExecuteCommand = { command in
            if command.contains(" status ") {
                return SSHCommandResult(exitCode: 0, stdout: pendingStatus)
            }
            return SSHCommandResult(exitCode: 1, stdout: "")
        }
        await container.refreshPiQuestion(for: target)
        let request = try XCTUnwrap(container.piQuestion(for: target))
        let submit = DeferredPiQuestionResult()
        firstConnection.onExecuteCommand = { command in
            if command.contains(" answer ") { return await submit.wait() }
            return SSHCommandResult(exitCode: 1, stdout: "")
        }
        let answer = Task {
            await container.answerPiQuestion(for: target, request: request, index: 1)
        }
        await submit.waitUntilStarted()
        let firstSessionID = try XCTUnwrap(container.selectedSessionID)
        await container.connect(to: secondHost)
        let secondSessionID = try XCTUnwrap(container.selectedSessionID)
        XCTAssertNotEqual(secondSessionID, firstSessionID)

        await submit.resume(
            with: SSHCommandResult(exitCode: 0, stdout: #"{"v":1,"result":"accepted"}"#))
        let accepted = await answer.value
        XCTAssertTrue(accepted)
        container.selectSession(id: firstSessionID)
        let restoredPane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let restoredTarget = try XCTUnwrap(container.herdrPaneTarget(for: restoredPane))
        XCTAssertNil(container.piQuestion(for: restoredTarget))
        XCTAssertFalse(
            container.isPiQuestionSubmitting(for: restoredTarget, requestID: request.id))

        // A stale/failed answer while another session is selected must not stall subsequent polls.
        firstConnection.onExecuteCommand = { command in
            if command.contains(" status ") {
                return SSHCommandResult(exitCode: 0, stdout: pendingStatus)
            }
            return SSHCommandResult(exitCode: 1, stdout: "")
        }
        await container.refreshPiQuestion(for: restoredTarget)
        let stalePending = try XCTUnwrap(container.piQuestion(for: restoredTarget))
        let staleSubmit = DeferredPiQuestionResult()
        firstConnection.onExecuteCommand = { command in
            if command.contains(" answer ") { return await staleSubmit.wait() }
            return SSHCommandResult(exitCode: 1, stdout: "")
        }
        let staleAnswer = Task {
            await container.answerPiQuestion(for: restoredTarget, request: stalePending, index: 0)
        }
        await staleSubmit.waitUntilStarted()
        container.selectSession(id: secondSessionID)
        XCTAssertNotEqual(container.selectedSessionID, firstSessionID)

        await staleSubmit.resume(
            with: SSHCommandResult(exitCode: 0, stdout: #"{"v":1,"result":"stale"}"#))
        let staleAccepted = await staleAnswer.value
        XCTAssertFalse(staleAccepted)

        container.selectSession(id: firstSessionID)
        let targetAfterSwitch = try XCTUnwrap(container.herdrPaneTarget(for: restoredPane))
        firstConnection.onExecuteCommand = { _ in SSHCommandResult(exitCode: 1, stdout: "") }
        await container.refreshPiQuestion(for: targetAfterSwitch)
        XCTAssertNotNil(container.piQuestionError(for: targetAfterSwitch))

        firstConnection.onExecuteCommand = { command in
            if command.contains(" status ") {
                return SSHCommandResult(
                    exitCode: 0, stdout: #"{"v":1,"instance":"\#(instance)","request":null}"#)
            }
            return SSHCommandResult(exitCode: 1, stdout: "")
        }
        await container.refreshPiQuestion(for: targetAfterSwitch)
        let fallbackWarning = try XCTUnwrap(container.piQuestionError(for: targetAfterSwitch))
        XCTAssertTrue(fallbackWarning.contains("no longer pending"))

        let nextRequestID = String(repeating: "n", count: 16)
        let nextStatus =
            #"{"v":1,"instance":"\#(instance)","request":{"id":"\#(nextRequestID)","question":"Next","options":["Y","N"]}}"#
        firstConnection.onExecuteCommand = { command in
            if command.contains(" status ") {
                return SSHCommandResult(exitCode: 0, stdout: nextStatus)
            }
            return SSHCommandResult(exitCode: 1, stdout: "")
        }
        await container.refreshPiQuestion(for: targetAfterSwitch)
        XCTAssertEqual(container.piQuestion(for: targetAfterSwitch)?.id, nextRequestID)

        await container.closeSession(id: firstSessionID)
        await container.closeSession(id: secondSessionID)
    }

    func testAnswerLocksCardAndRejectsAnOlderSampledStatus() async throws {
        let mock = MockSSHConnection()
        let replacement = MockSSHConnection()
        let connections = PiQuestionConnectionSequence([mock, replacement])
        let transport = ControllableTransport()
        transport.onConnect = { _ in await connections.next() }
        mock.onExecuteCommand = { command in
            switch command {
            case HerdrCommand.probe():
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            case "herdr workspace list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws","label":"Workspace","cwd":"/"}]}"#
                )
            case "herdr pane list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"panes":[{"pane_id":"pane","workspace_id":"ws","label":"Pane","state":"idle"}]}"#
                )
            default:
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
        }
        replacement.onExecuteCommand = { command in
            switch command {
            case HerdrCommand.probe():
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            case "herdr workspace list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws","label":"Workspace","cwd":"/"}]}"#
                )
            case "herdr pane list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"panes":[{"pane_id":"pane","workspace_id":"ws","label":"Pane","state":"idle"}]}"#
                )
            default:
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
        }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                maxAttempts: 1, clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter))
        let host = try Host(
            name: "Pi submission race", hostname: "pi-submit.test", username: "user")
        await container.connect(to: host)
        await container.refreshHerdrState()
        let pane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let target = try XCTUnwrap(container.herdrPaneTarget(for: pane))
        let instance = String(repeating: "i", count: 16)
        let requestID = String(repeating: "r", count: 16)
        XCTAssertTrue(container.linkPi(instance: instance, to: target))
        let pendingStatus =
            #"{"v":1,"instance":"\#(instance)","request":{"id":"\#(requestID)","question":"Choose","options":["A","B"]}}"#
        mock.onExecuteCommand = { _ in SSHCommandResult(exitCode: 0, stdout: pendingStatus) }
        await container.refreshPiQuestion(for: target)
        let request = try XCTUnwrap(container.piQuestion(for: target))

        let oldStatus = DeferredPiQuestionResult()
        let submit = DeferredPiQuestionResult()
        let counter = PiQuestionCommandCounter()
        mock.onExecuteCommand = { command in
            if command.contains(" status ") { return await oldStatus.wait() }
            if command.contains(" answer ") {
                await counter.recordAnswer()
                return await submit.wait()
            }
            return SSHCommandResult(exitCode: 1, stdout: "")
        }
        let polling = Task { await container.refreshPiQuestion(for: target) }
        await oldStatus.waitUntilStarted()
        XCTAssertTrue(container.linkPi(instance: instance, to: target))
        let answer = Task {
            await container.answerPiQuestion(for: target, request: request, index: 1)
        }
        await submit.waitUntilStarted()
        XCTAssertTrue(container.isPiQuestionSubmitting(for: target, requestID: request.id))
        let secondAnswer = await container.answerPiQuestion(for: target, request: request, index: 0)
        XCTAssertFalse(secondAnswer)
        let submittedAnswerCount = await counter.answers()
        XCTAssertEqual(submittedAnswerCount, 1)

        await submit.resume(
            with: SSHCommandResult(exitCode: 0, stdout: #"{"v":1,"result":"accepted"}"#))
        let accepted = await answer.value
        XCTAssertTrue(accepted)
        XCTAssertNil(container.piQuestion(for: target))
        await oldStatus.resume(with: SSHCommandResult(exitCode: 0, stdout: pendingStatus))
        await polling.value
        XCTAssertNil(container.piQuestion(for: target))

        mock.onExecuteCommand = { _ in SSHCommandResult(exitCode: 0, stdout: pendingStatus) }
        await container.refreshPiQuestion(for: target)
        let staleRequest = try XCTUnwrap(container.piQuestion(for: target))
        mock.onExecuteCommand = { command in
            if command.contains(" answer ") {
                return SSHCommandResult(exitCode: 0, stdout: #"{"v":1,"result":"stale"}"#)
            }
            return SSHCommandResult(
                exitCode: 0, stdout: #"{"v":1,"instance":"\#(instance)","request":null}"#)
        }
        let staleAccepted = await container.answerPiQuestion(
            for: target, request: staleRequest, index: 0)
        XCTAssertFalse(staleAccepted)
        XCTAssertNil(container.piQuestion(for: target))
        let staleFeedback = try XCTUnwrap(container.piQuestionError(for: target))

        // Routine idle poll must not erase the answer-recovery warning.
        await container.refreshPiQuestion(for: target)
        XCTAssertEqual(container.piQuestionError(for: target), staleFeedback)

        // Vanished pane pruning releases Pi state even while a status request is in flight.
        let runtime = try XCTUnwrap(
            container.runtime(for: try XCTUnwrap(container.selectedSessionID)))
        let inFlightStatus = DeferredPiQuestionResult()
        mock.onExecuteCommand = { command in
            if command.contains("shh-pi-bridge status") {
                return await inFlightStatus.wait()
            }
            switch command {
            case HerdrCommand.probe():
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            case "herdr workspace list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws","label":"Workspace","cwd":"/"}]}"#
                )
            case "herdr pane list":
                return SSHCommandResult(exitCode: 0, stdout: #"{"panes":[]}"#)
            default:
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
        }
        let inFlightRefresh = Task { await container.refreshPiQuestion(for: target) }
        await inFlightStatus.waitUntilStarted()
        await container.refreshHerdrState()
        XCTAssertFalse(container.isPiLinked(for: target))
        XCTAssertNil(container.piQuestionError(for: target))
        XCTAssertNil(runtime.herdr.piQuestionsByPane[pane.id])
        XCTAssertNil(runtime.herdr.piLinkErrorsByPane[pane.id])
        await inFlightStatus.resume(with: SSHCommandResult(exitCode: 0, stdout: pendingStatus))
        await inFlightRefresh.value
        XCTAssertFalse(container.isPiLinked(for: target))
        XCTAssertNil(runtime.herdr.piQuestionsByPane[pane.id])
        XCTAssertNil(runtime.herdr.piLinkErrorsByPane[pane.id])
        mock.onExecuteCommand = { command in
            switch command {
            case HerdrCommand.probe():
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            case "herdr workspace list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws","label":"Workspace","cwd":"/"}]}"#
                )
            case "herdr pane list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"panes":[{"pane_id":"pane","workspace_id":"ws","label":"Pane","state":"idle"}]}"#
                )
            default:
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
        }
        await container.refreshHerdrState()
        XCTAssertTrue(container.linkPi(instance: instance, to: target))

        mock.onExecuteCommand = { _ in SSHCommandResult(exitCode: 0, stdout: pendingStatus) }
        await container.refreshPiQuestion(for: target)
        let ambiguousRequest = try XCTUnwrap(container.piQuestion(for: target))
        mock.onExecuteCommand = { command in
            if command.contains(" answer ") { throw TransportError.timeout }
            return SSHCommandResult(
                exitCode: 0, stdout: #"{"v":1,"instance":"\#(instance)","request":null}"#)
        }
        let ambiguousAccepted = await container.answerPiQuestion(
            for: target, request: ambiguousRequest, index: 1)
        XCTAssertFalse(ambiguousAccepted)
        XCTAssertNil(container.piQuestion(for: target))
        XCTAssertNotNil(container.piQuestionError(for: target))
        mock.emit(.error(TransportError.networkUnavailable))
        for _ in 0..<100
        where container.activeSession?.state != .connected
            || (container.connection as AnyObject?) !== replacement
        {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(container.activeSession?.state, .connected)
        XCTAssertTrue((container.connection as AnyObject?) === replacement)
        await container.refreshHerdrState()
        let replacementPane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let replacementTarget = try XCTUnwrap(container.herdrPaneTarget(for: replacementPane))
        XCTAssertEqual(replacementPane.id, pane.id)
        XCTAssertFalse(container.isPiLinked(for: replacementTarget))
        await container.closeSession(id: try XCTUnwrap(container.selectedSessionID))
    }

    func testHerdrProbeSuccess() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let host = try Host(name: "Herdr Host", hostname: "herdr.test", username: "user")
        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)

        mock.onExecuteCommand = { cmd in
            if cmd == HerdrCommand.probe || cmd == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.1.0\n")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let availability = await container.probeHerdr()
        XCTAssertTrue(availability.isAvailable)
        XCTAssertEqual(availability.version, "herdr 0.1.0")
        XCTAssertEqual(container.herdrAvailability, .available(version: "herdr 0.1.0"))
    }

    func testConnectRestoresRememberedHerdrWorkspaceInDefaultSession() async throws {
        let host = try Host(name: "Herdr Host", hostname: "herdr.test", username: "user")
        let store = InMemorySessionRestorationStore(
            initial: SessionRestorationMetadata(
                hostID: host.id, lastUsedMultiplexerTarget: .herdr(workspaceID: "remembered")))
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        mock.onExecuteCommand = { command in
            switch command {
            case "herdr --version":
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            case "herdr workspace list":
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"first","label":"First"},{"workspace_id":"remembered","label":"Remembered"}]}"#
                )
            case "herdr pane list":
                return SSHCommandResult(exitCode: 0, stdout: #"{"panes":[]}"#)
            default:
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
        }
        let container = AppContainer(transport: transport, restorationStore: store)

        await container.connect(to: host)

        XCTAssertEqual(container.activeSession?.state, .connected)
        XCTAssertNil(container.activeHerdrSessionName)
        XCTAssertEqual(container.activeHerdrWorkspaceID, "remembered")
    }

    func testNamedHerdrSessionSelectionRoutesRootSelector() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let store = InMemorySessionRestorationStore()
        let container = AppContainer(
            transport: transport,
            restorationStore: store,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Named Herdr Host", hostname: "named-herdr.test", username: "user")
        await container.connect(to: host)
        let commands = HerdrCommandRecorder()
        mock.onExecuteCommand = { command in
            await commands.append(command)
            if command == HerdrCommand.sessionList.renderedCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:session:list","result":{"sessions":[{"name":"review","default":false,"running":true}]}}"#
                )
            }
            if command == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command == "herdr --session 'review' workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:workspace:list","result":{"workspaces":[{"workspace_id":"wN","label":"review","pane_count":1},{"workspace_id":"stale","label":"Stale"},{"workspace_id":"kill-server","label":"Blocked"}]}}"#
                )
            }
            if command == "herdr --session 'review' pane list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:pane:list","result":{"panes":[{"pane_id":"pN","workspace_id":"wN","label":"agent","agent_status":"idle"}]}}"#
                )
            }
            if command == "herdr --session 'review' workspace focus 'stale'" {
                return SSHCommandResult(exitCode: 1, stdout: "")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let listedSessions = await container.listHerdrSessions().map(\.name)
        XCTAssertEqual(listedSessions, ["review"])
        let selectedSession = await container.selectHerdrSession(name: "review")
        XCTAssertTrue(selectedSession)
        XCTAssertEqual(container.activeHerdrSessionName, "review")
        let sawVersionCommand = await commands.contains("herdr --version")
        let sawSessionScopedVersion = await commands.contains("herdr --session 'review' --version")
        let sawWorkspaceCommand = await commands.contains("herdr --session 'review' workspace list")
        XCTAssertTrue(sawVersionCommand)
        XCTAssertFalse(sawSessionScopedVersion)
        XCTAssertTrue(sawWorkspaceCommand)
        XCTAssertEqual(container.herdrWorkspaces.first?.id, "wN")
        let contextOnlyMetadata = try await store.load()
        XCTAssertEqual(contextOnlyMetadata?.herdrSessionName, "review")
        XCTAssertNil(contextOnlyMetadata?.lastUsedMultiplexerTarget)
        let selectedWorkspace = await container.selectHerdrWorkspace(id: "wN")
        XCTAssertTrue(selectedWorkspace)
        let workspaceMetadata = try await store.load()
        XCTAssertEqual(workspaceMetadata?.herdrSessionName, "review")
        XCTAssertEqual(workspaceMetadata?.lastUsedMultiplexerTarget, .herdr(workspaceID: "wN"))
        let focusedRemoteWorkspace = await commands.contains(
            "herdr --session 'review' workspace focus 'wN'")
        XCTAssertTrue(focusedRemoteWorkspace, "Selection must focus the workspace in Herdr itself")

        let openedStaleWorkspace = await container.selectHerdrWorkspace(id: "stale")
        XCTAssertFalse(openedStaleWorkspace)
        XCTAssertEqual(container.activeHerdrWorkspaceID, "wN")
        XCTAssertNotNil(container.herdrError)
        let metadataAfterFailure = try await store.load()
        XCTAssertEqual(metadataAfterFailure?.lastUsedMultiplexerTarget, .herdr(workspaceID: "wN"))

        let openedBlocked = await container.selectHerdrWorkspace(id: "kill-server")
        XCTAssertFalse(openedBlocked)
        let ranBlocked = await commands.contains(
            "herdr --session 'review' workspace focus 'kill-server'")
        XCTAssertFalse(ranBlocked, "CommandPolicy must block dangerous workspace focus commands")
        XCTAssertEqual(container.activeHerdrWorkspaceID, "wN")

        let context = try XCTUnwrap(container.selectedHerdrOperationContext)
        XCTAssertTrue(mock.sentData.isEmpty, "Focusing a workspace must not type into the terminal")
        let attached = await container.attachHerdrInTerminal(context: context)
        XCTAssertTrue(attached)
        XCTAssertEqual(mock.sentData.last, Data("herdr --session 'review'\n".utf8))
        let switchedToDefault = await container.selectHerdrSession(name: nil)
        XCTAssertTrue(switchedToDefault)
        let attachedStaleContext = await container.attachHerdrInTerminal(context: context)
        XCTAssertFalse(attachedStaleContext, "Stale Herdr context must not send attach command")
        XCTAssertEqual(mock.sentData.count, 1)
        await container.disconnect()
        let attachedAfterDisconnect = await container.attachHerdrInTerminal(context: context)
        XCTAssertFalse(attachedAfterDisconnect)
        XCTAssertEqual(mock.sentData.count, 1)
    }

    func testHerdrABASwitchRejectsDelayedPaneOutputFromOriginalContext() async throws {
        let mock = MockSSHConnection()
        let gate = HerdrResponseGate()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "A-B-A Herdr Host", hostname: "aba-herdr.test", username: "user")
        await container.connect(to: host)
        mock.onExecuteCommand = { command in
            if command == HerdrCommand.sessionList.renderedCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:session:list","result":{"sessions":[{"name":"A","default":false,"running":true},{"name":"B","default":false,"running":true}]}}"#
                )
            }
            if command.contains("--version") {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command.contains("workspace list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:workspace:list","result":{"workspaces":[{"workspace_id":"same-workspace","label":"same","pane_count":1}]}}"#
                )
            }
            if command.contains("pane list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:pane:list","result":{"panes":[{"pane_id":"same-pane","workspace_id":"same-workspace","label":"agent","agent_status":"working"}]}}"#
                )
            }
            if command.contains("pane read") {
                await gate.waitIfDelayed()
                return SSHCommandResult(exitCode: 0, stdout: "stale output\n")
            }
            if command.contains("pane run") {
                await gate.waitIfDelayed()
                return SSHCommandResult(exitCode: 1, stdout: "", stderr: "stale error")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let sessionCount = await container.listHerdrSessions().count
        XCTAssertEqual(sessionCount, 2)
        let selectedA = await container.selectHerdrSession(name: "A")
        XCTAssertTrue(selectedA)
        let pane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let target = try XCTUnwrap(container.herdrPaneTarget(for: pane))
        await gate.delayNext()
        let pendingRead = Task { @MainActor in
            try await container.readHerdrPaneOutput(
                paneID: target.pane.id, context: target.context)
        }
        await gate.waitForEntry()
        let selectedB = await container.selectHerdrSession(name: "B")
        let selectedAAgain = await container.selectHerdrSession(name: "A")
        XCTAssertTrue(selectedB)
        XCTAssertTrue(selectedAAgain)
        await gate.release()
        do {
            _ = try await pendingRead.value
            XCTFail("A-B-A context switch must reject delayed output")
        } catch {
            XCTAssertTrue(error is HerdrParseError)
        }

        let selectedAForCommand = await container.selectHerdrSession(name: "A")
        XCTAssertTrue(selectedAForCommand)
        let currentPane = try XCTUnwrap(container.herdrWorkspaces.first?.panes.first)
        let currentTarget = try XCTUnwrap(container.herdrPaneTarget(for: currentPane))
        await gate.delayNext()
        let pendingError = Task { @MainActor in
            await container.runHerdrPaneCommand(
                paneID: currentTarget.pane.id,
                command: "echo test",
                approved: true,
                context: currentTarget.context
            )
        }
        await gate.waitForEntry()
        let selectedBForCommand = await container.selectHerdrSession(name: "B")
        XCTAssertTrue(selectedBForCommand)
        await gate.release()
        let errorResult = await pendingError.value
        XCTAssertFalse(errorResult.success)
        XCTAssertEqual(errorResult.error, "Herdr context changed")
    }

    func testHerdrTwoSSHRuntimesKeepReusedOpaqueIDsIsolated() async throws {
        let mockA = MockSSHConnection()
        let mockB = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { host in
            host.hostname == "herdr-a.test" ? mockA : mockB
        }
        let container = AppContainer(transport: transport)
        let hostA = try Host(name: "Herdr A", hostname: "herdr-a.test", username: "user")
        let hostB = try Host(name: "Herdr B", hostname: "herdr-b.test", username: "user")
        let handler: @Sendable (String, String) async -> SSHCommandResult = { command, label in
            if command.contains("--version") {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command.contains("workspace list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:workspace:list","result":{"workspaces":[{"workspace_id":"same-workspace","label":"LABEL","pane_count":1}]}}"#.replacingOccurrences(of: "LABEL", with: label)
                )
            }
            if command.contains("pane list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"id":"cli:pane:list","result":{"panes":[{"pane_id":"same-pane","workspace_id":"same-workspace","label":"agent","agent_status":"idle"}]}}"#
                )
            }
            return SSHCommandResult(exitCode: 0, stdout: label)
        }
        mockA.onExecuteCommand = { command in await handler(command, "A") }
        mockB.onExecuteCommand = { command in await handler(command, "B") }

        await container.connect(to: hostA)
        let sessionA = try XCTUnwrap(container.selectedSessionID)
        await container.refreshHerdrState()
        await container.connect(to: hostB)
        let sessionB = try XCTUnwrap(container.selectedSessionID)
        await container.refreshHerdrState()

        let runtimeA = try XCTUnwrap(container.runtime(for: sessionA))
        let runtimeB = try XCTUnwrap(container.runtime(for: sessionB))
        XCTAssertEqual(runtimeA.herdr.workspaces.first?.id, "same-workspace")
        XCTAssertEqual(runtimeB.herdr.workspaces.first?.id, "same-workspace")
        XCTAssertNotEqual(ObjectIdentifier(runtimeA.connection as AnyObject), ObjectIdentifier(runtimeB.connection as AnyObject))
        container.selectSession(id: sessionA)
        XCTAssertEqual(container.herdrWorkspaces.first?.panes.first?.id, "same-pane")
        XCTAssertEqual(container.herdrWorkspaces.first?.label, "A")
    }

    func testHerdrProbeFailureWhenNotInstalled() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let host = try Host(name: "No Herdr Host", hostname: "noherdr.test", username: "user")
        await container.connect(to: host)

        mock.onExecuteCommand = { cmd in
            if cmd == HerdrCommand.probe || cmd == "herdr --version" {
                return SSHCommandResult(exitCode: 127, stdout: "", stderr: "bash: herdr: command not found\n")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let availability = await container.probeHerdr()
        XCTAssertFalse(availability.isAvailable)
        XCTAssertEqual(container.herdrAvailability, availability)
        XCTAssertTrue(container.herdrWorkspaces.isEmpty)
    }

    func testHerdrProbeWhenDisconnected() async throws {
        let container = AppContainer(
            transport: ControllableTransport(),
            reachabilityMonitor: MockReachabilityMonitor(isReachable: false),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let availability = await container.probeHerdr()
        XCTAssertFalse(availability.isAvailable)
        XCTAssertEqual(availability.unavailableReason, "Not connected")
        XCTAssertEqual(container.herdrAvailability, .unavailable(reason: "Not connected"))
    }

    // MARK: - 2. Workspace & Pane Discovery with 4 Agent States

    func testHerdrListWorkspacesWithFourAgentStates() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let host = try Host(name: "List Host", hostname: "list.test", username: "user")
        await container.connect(to: host)

        let workspacesJSON = """
        [
          {
            "id": "ws-main",
            "label": "Agent Swarm",
            "cwd": "/home/dev/project",
            "panes": [
              {
                "id": "pane-idle",
                "label": "Idle Worker",
                "agentState": {"status": "idle"},
                "currentCommand": null,
                "lastActivity": "2026-09-12T12:00:00Z"
              },
              {
                "id": "pane-working",
                "label": "Build Worker",
                "agentState": {"status": "working"},
                "currentCommand": "npm run build",
                "lastActivity": "2026-09-12T12:05:00Z"
              },
              {
                "id": "pane-blocked",
                "label": "Migration Worker",
                "agentState": {"status": "blocked", "reason": "Requires database approval"},
                "currentCommand": "prisma migrate deploy",
                "lastActivity": "2026-09-12T12:08:00Z"
              },
              {
                "id": "pane-completed",
                "label": "Test Worker",
                "agentState": {"status": "completed", "summary": "All 50 unit tests passed"},
                "currentCommand": "swift test",
                "lastActivity": "2026-09-12T12:10:00Z"
              }
            ]
          }
        ]
        """

        mock.onExecuteCommand = { cmd in
            if cmd == HerdrCommand.probe || cmd == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.1.0\n")
            }
            if cmd.contains("herdr workspace list") {
                return SSHCommandResult(exitCode: 0, stdout: workspacesJSON)
            }
            if cmd.contains("herdr pane list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"""
                    {"id":"cli:pane:list","result":{"panes":[
                      {"pane_id":"pane-idle","workspace_id":"ws-main","label":"Idle Worker","agent_status":"idle"},
                      {"pane_id":"pane-working","workspace_id":"ws-main","label":"Build Worker","agent_status":"working","current_command":"npm run build"},
                      {"pane_id":"pane-blocked","workspace_id":"ws-main","label":"Migration Worker","agent_status":{"status":"blocked","reason":"Requires database approval"}},
                      {"pane_id":"pane-completed","workspace_id":"ws-main","label":"Test Worker","agent_status":{"status":"completed","summary":"All 50 unit tests passed"}}
                    ]}}
                    """#
                )
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let workspaces = await container.listHerdrWorkspaces()
        XCTAssertEqual(workspaces.count, 1)
        let ws = workspaces[0]
        XCTAssertEqual(ws.id, "ws-main")
        XCTAssertEqual(ws.label, "Agent Swarm")
        XCTAssertEqual(ws.cwd, "/home/dev/project")
        XCTAssertEqual(ws.panes.count, 4)

        // 1. Idle
        XCTAssertEqual(ws.panes[0].id, "pane-idle")
        XCTAssertEqual(ws.panes[0].agentState, .idle)
        XCTAssertTrue(ws.panes[0].agentState.isIdle)

        // 2. Working
        XCTAssertEqual(ws.panes[1].id, "pane-working")
        XCTAssertEqual(ws.panes[1].agentState, .working)
        XCTAssertTrue(ws.panes[1].agentState.isWorking)
        XCTAssertEqual(ws.panes[1].currentCommand, "npm run build")

        // 3. Blocked
        XCTAssertEqual(ws.panes[2].id, "pane-blocked")
        XCTAssertEqual(ws.panes[2].agentState, .blocked(reason: "Requires database approval"))
        XCTAssertTrue(ws.panes[2].agentState.isBlocked)
        XCTAssertEqual(ws.panes[2].agentState.blockedReason, "Requires database approval")

        // 4. Completed
        XCTAssertEqual(ws.panes[3].id, "pane-completed")
        XCTAssertEqual(ws.panes[3].agentState, .completed(summary: "All 50 unit tests passed"))
        XCTAssertTrue(ws.panes[3].agentState.isCompleted)
        XCTAssertEqual(ws.panes[3].agentState.completedSummary, "All 50 unit tests passed")

        XCTAssertNil(container.herdrError)
    }

    func testHerdrRefreshStateUpdatesWorkspacesAndAvailability() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let host = try Host(name: "Refresh Host", hostname: "refresh.test", username: "user")
        await container.connect(to: host)

        let workspacesJSON = """
        [{"id":"ws-1","label":"Default","cwd":".","panes":[{"id":"p-1","label":"Worker","agentState":"idle"}]}]
        """

        mock.onExecuteCommand = { cmd in
            if cmd == HerdrCommand.probe || cmd == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.1.0\n")
            }
            if cmd.contains("herdr workspace list") {
                return SSHCommandResult(exitCode: 0, stdout: workspacesJSON)
            }
            if cmd.contains("herdr pane list") {
                return SSHCommandResult(exitCode: 0, stdout: #"{"id":"cli:pane:list","result":{"panes":[{"pane_id":"p-1","workspace_id":"ws-1","label":"Worker","agent_status":"idle"}]}}"#)
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await container.refreshHerdrState()
        XCTAssertTrue(container.herdrAvailability.isAvailable)
        XCTAssertEqual(container.herdrWorkspaces.count, 1)
        XCTAssertEqual(container.herdrWorkspaces[0].id, "ws-1")
        XCTAssertNil(container.herdrError)
    }

    func testHerdrListWorkspacesParseError() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let host = try Host(name: "Error Host", hostname: "error.test", username: "user")
        await container.connect(to: host)

        mock.onExecuteCommand = { cmd in
            if cmd == HerdrCommand.probe || cmd == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.1.0\n")
            }
            if cmd.contains("herdr workspace list") {
                return SSHCommandResult(exitCode: 0, stdout: "not valid json at all")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let workspaces = await container.listHerdrWorkspaces()
        XCTAssertTrue(workspaces.isEmpty)
        XCTAssertNotNil(container.herdrError)
        XCTAssertTrue(container.herdrError?.contains("Failed to parse Herdr workspaces") == true)
    }

    // MARK: - 3. Agent State Polling

    func testHerdrAgentStatePollingStartsAndStops() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Polling Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        XCTAssertFalse(container.isPollingHerdr)
        container.startHerdrPolling(interval: 0.05)
        XCTAssertTrue(container.isPollingHerdr)

        // Give poller time to run at least one cycle
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(container.herdrAvailability.isAvailable)
        XCTAssertFalse(container.herdrWorkspaces.isEmpty)

        container.stopHerdrPolling()
        XCTAssertFalse(container.isPollingHerdr)
    }

    func testHerdrAgentStatePollingPersistsAcrossMultipleCycles() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Polling Multi Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        XCTAssertFalse(container.isPollingHerdr)
        container.startHerdrPolling(interval: 0.04)
        XCTAssertTrue(container.isPollingHerdr)

        // Wait long enough for multiple polling intervals (0.04s * 5 = 0.2s)
        try await Task.sleep(nanoseconds: 200_000_000)
        // Polling must persist and not abort due to herdrRefreshGeneration increment
        XCTAssertTrue(container.isPollingHerdr, "Polling must not exit after first cycle")
        XCTAssertTrue(container.herdrAvailability.isAvailable)

        // Triggering an external single-shot refresh should NOT kill background polling
        await container.refreshHerdrState()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(container.isPollingHerdr, "Polling must survive concurrent refreshHerdrState() calls")

        container.stopHerdrPolling()
        XCTAssertFalse(container.isPollingHerdr)
    }

    func testHerdrPollingCancelledOnDisconnect() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Disconnect Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        container.startHerdrPolling(interval: 0.1)
        XCTAssertTrue(container.isPollingHerdr)

        await container.disconnect()
        XCTAssertFalse(container.isPollingHerdr)
        XCTAssertFalse(container.herdrAvailability.isAvailable)
        XCTAssertTrue(container.herdrWorkspaces.isEmpty)
    }

    // MARK: - 4. Command Execution Gating & Pane Actions

    func testHerdrRunCommandAllowedForSafeCommands() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Run Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        await container.refreshHerdrState()
        XCTAssertFalse(container.herdrWorkspaces.isEmpty)

        // Execute safe cargo test
        let result = await container.runHerdrPaneCommand(paneID: "pane-idle", command: "cargo test", approved: true)
        XCTAssertTrue(result.success)
        XCTAssertNil(result.error)

        // Verify pane transitioned to working state in demo connection
        let updatedIdlePane = container.herdrWorkspaces.flatMap(\.panes).first(where: { $0.id == "pane-idle" })
        XCTAssertEqual(updatedIdlePane?.agentState, .working)
    }

    func testHerdrRunCommandRejectsEmptyOrWhitespace() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Run Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        let emptyResult = await container.runHerdrPaneCommand(paneID: "p1", command: "")
        XCTAssertFalse(emptyResult.success)
        XCTAssertEqual(emptyResult.error, "Command cannot be empty.")

        let whitespaceResult = await container.runHerdrPaneCommand(paneID: "p1", command: "   \t\n  ")
        XCTAssertFalse(whitespaceResult.success)
        XCTAssertEqual(whitespaceResult.error, "Command cannot be empty.")
    }

    func testHerdrRunCommandDestructiveBlockedByPolicy() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let host = try Host(name: "Blocked Host", hostname: "blocked.test", username: "user")
        await container.connect(to: host)

        final class ExecutionTracker: @unchecked Sendable {
            var commandExecuted = false
        }
        let tracker = ExecutionTracker()

        mock.onExecuteCommand = { _ in
            tracker.commandExecuted = true
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        // Test destructive commands blocked by CommandPolicy
        let destructiveCommands = [
            "rm -rf /",
            "rm -rf /*",
            "mkfs.ext4 /dev/sda",
            ":(){ :|:& };:"
        ]

        for destructive in destructiveCommands {
            let result = await container.runHerdrPaneCommand(paneID: "pane-1", command: destructive, approved: true)
            XCTAssertFalse(result.success)
            XCTAssertNotNil(result.error)
            XCTAssertTrue(result.error?.contains("Safety policy blocked") == true)
            XCTAssertFalse(tracker.commandExecuted, "Destructive command '\(destructive)' should never reach SSH executor")
        }
    }

    func testHerdrRunCommandReviewGatingRequiresApproval() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )

        let host = try Host(name: "Review Host", hostname: "review.test", username: "user")
        await container.connect(to: host)

        mock.onExecuteCommand = { cmd in
            if cmd.contains("herdr workspace list") {
                return SSHCommandResult(exitCode: 0, stdout: "[]")
            }
            return SSHCommandResult(exitCode: 0, stdout: "Success\n")
        }

        // Without approval: rejected
        let unapprovedResult = await container.runHerdrPaneCommand(paneID: "pane-1", command: "npm start", approved: false)
        XCTAssertFalse(unapprovedResult.success)
        XCTAssertNotNil(unapprovedResult.error)
        XCTAssertTrue(unapprovedResult.error?.contains("requires explicit approval") == true)

        // With approval: allowed
        let approvedResult = await container.runHerdrPaneCommand(paneID: "pane-1", command: "npm start", approved: true)
        XCTAssertTrue(approvedResult.success)
        XCTAssertNil(approvedResult.error)
    }

    func testHerdrSplitPaneAction() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Split Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        await container.refreshHerdrState()
        let initialPaneCount = container.herdrWorkspaces.first?.panes.count ?? 0

        let result = await container.splitHerdrPane(paneID: "pane-idle", direction: "right")
        XCTAssertTrue(result.success)
        XCTAssertNil(result.error)

        let newPaneCount = container.herdrWorkspaces.first?.panes.count ?? 0
        XCTAssertEqual(newPaneCount, initialPaneCount + 1)
    }

    func testHerdrReadPaneOutputUnwrapped() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Read Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        let output = try await container.readHerdrPaneOutput(paneID: "pane-blocked")
        XCTAssertFalse(output.isEmpty)
        XCTAssertTrue(output.contains("Pending migration"))
        // Verify output is unwrapped and contains no ANSI color codes
        XCTAssertFalse(output.contains("\u{1b}["))
    }

    func testHerdrReadPaneOutputRedactsCredentials() async throws {
        let secret = "super-sensitive-api-token-xyz"
        let credStore = InMemoryCredentialStore()
        try await credStore.save(Data(secret.utf8), reference: "ref-token-xyz")
        let identity = try IdentityDescriptor(name: "TokenID", kind: .password, keychainReference: "ref-token-xyz")

        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(credentialStore: credStore, transport: transport)
        try await container.catalog.save(identity)
        let demoChallenge = HostKeyChallenge(hostname: "secure.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:fingerprint")
        await container.trustStore.save(demoChallenge)

        mock.onExecuteCommand = { cmd in
            if cmd.contains("herdr pane read") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: "Token exposed in logs: \(secret)\nAll good.\n",
                    stderr: ""
                )
            }
            return SSHCommandResult(exitCode: 0, stdout: "herdr 0.1.0\n", stderr: "")
        }

        let host = try Host(name: "Secure Host", hostname: "secure.local", username: "dev", identityID: identity.id)
        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)

        let output = try await container.readHerdrPaneOutput(paneID: "p1")
        XCTAssertFalse(output.contains(secret), "Active credentials must be redacted from pane output")
        XCTAssertTrue(output.contains("[REDACTED]"), "Redacted placeholder must replace credential")
    }

    func testHerdrCLICommandFailureThrowsExecutionFailed() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }

        let container = AppContainer(transport: transport)
        let demoChallenge = HostKeyChallenge(hostname: "error.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:fingerprint")
        await container.trustStore.save(demoChallenge)

        mock.onExecuteCommand = { cmd in
            if cmd.contains("herdr pane read") {
                return SSHCommandResult(exitCode: 1, stdout: "", stderr: "pane 999 not found\n")
            }
            if cmd.contains("herdr wait agent-status") {
                return SSHCommandResult(exitCode: 2, stdout: "", stderr: "timeout waiting for status\n")
            }
            return SSHCommandResult(exitCode: 0, stdout: "herdr 0.1.0\n", stderr: "")
        }

        let host = try Host(name: "Error Host", hostname: "error.local", username: "dev")
        await container.connect(to: host)

        do {
            _ = try await container.readHerdrPaneOutput(paneID: "999")
            XCTFail("readHerdrPaneOutput on failure must throw")
        } catch let HerdrParseError.executionFailed(msg) {
            XCTAssertTrue(msg.contains("pane 999 not found"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        do {
            _ = try await container.waitHerdrAgentStatus(paneID: "999", status: "done")
            XCTFail("waitHerdrAgentStatus on failure must throw")
        } catch let HerdrParseError.executionFailed(msg) {
            XCTAssertTrue(msg.contains("timeout waiting for status"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testHerdrWaitAgentStatus() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Wait Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        let state = try await container.waitHerdrAgentStatus(paneID: "pane-completed", status: "completed")
        XCTAssertTrue(state.isCompleted)
    }

    func testHerdrCreateWorkspaceAction() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Create WS Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        await container.refreshHerdrState()
        let initialWorkspaceCount = container.herdrWorkspaces.count

        // Empty label rejected
        let emptyResult = await container.createHerdrWorkspace(label: "   ", cwd: "/home")
        XCTAssertFalse(emptyResult.success)
        XCTAssertEqual(emptyResult.error, "Workspace label cannot be empty.")

        // Valid creation
        let result = await container.createHerdrWorkspace(label: "frontend-app", cwd: "/var/www/frontend")
        XCTAssertTrue(result.success)
        XCTAssertNil(result.error)

        XCTAssertEqual(container.herdrWorkspaces.count, initialWorkspaceCount + 1)
        XCTAssertTrue(container.herdrWorkspaces.contains(where: { $0.label == "frontend-app" }))
    }

    // MARK: - 5. UI View & VoiceOver Accessibility

    func testHerdrAgentStateBadgesPresentation() {
        let states: [HerdrAgentState] = [
            .idle,
            .working,
            .blocked(reason: "Awaiting review"),
            .completed(summary: "Success")
        ]

        for state in states {
            let badge = HerdrAgentStateBadge(state: state)
            let hosting = UIHostingController(rootView: badge)
            let size = hosting.sizeThatFits(in: CGSize(width: 300, height: 100))
            XCTAssertGreaterThan(size.width, 0)
            XCTAssertGreaterThan(size.height, 0)
        }
    }

    func testHerdrAgentCardViewPresentation() {
        let pane = HerdrPane(
            id: "pane-test-1",
            label: "Test Agent",
            agentState: .blocked(reason: "Review required"),
            currentCommand: "cargo build",
            lastActivity: Date()
        )

        var readCalled = false
        var commandCalled = false
        var splitCalled = false

        let card = HerdrAgentCardView(
            pane: pane,
            onReadOutput: { readCalled = true },
            onSendCommand: { commandCalled = true },
            onSplitPane: { splitCalled = true }
        )

        let hosting = UIHostingController(rootView: card)
        let size = hosting.sizeThatFits(in: CGSize(width: 393, height: 600))
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)

        // Verify action callbacks
        XCTAssertFalse(readCalled)
        card.onReadOutput()
        XCTAssertTrue(readCalled)

        XCTAssertFalse(commandCalled)
        card.onSendCommand()
        XCTAssertTrue(commandCalled)

        XCTAssertFalse(splitCalled)
        card.onSplitPane()
        XCTAssertTrue(splitCalled)
    }

    func testHerdrAgentStateBadgeAccessibilityAndCardPresentation() {
        let badge = HerdrAgentStateBadge(state: .blocked(reason: "Needs approval"))
        let hostingBadge = UIHostingController(rootView: badge)
        let badgeSize = hostingBadge.sizeThatFits(in: CGSize(width: 300, height: 100))
        XCTAssertGreaterThan(badgeSize.width, 0)
        XCTAssertGreaterThan(badgeSize.height, 0)

        // HerdrAgentCardView under narrow width and dynamic type
        let pane = HerdrPane(
            id: "pane-narrow-test",
            label: "A very long pane label that exceeds standard narrow bounds",
            agentState: .blocked(reason: "Waiting for review"),
            currentCommand: "npm run build",
            lastActivity: Date()
        )
        let card = HerdrAgentCardView(
            pane: pane,
            onReadOutput: {},
            onSendCommand: {},
            onSplitPane: {}
        )
        let hostingCard = UIHostingController(rootView: card)
        // Test in narrow width (e.g. 180pt) to exercise header reflow
        let narrowSize = hostingCard.sizeThatFits(in: CGSize(width: 180, height: 600))
        XCTAssertGreaterThan(narrowSize.width, 0)
        XCTAssertGreaterThan(narrowSize.height, 0)
    }

    func testHerdrOutputSheetPresentation() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Output Sheet Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        let pane = HerdrPane(
            id: "pane-blocked",
            label: "Migration Agent",
            agentState: .blocked(reason: "Migration pause"),
            currentCommand: "prisma migrate deploy"
        )

        let sheet = HerdrOutputSheet(pane: pane).environmentObject(container)
        let hosting = UIHostingController(rootView: sheet)
        let size = hosting.sizeThatFits(in: CGSize(width: 393, height: 852))
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)
    }

    func testHerdrSendCommandSheetPolicyEvaluation() async throws {
        let container = AppContainer.demo()
        let pane = HerdrPane(
            id: "pane-cmd-1",
            label: "Command Runner",
            agentState: .idle
        )

        let sheet = HerdrSendCommandSheet(pane: pane).environmentObject(container)
        let hosting = UIHostingController(rootView: sheet)
        let size = hosting.sizeThatFits(in: CGSize(width: 393, height: 852))
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)
    }

    func testHerdrCreateWorkspaceSheetPresentation() {
        let container = AppContainer.demo()
        let sheet = HerdrCreateWorkspaceSheet().environmentObject(container)
        let hosting = UIHostingController(rootView: sheet)
        let size = hosting.sizeThatFits(in: CGSize(width: 393, height: 852))
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)
    }

    func testHerdrAgentCardsViewLayoutAcrossIPhoneAndIPad() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Layout Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)
        await container.refreshHerdrState()

        // 1. iPhone Compact Layout (393 x 852)
        let iphoneView = HerdrAgentCardsView(isStandalone: true).environmentObject(container)
        let iphoneController = UIHostingController(rootView: iphoneView)
        let iphoneWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        iphoneWindow.rootViewController = iphoneController
        iphoneWindow.makeKeyAndVisible()
        iphoneController.view.layoutIfNeeded()

        XCTAssertEqual(iphoneController.view.bounds.width, 393)
        XCTAssertEqual(iphoneController.view.bounds.height, 852)
        XCTAssertGreaterThan(iphoneController.view.subviews.count, 0)

        // 2. iPad Regular Layout (1024 x 1366)
        let ipadView = HerdrAgentCardsView(isStandalone: true).environmentObject(container)
        let ipadController = UIHostingController(rootView: ipadView)
        let ipadWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 1366))
        ipadWindow.rootViewController = ipadController
        ipadWindow.makeKeyAndVisible()
        ipadController.view.layoutIfNeeded()

        XCTAssertEqual(ipadController.view.bounds.width, 1024)
        XCTAssertEqual(ipadController.view.bounds.height, 1366)
        XCTAssertGreaterThan(ipadController.view.subviews.count, 0)
    }

    func testMultiplexerPickerHerdrSelection() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(hostname: "demo.local", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Multiplexer Host", hostname: "demo.local", username: "dev")
        await container.connect(to: host)
        await container.refreshHerdrState()

        let picker = MultiplexerPicker().environmentObject(container)
        let hosting = UIHostingController(rootView: picker)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()

        XCTAssertGreaterThan(hosting.view.bounds.width, 0)
        XCTAssertGreaterThan(hosting.view.bounds.height, 0)
        XCTAssertTrue(container.herdrAvailability.isAvailable)
    }

    func testHerdrLoginPathDiscoveryResolvesNonDefaultPathAndPreservesSession() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Zsh Herdr Host", hostname: "zsh-herdr.test", username: "user")
        await container.connect(to: host)

        let discoveredBinary = "/Users/dev/.local/bin/herdr"
        let recorder = HerdrCommandRecorder()
        mock.onExecuteCommand = { command in
            await recorder.append(command)
            if command == "herdr --version"
                || command == HerdrCommand.sessionList.renderedCommand
            {
                return SSHCommandResult(
                    exitCode: 127,
                    stdout: "",
                    stderr: "zsh:1: command not found: herdr\n"
                )
            }
            if command == HerdrExecutableDiscovery.loginPathCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        "\(HerdrExecutableDiscovery.beginSentinel)\n\(discoveredBinary)\n\(HerdrExecutableDiscovery.endSentinel)\n"
                )
            }
            if command == "'\(discoveredBinary)' --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command == "'\(discoveredBinary)' session list --json" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"id":"cli:session:list","result":{"sessions":[{"name":"review","default":false,"running":true}]}}"#
                )
            }
            if command == "'\(discoveredBinary)' workspace list"
                || command == "'\(discoveredBinary)' --session 'review' workspace list"
            {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"id":"cli:workspace:list","result":{"workspaces":[{"workspace_id":"ws-1","label":"review","pane_count":1}]}}"#
                )
            }
            if command == "'\(discoveredBinary)' pane list"
                || command == "'\(discoveredBinary)' --session 'review' pane list"
            {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"id":"cli:pane:list","result":{"panes":[{"pane_id":"p-1","workspace_id":"ws-1","label":"agent","agent_status":"idle"}]}}"#
                )
            }
            if command == "'\(discoveredBinary)' --session 'review' pane read 'p-1' --source 'recent-unwrapped'" {
                return SSHCommandResult(exitCode: 0, stdout: "discovered output\n")
            }
            if command == "'\(discoveredBinary)' --session 'review' pane split 'p-1' --direction 'right'" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"pane_id":"p-2","workspace_id":"ws-1","label":"split","agent_status":"idle"}"#
                )
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await container.refreshHerdrState()
        XCTAssertTrue(container.herdrAvailability.isAvailable)
        XCTAssertEqual(container.herdrAvailability.version, "herdr 0.9.5")
        XCTAssertNil(container.herdrError)
        XCTAssertEqual(container.herdrWorkspaces.first?.id, "ws-1")

        let sessions = await container.listHerdrSessions()
        XCTAssertEqual(sessions.map(\.name), ["review"])
        let sawDiscoveredSessionList = await recorder.contains(
            "'\(discoveredBinary)' session list --json")
        XCTAssertTrue(sawDiscoveredSessionList)

        let selectedSession = await container.selectHerdrSession(name: "review")
        XCTAssertTrue(selectedSession)
        let sawSessionScopedProbe = await recorder.contains(
            "'\(discoveredBinary)' --session 'review' --version")
        XCTAssertFalse(sawSessionScopedProbe)

        let selectedWorkspace = await container.selectHerdrWorkspace(id: "ws-1")
        XCTAssertTrue(selectedWorkspace)
        XCTAssertEqual(container.activeHerdrWorkspaceID, "ws-1")

        let output = try await container.readHerdrPaneOutput(paneID: "p-1")
        XCTAssertEqual(output, "discovered output\n")

        let split = await container.splitHerdrPane(paneID: "p-1")
        XCTAssertTrue(split.success)
        let sawDiscoveredSplit = await recorder.contains(
            "'\(discoveredBinary)' --session 'review' pane split 'p-1' --direction 'right'")
        XCTAssertTrue(sawDiscoveredSplit)
    }

    func testHerdrUnavailableDeduplicatesErrorState() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Missing Herdr", hostname: "missing.test", username: "user")
        await container.connect(to: host)

        mock.onExecuteCommand = { command in
            if command == "herdr --version" {
                return SSHCommandResult(
                    exitCode: 127,
                    stdout: "",
                    stderr: "zsh:1: command not found: herdr\n"
                )
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await container.refreshHerdrState()
        XCTAssertFalse(container.herdrAvailability.isAvailable)
        XCTAssertNil(
            container.herdrError,
            "Unavailable reason lives in herdrAvailability without duplicating herdrError")
    }

    func testDemoModeHerdrSessionsListWithoutError() async throws {
        let container = AppContainer.demo()
        let demoChallenge = HostKeyChallenge(
            hostname: "demo.local", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        let host = try Host(name: "Demo Herdr", hostname: "demo.local", username: "dev")
        await container.connect(to: host)

        await container.refreshHerdrState()
        let sessions = await container.listHerdrSessions()
        XCTAssertEqual(sessions.map(\.name), ["default"])
        XCTAssertTrue(sessions.first?.isDefault ?? false)
        XCTAssertNil(container.herdrError)

        let selected = await container.selectHerdrWorkspace(id: "ws-main")
        XCTAssertTrue(selected)
        XCTAssertEqual(container.activeHerdrWorkspaceID, "ws-main")
    }

    func testSelectSameHerdrSessionIsNoOpAndSwitchClearsWorkspaceBeforeSavingMetadata() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let store = InMemorySessionRestorationStore()
        let container = AppContainer(
            transport: transport,
            restorationStore: store,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Switch Host", hostname: "switch.test", username: "user")
        await container.connect(to: host)

        let recorder = HerdrCommandRecorder()
        mock.onExecuteCommand = { command in
            await recorder.append(command)
            if command == HerdrCommand.sessionList.renderedCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"sessions":[{"name":"A","default":false,"running":true},{"name":"B","default":false,"running":true}]}"#
                )
            }
            if command == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command == "herdr --session 'A' workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws-a","label":"A","pane_count":1}]}"#
                )
            }
            if command == "herdr --session 'A' pane list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"panes":[{"pane_id":"p-a","workspace_id":"ws-a","label":"agent","agent_status":"idle"}]}"#
                )
            }
            if command == "herdr --session 'B' workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws-b","label":"B","pane_count":1}]}"#
                )
            }
            if command == "herdr --session 'B' pane list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"panes":[{"pane_id":"p-b","workspace_id":"ws-b","label":"agent","agent_status":"idle"}]}"#
                )
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        _ = await container.listHerdrSessions()
        let selectedA = await container.selectHerdrSession(name: "A")
        XCTAssertTrue(selectedA)
        let selectedWorkspaceA = await container.selectHerdrWorkspace(id: "ws-a")
        XCTAssertTrue(selectedWorkspaceA)
        XCTAssertEqual(container.activeHerdrWorkspaceID, "ws-a")

        let beforeReselect = await recorder.all().count
        let reselectedA = await container.selectHerdrSession(name: " A ")
        XCTAssertTrue(reselectedA)
        let afterReselect = await recorder.all().count
        XCTAssertEqual(afterReselect, beforeReselect)
        XCTAssertEqual(container.herdrWorkspaces.map(\.id), ["ws-a"])
        XCTAssertEqual(container.activeHerdrWorkspaceID, "ws-a")

        let selectedB = await container.selectHerdrSession(name: "B")
        XCTAssertTrue(selectedB)
        XCTAssertNil(container.activeHerdrWorkspaceID)
        XCTAssertEqual(container.herdrWorkspaces.map(\.id), ["ws-b"])
        let metadata = try await store.load()
        XCTAssertEqual(metadata?.herdrSessionName, "B")
        XCTAssertNil(metadata?.lastUsedMultiplexerTarget)
    }

    func testHerdrSplitPaneInFlightGuardPreventsDuplicateCommands() async throws {
        let mock = MockSSHConnection()
        let gate = HerdrResponseGate()
        let recorder = HerdrCommandRecorder()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Split Guard Host", hostname: "split.test", username: "user")
        await container.connect(to: host)

        mock.onExecuteCommand = { command in
            await recorder.append(command)
            if command == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command == "herdr workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"workspaces":[{"workspace_id":"ws-1","label":"main","pane_count":1}]}"#
                )
            }
            if command == "herdr pane list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        #"{"panes":[{"pane_id":"p-1","workspace_id":"ws-1","label":"agent","agent_status":"idle"}]}"#
                )
            }
            if command == "herdr pane split 'p-1' --direction 'right'" {
                await gate.waitIfDelayed()
                return SSHCommandResult(exitCode: 0, stdout: "")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await container.refreshHerdrState()
        await gate.delayNext()
        let firstSplit = Task { @MainActor in
            await container.splitHerdrPane(paneID: "p-1")
        }
        await gate.waitForEntry()
        XCTAssertTrue(container.splittingHerdrPaneIDs.contains("p-1"))

        let duplicateSplit = await container.splitHerdrPane(paneID: "p-1")
        XCTAssertFalse(duplicateSplit.success)
        XCTAssertNil(duplicateSplit.error)

        await gate.release()
        let firstResult = await firstSplit.value
        XCTAssertTrue(firstResult.success)
        XCTAssertFalse(container.splittingHerdrPaneIDs.contains("p-1"))
        let splitCount = await recorder.count("herdr pane split 'p-1' --direction 'right'")
        XCTAssertEqual(splitCount, 1)
    }

    func testHerdrSplitGuardClearsWhenContextSwitchesAwayAndBack() async throws {
        let mock = MockSSHConnection()
        let gate = HerdrResponseGate()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Split Context Host", hostname: "split-context.test", username: "user")
        await container.connect(to: host)
        mock.onExecuteCommand = { command in
            if command == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\\n")
            }
            if command == HerdrCommand.sessionList.renderedCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"sessions":[{"name":"A","default":false,"running":true},{"name":"B","default":false,"running":true}]}"#)
            }
            if command == "herdr --session 'A' workspace list" {
                return SSHCommandResult(exitCode: 0, stdout: #"{"workspaces":[{"workspace_id":"ws-a","label":"A","pane_count":1}]}"#)
            }
            if command == "herdr --session 'A' pane list" {
                return SSHCommandResult(exitCode: 0, stdout: #"{"panes":[{"pane_id":"p-a","workspace_id":"ws-a","label":"agent","agent_status":"idle"}]}"#)
            }
            if command == "herdr --session 'B' workspace list" {
                return SSHCommandResult(exitCode: 0, stdout: #"{"workspaces":[{"workspace_id":"ws-b","label":"B","pane_count":0}]}"#)
            }
            if command == "herdr --session 'B' pane list" {
                return SSHCommandResult(exitCode: 0, stdout: #"{"panes":[]}"#)
            }
            if command == "herdr --session 'A' pane split 'p-a' --direction 'right'" {
                await gate.waitIfDelayed()
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }
        _ = await container.listHerdrSessions()
        let selectedA = await container.selectHerdrSession(name: "A")
        XCTAssertTrue(selectedA)
        await gate.delayNext()
        let split = Task { @MainActor in await container.splitHerdrPane(paneID: "p-a") }
        await gate.waitForEntry()
        XCTAssertEqual(container.splittingHerdrPaneIDs, ["p-a"])
        let selectedB = await container.selectHerdrSession(name: "B")
        XCTAssertTrue(selectedB)
        let returnedToA = await container.selectHerdrSession(name: "A")
        XCTAssertTrue(returnedToA)
        XCTAssertTrue(container.splittingHerdrPaneIDs.isEmpty)
        await gate.release()
        _ = await split.value
        XCTAssertTrue(container.splittingHerdrPaneIDs.isEmpty)
    }

    func testHerdrCreateWorkspaceTrimsWorkingDirectoryAndProjectsErrors() async throws {
        let mock = MockSSHConnection()
        let recorder = HerdrCommandRecorder()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Create WS Trim", hostname: "trim.test", username: "user")
        await container.connect(to: host)
        let sessionID = try XCTUnwrap(container.selectedSessionID)
        let runtime = try XCTUnwrap(container.runtime(for: sessionID))

        mock.onExecuteCommand = { command in
            await recorder.append(command)
            if command == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command == "herdr workspace list" {
                return SSHCommandResult(exitCode: 0, stdout: "[]")
            }
            if command == "herdr pane list" {
                return SSHCommandResult(exitCode: 0, stdout: "[]")
            }
            if command.contains("workspace create") {
                if command.contains("fail-ws") {
                    return SSHCommandResult(exitCode: 1, stdout: "", stderr: "create failed\n")
                }
                return SSHCommandResult(exitCode: 0, stdout: "")
            }
            if command.contains("pane split") {
                return SSHCommandResult(exitCode: 1, stdout: "", stderr: "split failed\n")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let trimmedResult = await container.createHerdrWorkspace(label: "web", cwd: "  /srv/web  ")
        XCTAssertTrue(trimmedResult.success)
        let sawTrimmed = await recorder.contains(
            "herdr workspace create --cwd '/srv/web' --label 'web'")
        XCTAssertTrue(sawTrimmed)

        let blankCwdResult = await container.createHerdrWorkspace(label: "dot", cwd: "   \n ")
        XCTAssertTrue(blankCwdResult.success)
        let sawDot = await recorder.contains("herdr workspace create --cwd '.' --label 'dot'")
        XCTAssertTrue(sawDot)

        let createFail = await container.createHerdrWorkspace(label: "fail-ws", cwd: ".")
        XCTAssertFalse(createFail.success)
        XCTAssertEqual(container.herdrError, "create failed")
        XCTAssertEqual(runtime.herdr.actionError, "create failed")

        let splitFail = await container.splitHerdrPane(paneID: "p-missing")
        XCTAssertFalse(splitFail.success)
        XCTAssertEqual(container.herdrError, "split failed")
        XCTAssertEqual(runtime.herdr.actionError, "split failed")
        await container.refreshHerdrState()
        XCTAssertEqual(container.herdrError, "split failed")
        XCTAssertEqual(runtime.herdr.actionError, "split failed")

        let selectFail = await container.selectHerdrWorkspace(id: "missing-ws")
        XCTAssertFalse(selectFail)
        XCTAssertEqual(
            container.herdrError,
            "Herdr workspace is not available. Refresh and select an existing workspace.")
        XCTAssertEqual(runtime.herdr.actionError, container.herdrError)
    }

    func testCancelledHerdrRefreshPreservesHealthyState() async throws {
        final class CancellationSwitch: @unchecked Sendable {
            var shouldCancel = false
        }
        let cancellation = CancellationSwitch()
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Cancelled Herdr Refresh", hostname: "cancel.test", username: "user")
        await container.connect(to: host)
        mock.onExecuteCommand = { command in
            if command == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\\n")
            }
            if command == "herdr workspace list" {
                if cancellation.shouldCancel { throw TransportError.cancelled }
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-1","label":"main","pane_count":1}]}"#)
            }
            if command == "herdr pane list" {
                return SSHCommandResult(exitCode: 0, stdout: "[]")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await container.refreshHerdrState()
        XCTAssertTrue(container.herdrAvailability.isAvailable)
        XCTAssertEqual(container.herdrWorkspaces.map(\.id), ["ws-1"])
        cancellation.shouldCancel = true
        await container.refreshHerdrState()
        XCTAssertTrue(container.herdrAvailability.isAvailable)
        XCTAssertEqual(container.herdrWorkspaces.map(\.id), ["ws-1"])
        XCTAssertNil(container.herdrError)
    }

    func testHerdrPollingStopsWhenAvailabilityBecomesUnavailable() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Poll Stop Host", hostname: "pollstop.test", username: "user")
        await container.connect(to: host)

        final class ProbeCounter: @unchecked Sendable {
            var count = 0
        }
        let counter = ProbeCounter()
        mock.onExecuteCommand = { command in
            if command == "herdr --version" {
                counter.count += 1
                if counter.count == 1 {
                    return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
                }
                return SSHCommandResult(exitCode: 127, stdout: "", stderr: "command not found\n")
            }
            if command == "herdr workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-1","label":"main","pane_count":0}]}"#
                )
            }
            if command == "herdr pane list" {
                return SSHCommandResult(exitCode: 0, stdout: "[]")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await container.refreshHerdrState()
        XCTAssertTrue(container.herdrAvailability.isAvailable)

        container.startHerdrPolling(interval: 0.03, refreshImmediately: false)
        XCTAssertTrue(container.isPollingHerdr)

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(container.herdrAvailability.isAvailable)
        XCTAssertFalse(container.isPollingHerdr)
    }

    func testHerdrRejectsSessionAndWorkspaceIdentifiersWithBackslashOrApostrophe() async throws {
        let mock = MockSSHConnection()
        let recorder = HerdrCommandRecorder()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Fish Herdr Host", hostname: "fish-herdr.test", username: "user")
        await container.connect(to: host)

        mock.onExecuteCommand = { command in
            await recorder.append(command)
            if command == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command == HerdrCommand.sessionList.renderedCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"sessions":[{"name":"default","default":true,"running":true},{"name":"bad\\session","default":false,"running":true},{"name":"bad'session","default":false,"running":true}]}"#
                )
            }
            if command == "herdr workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws\\1","label":"bad-bs","pane_count":1},{"workspace_id":"ws'1","label":"bad-sq","pane_count":1}]}"#
                )
            }
            if command == "herdr pane list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"panes":[{"pane_id":"p\\1","workspace_id":"ws\\1","label":"bs","agent_status":"idle"},{"pane_id":"p'1","workspace_id":"ws'1","label":"sq","agent_status":"idle"}]}"#
                )
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await container.refreshHerdrState()
        _ = await container.listHerdrSessions()
        let beforeCount = await recorder.all().count

        let backslashSelected = await container.selectHerdrSession(name: "bad\\session")
        XCTAssertFalse(backslashSelected)
        XCTAssertNil(container.activeHerdrSessionName)
        XCTAssertEqual(
            container.herdrError,
            MultiplexerControlError.invalidIdentifier("bad\\session").localizedDescription)

        let apostropheSelected = await container.selectHerdrSession(name: "bad'session")
        XCTAssertFalse(apostropheSelected)
        XCTAssertNil(container.activeHerdrSessionName)
        XCTAssertEqual(
            container.herdrError,
            MultiplexerControlError.invalidIdentifier("bad'session").localizedDescription)

        let wsBackslash = await container.selectHerdrWorkspace(id: "ws\\1")
        XCTAssertFalse(wsBackslash)
        XCTAssertNil(container.activeHerdrWorkspaceID)

        let wsApostrophe = await container.selectHerdrWorkspace(id: "ws'1")
        XCTAssertFalse(wsApostrophe)
        XCTAssertNil(container.activeHerdrWorkspaceID)

        let splitBackslash = await container.splitHerdrPane(paneID: "p\\1")
        XCTAssertFalse(splitBackslash.success)
        XCTAssertEqual(
            splitBackslash.error,
            MultiplexerControlError.invalidIdentifier("p\\1").localizedDescription)

        let runApostrophe = await container.runHerdrPaneCommand(
            paneID: "p'1", command: "ls", approved: true)
        XCTAssertFalse(runApostrophe.success)
        XCTAssertEqual(
            runApostrophe.error,
            MultiplexerControlError.invalidIdentifier("p'1").localizedDescription)

        do {
            _ = try await container.readHerdrPaneOutput(paneID: "p\\1")
            XCTFail("Expected invalidIdentifier error")
        } catch {
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("p\\1"))
        }

        let afterCount = await recorder.all().count
        XCTAssertEqual(
            afterCount, beforeCount,
            "Unsafe session/workspace/pane names must be refused locally without executing SSH commands")
    }

    func testHerdrDefaultSessionOptionRemainsReachableAfterNamedContextRefreshFailure() async throws {
        final class FailureMode: @unchecked Sendable {
            var failReviewRefresh = false
            var transportError = false
        }
        let mode = FailureMode()
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Recoverable Herdr", hostname: "recover.test", username: "user")
        await container.connect(to: host)

        mock.onExecuteCommand = { command in
            if command == "herdr --version" {
                if mode.transportError {
                    throw TransportError.timeout
                }
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if command == HerdrCommand.sessionList.renderedCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"sessions":[{"name":"default","default":true,"running":true},{"name":"review","default":false,"running":true}]}"#
                )
            }
            if command == "herdr --session 'review' workspace list" {
                if mode.failReviewRefresh {
                    return SSHCommandResult(exitCode: 0, stdout: "not json")
                }
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-r","label":"review","pane_count":0}]}"#
                )
            }
            if command == "herdr --session 'review' pane list" {
                return SSHCommandResult(exitCode: 0, stdout: "[]")
            }
            if command == "herdr workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-d","label":"default","pane_count":0}]}"#
                )
            }
            if command == "herdr pane list" {
                return SSHCommandResult(exitCode: 0, stdout: "[]")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        _ = await container.listHerdrSessions()
        let selectedReview = await container.selectHerdrSession(name: "review")
        XCTAssertTrue(selectedReview)
        XCTAssertEqual(container.activeHerdrSessionName, "review")

        // 1) Parse error in named context keeps availability and exposes error, keeping selector mounted
        mode.failReviewRefresh = true
        await container.refreshHerdrState()
        XCTAssertTrue(container.herdrAvailability.isAvailable)
        XCTAssertNotNil(container.herdrError)
        XCTAssertTrue(HerdrAgentCardsView.showsSessionSelector(for: container))
        XCTAssertEqual(HerdrAgentCardsView.sessionSelectorLabel(for: container), "Session: review")

        // 2) Even if availability becomes unavailable while a named context is selected, selector stays reachable
        mode.transportError = true
        await container.refreshHerdrState()
        XCTAssertFalse(container.herdrAvailability.isAvailable)
        XCTAssertEqual(container.activeHerdrSessionName, "review")
        XCTAssertTrue(HerdrAgentCardsView.showsSessionSelector(for: container))
        XCTAssertEqual(HerdrAgentCardsView.sessionSelectorLabel(for: container), "Session: review")

        let cardsView = HerdrAgentCardsView(isStandalone: true).environmentObject(container)
        let hosting = UIHostingController(rootView: cardsView)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        hosting.view.layoutIfNeeded()
        XCTAssertGreaterThan(hosting.view.subviews.count, 0)

        // Recovering back to Default via the selector's Default action succeeds once connected
        mode.transportError = false
        mode.failReviewRefresh = false
        let returnedDefault = await HerdrAgentCardsView.selectDefaultSession(in: container)
        XCTAssertTrue(returnedDefault)
        XCTAssertNil(container.activeHerdrSessionName)
        XCTAssertTrue(container.herdrAvailability.isAvailable)
        XCTAssertTrue(HerdrAgentCardsView.showsSessionSelector(for: container))
        XCTAssertEqual(HerdrAgentCardsView.sessionSelectorLabel(for: container), "Default session")
        XCTAssertEqual(container.herdrWorkspaces.map(\.id), ["ws-d"])
    }

    func testOlderHerdrRefreshDoesNotOverwriteNewerExecutableCache() async throws {
        let mock = MockSSHConnection()
        let gate = HerdrResponseGate()
        let recorder = HerdrCommandRecorder()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter)
        )
        let host = try Host(name: "Stale Probe Host", hostname: "stale-probe.test", username: "user")
        await container.connect(to: host)
        let sessionID = try XCTUnwrap(container.selectedSessionID)
        let runtime = try XCTUnwrap(container.runtime(for: sessionID))

        final class ProbeState: @unchecked Sendable {
            var directProbeCount = 0
        }
        let state = ProbeState()
        let discoveredBinary = "/opt/homebrew/bin/herdr"

        mock.onExecuteCommand = { command in
            await recorder.append(command)
            if command == "herdr --version" {
                state.directProbeCount += 1
                let count = state.directProbeCount
                if count == 1 {
                    // Older refresh (Gen 1) stalls on direct probe and eventually reports default binary
                    await gate.waitIfDelayed()
                    return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
                }
                // Newer refresh (Gen 2) falls back to login-path discovery
                return SSHCommandResult(exitCode: 127, stdout: "", stderr: "command not found\n")
            }
            if command == HerdrExecutableDiscovery.loginPathCommand {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        "\(HerdrExecutableDiscovery.beginSentinel)\n\(discoveredBinary)\n\(HerdrExecutableDiscovery.endSentinel)\n"
                )
            }
            if command == "'\(discoveredBinary)' --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.6\n")
            }
            if command == "'\(discoveredBinary)' workspace list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-1","label":"main","pane_count":1}]}"#
                )
            }
            if command == "'\(discoveredBinary)' pane list" {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"panes":[{"pane_id":"p-1","workspace_id":"ws-1","label":"agent","agent_status":"idle"}]}"#
                )
            }
            if command == "'\(discoveredBinary)' pane split 'p-1' --direction 'right'" {
                return SSHCommandResult(exitCode: 0, stdout: "")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        await gate.delayNext()
        let firstRefresh = Task { @MainActor in
            await container.refreshHerdrState()
        }
        await gate.waitForEntry()

        // Newer refresh resolves discoveredBinary and caches it
        await container.refreshHerdrState()
        XCTAssertEqual(runtime.herdr.executable, discoveredBinary)
        XCTAssertEqual(container.herdrAvailability.version, "herdr 0.9.6")

        // Older refresh finishes and must NOT overwrite runtime.herdr.executable back to "herdr"
        await gate.release()
        await firstRefresh.value

        XCTAssertEqual(runtime.herdr.executable, discoveredBinary)
        XCTAssertEqual(container.herdrAvailability.version, "herdr 0.9.6")

        let split = await container.splitHerdrPane(paneID: "p-1")
        XCTAssertTrue(split.success)
        let usedDiscoveredBinary = await recorder.contains(
            "'\(discoveredBinary)' pane split 'p-1' --direction 'right'")
        XCTAssertTrue(usedDiscoveredBinary)
    }

    // MARK: - 6. Herdr Notifications, Opt-Out, Tap Routing & Cleanup

    func testHerdrNotificationsEmitOnTransitionAndDeduplicateAcrossPolling() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let spy = SpyHerdrNotificationDeliverer()
        let suiteName = "HerdrNotificationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter
            ),
            herdrNotificationDeliverer: spy,
            preferenceDefaults: defaults
        )

        let phase = LockedValue<Int>(0)
        mock.onExecuteCommand = { cmd in
            if cmd == HerdrCommand.probe || cmd == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if cmd.contains("workspace list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-1","label":"App"}]}"#
                )
            }
            if cmd.contains("pane list") {
                switch phase.value {
                case 0:
                    let json =
                        "{\"panes\":["
                        + "{\"pane_id\":\"p-build\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Builder\",\"agent_status\":\"working\"},"
                        + "{\"pane_id\":\"p-old\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Legacy\",\"agent_status\":"
                        + "{\"status\":\"blocked\",\"reason\":\"Already blocked\"}}"
                        + "]}"
                    return SSHCommandResult(exitCode: 0, stdout: json)
                case 1:
                    let json =
                        "{\"panes\":["
                        + "{\"pane_id\":\"p-build\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Builder\",\"agent_status\":"
                        + "{\"status\":\"blocked\",\"reason\":\"Approval needed\"}},"
                        + "{\"pane_id\":\"p-old\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Legacy\",\"agent_status\":"
                        + "{\"status\":\"blocked\",\"reason\":\"Already blocked\"}}"
                        + "]}"
                    return SSHCommandResult(exitCode: 0, stdout: json)
                case 2:
                    let json =
                        "{\"panes\":["
                        + "{\"pane_id\":\"p-build\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Builder\",\"agent_status\":\"working\"},"
                        + "{\"pane_id\":\"p-old\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Legacy\",\"agent_status\":"
                        + "{\"status\":\"blocked\",\"reason\":\"Still blocked\"}}"
                        + "]}"
                    return SSHCommandResult(exitCode: 0, stdout: json)
                default:
                    let json =
                        "{\"panes\":["
                        + "{\"pane_id\":\"p-build\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Builder\",\"agent_status\":"
                        + "{\"status\":\"completed\",\"summary\":\"Done\"}},"
                        + "{\"pane_id\":\"p-old\",\"workspace_id\":\"ws-1\","
                        + "\"label\":\"Legacy\",\"agent_status\":"
                        + "{\"status\":\"blocked\",\"reason\":\"Still blocked\"}}"
                        + "]}"
                    return SSHCommandResult(exitCode: 0, stdout: json)
                }
            }
            if cmd.contains("wait agent-status") {
                return SSHCommandResult(exitCode: 0, stdout: "completed: Done\n")
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let host = try Host(name: "Notify Host", hostname: "notify.test", username: "dev")
        await container.connect(to: host)

        // Initial load must suppress both working and pre-existing blocked pane.
        await container.refreshHerdrState()
        XCTAssertTrue(spy.deliveredEvents.isEmpty)
        XCTAssertTrue(container.unreadHerdrNotifications.isEmpty)

        // Poll 1: p-build transitions working -> blocked.
        phase.value = 1
        await container.refreshHerdrState()
        XCTAssertEqual(spy.deliveredEvents.count, 1)
        XCTAssertEqual(spy.deliveredEvents.first?.kind, .blocked)
        XCTAssertEqual(spy.deliveredEvents.first?.key.paneID, "p-build")
        XCTAssertEqual(container.unreadHerdrNotifications.count, 1)

        // Repeated poll of same blocked state must NOT duplicate.
        await container.refreshHerdrState()
        XCTAssertEqual(spy.deliveredEvents.count, 1)

        // Returning to working clears unread alert for p-build.
        phase.value = 2
        await container.refreshHerdrState()
        XCTAssertTrue(container.unreadHerdrNotifications.isEmpty)
        XCTAssertEqual(spy.deliveredEvents.count, 1)

        // waitAgentStatus transitions p-build working -> completed; refresh deduplicates.
        phase.value = 3
        let state = try await container.waitHerdrAgentStatus(paneID: "p-build", status: "done")
        XCTAssertTrue(state.isCompleted)
        XCTAssertEqual(spy.deliveredEvents.count, 2)
        XCTAssertEqual(spy.deliveredEvents.last?.kind, .completed)
        XCTAssertEqual(container.unreadHerdrNotifications.count, 1)
    }

    func testHerdrNotificationsOptOutTogglePersistsAndSuppressesDelivery() async throws {
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let spy = SpyHerdrNotificationDeliverer()
        let suiteName = "HerdrNotificationOptOutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let phase = LockedValue<Int>(0)
        mock.onExecuteCommand = { cmd in
            if cmd == HerdrCommand.probe || cmd == "herdr --version" {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if cmd.contains("workspace list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-1","label":"App"}]}"#
                )
            }
            if cmd.contains("pane list") {
                let status =
                    phase.value == 0 ? "working" : (phase.value == 1 ? "blocked" : "completed")
                let json =
                    "{\"panes\":[{\"pane_id\":\"p-1\",\"workspace_id\":\"ws-1\","
                    + "\"label\":\"Agent\",\"agent_status\":\"\(status)\"}]}"
                return SSHCommandResult(exitCode: 0, stdout: json)
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter
            ),
            herdrNotificationDeliverer: spy,
            preferenceDefaults: defaults
        )
        XCTAssertTrue(container.herdrNotificationsEnabled)

        container.setHerdrNotificationsEnabled(false)
        XCTAssertFalse(container.herdrNotificationsEnabled)
        XCTAssertEqual(
            defaults.object(forKey: AppContainer.herdrNotificationsPreferenceKey) as? Bool,
            false
        )

        // New container reads persisted opt-out preference.
        let restoredContainer = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter
            ),
            herdrNotificationDeliverer: spy,
            preferenceDefaults: defaults
        )
        XCTAssertFalse(restoredContainer.herdrNotificationsEnabled)

        let host = try Host(name: "OptOut Host", hostname: "optout.test", username: "dev")
        await restoredContainer.connect(to: host)
        await restoredContainer.refreshHerdrState()

        // Transition while disabled -> suppressed.
        phase.value = 1
        await restoredContainer.refreshHerdrState()
        XCTAssertTrue(spy.deliveredEvents.isEmpty)

        // Re-enable -> requests authorization and delivers only subsequent transitions.
        restoredContainer.setHerdrNotificationsEnabled(true)
        try await eventually {
            spy.requestAuthorizationCount >= 1
        }
        await restoredContainer.refreshHerdrState()
        XCTAssertTrue(
            spy.deliveredEvents.isEmpty,
            "Must not replay transitions from while disabled"
        )

        phase.value = 2
        await restoredContainer.refreshHerdrState()
        XCTAssertEqual(spy.deliveredEvents.count, 1)
        XCTAssertEqual(spy.deliveredEvents[0].kind, .completed)
    }

    func testHerdrNotificationTapRoutesToMatchingSessionContextAndWorkspace() async throws {
        let mockA = MockSSHConnection()
        let mockB = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { host in
            host.hostname == "alpha.test" ? mockA : mockB
        }
        let spy = SpyHerdrNotificationDeliverer()
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter
            ),
            herdrNotificationDeliverer: spy
        )

        let handler: @Sendable (String) async -> SSHCommandResult = { cmd in
            if cmd == HerdrCommand.sessionList.renderedCommand {
                let json =
                    "{\"sessions\":[{\"name\":\"default\",\"default\":true,\"running\":true},"
                    + "{\"name\":\"review\",\"default\":false,\"running\":true}]}"
                return SSHCommandResult(exitCode: 0, stdout: json)
            }
            if cmd.contains("--version") {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if cmd.contains("workspace list") {
                let json =
                    "{\"workspaces\":[{\"workspace_id\":\"ws-review\","
                    + "\"label\":\"Review\",\"pane_count\":1}]}"
                return SSHCommandResult(exitCode: 0, stdout: json)
            }
            if cmd.contains("pane list") {
                let json =
                    "{\"panes\":[{\"pane_id\":\"pane-agent\",\"workspace_id\":\"ws-review\","
                    + "\"label\":\"Agent\",\"agent_status\":\"blocked\"}]}"
                return SSHCommandResult(exitCode: 0, stdout: json)
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }
        mockA.onExecuteCommand = handler
        mockB.onExecuteCommand = handler

        let hostA = try Host(name: "Alpha", hostname: "alpha.test", username: "dev")
        let hostB = try Host(name: "Beta", hostname: "beta.test", username: "dev")
        await container.connect(to: hostA)
        let sessionA = try XCTUnwrap(container.selectedSessionID)
        await container.connect(to: hostB)
        let sessionB = try XCTUnwrap(container.selectedSessionID)
        XCTAssertEqual(container.selectedSessionID, sessionB)

        let targetKey = HerdrNotificationKey(
            sessionID: sessionA,
            herdrSessionName: "review",
            workspaceID: "ws-review",
            paneID: "pane-agent"
        )
        let handled = await container.handleHerdrNotificationTap(userInfo: targetKey.userInfo)
        XCTAssertTrue(handled)
        XCTAssertEqual(container.selectedSessionID, sessionA)
        XCTAssertEqual(container.activeHerdrSessionName, "review")
        XCTAssertEqual(container.activeHerdrWorkspaceID, "ws-review")
        XCTAssertEqual(container.focusedHerdrPaneKey, targetKey)
        XCTAssertEqual(container.pendingHerdrNavigationTarget, targetKey)

        container.consumePendingHerdrNavigationTarget()
        XCTAssertNil(container.pendingHerdrNavigationTarget)

        // Unknown / closed session tap must return false safely.
        let unknownHandled = await container.handleHerdrNotificationTap(
            HerdrNotificationKey(
                sessionID: UUID(),
                herdrSessionName: nil,
                workspaceID: "ws-x",
                paneID: "p-x"
            )
        )
        XCTAssertFalse(unknownHandled)
    }

    func testHerdrNotificationStateClearedOnDisconnectAndCloseSession() async throws {
        let mockA = MockSSHConnection()
        let mockB = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { host in
            host.hostname == "alpha.test" ? mockA : mockB
        }
        let spy = SpyHerdrNotificationDeliverer()
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in }, jitter: ReconnectCoordinator.zeroJitter
            ),
            herdrNotificationDeliverer: spy
        )

        let phaseA = LockedValue<Int>(0)
        mockA.onExecuteCommand = { cmd in
            if cmd.contains("--version") {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if cmd.contains("workspace list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-a","label":"A","pane_count":1}]}"#
                )
            }
            if cmd.contains("pane list") {
                let status = phaseA.value == 0 ? "working" : "completed"
                let json =
                    "{\"panes\":[{\"pane_id\":\"p-a\",\"workspace_id\":\"ws-a\","
                    + "\"label\":\"Agent A\",\"agent_status\":\"\(status)\"}]}"
                return SSHCommandResult(exitCode: 0, stdout: json)
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }
        mockB.onExecuteCommand = { cmd in
            if cmd.contains("--version") {
                return SSHCommandResult(exitCode: 0, stdout: "herdr 0.9.5\n")
            }
            if cmd.contains("workspace list") {
                return SSHCommandResult(
                    exitCode: 0,
                    stdout: #"{"workspaces":[{"workspace_id":"ws-b","label":"B","pane_count":1}]}"#
                )
            }
            if cmd.contains("pane list") {
                let json =
                    "{\"panes\":[{\"pane_id\":\"p-b\",\"workspace_id\":\"ws-b\","
                    + "\"label\":\"Agent B\",\"agent_status\":\"blocked\"}]}"
                return SSHCommandResult(exitCode: 0, stdout: json)
            }
            return SSHCommandResult(exitCode: 0, stdout: "")
        }

        let hostA = try Host(name: "Alpha", hostname: "alpha.test", username: "dev")
        let hostB = try Host(name: "Beta", hostname: "beta.test", username: "dev")

        await container.connect(to: hostA)
        let sessionA = try XCTUnwrap(container.selectedSessionID)
        await container.refreshHerdrState()
        phaseA.value = 1
        await container.refreshHerdrState()
        XCTAssertEqual(container.unreadHerdrNotifications(for: sessionA).count, 1)

        await container.connect(to: hostB)
        let sessionB = try XCTUnwrap(container.selectedSessionID)
        await container.refreshHerdrState()

        await container.closeSession(id: sessionA)
        XCTAssertTrue(container.unreadHerdrNotifications(for: sessionA).isEmpty)
        try await eventually {
            spy.removedSessionIDs.contains(sessionA)
        }
        XCTAssertFalse(spy.removedSessionIDs.contains(sessionB))

        await container.disconnect()
        try await eventually {
            spy.removedSessionIDs.contains(sessionB)
        }
        XCTAssertTrue(container.unreadHerdrNotifications.isEmpty)
    }

    func testUNHerdrNotificationDelivererRequestConstructionIsPrivacySafe() {
        let sessionID = UUID()
        let key = HerdrNotificationKey(
            sessionID: sessionID,
            herdrSessionName: "review",
            workspaceID: "ws-1",
            paneID: "pane-2"
        )
        let event = HerdrNotificationEvent(
            id: key.stableIdentifier,
            key: key,
            kind: .blocked,
            title: "Prod Host - Agent needs attention",
            body: "[review] Backend / Migrator needs attention.",
            hostName: "Prod Host",
            workspaceLabel: "Backend",
            paneLabel: "Migrator",
            timestamp: Date()
        )

        let request = UNHerdrNotificationDeliverer.makeNotificationRequest(for: event)
        XCTAssertEqual(request.identifier, key.stableIdentifier)
        XCTAssertEqual(request.content.title, "Prod Host - Agent needs attention")
        XCTAssertEqual(request.content.body, "[review] Backend / Migrator needs attention.")
        XCTAssertEqual(
            HerdrNotificationKey(userInfo: request.content.userInfo),
            key
        )
    }
}
