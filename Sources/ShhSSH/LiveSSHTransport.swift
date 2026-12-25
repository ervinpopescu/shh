@preconcurrency import Crypto
import Foundation
import Citadel
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import ShhCore

// NIOSSHHandler is intentionally non-Sendable: its mutable state belongs to one
// channel's event loop. These synchronous pipeline operations are only called from
// NIO event-loop callbacks, so the handler never crosses an isolation boundary.
final class SSHAttemptAuthenticationState: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var currentAttempt: UInt64 = 0
    private var retryClaimedAttempt: UInt64?

    @discardableResult
    func beginAttempt() -> UInt64 {
        lock.withLock {
            currentAttempt &+= 1
            return currentAttempt
        }
    }

    var activeAttempt: UInt64 { lock.withLock { currentAttempt } }

    func beginAuthentication(attempt: UInt64) throws {
        let failure: Error? = lock.withLock {
            guard attempt == currentAttempt else { return CancellationError() }
            guard retryClaimedAttempt != attempt else { return TransportError.timeout }
            started = true
            return nil
        }
        if let failure { throw failure }
    }

    func claimRetrySlice() -> Bool {
        lock.withLock {
            guard !started else { return false }
            retryClaimedAttempt = currentAttempt
            return true
        }
    }

    var hasStarted: Bool { lock.withLock { started } }
}

private final class CancellableChannelConnect: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Channel, Error>?
    private var result: Result<Channel, Error>?

    func install(_ continuation: CheckedContinuation<Channel, Error>) {
        let result = lock.withLock { () -> Result<Channel, Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    func complete(_ result: Result<Channel, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<Channel, Error>? in
            guard self.result == nil else {
                if case .success(let channel) = result { channel.close(promise: nil) }
                return nil
            }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
    }

    func cancel() { complete(.failure(CancellationError())) }
}

private func cancellableChannelConnect(_ future: EventLoopFuture<Channel>) async throws -> Channel {
    let state = CancellableChannelConnect()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            state.install(continuation)
            future.whenComplete { state.complete($0) }
        }
    } onCancel: {
        state.cancel()
    }
}

private func addHandlersOnEventLoop(
    _ handlers: ChannelHandler...,
    to pipeline: ChannelPipeline
) -> EventLoopFuture<Void> {
    do {
        try pipeline.syncOperations.addHandlers(handlers)
        return pipeline.eventLoop.makeSucceededFuture(())
    } catch {
        return pipeline.eventLoop.makeFailedFuture(error)
    }
}

final class LiveSSHUserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    enum Credential: @unchecked Sendable {
        case password(String)
        case privateKey(Curve25519.Signing.PrivateKey)
        case none
    }

    private let username: String
    private let resolveCredential: @Sendable () async throws -> Credential
    private let lock = NSLock()
    private var hasAttempted = false

    init(username: String, resolveCredential: @escaping @Sendable () async throws -> Credential) {
        self.username = username
        self.resolveCredential = resolveCredential
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let alreadyAttempted = lock.withLock {
            let prev = hasAttempted
            hasAttempted = true
            return prev
        }

        guard !alreadyAttempted else {
            nextChallengePromise.fail(TransportError.authenticationRequired)
            return
        }

        Task {
            do {
                let credential = try await resolveCredential()
                switch credential {
                case .password(let password):
                    guard availableMethods.contains(.password) else {
                        nextChallengePromise.fail(TransportError.authenticationRequired)
                        return
                    }
                    let offer = NIOSSHUserAuthenticationOffer(
                        username: username,
                        serviceName: "ssh-connection",
                        offer: .password(.init(password: password))
                    )
                    nextChallengePromise.succeed(offer)

                case .privateKey(let key):
                    guard availableMethods.contains(.publicKey) else {
                        nextChallengePromise.fail(TransportError.authenticationRequired)
                        return
                    }
                    let nioKey = NIOSSHPrivateKey(ed25519Key: key)
                    let offer = NIOSSHUserAuthenticationOffer(
                        username: username,
                        serviceName: "ssh-connection",
                        offer: .privateKey(.init(privateKey: nioKey))
                    )
                    nextChallengePromise.succeed(offer)

                case .none:
                    nextChallengePromise.fail(TransportError.authenticationRequired)
                }
            } catch {
                nextChallengePromise.fail(error)
            }
        }
    }
}

final class LiveSSHHandshakeHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    private let promise: EventLoopPromise<Void>
    private let lock = NSLock()
    private var completed = false

    init(promise: EventLoopPromise<Void>) {
        self.promise = promise
    }

    deinit {
        fail(TransportError.cancelled)
    }

    private func claimCompletion() -> Bool {
        lock.withLock {
            guard !completed else { return false }
            completed = true
            return true
        }
    }

    func succeed() {
        if claimCompletion() {
            promise.succeed(())
        }
    }

    func fail(_ error: Error) {
        if claimCompletion() {
            promise.fail(error)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            succeed()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(TransportError.remoteFailure("SSH connection disconnected during handshake"))
        context.fireChannelInactive()
    }
}

private final class InboundEventRouter: @unchecked Sendable {
    private let lock = NSLock()
    private weak var connection: LiveSSHConnection?

    func setConnection(_ connection: LiveSSHConnection) {
        lock.withLock { self.connection = connection }
    }

    func onData(_ data: Data) {
        let conn = lock.withLock { self.connection }
        conn?.handleInboundData(data)
    }

    func onClosed() {
        let conn = lock.withLock { self.connection }
        conn?.handleChannelClosed()
    }

    func onError(_ error: Error) {
        let conn = lock.withLock { self.connection }
        conn?.handleChannelError(error)
    }
}

public struct CloudflareAccessResolvedCredentials: Equatable, Sendable {
    public let clientID: String
    public let clientSecret: String?

    public init(clientID: String, clientSecret: String? = nil) {
        self.clientID = clientID
        self.clientSecret = clientSecret
    }
}

public struct ResolvedTransportTarget: Equatable, Sendable {
    public let hostname: String
    public let port: UInt16
    public let username: String
    public let options: SSHOptions
    public let cloudflareHeaders: [String: String]?
    public let cloudflareCredentials: CloudflareAccessResolvedCredentials?
    public let tailscaleOptions: TailscaleOptions?
    public let cloudflareOptions: CloudflareAccessOptions?

    public init(
        hostname: String,
        port: UInt16,
        username: String,
        options: SSHOptions,
        cloudflareHeaders: [String: String]? = nil,
        cloudflareCredentials: CloudflareAccessResolvedCredentials? = nil,
        tailscaleOptions: TailscaleOptions? = nil,
        cloudflareOptions: CloudflareAccessOptions? = nil
    ) {
        self.hostname = hostname
        self.port = port
        self.username = username
        self.options = options
        self.cloudflareHeaders = cloudflareHeaders
        self.cloudflareCredentials = cloudflareCredentials
        self.tailscaleOptions = tailscaleOptions
        self.cloudflareOptions = cloudflareOptions
    }
}

public struct LiveSSHTransport: SSHTransport {
    public typealias HostResolver =
        @Sendable (UUID) async throws -> (ShhCore.Host, IdentityDescriptor?)
    public let credentialStore: any CredentialStore
    public let hostResolver: HostResolver?
    public let keepaliveInterval: TimeInterval
    public let keepaliveTimeout: TimeInterval
    private let customGroup: EventLoopGroup?

    public init(
        credentialStore: any CredentialStore = KeychainCredentialStore(),
        hostResolver: HostResolver? = nil,
        keepaliveInterval: TimeInterval = 30.0,
        keepaliveTimeout: TimeInterval = 8.0
    ) {
        self.credentialStore = credentialStore
        self.hostResolver = hostResolver
        self.keepaliveInterval = max(0, keepaliveInterval)
        self.keepaliveTimeout = max(0.1, keepaliveTimeout)
        self.customGroup = nil
    }

    init(
        credentialStore: any CredentialStore,
        hostResolver: HostResolver? = nil,
        group: EventLoopGroup?,
        keepaliveInterval: TimeInterval = 30.0,
        keepaliveTimeout: TimeInterval = 8.0
    ) {
        self.credentialStore = credentialStore
        self.hostResolver = hostResolver
        self.keepaliveInterval = max(0, keepaliveInterval)
        self.keepaliveTimeout = max(0.1, keepaliveTimeout)
        self.customGroup = group
    }

    public func connect(
        host: ShhCore.Host,
        identity: IdentityDescriptor?,
        trustEvaluator: any HostTrustEvaluator,
        initialSize: TerminalSize = TerminalSize(columns: 80, rows: 24)
    ) async throws -> any SSHConnection {
        switch host.connection {
        case .ssh(let options):
            let primaryPins = await trustEvaluator.permanentPins(hostname: host.hostname, port: host.port)
            let authState = SSHAttemptAuthenticationState()
            let result = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: host.hostname,
                primaryPort: host.port,
                fallbacks: host.fallbackEndpoints,
                fallbackPins: primaryPins,
                totalBudget: options.connectTimeoutSeconds,
                shouldRetry: { error in
                    !authState.hasStarted && SSHRouteAttemptPolicy.mayRetry(error)
                },
                fallbackEligible: { !authState.hasStarted },
                claimRetrySlice: { authState.claimRetrySlice() },
                willAttempt: { _ = authState.beginAttempt() },
                discard: { await $0.close() }
            ) { endpoint, remaining, expectedPins in
                let attempt = authState.activeAttempt
                let attemptHost: ShhCore.Host = {
                    var copy = host
                    copy.hostname = endpoint.hostname
                    copy.port = endpoint.port
                    return copy
                }()
                let attemptOptions: SSHOptions = {
                    var copy = options
                    copy.connectTimeoutSeconds = remaining
                    return copy
                }()
                return try await self.performConnect(
                    host: attemptHost,
                    identity: identity,
                    trustEvaluator: trustEvaluator,
                    initialSize: initialSize,
                    options: attemptOptions,
                    expectedPins: expectedPins ?? [],
                    onAuthenticationStart: {
                        try authState.beginAuthentication(attempt: attempt)
                    }
                )
            }
            return result.value
        case .proxyJump(let jumpOptions):
            var resolvedHops: [(ShhCore.Host, IdentityDescriptor?)] = []
            if !jumpOptions.config.hops.isEmpty {
                for hop in jumpOptions.config.hops {
                    switch hop {
                    case .hostID(let id):
                        guard let hostResolver else { throw TransportError.unsupported }
                        let resolved = try await hostResolver(id)
                        resolvedHops.append(resolved)
                    case .endpoint(let ep):
                        let epHost = try ShhCore.Host(
                            name: ep.hostname,
                            hostname: ep.hostname,
                            port: ep.port,
                            username: ep.username,
                            identityID: ep.identityID
                        )
                        var epIdent: IdentityDescriptor? = nil
                        if let idID = ep.identityID, let hostResolver {
                            let (_, resolvedIdent) = try await hostResolver(idID)
                            epIdent = resolvedIdent
                        }
                        resolvedHops.append((epHost, epIdent))
                    }
                }
            } else if !jumpOptions.hopHostIDs.isEmpty {
                guard let hostResolver else { throw TransportError.unsupported }
                for hopID in jumpOptions.hopHostIDs {
                    let resolved = try await hostResolver(hopID)
                    resolvedHops.append(resolved)
                }
            }

            if resolvedHops.isEmpty {
                return try await withConnectTimeout(
                    seconds: jumpOptions.sshOptions.connectTimeoutSeconds
                ) {
                    try await self.performConnect(
                        host: host,
                        identity: identity,
                        trustEvaluator: trustEvaluator,
                        initialSize: initialSize,
                        options: jumpOptions.sshOptions
                    )
                }
            } else {
                let hopsSnapshot = resolvedHops
                return try await withConnectTimeout(
                    seconds: jumpOptions.sshOptions.connectTimeoutSeconds
                ) {
                    try await self.performConnectProxyJump(
                        hops: hopsSnapshot,
                        target: host,
                        targetIdentity: identity,
                        trustEvaluator: trustEvaluator,
                        initialSize: initialSize,
                        options: jumpOptions.sshOptions
                    )
                }
            }
        case .mosh:
            let moshTransport: any SSHTransport = LiveMoshTransport(sshTransport: self)
            return try await moshTransport.connect(
                host: host,
                identity: identity,
                trustEvaluator: trustEvaluator,
                initialSize: initialSize
            )
        case .cloudflareAccess(let cfOptions):
            // Resolve only non-secret endpoint metadata before the SSH host-key
            // challenge. The client secret is loaded by performConnect after
            // host-key validation and installed only in the connection redactor.
            let target = try await Self.resolveTransportTarget(
                for: host, credentialStore: nil)
            let effectiveHost = try Self.retargetedHost(
                host, hostname: target.hostname, port: target.port)
            return try await withConnectTimeout(seconds: target.options.connectTimeoutSeconds) {
                try await self.performConnect(
                    host: effectiveHost,
                    identity: identity,
                    trustEvaluator: trustEvaluator,
                    initialSize: initialSize,
                    options: target.options,
                    additionalSecretRefs: [cfOptions.clientSecretKeychainRef]
                )
            }
        case .tailscale:
            let target = try await resolveTransportTarget(for: host)
            let effectiveHost = try Self.retargetedHost(
                host, hostname: target.hostname, port: target.port)
            return try await withConnectTimeout(seconds: target.options.connectTimeoutSeconds) {
                try await self.performConnect(
                    host: effectiveHost,
                    identity: identity,
                    trustEvaluator: trustEvaluator,
                    initialSize: initialSize,
                    options: target.options
                )
            }
        }
    }

    public func connectProxyJump(
        hops: [(ShhCore.Host, IdentityDescriptor?)],
        target: ShhCore.Host,
        targetIdentity: IdentityDescriptor?,
        trustEvaluator: any HostTrustEvaluator,
        initialSize: TerminalSize = TerminalSize(columns: 80, rows: 24),
        options: SSHOptions? = nil
    ) async throws -> any SSHConnection {
        let effectiveOptions: SSHOptions
        if let options {
            effectiveOptions = options
        } else {
            switch target.connection {
            case .ssh(let opts):
                effectiveOptions = opts
            case .proxyJump(let jumpOpts):
                effectiveOptions = jumpOpts.sshOptions
            case .tailscale(let tsOpts):
                effectiveOptions = SSHOptions(
                    strictHostKeyChecking: tsOpts.checkHostKey ? .trustedOnly : .prompt)
            case .cloudflareAccess, .mosh:
                effectiveOptions = SSHOptions()
            }
        }

        if hops.isEmpty {
            return try await connect(
                host: target,
                identity: targetIdentity,
                trustEvaluator: trustEvaluator,
                initialSize: initialSize
            )
        }

        return try await withConnectTimeout(seconds: effectiveOptions.connectTimeoutSeconds) {
            try await self.performConnectProxyJump(
                hops: hops,
                target: target,
                targetIdentity: targetIdentity,
                trustEvaluator: trustEvaluator,
                initialSize: initialSize,
                options: effectiveOptions
            )
        }
    }

    private static func retargetedHost(_ host: ShhCore.Host, hostname: String, port: UInt16) throws
        -> ShhCore.Host
    {
        try ShhCore.Host(
            id: host.id,
            name: host.name,
            hostname: hostname,
            port: port,
            username: host.username,
            groupID: host.groupID,
            tagIDs: host.tagIDs,
            identityID: host.identityID,
            connection: host.connection,
            health: host.health,
            lastUsedAt: host.lastUsedAt,
            tmuxPreferences: host.tmuxPreferences,
            voicePolicy: host.voicePolicy,
            isProduction: host.isProduction,
            forwardingRules: host.forwardingRules
        )
    }

    public func resolveTransportTarget(for host: ShhCore.Host) async throws
        -> ResolvedTransportTarget
    {
        try await Self.resolveTransportTarget(for: host, credentialStore: credentialStore)
    }

    public static func resolveTransportTarget(
        for host: ShhCore.Host,
        credentialStore: (any CredentialStore)? = nil
    ) async throws -> ResolvedTransportTarget {
        switch host.connection {
        case .ssh(let opts):
            return ResolvedTransportTarget(
                hostname: host.hostname,
                port: host.port,
                username: host.username,
                options: opts
            )
        case .proxyJump(let jumpOpts):
            return ResolvedTransportTarget(
                hostname: host.hostname,
                port: host.port,
                username: host.username,
                options: jumpOpts.sshOptions
            )
        case .mosh(let moshOpts):
            return ResolvedTransportTarget(
                hostname: host.hostname,
                port: host.port,
                username: host.username,
                options: moshOpts.sshOptions
            )
        case .tailscale(let tsOpts):
            let trimmed = tsOpts.tailscaleHostname.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedHostname = trimmed.isEmpty ? host.hostname : trimmed
            let resolvedPort = host.port != 0 ? host.port : 22
            let effectiveOptions = SSHOptions(
                strictHostKeyChecking: tsOpts.checkHostKey ? .trustedOnly : .prompt
            )
            return ResolvedTransportTarget(
                hostname: resolvedHostname,
                port: resolvedPort,
                username: host.username,
                options: effectiveOptions,
                tailscaleOptions: tsOpts
            )
        case .cloudflareAccess(let cfOpts):
            let trimmed = cfOpts.tunnelDomain.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedHostname = trimmed.isEmpty ? host.hostname : trimmed
            let resolvedPort = host.port != 0 ? host.port : 22

            var headers: [String: String] = [:]
            var secretString: String? = nil

            if !cfOpts.clientID.isEmpty {
                headers["CF-Access-Client-Id"] = cfOpts.clientID
            }

            if let store = credentialStore, !cfOpts.clientSecretKeychainRef.isEmpty {
                if let secretData = try? await store.load(
                    reference: cfOpts.clientSecretKeychainRef),
                    let secret = String(data: secretData, encoding: .utf8),
                    !secret.isEmpty
                {
                    secretString = secret
                    headers["CF-Access-Client-Secret"] = secret
                }
            }

            let credentials = CloudflareAccessResolvedCredentials(
                clientID: cfOpts.clientID,
                clientSecret: secretString
            )

            return ResolvedTransportTarget(
                hostname: resolvedHostname,
                port: resolvedPort,
                username: host.username,
                options: SSHOptions(),
                cloudflareHeaders: headers.isEmpty ? nil : headers,
                cloudflareCredentials: credentials,
                cloudflareOptions: cfOpts
            )
        }
    }

    private func withConnectTimeout(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> any SSHConnection
    ) async throws -> any SSHConnection {
        do {
            if seconds.isFinite, seconds > 0 {
                return try await withThrowingTaskGroup(of: (any SSHConnection).self) { group in
                    group.addTask {
                        let connection = try await operation()
                        if Task.isCancelled {
                            await connection.close()
                            throw CancellationError()
                        }
                        return connection
                    }
                    group.addTask {
                        let nanos = UInt64(min(max(0.001, seconds) * 1_000_000_000, 9_000_000_000_000_000_000))
                        try await Task.sleep(nanoseconds: nanos)
                        throw TransportError.timeout
                    }

                    do {
                        let connection = try await group.next()!
                        group.cancelAll()
                        return connection
                    } catch {
                        group.cancelAll()
                        while !group.isEmpty {
                            do {
                                if let lingering = try await group.next() {
                                    await lingering.close()
                                }
                            } catch {}
                        }
                        throw error
                    }
                }
            } else {
                return try await operation()
            }
        } catch {
            if Task.isCancelled || error is CancellationError {
                throw TransportError.cancelled
            }
            throw error
        }
    }

    private func loadRedactionSecret(reference: String?) async -> String? {
        guard let reference, !reference.isEmpty,
            let secretData = try? await credentialStore.load(reference: reference),
            let secretString = String(data: secretData, encoding: .utf8),
            !secretString.isEmpty
        else {
            return nil
        }
        return secretString
    }

    private func makeClientConfiguration(
        for host: ShhCore.Host,
        identity: IdentityDescriptor?,
        options: SSHOptions,
        trustEvaluator: any HostTrustEvaluator,
        expectedPins: [HostKeyPin] = [],
        onAuthenticationStart: (@Sendable () throws -> Void)? = nil
    ) -> (config: SSHClientConfiguration, validator: HostKeyValidatorDelegate) {
        let validator = HostKeyValidatorDelegate(
            hostname: host.hostname,
            port: host.port,
            strictChecking: options.strictHostKeyChecking,
            trustEvaluator: trustEvaluator,
            expectedPins: expectedPins
        )
        let credStore = self.credentialStore
        let userAuthDelegate = LiveSSHUserAuthDelegate(
            username: host.username,
            resolveCredential: {
                try onAuthenticationStart?()
                return try await Self.resolveAuthenticationCredential(
                    identity: identity, credentialStore: credStore)
            }
        )
        let config = SSHClientConfiguration(
            userAuthDelegate: userAuthDelegate,
            serverAuthDelegate: validator
        )
        return (config, validator)
    }

    private func openTunneledChannel(
        from parentChannel: Channel,
        to host: ShhCore.Host,
        identity: IdentityDescriptor?,
        options: SSHOptions,
        trustEvaluator: any HostTrustEvaluator,
        eventLoopGroup: EventLoopGroup,
        inboundRouter: InboundChildChannelRouter?,
        label: String,
        openedChannels: inout [Channel],
        lastValidator: inout HostKeyValidatorDelegate?
    ) async throws -> Channel {
        if Task.isCancelled { throw TransportError.cancelled }

        let (config, validator) = makeClientConfiguration(
            for: host,
            identity: identity,
            options: options,
            trustEvaluator: trustEvaluator
        )
        lastValidator = validator

        let handshakePromise = eventLoopGroup.next().makePromise(of: Void.self)
        let handshakeHandler = LiveSSHHandshakeHandler(promise: handshakePromise)
        defer {
            handshakeHandler.fail(TransportError.cancelled)
        }

        let defaultOrigin = try? SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let localOrigin = parentChannel.localAddress ?? defaultOrigin!
        let directSettings = SSHChannelType.DirectTCPIP(
            targetHost: host.hostname,
            targetPort: Int(host.port),
            originatorAddress: localOrigin
        )

        let nextChannel = try await parentChannel.eventLoop.flatSubmit { [inboundRouter] in
            do {
                let currentSSHHandler = try parentChannel.pipeline.syncOperations.handler(
                    type: NIOSSHHandler.self
                )
                let childPromise = parentChannel.eventLoop.makePromise(of: Channel.self)
                currentSSHHandler.createChannel(
                    childPromise, channelType: .directTCPIP(directSettings)
                ) { childChannel, channelType in
                    guard case .directTCPIP = channelType else {
                        return childChannel.eventLoop.makeFailedFuture(
                            TransportError.remoteFailure(
                                "Failed to open direct-tcpip channel for \(label)")
                        )
                    }
                    let codec = DataToBufferCodec()
                    let nestedSSHHandler = NIOSSHHandler(
                        role: .client(config),
                        allocator: childChannel.allocator,
                        inboundChildChannelInitializer: inboundRouter.map { router in
                            { [weak router] child, type in
                                guard let router else { return child.close() }
                                return router.handle(childChannel: child, type: type)
                            }
                        }
                    )
                    return addHandlersOnEventLoop(
                        codec,
                        nestedSSHHandler,
                        handshakeHandler,
                        to: childChannel.pipeline
                    )
                }
                return childPromise.futureResult
            } catch {
                return parentChannel.eventLoop.makeFailedFuture(error)
            }
        }.get()
        openedChannels.append(nextChannel)

        if Task.isCancelled { throw TransportError.cancelled }

        let closeMessage =
            label == "target"
            ? "Target connection closed before handshake"
            : "Bastion hop connection closed before handshake"
        nextChannel.closeFuture.whenComplete { _ in
            handshakeHandler.fail(TransportError.remoteFailure(closeMessage))
        }

        try await withTaskCancellationHandler {
            try await handshakePromise.futureResult.get()
        } onCancel: {
            handshakeHandler.fail(TransportError.cancelled)
            _ = nextChannel.close()
        }

        if let captured = validator.capturedError {
            throw captured
        }

        return nextChannel
    }

    private func openInteractiveSession(
        on channel: Channel,
        hopChannels: [Channel],
        eventLoopGroup: EventLoopGroup,
        ownsGroup: Bool,
        redactor: Redactor,
        inboundRouter: InboundChildChannelRouter?,
        activeRoute: SSHFallbackEndpoint?,
        initialSize: TerminalSize,
        createdConnection: inout LiveSSHConnection?
    ) async throws -> LiveSSHConnection {
        let router = InboundEventRouter()
        let (sessionChannel, sessionHandler) = try await withTaskCancellationHandler {
            try await channel.eventLoop.flatSubmit {
                channel.pipeline.handler(type: NIOSSHHandler.self).flatMap { sshHandler in
                let childPromise = channel.eventLoop.makePromise(of: Channel.self)
                let handlerPromise = channel.eventLoop.makePromise(
                    of: LiveSSHChildChannelHandler.self)
                childPromise.futureResult.whenFailure { error in
                    handlerPromise.fail(error)
                }
                sshHandler.createChannel(childPromise, channelType: .session) {
                    newChildChannel, channelType in
                    guard channelType == .session else {
                        handlerPromise.fail(
                            TransportError.remoteFailure("Unexpected channel type: \(channelType)"))
                        return newChildChannel.close()
                    }
                    let handler = LiveSSHChildChannelHandler(
                        onData: { data in router.onData(data) },
                        onClosed: { router.onClosed() },
                        onError: { error in router.onError(error) }
                    )
                    handlerPromise.succeed(handler)
                    return newChildChannel.pipeline.addHandler(handler)
                }
                return childPromise.futureResult.flatMap { child in
                    handlerPromise.futureResult.map { handler in (child, handler) }
                    }
                }
            }.get()
        } onCancel: {
            channel.close(promise: nil)
        }

        let connection = LiveSSHConnection(
            childChannel: sessionChannel,
            parentChannel: channel,
            hopChannels: hopChannels,
            eventLoopGroup: eventLoopGroup,
            ownsGroup: ownsGroup,
            redactor: redactor,
            inboundRouter: inboundRouter,
            activeRoute: activeRoute
        )
        createdConnection = connection
        router.setConnection(connection)

        let ptyRequest = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: initialSize.columns,
            terminalRowHeight: initialSize.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
        let ptyPromise = sessionChannel.eventLoop.makePromise(of: Void.self)
        sessionHandler.addPendingReplyPromise(ptyPromise)
        try await sessionChannel.triggerUserOutboundEvent(ptyRequest).get()
        try await withTaskCancellationHandler {
            try await ptyPromise.futureResult.get()
        } onCancel: {
            channel.close(promise: nil)
        }

        if Task.isCancelled { throw TransportError.cancelled }

        let shellRequest = SSHChannelRequestEvent.ShellRequest(wantReply: true)
        let shellPromise = sessionChannel.eventLoop.makePromise(of: Void.self)
        sessionHandler.addPendingReplyPromise(shellPromise)
        try await sessionChannel.triggerUserOutboundEvent(shellRequest).get()
        try await withTaskCancellationHandler {
            try await shellPromise.futureResult.get()
        } onCancel: {
            channel.close(promise: nil)
        }

        if Task.isCancelled { throw TransportError.cancelled }

        connection.startSSHKeepalive(interval: keepaliveInterval, timeout: keepaliveTimeout)
        return connection
    }

    private func performConnect(
        host: ShhCore.Host,
        identity: IdentityDescriptor?,
        trustEvaluator: any HostTrustEvaluator,
        initialSize: TerminalSize,
        options: SSHOptions,
        additionalSecretRefs: [String] = [],
        expectedPins: [HostKeyPin] = [],
        onAuthenticationStart: (@Sendable () throws -> Void)? = nil
    ) async throws -> any SSHConnection {
        if Task.isCancelled { throw TransportError.cancelled }

        let ownsGroup = (customGroup == nil)
        let eventLoopGroup = customGroup ?? MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let (clientConfig, validator) = makeClientConfiguration(
            for: host,
            identity: identity,
            options: options,
            trustEvaluator: trustEvaluator,
            expectedPins: expectedPins,
            onAuthenticationStart: onAuthenticationStart
        )

        var rawChannel: Channel?
        var createdConnection: LiveSSHConnection?

        do {
            var bootstrap = ClientBootstrap(group: eventLoopGroup)
                .channelOption(
                    ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1
                )
                .channelOption(
                    ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1
                )
                .channelOption(
                    ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)

            if options.connectTimeoutSeconds > 0 {
                bootstrap = bootstrap.connectTimeout(
                    .milliseconds(Self.connectTimeoutMilliseconds(options.connectTimeoutSeconds)))
            }

            let handshakePromise = eventLoopGroup.next().makePromise(of: Void.self)
            let handshakeHandler = LiveSSHHandshakeHandler(promise: handshakePromise)
            defer {
                handshakeHandler.fail(TransportError.cancelled)
            }

            let inboundRouter = InboundChildChannelRouter()
            bootstrap = bootstrap.channelInitializer { [inboundRouter] channel in
                let sshHandler = NIOSSHHandler(
                    role: .client(clientConfig),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: {
                        [weak inboundRouter] childChannel, channelType in
                        guard let inboundRouter else { return childChannel.close() }
                        return inboundRouter.handle(childChannel: childChannel, type: channelType)
                    }
                )
                return addHandlersOnEventLoop(sshHandler, handshakeHandler, to: channel.pipeline)
            }

            let channel = try await cancellableChannelConnect(
                bootstrap.connect(host: host.hostname, port: Int(host.port)))
            rawChannel = channel

            if Task.isCancelled { throw TransportError.cancelled }

            channel.closeFuture.whenComplete { _ in
                handshakeHandler.fail(
                    TransportError.remoteFailure("Connection closed before handshake"))
            }

            try await withTaskCancellationHandler {
                try await handshakePromise.futureResult.get()
            } onCancel: {
                handshakeHandler.fail(TransportError.cancelled)
                channel.close(promise: nil)
            }

            if Task.isCancelled { throw TransportError.cancelled }

            if let captured = validator.capturedError {
                throw captured
            }

            var redactionSecrets: [String] = []
            if let secret = await loadRedactionSecret(reference: identity?.keychainReference) {
                redactionSecrets.append(secret)
            }
            for ref in additionalSecretRefs {
                if let secret = await loadRedactionSecret(reference: ref) {
                    redactionSecrets.append(secret)
                }
            }
            let redactor = Redactor(secrets: redactionSecrets)

            return try await openInteractiveSession(
                on: channel,
                hopChannels: [channel],
                eventLoopGroup: eventLoopGroup,
                ownsGroup: ownsGroup,
                redactor: redactor,
                inboundRouter: inboundRouter,
                activeRoute: try? SSHFallbackEndpoint(hostname: host.hostname, port: host.port),
                initialSize: initialSize,
                createdConnection: &createdConnection
            )
        } catch {
            if let createdConnection {
                await createdConnection.close()
            } else {
                await cleanup(channel: rawChannel, group: ownsGroup ? eventLoopGroup : nil)
            }
            if let captured = validator.capturedError {
                throw captured
            }
            if Task.isCancelled {
                throw TransportError.cancelled
            }
            throw Self.mapError(error)
        }
    }

    private func performConnectProxyJump(
        hops: [(ShhCore.Host, IdentityDescriptor?)],
        target: ShhCore.Host,
        targetIdentity: IdentityDescriptor?,
        trustEvaluator: any HostTrustEvaluator,
        initialSize: TerminalSize,
        options: SSHOptions
    ) async throws -> any SSHConnection {
        if Task.isCancelled { throw TransportError.cancelled }

        let ownsGroup = (customGroup == nil)
        let eventLoopGroup = customGroup ?? MultiThreadedEventLoopGroup(numberOfThreads: 1)

        var openedChannels: [Channel] = []
        var redactionSecrets: [String] = []
        var lastValidator: HostKeyValidatorDelegate?
        var createdConnection: LiveSSHConnection?

        do {
            guard let firstHop = hops.first else {
                throw TransportError.unsupported
            }

            // Hop 1: Direct TCP bootstrap
            let (b1Host, b1Identity) = firstHop
            let (b1Config, b1Validator) = makeClientConfiguration(
                for: b1Host,
                identity: b1Identity,
                options: options,
                trustEvaluator: trustEvaluator
            )
            lastValidator = b1Validator

            var bootstrap = ClientBootstrap(group: eventLoopGroup)
                .channelOption(
                    ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1
                )
                .channelOption(
                    ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1
                )
                .channelOption(
                    ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)

            if options.connectTimeoutSeconds > 0 {
                bootstrap = bootstrap.connectTimeout(
                    .milliseconds(Self.connectTimeoutMilliseconds(options.connectTimeoutSeconds)))
            }

            let b1HandshakePromise = eventLoopGroup.next().makePromise(of: Void.self)
            let b1HandshakeHandler = LiveSSHHandshakeHandler(promise: b1HandshakePromise)
            defer {
                b1HandshakeHandler.fail(TransportError.cancelled)
            }

            bootstrap = bootstrap.channelInitializer { channel in
                let sshHandler = NIOSSHHandler(
                    role: .client(b1Config),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: nil
                )
                return addHandlersOnEventLoop(sshHandler, b1HandshakeHandler, to: channel.pipeline)
            }

            let b1Channel = try await withTaskCancellationHandler {
                try await bootstrap.connect(host: b1Host.hostname, port: Int(b1Host.port)).get()
            } onCancel: {
            }
            openedChannels.append(b1Channel)

            if Task.isCancelled { throw TransportError.cancelled }

            b1Channel.closeFuture.whenComplete { _ in
                b1HandshakeHandler.fail(
                    TransportError.remoteFailure("Bastion connection closed before handshake"))
            }

            try await withTaskCancellationHandler {
                try await b1HandshakePromise.futureResult.get()
            } onCancel: {
                b1HandshakeHandler.fail(TransportError.cancelled)
                _ = b1Channel.close()
            }

            if let captured = b1Validator.capturedError {
                throw captured
            }

            if let secret = await loadRedactionSecret(reference: b1Identity?.keychainReference) {
                redactionSecrets.append(secret)
            }

            var currentChannel = b1Channel

            // Intermediate hops: Bastion 2, Bastion 3, etc.
            for (hopHost, hopIdentity) in hops.dropFirst() {
                currentChannel = try await openTunneledChannel(
                    from: currentChannel,
                    to: hopHost,
                    identity: hopIdentity,
                    options: options,
                    trustEvaluator: trustEvaluator,
                    eventLoopGroup: eventLoopGroup,
                    inboundRouter: nil,
                    label: "hop",
                    openedChannels: &openedChannels,
                    lastValidator: &lastValidator
                )
                if let secret = await loadRedactionSecret(reference: hopIdentity?.keychainReference)
                {
                    redactionSecrets.append(secret)
                }
            }

            // Target connection over direct-tcpip on the last bastion
            let targetInboundRouter = InboundChildChannelRouter()
            let targetTransportChannel = try await openTunneledChannel(
                from: currentChannel,
                to: target,
                identity: targetIdentity,
                options: options,
                trustEvaluator: trustEvaluator,
                eventLoopGroup: eventLoopGroup,
                inboundRouter: targetInboundRouter,
                label: "target",
                openedChannels: &openedChannels,
                lastValidator: &lastValidator
            )
            if let secret = await loadRedactionSecret(reference: targetIdentity?.keychainReference)
            {
                redactionSecrets.append(secret)
            }

            // Interactive session channel on target
            let redactor = Redactor(secrets: redactionSecrets)
            return try await openInteractiveSession(
                on: targetTransportChannel,
                hopChannels: openedChannels,
                eventLoopGroup: eventLoopGroup,
                ownsGroup: ownsGroup,
                redactor: redactor,
                inboundRouter: targetInboundRouter,
                activeRoute: try? SSHFallbackEndpoint(hostname: target.hostname, port: target.port),
                initialSize: initialSize,
                createdConnection: &createdConnection
            )
        } catch {
            if let createdConnection {
                await createdConnection.close()
            } else {
                for ch in openedChannels.reversed() {
                    _ = try? await ch.close().get()
                }
                if ownsGroup {
                    try? await eventLoopGroup.shutdownGracefully()
                }
            }
            if let captured = lastValidator?.capturedError {
                throw captured
            }
            if Task.isCancelled {
                throw TransportError.cancelled
            }
            throw Self.mapError(error)
        }
    }

    static func resolveAuthenticationCredential(
        identity: IdentityDescriptor?,
        credentialStore: any CredentialStore
    ) async throws -> LiveSSHUserAuthDelegate.Credential {
        guard let identity else {
            return .none
        }

        switch identity.kind {
        case .password:
            let data: Data
            do {
                data = try await credentialStore.load(reference: identity.keychainReference)
            } catch {
                throw TransportError.missingCredential(reference: identity.keychainReference)
            }
            guard let password = String(data: data, encoding: .utf8), !password.isEmpty else {
                throw TransportError.authenticationRequired
            }
            return .password(password)
        case .privateKey:
            let data: Data
            do {
                data = try await credentialStore.load(reference: identity.keychainReference)
            } catch {
                throw TransportError.missingCredential(reference: identity.keychainReference)
            }
            do {
                let privateKey = try Ed25519Parser.parse(from: data)
                return .privateKey(privateKey)
            } catch {
                throw TransportError.invalidPrivateKey(
                    detail: "Failed to parse Ed25519 private key from credential")
            }
        case .agent:
            throw TransportError.unsupported
        }
    }

    private func cleanup(channel: Channel?, group: EventLoopGroup?) async {
        _ = try? await channel?.close().get()
        if let group {
            try? await group.shutdownGracefully()
        }
    }

    static func connectTimeoutMilliseconds(_ seconds: TimeInterval) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int64(min(seconds, 9_000_000_000_000_000) * 1_000)
    }

    static func mapError(_ error: Error) -> TransportError {
        if let transportError = error as? TransportError {
            return transportError
        }
        if Task.isCancelled || error is CancellationError {
            return .cancelled
        }

        if let clientError = error as? SSHClientError,
            case .allAuthenticationOptionsFailed = clientError
        {
            return .authenticationRequired
        }

        if let nioError = error as? NIOConnectionError {
            return mapNIOConnectionError(nioError)
        }

        if let channelError = error as? ChannelError {
            switch channelError {
            case .connectTimeout:
                return .timeout
            default:
                break
            }
        }

        if let mapped = mapSocketError(error) {
            return mapped
        }

        return .remoteFailure("SSH connection failed.")
    }

    /// Maps a `NIOConnectionError` by unpacking child connection failures and distinguishing
    /// dual-stack DNS resolution errors from TCP connection failures.
    private static func mapNIOConnectionError(_ error: NIOConnectionError) -> TransportError {
        if error.connectionErrors.isEmpty && (error.dnsAError != nil || error.dnsAAAAError != nil) {
            return .dnsFailure("DNS resolution failed for hostname")
        }

        let childErrors = error.connectionErrors.map { mapError($0.error) }
        if childErrors.contains(.connectionRefused) {
            return .connectionRefused
        }
        if childErrors.contains(.timeout) {
            return .timeout
        }
        if childErrors.contains(.networkUnavailable) {
            return .networkUnavailable
        }
        if let specific = childErrors.first(where: {
            if case .remoteFailure = $0 { return false }
            return true
        }) {
            return specific
        }

        return .remoteFailure("SSH connection failed.")
    }

    /// Maps low-level POSIX and IOError socket failures to high-level `TransportError` cases.
    private static func mapSocketError(_ error: Error) -> TransportError? {
        if let posixError = error as? POSIXError {
            switch posixError.code {
            case .ECONNREFUSED:
                return .connectionRefused
            case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN:
                return .networkUnavailable
            case .ETIMEDOUT:
                return .timeout
            default:
                break
            }
        }

        if let ioError = error as? IOError {
            switch ioError.errnoCode {
            case ECONNREFUSED:
                return .connectionRefused
            case EHOSTUNREACH, ENETUNREACH, ENETDOWN:
                return .networkUnavailable
            case ETIMEDOUT:
                return .timeout
            default:
                break
            }
        }

        return nil
    }
}
