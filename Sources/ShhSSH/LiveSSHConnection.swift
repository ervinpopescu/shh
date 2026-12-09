import Foundation
import NIOCore
@preconcurrency import NIOSSH
import ShhCore

public final class LiveSSHConnection: SSHConnection, SSHCommandExecuting, @unchecked Sendable {
    private static let closeDrainTimeoutNanoseconds: UInt64 = 1_000_000_000
    private let childChannel: Channel
    private let parentChannel: Channel
    private let hopChannels: [Channel]
    private let eventLoopGroup: EventLoopGroup?
    private let ownsGroup: Bool
    private let inboundRouter: InboundChildChannelRouter?
    public let activeRoute: SSHFallbackEndpoint?
    private let lock = NSLock()
    private(set) var isClosed = false
    private var closeTask: Task<Void, Never>?
    private var activeWriteOperations = 0
    private(set) var didQuarantine = false
    private var keepaliveTask: Task<Void, Never>?
    private var pendingTerminalError: TransportError?
    private var bufferedData: [Data] = []
    private var continuations: [UUID: AsyncThrowingStream<TerminalEvent, Error>.Continuation] = [:]
    private var activeExecChannels: [UUID: Channel] = [:]
    private var activeForwardedChannels: [UUID: Channel] = [:]
    private var redactor: Redactor
    private var redactorClearRequested = false

    public var eventLoop: EventLoop { parentChannel.eventLoop }
    public var group: EventLoopGroup { eventLoopGroup ?? parentChannel.eventLoop }

    init(
        childChannel: Channel,
        parentChannel: Channel,
        hopChannels: [Channel] = [],
        eventLoopGroup: EventLoopGroup?,
        ownsGroup: Bool,
        redactor: Redactor = Redactor(),
        inboundRouter: InboundChildChannelRouter? = nil,
        activeRoute: SSHFallbackEndpoint? = nil
    ) {
        self.childChannel = childChannel
        self.parentChannel = parentChannel
        self.hopChannels = hopChannels
        self.eventLoopGroup = eventLoopGroup
        self.ownsGroup = ownsGroup
        self.redactor = redactor
        self.inboundRouter = inboundRouter
        self.activeRoute = activeRoute
    }

    /// Starts a cancellable SSH-level liveness probe. NIOSSH 0.3 exposes
    /// forwarding global requests, but not arbitrary global request messages,
    /// so use a no-op cancel request rather than writing anything to the PTY.
    func startSSHKeepalive(interval: TimeInterval, timeout: TimeInterval) {
        guard interval > 0 else { return }
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            await self?.runKeepalive(interval: interval, timeout: timeout)
        }
    }

    private func runKeepalive(interval: TimeInterval, timeout: TimeInterval) async {
        let delay = UInt64(max(0.1, interval) * 1_000_000_000)
        while !Task.isCancelled {
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }

            guard !Task.isCancelled, !lock.withLock({ isClosed }) else { return }
            do {
                try await sendKeepaliveProbe(timeout: timeout)
            } catch let error as NIOSSHError
                where error.type == .globalRequestRefused || error.type == .remotePeerDoesNotSupportMessage {
                // Refused or unsupported probes still prove that SSH replied.
                // Do not disconnect a usable session for server policy.
            } catch {
                // A timeout, write failure, or inactive transport is a real
                // liveness failure even when the TCP socket has not reported a
                // close yet. Publish it through the normal session event path.
                handleChannelError(error)
                return
            }
        }
    }

    private func sendKeepaliveProbe(timeout: TimeInterval) async throws {
        try beginWriteOperation()
        defer { finishWriteOperation() }

        let eventLoop = parentChannel.eventLoop
        let requestPromise = eventLoop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
        let requestFuture = eventLoop.flatSubmit {
            self.parentChannel.pipeline.handler(type: NIOSSHHandler.self).flatMap { handler in
                // cancel-tcpip-forward never creates a listener. It is a
                // harmless global request that receives a protocol response.
                handler.sendTCPForwardingRequest(
                    .cancel(host: "127.0.0.1", port: 0),
                    promise: requestPromise
                )
                return requestPromise.futureResult.map { _ in () }
            }
        }

        // Do not race an async task against EventLoopFuture.get(). A future
        // waiting for a lost SSH response is not cancellation-aware, so a task
        // group can wait forever for that child after the timeout wins. Resolve
        // a second NIO promise from the event loop instead, which gives the
        // foreground recovery path a deterministic bound even on a black-holed
        // socket.
        let responsePromise = eventLoop.makePromise(of: Void.self)
        var responseCompleted = false
        let completeResponse: (Result<Void, Error>) -> Void = { result in
            guard !responseCompleted else { return }
            responseCompleted = true
            responsePromise.completeWith(result)
        }
        let timeoutTask = eventLoop.scheduleTask(in: .milliseconds(Int64(max(0.1, timeout) * 1_000))) {
            guard !responseCompleted else { return }
            responseCompleted = true
            responsePromise.fail(TransportError.timeout)
            // Latch the timeout error before closing the parent channel so
            // NIOSSHHandler teardown errors cannot win the close-error race.
            self.handleChannelError(TransportError.timeout)
            // Let NIOSSH fail its own request promise from handlerRemoved;
            // closing the parent is the cancellation path for the protocol
            // request and avoids completing that promise twice.
            self.parentChannel.close(promise: nil)
        }
        requestFuture.whenComplete { result in
            timeoutTask.cancel()
            completeResponse(result.map { _ in () })
        }

        try await responsePromise.futureResult.get()
    }

    public func setRedactor(_ redactor: Redactor) {
        lock.withLock {
            self.redactor = redactor
            redactorClearRequested = false
        }
    }

    /// Requests secret cleanup without racing an admitted exec operation's
    /// final stderr/error redaction. The close barrier performs the same
    /// cleanup after its write-drain wait.
    public func clearRedactorAfterOperations() {
        lock.withLock {
            redactorClearRequested = true
            if activeWriteOperations == 0 {
                redactor = Redactor()
            }
        }
    }

    /// Sends a keepalive probe over the SSH channel to verify connection responsiveness.
    ///
    /// A peer may reject the forwarding probe because TCP forwarding is disabled. That
    /// is still a completed SSH exchange, so it must not make an otherwise active
    /// session look dead during foreground recovery.
    public func testResponsiveness(timeout: TimeInterval = 3.0) async -> Bool {
        let (closed, active): (Bool, Bool) = lock.withLock {
            (isClosed, parentChannel.isActive && childChannel.isActive)
        }
        guard !closed, active else { return false }

        do {
            try await sendKeepaliveProbe(timeout: timeout)
        } catch let error as NIOSSHError
            where error.type == .globalRequestRefused || error.type == .remotePeerDoesNotSupportMessage {
            // The SSH peer replied at the protocol level. A forwarding policy
            // rejection is not evidence that the terminal session is dead.
        } catch {
            return false
        }

        return lock.withLock { !isClosed && parentChannel.isActive && childChannel.isActive }
    }

    public func events() async -> AsyncThrowingStream<TerminalEvent, Error> {
        let id = UUID()
        return AsyncThrowingStream { continuation in
            let (alreadyClosed, pendingData, pendingError): (Bool, [Data], TransportError?) = self.lock.withLock {
                if self.isClosed {
                    let error = self.pendingTerminalError
                    self.pendingTerminalError = nil
                    return (true, [], error)
                }
                self.continuations[id] = continuation
                let data = self.bufferedData
                self.bufferedData.removeAll()
                return (false, data, nil)
            }

            if alreadyClosed {
                if let pendingError {
                    continuation.yield(.error(pendingError))
                    continuation.finish(throwing: pendingError)
                } else {
                    continuation.yield(.closed)
                    continuation.finish()
                }
                return
            }

            for chunk in pendingData {
                continuation.yield(.bytes(chunk))
            }

            continuation.onTermination = { [weak self] _ in
                self?.removeContinuation(id: id)
            }
        }
    }

    public func send(_ data: Data) async throws {
        try beginWriteOperation()
        defer { finishWriteOperation() }

        var buffer = childChannel.allocator.buffer(capacity: data.count)
        buffer.writeBytes(data)
        let channelData = SSHChannelData(type: .channel, data: .byteBuffer(buffer))

        do {
            try await childChannel.writeAndFlush(channelData)
        } catch {
            throw TransportError.remoteFailure("Failed to send data: \(error.localizedDescription)")
        }
    }

    public func resize(_ size: TerminalSize) async throws {
        try beginWriteOperation()
        defer { finishWriteOperation() }

        let request = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: size.columns,
            terminalRowHeight: size.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0
        )

        do {
            try await childChannel.triggerUserOutboundEvent(request).get()
        } catch {
            throw TransportError.remoteFailure("Failed to resize terminal: \(error.localizedDescription)")
        }
    }

    public func executeCommand(_ command: String) async throws -> SSHCommandResult {
        try await executeCommand(command, timeout: 15.0, maxOutputBytes: 1_048_576)
    }

    public func executeCommand(
        _ command: String,
        timeout: TimeInterval?,
        maxOutputBytes: Int?
    ) async throws -> SSHCommandResult {
        try beginWriteOperation()
        defer { finishWriteOperation() }

        let effectiveTimeout = timeout ?? 15.0
        let effectiveMaxBytes = maxOutputBytes ?? 1_048_576

        let (closed, activeRedactor): (Bool, Redactor) = lock.withLock { (isClosed, redactor) }
        guard !closed else {
            throw TransportError.remoteFailure(activeRedactor.redact("SSH connection is closed"))
        }

        if Task.isCancelled {
            throw TransportError.cancelled
        }

        let promise = parentChannel.eventLoop.makePromise(of: SSHCommandResult.self)
        let handlerPromise = parentChannel.eventLoop.makePromise(of: LiveSSHExecChannelHandler.self)
        let childPromise = parentChannel.eventLoop.makePromise(of: Channel.self)
        childPromise.futureResult.whenFailure { error in
            handlerPromise.fail(error)
            promise.fail(error)
        }

        let execChannel: Channel
        let execHandler: LiveSSHExecChannelHandler
        do {
            (execChannel, execHandler) = try await parentChannel.eventLoop.flatSubmit {
                self.parentChannel.pipeline.handler(type: NIOSSHHandler.self).flatMap { sshHandler in
                    sshHandler.createChannel(childPromise, channelType: .session) { newChildChannel, channelType in
                        guard channelType == .session else {
                            let err = TransportError.remoteFailure("Unexpected channel type: \(channelType)")
                            handlerPromise.fail(err)
                            promise.fail(err)
                            return newChildChannel.close()
                        }
                        let handler = LiveSSHExecChannelHandler(
                            allocator: newChildChannel.allocator,
                            promise: promise,
                            maxOutputBytes: effectiveMaxBytes
                        )
                        handlerPromise.succeed(handler)
                        _ = newChildChannel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                        return newChildChannel.pipeline.addHandler(handler)
                    }
                    return childPromise.futureResult.flatMap { child in
                        handlerPromise.futureResult.map { handler in (child, handler) }
                    }
                }
            }.get()
        } catch {
            throw TransportError.remoteFailure(activeRedactor.redact("Failed to create SSH exec channel: \(error.localizedDescription)"))
        }

        let execID = UUID()
        let registerSuccess: Bool = lock.withLock {
            if self.isClosed {
                return false
            }
            self.activeExecChannels[execID] = execChannel
            return true
        }

        guard registerSuccess else {
            execHandler.failAndClose(TransportError.remoteFailure("SSH connection is closed"))
            throw TransportError.remoteFailure(activeRedactor.redact("SSH connection is closed"))
        }

        defer {
            lock.withLock {
                _ = self.activeExecChannels.removeValue(forKey: execID)
            }
        }

        let execRequest = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        do {
            try await execChannel.triggerUserOutboundEvent(execRequest).get()
        } catch {
            execHandler.failAndClose(error)
            throw TransportError.remoteFailure(activeRedactor.redact("Failed to send exec request: \(error.localizedDescription)"))
        }

        let timeoutTask = effectiveTimeout > 0
            ? execChannel.eventLoop.scheduleTask(
                in: .milliseconds(Int64(effectiveTimeout * 1_000))
            ) {
                execHandler.failAndClose(TransportError.timeout)
            }
            : nil
        defer { timeoutTask?.cancel() }

        do {
            let result = try await withTaskCancellationHandler {
                try await promise.futureResult.get()
            } onCancel: {
                execHandler.failAndClose(TransportError.cancelled)
            }

            let currentRedactor = lock.withLock { self.redactor }
            return SSHCommandResult(
                exitCode: result.exitCode,
                stdout: result.stdout,
                stderr: currentRedactor.redact(result.stderr)
            )
        } catch let error as TransportError {
            execHandler.failAndClose(error)
            let currentRedactor = lock.withLock { self.redactor }
            switch error {
            case .remoteFailure(let message):
                throw TransportError.remoteFailure(currentRedactor.redact(message))
            default:
                throw error
            }
        } catch is CancellationError {
            execHandler.failAndClose(TransportError.cancelled)
            throw TransportError.cancelled
        } catch {
            execHandler.failAndClose(error)
            let currentRedactor = lock.withLock { self.redactor }
            throw TransportError.remoteFailure(currentRedactor.redact(error.localizedDescription))
        }
    }

    public func createDirectTCPIPChannel(
        targetHost: String,
        targetPort: Int,
        originatorAddress: SocketAddress? = nil
    ) async throws -> Channel {
        try beginWriteOperation()
        defer { finishWriteOperation() }

        let closed: Bool = lock.withLock { isClosed }
        guard !closed else {
            throw TransportError.remoteFailure("SSH connection is closed")
        }

        let defaultOrigin = try? SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let origin = originatorAddress ?? parentChannel.localAddress ?? defaultOrigin!

        let channel = try await parentChannel.eventLoop.flatSubmit {
            self.parentChannel.pipeline.handler(type: NIOSSHHandler.self).flatMap { sshHandler in
                let childPromise = self.parentChannel.eventLoop.makePromise(of: Channel.self)
                let direct = SSHChannelType.DirectTCPIP(
                    targetHost: targetHost,
                    targetPort: targetPort,
                    originatorAddress: origin
                )
                sshHandler.createChannel(childPromise, channelType: .directTCPIP(direct)) { childChannel, channelType in
                    guard case .directTCPIP = channelType else {
                        return childChannel.eventLoop.makeFailedFuture(TransportError.remoteFailure("Invalid channel type created"))
                    }
                    return childChannel.pipeline.addHandler(DataToBufferCodec())
                }
                return childPromise.futureResult
            }
        }.get()

        let id = UUID()
        let registered = lock.withLock { () -> Bool in
            guard !isClosed else { return false }
            self.activeForwardedChannels[id] = channel
            return true
        }
        guard registered else {
            channel.close(promise: nil)
            throw TransportError.remoteFailure("SSH connection is closed")
        }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.lock.withLock {
                _ = self?.activeForwardedChannels.removeValue(forKey: id)
            }
        }
        return channel
    }

    public func requestRemoteForwarding(
        bindHost: String,
        bindPort: Int
    ) async throws -> Int? {
        try beginWriteOperation()
        defer { finishWriteOperation() }

        let closed: Bool = lock.withLock { isClosed }
        guard !closed else {
            throw TransportError.remoteFailure("SSH connection is closed")
        }

        return try await parentChannel.eventLoop.flatSubmit {
            self.parentChannel.pipeline.handler(type: NIOSSHHandler.self).flatMap { sshHandler in
                let promise = self.parentChannel.eventLoop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
                sshHandler.sendTCPForwardingRequest(.listen(host: bindHost, port: bindPort), promise: promise)
                return promise.futureResult.map { response in
                    response?.boundPort
                }
            }
        }.get()
    }

    public func cancelRemoteForwarding(
        bindHost: String,
        bindPort: Int
    ) async throws {
        try beginWriteOperation()
        defer { finishWriteOperation() }

        let closed: Bool = lock.withLock { isClosed }
        guard !closed else { return }

        try await parentChannel.eventLoop.flatSubmit {
            self.parentChannel.pipeline.handler(type: NIOSSHHandler.self).flatMap { sshHandler in
                let promise = self.parentChannel.eventLoop.makePromise(of: GlobalRequest.TCPForwardingResponse?.self)
                sshHandler.sendTCPForwardingRequest(.cancel(host: bindHost, port: bindPort), promise: promise)
                return promise.futureResult.map { _ in () }
            }
        }.get()
    }

    public func registerForwardedTCPIPHandler(
        _ handler: @escaping @Sendable (Channel, SSHChannelType.ForwardedTCPIP) -> EventLoopFuture<Void>
    ) {
        inboundRouter?.register(handler)
    }

    func trackForwardedChannel(_ channel: Channel) -> UUID? {
        let id = UUID()
        let registered = lock.withLock { () -> Bool in
            guard !isClosed else { return false }
            self.activeForwardedChannels[id] = channel
            return true
        }
        guard registered else {
            channel.close(promise: nil)
            return nil
        }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.lock.withLock {
                _ = self?.activeForwardedChannels.removeValue(forKey: id)
            }
        }
        return id
    }

    public func close() async {
        await startClose().value
    }

    private struct CloseSnapshot {
        let activeChannels: [Channel]
        let forwardedChannels: [Channel]
    }

    private func startClose(error: TransportError? = nil) -> Task<Void, Never> {
        let start: (Task<Void, Never>, [AsyncThrowingStream<TerminalEvent, Error>.Continuation]) = lock.withLock {
            if let closeTask {
                return (closeTask, [])
            }

            isClosed = true
            redactorClearRequested = true
            if activeWriteOperations == 0 {
                redactor = Redactor()
            }
            keepaliveTask?.cancel()
            keepaliveTask = nil
            let activeContinuations = Array(continuations.values)
            continuations.removeAll()
            bufferedData.removeAll()
            if activeContinuations.isEmpty, let error {
                pendingTerminalError = error
            }
            let snapshot = CloseSnapshot(
                activeChannels: Array(activeExecChannels.values),
                forwardedChannels: Array(activeForwardedChannels.values)
            )
            activeExecChannels.removeAll()
            activeForwardedChannels.removeAll()
            let task: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.finishClose(snapshot: snapshot)
            }
            closeTask = task
            return (task, activeContinuations)
        }

        for continuation in start.1 {
            if let error {
                continuation.yield(.error(error))
                continuation.finish(throwing: error)
            } else {
                continuation.yield(.closed)
                continuation.finish()
            }
        }
        return start.0
    }

    private func finishClose(snapshot: CloseSnapshot) async {
        let deadline = DispatchTime.now().uptimeNanoseconds &+ Self.closeDrainTimeoutNanoseconds
        let drained = await waitForWriteDrain(until: deadline)
        lock.withLock {
            if !drained {
                didQuarantine = true
            }
            // Redaction remains installed until admitted operations have
            // completed their final stderr/error transformation.
            if drained && redactorClearRequested {
                redactor = Redactor()
            }
        }

        // NIO close futures are not cancellation-aware. Initiate every close
        // without awaiting the future; when drain times out, this is a
        // quarantine path rather than proof that in-flight writes stopped.
        for channel in snapshot.activeChannels {
            channel.close(promise: nil)
        }
        for channel in snapshot.forwardedChannels {
            channel.close(promise: nil)
        }
        childChannel.close(promise: nil)
        parentChannel.close(promise: nil)
        for channel in hopChannels.reversed() {
            channel.close(promise: nil)
        }

        guard ownsGroup, let group = eventLoopGroup else { return }
        // Do not let a group shutdown future extend the bounded quarantine.
        Task {
            try? await group.shutdownGracefully()
        }
    }

    private func beginWriteOperation() throws {
        let admitted = lock.withLock { () -> Bool in
            guard !isClosed, !redactorClearRequested else { return false }
            activeWriteOperations += 1
            return true
        }
        guard admitted else {
            throw TransportError.remoteFailure("SSH connection is closed")
        }
    }

    private func finishWriteOperation() {
        lock.withLock {
            activeWriteOperations = max(0, activeWriteOperations - 1)
            if activeWriteOperations == 0, redactorClearRequested {
                redactor = Redactor()
            }
        }
    }

    private func waitForWriteDrain(until deadline: UInt64) async -> Bool {
        while true {
            if lock.withLock({ activeWriteOperations == 0 }) {
                return true
            }
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline > now else { return false }
            try? await Task.sleep(nanoseconds: min(deadline - now, 1_000_000))
        }
    }

    func handleInboundData(_ data: Data) {
        let activeContinuations: [AsyncThrowingStream<TerminalEvent, Error>.Continuation] = lock.withLock {
            if isClosed { return [] }
            if continuations.isEmpty {
                bufferedData.append(data)
                return []
            }
            return Array(continuations.values)
        }

        for continuation in activeContinuations {
            continuation.yield(.bytes(data))
        }
    }

    func handleChannelClosed() {
        _ = startClose()
    }

    func handleChannelError(_ error: Error) {
        let transportError =
            (error as? TransportError) ?? TransportError.remoteFailure(error.localizedDescription)
        _ = startClose(error: transportError)
    }

    private func removeContinuation(id: UUID) {
        lock.withLock {
            _ = continuations.removeValue(forKey: id)
        }
    }

    deinit {
        keepaliveTask?.cancel()
        let (shouldClose, activeChannels, forwardedChannels): (Bool, [Channel], [Channel]) = lock.withLock {
            if !isClosed {
                isClosed = true
                let execs = Array(activeExecChannels.values)
                activeExecChannels.removeAll()
                let fwds = Array(activeForwardedChannels.values)
                activeForwardedChannels.removeAll()
                return (true, execs, fwds)
            }
            return (false, [], [])
        }
        for execChannel in activeChannels {
            execChannel.close(promise: nil)
        }
        for forwardedChannel in forwardedChannels {
            forwardedChannel.close(promise: nil)
        }
        let owns = ownsGroup
        let grp = eventLoopGroup
        let ch = childChannel
        let pch = parentChannel
        let hops = hopChannels
        if shouldClose {
            Task {
                _ = try? await ch.close().get()
                _ = try? await pch.close().get()
                for hop in hops.reversed() {
                    _ = try? await hop.close().get()
                }
                if owns, let grp {
                    try? await grp.shutdownGracefully()
                }
            }
        }
    }
}
