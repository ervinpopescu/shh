import Foundation
import ShhCore
import ShhSSH
import ShhTerminal

protocol SessionRuntimeRedactorInstallingConnection: AnyObject {
    func setRedactor(_ redactor: Redactor)
    func clearRedactorAfterOperations()
}

extension SessionRuntimeRedactorInstallingConnection {
    func clearRedactorAfterOperations() {
        setRedactor(Redactor())
    }
}

extension LiveSSHConnection: SessionRuntimeRedactorInstallingConnection {}

/// Owns the state and callback lifetime for one interactive SSH terminal.
///
/// State owned by one SSH runtime for one Herdr persistent-session context.
@MainActor
final class HerdrRuntimeState {
    var sessionName: String?
    var executable: String?
    var sessions: [HerdrSessionDescriptor] = []
    var availability: HerdrAvailability = .unavailable(reason: "Not connected")
    var workspaces: [HerdrWorkspace] = []
    var activeWorkspaceID: String?
    var error: String?
    var actionError: String?
    var splittingPaneIDs: Set<String> = []
    var isProbing = false
    var isPolling = false
    /// Changes whenever the named Herdr context changes, including A-B-A.
    var contextGeneration: UInt64 = 0
    var refreshGeneration: Int = 0
    var pollingGeneration: Int = 0
    var pollingTask: Task<Void, Never>?
    var piQuestionsByPane: [String: PiQuestionPaneState] = [:]
    var piLinkErrorsByPane: [String: String] = [:]
    private var piLinkGeneration: UInt64 = 0

    func makePiQuestionState(instance: String) -> PiQuestionPaneState {
        piLinkGeneration &+= 1
        return PiQuestionPaneState(instance: instance, linkGeneration: piLinkGeneration)
    }

    func clearPiQuestions() {
        piLinkGeneration &+= 1
        piQuestionsByPane.removeAll()
        piLinkErrorsByPane.removeAll()
    }

    @discardableResult
    func prunePiQuestions(keepingPaneIDs livePaneIDs: Set<String>) -> Bool {
        let staleQuestionIDs = piQuestionsByPane.keys.filter { !livePaneIDs.contains($0) }
        let staleErrorIDs = piLinkErrorsByPane.keys.filter { !livePaneIDs.contains($0) }
        guard !staleQuestionIDs.isEmpty || !staleErrorIDs.isEmpty else { return false }
        for paneID in staleQuestionIDs {
            piQuestionsByPane.removeValue(forKey: paneID)
        }
        for paneID in staleErrorIDs {
            piLinkErrorsByPane.removeValue(forKey: paneID)
        }
        return true
    }

    init(sessionName: String? = nil) {
        self.sessionName = sessionName
    }
}

struct PiQuestionPaneState {
    let instance: String
    let linkGeneration: UInt64
    var statusGeneration: UInt64 = 0
    var request: PiQuestionRequest?
    var submittingRequestID: String?
    var error: String?
    var answerFeedback: String?
    var isRecoveringAnswer: Bool = false
}

/// State owned by one SSH runtime for its file transfers. The queue records are
/// tagged with the owning session in TransferQueueCoordinator.
@MainActor
final class TransferRuntimeState {
    /// Advances when this runtime's transfer work is torn down. In-flight work
    /// compares it to its captured value to detect that its owner was disconnected
    /// or closed.
    var generation: UInt64 = 0
    var activeTasks: [UUID: Task<Void, Never>] = [:]
}

/// This runtime owns terminal and Herdr state. AppContainer projects the
/// selected runtime's values for existing SwiftUI callers.
@MainActor
final class SessionRuntime {
    struct CallbackToken: Equatable, Sendable {
        let sessionID: UUID
        let generation: UInt64
        let transportGeneration: UInt64
    }

    private struct PendingTasks {
        let event: Task<Void, Never>?
        let outbound: Task<Bool, Never>?
        let resize: Task<Bool, Never>?
    }

    @MainActor
    private final class EventIteratorBox {
        private var iterator: AsyncThrowingStream<TerminalEvent, Error>.AsyncIterator

        init(_ iterator: AsyncThrowingStream<TerminalEvent, Error>.AsyncIterator) {
            self.iterator = iterator
        }

        func next() async throws -> TerminalEvent? {
            var current = iterator
            let event = try await current.next()
            iterator = current
            return event
        }
    }

    private(set) var host: Host
    let terminalController: ShhTerminalController
    let herdr = HerdrRuntimeState()
    let transfers = TransferRuntimeState()
    func updateHost(_ host: Host) {
        guard self.host.id == host.id else { return }
        self.host = host
    }

    private(set) var session: TerminalSession
    private(set) var connection: any SSHConnection
    private(set) var redactor: Redactor
    private(set) var moshSessionInfo: MoshSessionInfo?
    private(set) var moshState: MoshState?
    private(set) var networkRoamingState: NetworkRoamingState?
    private(set) var moshRoamingGeneration: UInt64 = 0
    private(set) var terminalGrid: TerminalGrid
    private(set) var ansiParser: ANSIParser
    private(set) var terminalText = ""
    private(set) var reconnectState: ReconnectState = .idle
    private(set) var reconnectGeneration: UInt64 = 0
    private(set) var lastConfirmedPTYResize: TerminalSize?
    private var resizeGeneration: UInt64 = 0

    private(set) var eventTask: Task<Void, Never>?
    private(set) var outboundTask: Task<Bool, Never>?
    private(set) var terminalResizeTask: Task<Bool, Never>?

    private var callbackGeneration: UInt64 = 0
    private var transportGeneration: UInt64 = 0
    private var acceptsForegroundProbeEvents = false
    private var eventReadyWaiters: [CheckedContinuation<Void, Never>] = []
    /// Marks a transport before invoking close so timeout paths cannot invoke
    /// a second close on the same object during later teardown attempts.
    private var closeStartedConnectionIdentity: ObjectIdentifier?

    private static let teardownTimeoutNanoseconds: UInt64 = 250_000_000

    /// Receives already-redacted terminal bytes after this runtime feeds the
    /// shared terminal controller. AppContainer uses this projection to retain
    /// its legacy terminal text API without owning the event stream.
    var onOutput: (@MainActor (Data) -> Void)?

    /// Receives successful terminal resize projections for legacy app state.
    var onResize: (@MainActor (TerminalSize) -> Void)?

    /// Receives terminal termination after the runtime has invalidated callbacks
    /// and closed the transport. The runtime remains the owner of the transport;
    /// the owner may use this hook to start recovery or update projections.
    var onTermination: (@MainActor (TerminalEvent?, Bool) async -> Void)?
    var onPiStateReset: (@MainActor () -> Void)?

    convenience init(
        host: Host,
        session: TerminalSession,
        connection: any SSHConnection
    ) {
        self.init(
            host: host,
            session: session,
            connection: connection,
            terminalController: ShhTerminalController(),
            redactor: Redactor()
        )
    }

    init(
        host: Host,
        session: TerminalSession,
        connection: any SSHConnection,
        terminalController: ShhTerminalController,
        redactor: Redactor
    ) {
        self.host = host
        self.session = session
        self.connection = connection
        self.terminalController = terminalController
        self.redactor = redactor
        (connection as? SessionRuntimeRedactorInstallingConnection)?.setRedactor(redactor)
        self.terminalGrid = TerminalGrid(size: session.terminalSize)
        self.ansiParser = ANSIParser()
    }

    var callbackToken: CallbackToken {
        CallbackToken(
            sessionID: session.id,
            generation: callbackGeneration,
            transportGeneration: transportGeneration
        )
    }

    func accepts(_ token: CallbackToken) -> Bool {
        token == callbackToken
            && (session.state == .connected || acceptsForegroundProbeEvents)
    }

    /// Keeps the existing event stream admitted while a foreground probe marks
    /// the session as connecting in the selected projection. A real transport
    /// replacement still invalidates callbacks before installing its runtime.
    func beginForegroundProbe() {
        acceptsForegroundProbeEvents = true
    }

    func endForegroundProbe() {
        acceptsForegroundProbeEvents = false
    }

    func setRedactor(_ redactor: Redactor) {
        self.redactor = redactor
        (connection as? SessionRuntimeRedactorInstallingConnection)?.setRedactor(redactor)
    }

    func updateMoshProjection(
        info: MoshSessionInfo, state: MoshState, roamingState: NetworkRoamingState
    ) {
        moshSessionInfo?.zeroize()
        moshSessionInfo = MoshSessionInfo(
            udpPort: info.udpPort,
            sessionKey: info.sessionKey.base64String,
            pid: info.pid
        )
        moshState = state
        networkRoamingState = roamingState
    }

    @discardableResult
    func beginMoshRoamingTransition(_ roamingState: NetworkRoamingState) -> UInt64 {
        moshRoamingGeneration &+= 1
        networkRoamingState = roamingState
        return moshRoamingGeneration
    }

    func updateMoshState(_ state: MoshState, roamingState: NetworkRoamingState? = nil) {
        moshState = state
        if let roamingState {
            networkRoamingState = roamingState
        } else if case .roaming(let roaming) = state {
            networkRoamingState = roaming
        }
    }

    func clearMoshProjection() {
        moshSessionInfo?.zeroize()
        moshSessionInfo = nil
        moshState = nil
        networkRoamingState = nil
        moshRoamingGeneration = 0
    }

    private func clearRedactor() {
        redactor = Redactor()
        (connection as? SessionRuntimeRedactorInstallingConnection)?.clearRedactorAfterOperations()
    }

    /// Activates the current connection and wires callbacks to this runtime.
    func activate() {
        session.state = .connected
        reconnectState = .connected
        installCallbacks()
        startEventMonitoring()
    }

    /// Activates the runtime and waits until the transport event stream has
    /// been subscribed. This closes the admission race for callers that emit
    /// an event immediately after connect returns.
    func activateAndWait() async {
        activate()
        await withCheckedContinuation { continuation in
            eventReadyWaiters.append(continuation)
        }
    }

    /// Updates the session state projection for external lifecycle probes.
    func updateSessionState(_ state: TerminalSessionState) {
        session.state = state
    }

    /// Keeps a disconnected runtime retryable without starting recovery itself.
    /// The owner exposes the existing Retry action when this runtime is selected.
    func markRetryAvailable(reason: String = "Connection closed.") {
        guard session.state == .disconnected else { return }
        reconnectState = .failed(reason: reason)
    }

    /// Projects coordinator progress onto this runtime before reconnect work
    /// awaits credential or transport operations. This keeps a runtime truthful
    /// when selection changes during a slow reconnect.
    func updateReconnectState(_ state: ReconnectState) {
        reconnectState = state
        switch state {
        case .waiting, .connecting:
            session.state = .connecting
        case .connected:
            session.state = .connected
        case .cancelled:
            if session.state == .connecting {
                session.state = .disconnected
            }
        case .exhausted, .failed:
            // Coordinator terminal states can arrive after a preflight failure
            // that never reached the transport. Reconcile the runtime owner so
            // a later retry or foreground recovery is not stranded as connecting.
            if session.state == .connecting {
                session.state = .failed
            }
        case .idle:
            break
        }
    }

    /// Records a failed reconnect attempt while preserving this runtime as the
    /// owner of its lifecycle projection. AppContainer may be projecting a
    /// different session when the transport operation finishes.
    func markReconnectFailed(reason: String) {
        clearPiQuestions()
        session.state = .failed
        reconnectState = .failed(reason: reason)
        clearRedactor()
        _ = invalidateCallbacks()
    }

    /// Records a cancelled reconnect without allowing a stale operation to
    /// resurrect this runtime as connecting.
    func markReconnectCancelled() {
        clearPiQuestions()
        session.state = .disconnected
        reconnectState = .cancelled
        clearRedactor()
        _ = invalidateCallbacks()
    }

    /// Replaces only this session's transport. The session identity and terminal
    /// model remain stable, while the generation rejects callbacks from the old
    /// connection even if its event stream races cancellation.
    @discardableResult
    func reconnect(
        with replacement: any SSHConnection,
        redactor replacementRedactor: Redactor = Redactor()
    ) async -> Bool {
        let previous = connection
        let pending = invalidateCallbacks()
        clearPiQuestions()
        clearMoshProjection()
        transportGeneration &+= 1
        reconnectGeneration &+= 1
        reconnectState = .connecting(attempt: Int(reconnectGeneration))
        session.state = .connecting
        clearRedactor()

        let deadline = teardownDeadline()
        guard
            await closeAndAwaitQuiescence(
                previous,
                pending: pending,
                deadline: deadline
            )
        else {
            failTeardown()
            return false
        }

        connection = replacement
        herdr.executable = nil
        redactor = replacementRedactor
        (replacement as? SessionRuntimeRedactorInstallingConnection)?.setRedactor(redactor)
        resizeGeneration &+= 1
        lastConfirmedPTYResize = nil
        terminalGrid = TerminalGrid(size: session.terminalSize)
        ansiParser = ANSIParser()
        terminalText = ""
        terminalController.reset()
        session.state = .connected
        reconnectState = .connected
        installCallbacks()
        startEventMonitoring()
        return true
    }

    @discardableResult
    func send(_ data: Data) async -> Bool {
        guard session.state == .connected else { return false }
        let token = callbackToken
        let activeConnection = connection
        let previous = outboundTask
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, self.accepts(token) else { return false }
            do {
                try await activeConnection.send(data)
                return self.accepts(token)
            } catch {
                return false
            }
        }
        outboundTask = task
        return await task.value
    }

    @discardableResult
    func resize(_ size: TerminalSize) async -> Bool {
        guard session.state == .connected else { return false }
        return await queueResize(size, token: callbackToken).value
    }

    func disconnect() async {
        let activeConnection = connection
        let pending = invalidateCallbacks()
        clearPiQuestions()
        session.state = .disconnected
        reconnectState = .idle
        clearMoshProjection()
        clearRedactor()
        _ = await closeAndAwaitQuiescence(
            activeConnection,
            pending: pending,
            deadline: teardownDeadline()
        )
    }

    private func installCallbacks() {
        let token = callbackToken
        terminalController.onOutput = { [weak self] data in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.enqueue(data, token: token)
            }
        }
        terminalController.onResize = { [weak self] size in
            Task { @MainActor [weak self] in
                guard let self, self.accepts(token), self.lastConfirmedPTYResize != size else {
                    return
                }
                _ = self.queueResize(size, token: token)
            }
        }
    }

    private func enqueue(_ data: Data, token: CallbackToken) {
        guard accepts(token) else { return }
        let previous = outboundTask
        let activeConnection = connection
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, self.accepts(token) else { return false }
            do {
                try await activeConnection.send(data)
                return self.accepts(token)
            } catch {
                return false
            }
        }
        outboundTask = task
    }

    private func queueResize(_ size: TerminalSize, token: CallbackToken) -> Task<Bool, Never> {
        resizeGeneration &+= 1
        let expectedGeneration = resizeGeneration
        lastConfirmedPTYResize = nil
        let previous = terminalResizeTask
        let activeConnection = connection
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self, self.accepts(token) else { return false }
            do {
                try await activeConnection.resize(size)
                guard self.accepts(token) else { return false }
                if self.resizeGeneration == expectedGeneration {
                    self.lastConfirmedPTYResize = size
                }
                self.session.terminalSize = size
                self.terminalGrid.resize(size)
                self.onResize?(size)
                return true
            } catch {
                return false
            }
        }
        terminalResizeTask = task
        return task
    }

    private func startEventMonitoring() {
        eventTask?.cancel()
        let eventsConnection = connection
        let token = callbackToken
        eventTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let events = await eventsConnection.events()
                let waiters = self.eventReadyWaiters
                self.eventReadyWaiters.removeAll()
                waiters.forEach { $0.resume() }
                let iteratorBox = EventIteratorBox(events.makeAsyncIterator())
                while let event = try await iteratorBox.next() {
                    guard self.accepts(token), !Task.isCancelled else { return }
                    switch event {
                    case .bytes(let data):
                        self.consume(data)
                    case .closed:
                        await self.terminate(
                            connection: eventsConnection,
                            token: token,
                            state: .disconnected,
                            reconnectState: .failed(reason: "Connection closed.")
                        )
                        await self.onTermination?(.closed, false)
                        return
                    case .error(let error):
                        await self.terminate(
                            connection: eventsConnection,
                            token: token,
                            state: .failed,
                            reconnectState: .failed(reason: "Connection failed.")
                        )
                        var followedByClose = false
                        if case .networkUnavailable = error {
                            let nextTask = Task { @MainActor in
                                try? await iteratorBox.next()
                            }
                            let timeoutTask = Task {
                                try? await Task.sleep(nanoseconds: 5_000_000)
                                nextTask.cancel()
                            }
                            let nextEvent = await nextTask.value
                            timeoutTask.cancel()
                            if case .closed = nextEvent {
                                followedByClose = true
                            }
                        }
                        await self.onTermination?(.error(error), followedByClose)
                        return
                    }
                }
                guard self.accepts(token), !Task.isCancelled else { return }
                await self.terminate(
                    connection: eventsConnection,
                    token: token,
                    state: .disconnected,
                    reconnectState: .failed(reason: "Connection closed.")
                )
                await self.onTermination?(.closed, false)
            } catch {
                guard self.accepts(token), !Task.isCancelled else { return }
                await self.terminate(
                    connection: eventsConnection,
                    token: token,
                    state: .failed,
                    reconnectState: .failed(reason: "Connection failed.")
                )
                await self.onTermination?(nil, false)
            }
        }
    }

    private func terminate(
        connection: any SSHConnection,
        token: CallbackToken,
        state: TerminalSessionState,
        reconnectState: ReconnectState
    ) async {
        guard accepts(token) else { return }
        session.state = state
        self.reconnectState = reconnectState
        clearPiQuestions()
        clearRedactor()
        let pending = invalidateCallbacks()
        _ = await closeAndAwaitQuiescence(
            connection,
            pending: PendingTasks(event: nil, outbound: pending.outbound, resize: pending.resize),
            deadline: teardownDeadline()
        )
        // The event task invokes this method and must not await itself.
    }

    private func clearPiQuestions() {
        herdr.clearPiQuestions()
        onPiStateReset?()
    }

    private func consume(_ data: Data) {
        let redacted = Data(redactor.redact(String(decoding: data, as: UTF8.self)).utf8)
        terminalText += String(decoding: redacted, as: UTF8.self)
        ansiParser.consume(redacted, into: &terminalGrid)
        terminalController.feed(redacted)
        onOutput?(redacted)
    }

    private func invalidateCallbacks() -> PendingTasks {
        callbackGeneration &+= 1
        let pending = PendingTasks(
            event: eventTask,
            outbound: outboundTask,
            resize: terminalResizeTask
        )
        eventTask?.cancel()
        eventTask = nil
        eventReadyWaiters.forEach { $0.resume() }
        eventReadyWaiters.removeAll()
        outboundTask?.cancel()
        outboundTask = nil
        terminalResizeTask?.cancel()
        terminalResizeTask = nil
        terminalController.onOutput = nil
        terminalController.onResize = nil
        return pending
    }

    private func teardownDeadline() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds &+ Self.teardownTimeoutNanoseconds
    }

    private func closeAndAwaitQuiescence(
        _ connection: any SSHConnection,
        pending: PendingTasks,
        deadline: UInt64
    ) async -> Bool {
        let connectionIdentity = ObjectIdentifier(connection as AnyObject)
        if closeStartedConnectionIdentity != connectionIdentity {
            // Record close ownership before awaiting. The close operation may
            // outlive the bounded wait when a transport is non-cooperative.
            closeStartedConnectionIdentity = connectionIdentity
            guard
                await waitForCompletion(
                    until: deadline,
                    operation: {
                        await connection.close()
                    })
            else {
                return false
            }
        }

        if let outbound = pending.outbound {
            guard
                await waitForCompletion(
                    until: deadline,
                    operation: {
                        _ = await outbound.value
                    })
            else {
                return false
            }
        }
        if let resize = pending.resize {
            guard
                await waitForCompletion(
                    until: deadline,
                    operation: {
                        _ = await resize.value
                    })
            else {
                return false
            }
        }
        if let event = pending.event {
            guard
                await waitForCompletion(
                    until: deadline,
                    operation: {
                        _ = await event.value
                    })
            else {
                return false
            }
        }
        return true
    }

    private func waitForCompletion(
        until deadline: UInt64,
        operation: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline > now else { return false }
        let remaining = deadline - now

        let signal = AsyncStream<Bool> { continuation in
            Task {
                await operation()
                continuation.yield(true)
                continuation.finish()
            }
            Task {
                try? await Task.sleep(nanoseconds: remaining)
                continuation.yield(false)
                continuation.finish()
            }
        }
        var iterator = signal.makeAsyncIterator()
        return await iterator.next() ?? false
    }

    private func failTeardown() {
        session.state = .failed
        reconnectState = .failed(reason: "Connection shutdown timed out.")
        clearRedactor()
        terminalController.onOutput = nil
        terminalController.onResize = nil
    }
}
