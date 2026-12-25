import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Citadel
import ShhCore

private final class SFTPCancellationRace<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?

    func install(_ continuation: CheckedContinuation<Value, Error>) {
        let result = lock.withLock { () -> Result<Value, Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    @discardableResult
    func resolve(_ result: Result<Value, Error>) -> Bool {
        let continuation = lock.withLock { () -> CheckedContinuation<Value, Error>? in
            guard self.result == nil else { return nil }
            self.result = result
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(with: result)
        return continuation != nil
    }
}

private func openSFTPWithCancellation(on client: SSHClient) async throws -> SFTPClient {
    let race = SFTPCancellationRace<SFTPClient>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.install(continuation)
            Task.detached {
                do {
                    let sftpClient = try await client.openSFTP()
                    if !race.resolve(.success(sftpClient)) {
                        try? await sftpClient.close()
                    }
                } catch {
                    race.resolve(.failure(error))
                }
            }
        }
    } onCancel: {
        race.resolve(.failure(CancellationError()))
    }
}

final class SFTPDialCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var client: SSHClient?
    private var ownedGroup: MultiThreadedEventLoopGroup?
    private var cleanupStarted = false

    @discardableResult
    func set(ownedGroup: MultiThreadedEventLoopGroup?) -> Task<Void, Never>? {
        let dispose = lock.withLock { () -> Bool in
            guard !cleanupStarted else { return true }
            self.ownedGroup = ownedGroup
            return false
        }
        guard dispose, let ownedGroup else { return nil }
        return Task { try? await ownedGroup.shutdownGracefully() }
    }

    func register(client: SSHClient) -> Bool {
        let dispose = lock.withLock { () -> Bool in
            guard !cleanupStarted else { return true }
            self.client = client
            return false
        }
        if dispose {
            Task { try? await client.close() }
            return false
        }
        return true
    }

    func takeRepositoryResources() -> (SSHClient, MultiThreadedEventLoopGroup)? {
        lock.withLock {
            guard !cleanupStarted, let client, let group = ownedGroup else { return nil }
            cleanupStarted = true
            self.client = nil
            self.ownedGroup = nil
            return (client, group)
        }
    }

    func cancel() { cleanup() }

    func cleanup() {
        let resources = lock.withLock { () -> (SSHClient?, MultiThreadedEventLoopGroup?)? in
            guard !cleanupStarted else { return nil }
            cleanupStarted = true
            let clientToClose = client
            let groupToShutdown = ownedGroup
            client = nil
            ownedGroup = nil
            return (clientToClose, groupToShutdown)
        }
        guard let (client, group) = resources else { return }
        Task {
            if let client { try? await client.close() }
            if let group { try? await group.shutdownGracefully() }
        }
    }
}

private func connectCitadelWithCancellation(
    host: String,
    port: Int,
    authenticationMethod: SSHAuthenticationMethod,
    hostKeyValidator: SSHHostKeyValidator,
    group: MultiThreadedEventLoopGroup,
    connectTimeout: TimeAmount,
    cancellationState: SFTPDialCancellationState
) async throws -> SSHClient {
    let race = SFTPCancellationRace<SSHClient>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.install(continuation)
            Task.detached {
                do {
                    let client = try await Citadel.SSHClient.connect(
                        host: host, port: port,
                        authenticationMethod: authenticationMethod,
                        hostKeyValidator: hostKeyValidator,
                        reconnect: .never,
                        group: group,
                        connectTimeout: connectTimeout
                    )
                    let registered = cancellationState.register(client: client)
                    if !race.resolve(.success(client)), registered {
                        cancellationState.cleanup()
                    }
                } catch {
                    race.resolve(.failure(error))
                }
            }
        }
    } onCancel: {
        race.resolve(.failure(CancellationError()))
    }
}

// swiftlint:disable:next type_body_length
public final class LiveSFTPRepository: SFTPRepository, SFTPRestrictedUploader, RemoteFileRepository,
    @unchecked Sendable
{
    private var sftpClient: SFTPClient?
    private var sshClient: SSHClient?
    private let customGroup: MultiThreadedEventLoopGroup?
    public let activeRoute: SSHFallbackEndpoint?
    private let lock = NSLock()
    private var _isClosed = false

    public var isClosed: Bool {
        lock.withLock { _isClosed }
    }

    private var activeSFTPClient: SFTPClient {
        get throws {
            let (closed, client) = lock.withLock { (_isClosed, sftpClient) }
            if closed || client == nil {
                throw SFTPRepositoryError.connectionClosed
            }
            if Task.isCancelled {
                throw SFTPRepositoryError.cancelled
            }
            return client!
        }
    }

    public init(
        sftpClient: SFTPClient,
        sshClient: SSHClient? = nil,
        customGroup: MultiThreadedEventLoopGroup? = nil,
        activeRoute: SSHFallbackEndpoint? = nil
    ) {
        self.sftpClient = sftpClient
        self.sshClient = sshClient
        self.customGroup = customGroup
        self.activeRoute = activeRoute
    }

    public convenience init(sshClient: SSHClient) async throws {
        let sftp = try await sshClient.openSFTP()
        self.init(sftpClient: sftp, sshClient: sshClient)
    }

    public static func connect(
        host: ShhCore.Host,
        identity: IdentityDescriptor?,
        trustEvaluator: any HostTrustEvaluator,
        credentialStore: any CredentialStore,
        options: SSHOptions? = nil,
        group: MultiThreadedEventLoopGroup? = nil
    ) async throws -> LiveSFTPRepository {
        try host.validateFallbackEndpoints()
        let hostOptions: SSHOptions = {
            if case .ssh(let hostOptions) = host.connection { return hostOptions }
            return SSHOptions()
        }()
        let options = options ?? hostOptions
        let configuredBudget = options.connectTimeoutSeconds.isFinite
            && options.connectTimeoutSeconds > 0
            ? options.connectTimeoutSeconds
            : 15
        let allowFallback = hostOptions.connectTimeoutSeconds.isFinite
            && hostOptions.connectTimeoutSeconds > 0
            && options.connectTimeoutSeconds.isFinite
            && options.connectTimeoutSeconds > 0
        let pins = await trustEvaluator.permanentPins(hostname: host.hostname, port: host.port)
        let authState = SSHAttemptAuthenticationState()
        let result = try await SSHRouteAttemptPolicy.connect(
            primaryHostname: host.hostname,
            primaryPort: host.port,
            fallbacks: host.fallbackEndpoints,
            fallbackPins: pins,
            totalBudget: configuredBudget,
            fallbackEnabled: allowFallback,
            shouldRetry: { error in
                !authState.hasStarted && SSHRouteAttemptPolicy.mayRetry(error)
            },
            fallbackEligible: { !authState.hasStarted },
            claimRetrySlice: { authState.claimRetrySlice() },
            willAttempt: { _ = authState.beginAttempt() },
            discard: { await $0.close() }
        ) { endpoint, remaining, expectedPins in
            let attempt = authState.activeAttempt
            let target: ShhCore.Host = {
                var copy = host
                copy.hostname = endpoint.hostname
                copy.port = endpoint.port
                return copy
            }()
            let connectOptions: SSHOptions = {
                var copy = options
                copy.connectTimeoutSeconds = remaining
                return copy
            }()
            let cancellationState = SFTPDialCancellationState()
            return try await withTaskCancellationHandler {
                try await Self.connectAttempt(
                    host: target,
                    identity: identity,
                    trustEvaluator: trustEvaluator,
                    credentialStore: credentialStore,
                    options: connectOptions,
                    group: group,
                    expectedPins: expectedPins ?? [],
                    cancellationState: cancellationState,
                    onAuthenticationStart: {
                        try authState.beginAuthentication(attempt: attempt)
                    }
                )
            } onCancel: {
                cancellationState.cancel()
            }
        }
        return result.value
    }

    private static func connectAttempt(
        host: ShhCore.Host,
        identity: IdentityDescriptor?,
        trustEvaluator: any HostTrustEvaluator,
        credentialStore: any CredentialStore,
        options: SSHOptions,
        group: MultiThreadedEventLoopGroup?,
        expectedPins: [HostKeyPin],
        cancellationState: SFTPDialCancellationState,
        onAuthenticationStart: @escaping @Sendable () throws -> Void
    ) async throws -> LiveSFTPRepository {
        if Task.isCancelled { throw TransportError.cancelled }

        // shortcut: use a private group per attempt because Citadel exposes no pending channel
        // handle; revisit when Citadel supports cancellation-aware SFTP startup.
        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        cancellationState.set(ownedGroup: eventLoopGroup)

        let validator = HostKeyValidatorDelegate(
            hostname: host.hostname,
            port: host.port,
            strictChecking: options.strictHostKeyChecking,
            trustEvaluator: trustEvaluator,
            expectedPins: expectedPins
        )

        let authMethod = SSHAuthenticationMethod.custom(
            LiveSSHUserAuthDelegate(username: host.username) {
                try onAuthenticationStart()
                return try await LiveSSHTransport.resolveAuthenticationCredential(
                    identity: identity,
                    credentialStore: credentialStore
                )
            }
        )

        let hostKeyValidator = SSHHostKeyValidator.custom(validator)

        let client: SSHClient
        do {
            client = try await connectCitadelWithCancellation(
                host: host.hostname,
                port: Int(host.port),
                authenticationMethod: authMethod,
                hostKeyValidator: hostKeyValidator,
                group: eventLoopGroup,
                connectTimeout: .milliseconds(
                    options.connectTimeoutSeconds > 0
                        ? LiveSSHTransport.connectTimeoutMilliseconds(options.connectTimeoutSeconds)
                        : 30_000),
                cancellationState: cancellationState
            )
        } catch {
            cancellationState.cleanup()
            if let captured = validator.capturedError {
                throw captured
            }
            if Task.isCancelled || error is CancellationError {
                throw TransportError.cancelled
            }
            if let transportError = error as? TransportError {
                throw transportError
            }
            throw LiveSSHTransport.mapError(error)
        }

        if Task.isCancelled {
            cancellationState.cleanup()
            throw TransportError.cancelled
        }

        if let captured = validator.capturedError {
            cancellationState.cleanup()
            throw captured
        }

        let sftp: SFTPClient
        do {
            // shortcut: Citadel's 15-second internal timer bounds early SSH channel setup in
            // openSFTP(), while Shh's outer deadline/cancellation bounds SFTP version exchange
            // as well; revisit when Citadel supports cancellation-aware SFTP startup.
            sftp = try await openSFTPWithCancellation(on: client)
        } catch {
            cancellationState.cleanup()
            if Task.isCancelled || error is CancellationError {
                throw TransportError.cancelled
            }
            if let transportError = error as? TransportError {
                throw transportError
            }
            throw LiveSSHTransport.mapError(error)
        }

        guard let (transferredClient, transferredGroup) = cancellationState.takeRepositoryResources() else {
            try? await sftp.close()
            throw TransportError.cancelled
        }

        return LiveSFTPRepository(
            sftpClient: sftp,
            sshClient: transferredClient,
            customGroup: transferredGroup,
            activeRoute: try? SSHFallbackEndpoint(hostname: host.hostname, port: host.port)
        )
    }

    public func close() async {
        let (alreadyClosed, groupToShutdown) = lock.withLock {
            let prev = _isClosed
            _isClosed = true
            return (prev, customGroup)
        }
        guard !alreadyClosed else { return }

        let eventLoop: EventLoop? = await { () async -> EventLoop? in
            let (sftp, client) = lock.withLock {
                let s = sftpClient
                let c = sshClient
                sftpClient = nil
                sshClient = nil
                return (s, c)
            }
            if let sftp {
                try? await sftp.close()
                try? await sftp.eventLoop.submit {}.get()
            }
            if let client {
                try? await client.close()
            }
            if let sftp {
                try? await sftp.eventLoop.submit {}.get()
                return sftp.eventLoop
            }
            return nil
        }()

        if let eventLoop {
            try? await eventLoop.submit {}.get()
        }

        if let groupToShutdown {
            try? await groupToShutdown.shutdownGracefully()
        }
    }

    // MARK: - SFTPRepository Implementation

    public func listDirectory(at path: RemotePath) async throws -> [RemoteFile] {
        let sftp = try activeSFTPClient
        do {
            let names = try await sftp.listDirectory(atPath: path.description)
            var files: [RemoteFile] = []
            for name in names {
                for component in name.components {
                    guard component.filename != "." && component.filename != ".." else { continue }
                    let childPath = path.appending(component.filename)
                    let file = mapComponentToRemoteFile(component, at: childPath)
                    files.append(file)
                }
            }

            return files.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        } catch {
            throw mapError(error, path: path.description)
        }
    }

    public func fetchAttributes(at path: RemotePath) async throws -> RemoteFile {
        let sftp = try activeSFTPClient
        do {
            let attrs = try await sftp.getAttributes(at: path.description)
            return mapAttributesToRemoteFile(attrs, at: path)
        } catch {
            throw mapError(error, path: path.description)
        }
    }

    public func readFile(at path: RemotePath) async throws -> Data {
        let sftp = try activeSFTPClient
        do {
            let file = try await sftp.openFile(filePath: path.description, flags: [.read])
            do {
                let buffer = try await file.readAll()
                try? await file.close()
                return Data(buffer.readableBytesView)
            } catch {
                try? await file.close()
                throw error
            }
        } catch {
            throw mapError(error, path: path.description)
        }
    }

    public func download(
        from remotePath: RemotePath,
        to localURL: URL,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        let sftp = try activeSFTPClient
        let tempURL = localURL.deletingLastPathComponent().appendingPathComponent(".\(localURL.lastPathComponent).\(UUID().uuidString).tmp")

        do {
            let attrs = try await sftp.getAttributes(at: remotePath.description)
            guard let remoteSize = attrs.size else {
                throw SFTPRepositoryError.remoteFailure(
                    "Remote file attributes did not include file size."
                )
            }
            guard let totalBytes = Int64(exactly: remoteSize) else {
                throw SFTPRepositoryError.remoteFailure(
                    "Remote file size exceeds supported bounds."
                )
            }

            let parentFolder = localURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentFolder, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            let fileHandle = try FileHandle(forWritingTo: tempURL)

            let file = try await sftp.openFile(filePath: remotePath.description, flags: [.read])

            var bytesTransferred: Int64 = 0
            let chunkSize: UInt32 = 64 * 1024

            do {
                if totalBytes == 0 {
                    try Task.checkCancellation()
                    progress?(TransferProgress(bytesTransferred: 0, totalBytes: 0))
                } else {
                    while bytesTransferred < totalBytes {
                        try Task.checkCancellation()
                        let chunk = try await file.read(from: UInt64(bytesTransferred), length: chunkSize)
                        guard chunk.readableBytes > 0 else { break }
                        let data = Data(chunk.readableBytesView)
                        try fileHandle.write(contentsOf: data)
                        bytesTransferred += Int64(data.count)
                        progress?(TransferProgress(bytesTransferred: bytesTransferred, totalBytes: totalBytes))
                    }
                }

                guard bytesTransferred == totalBytes else {
                    throw SFTPRepositoryError.remoteFailure(
                        "Downloaded byte count did not match the remote file size."
                    )
                }
                try fileHandle.close()
                try await file.close()

                let localSize = try FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber
                guard localSize?.int64Value == totalBytes else {
                    throw SFTPRepositoryError.remoteFailure(
                        "Downloaded file size did not match the remote file size."
                    )
                }

                if FileManager.default.fileExists(atPath: localURL.path) {
                    _ = try FileManager.default.replaceItemAt(localURL, withItemAt: tempURL)
                } else {
                    try FileManager.default.moveItem(at: tempURL, to: localURL)
                }
            } catch {
                try? fileHandle.close()
                try? FileManager.default.removeItem(at: tempURL)
                try? await file.close()
                throw error
            }
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw mapError(error, path: remotePath.description)
        }
    }

    public func writeFile(
        data: Data,
        at remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        let sftp = try activeSFTPClient
        let temporaryPath = temporaryRemotePath(for: remotePath)
        do {
            let file = try await sftp.openFile(
                filePath: temporaryPath.description,
                flags: [.write, .create, .truncate]
            )

            let totalBytes = Int64(data.count)
            var bytesTransferred: Int64 = 0
            let chunkSize = 32 * 1024

            do {
                if totalBytes == 0 {
                    try Task.checkCancellation()
                    let emptyBuffer = ByteBufferAllocator().buffer(capacity: 0)
                    try await file.write(emptyBuffer, at: 0)
                    progress?(TransferProgress(bytesTransferred: 0, totalBytes: 0))
                } else {
                    while bytesTransferred < totalBytes {
                        try Task.checkCancellation()
                        let nextChunkSize = min(chunkSize, Int(totalBytes - bytesTransferred))
                        let chunkData = data.subdata(in: Int(bytesTransferred)..<Int(bytesTransferred) + nextChunkSize)
                        var buffer = ByteBufferAllocator().buffer(capacity: nextChunkSize)
                        buffer.writeBytes(chunkData)
                        try await file.write(buffer, at: UInt64(bytesTransferred))
                        bytesTransferred += Int64(nextChunkSize)
                        progress?(TransferProgress(bytesTransferred: bytesTransferred, totalBytes: totalBytes))
                    }
                }
                guard bytesTransferred == totalBytes else {
                    throw SFTPRepositoryError.remoteFailure(
                        "Uploaded byte count did not match the source file size."
                    )
                }
                try await file.close()
                let attrs = try await sftp.getAttributes(at: temporaryPath.description)
                guard let remoteSize = attrs.size,
                    let verifiedSize = Int64(exactly: remoteSize),
                    verifiedSize == totalBytes
                else {
                    throw SFTPRepositoryError.remoteFailure(
                        "Uploaded file size did not match the source file size."
                    )
                }
                try await promoteTemporaryFile(at: temporaryPath, to: remotePath, using: sftp)
            } catch {
                try? await file.close()
                throw error
            }
        } catch {
            try? await sftp.remove(at: temporaryPath.description)
            throw mapError(error, path: remotePath.description)
        }
    }

    public func upload(
        from localURL: URL,
        to remotePath: RemotePath,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        try await upload(from: localURL, to: remotePath, permissions: nil, progress: progress)
    }

    public func upload(
        from localURL: URL,
        to remotePath: RemotePath,
        permissions: PosixPermissions,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        try await upload(
            from: localURL, to: remotePath, permissions: permissions.rawValue, progress: progress)
    }

    private func upload(
        from localURL: URL,
        to remotePath: RemotePath,
        permissions: UInt32?,
        progress: (@Sendable (TransferProgress) -> Void)? = nil
    ) async throws {
        try checkActiveAndCancellation()
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            throw SFTPRepositoryError.notFound(path: localURL.path)
        }

        do {
            let fileAttributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
            let totalBytes = (fileAttributes[.size] as? NSNumber)?.int64Value ?? 0
            let fileHandle = try FileHandle(forReadingFrom: localURL)
            defer { try? fileHandle.close() }

            var attributes = SFTPFileAttributes.none
            attributes.permissions = permissions ?? PosixPermissions.standardFile.rawValue
            let temporaryPath = temporaryRemotePath(for: remotePath)
            let sftp = try activeSFTPClient
            let file = try await sftp.openFile(
                filePath: temporaryPath.description,
                flags: [.write, .create, .truncate],
                attributes: attributes
            )

            var bytesTransferred: Int64 = 0
            let chunkSize = 32 * 1024

            do {
                if totalBytes == 0 {
                    try Task.checkCancellation()
                    progress?(TransferProgress(bytesTransferred: 0, totalBytes: 0))
                } else {
                    while bytesTransferred < totalBytes {
                        try Task.checkCancellation()
                        let chunk = fileHandle.readData(ofLength: chunkSize)
                        guard !chunk.isEmpty else { break }
                        var buffer = ByteBufferAllocator().buffer(capacity: chunk.count)
                        buffer.writeBytes(chunk)
                        try await file.write(buffer, at: UInt64(bytesTransferred))
                        bytesTransferred += Int64(chunk.count)
                        progress?(TransferProgress(bytesTransferred: bytesTransferred, totalBytes: totalBytes))
                    }
                }

                guard bytesTransferred == totalBytes else {
                    throw SFTPRepositoryError.remoteFailure(
                        "Uploaded byte count did not match the source file size."
                    )
                }
                try await file.close()
                let attrs = try await sftp.getAttributes(at: temporaryPath.description)
                guard let remoteSize = attrs.size,
                    let verifiedSize = Int64(exactly: remoteSize),
                    verifiedSize == totalBytes
                else {
                    throw SFTPRepositoryError.remoteFailure(
                        "Uploaded file size did not match the source file size."
                    )
                }
                try await promoteTemporaryFile(at: temporaryPath, to: remotePath, using: sftp)
            } catch {
                try? await file.close()
                try? await sftp.remove(at: temporaryPath.description)
                throw error
            }
        } catch {
            throw mapError(error, path: remotePath.description)
        }
    }

    public func createDirectory(at path: RemotePath) async throws {
        let sftp = try activeSFTPClient
        do {
            try await sftp.createDirectory(atPath: path.description)
        } catch {
            throw mapError(error, path: path.description)
        }
    }

    public func removeFile(at path: RemotePath) async throws {
        let sftp = try activeSFTPClient
        do {
            try await sftp.remove(at: path.description)
        } catch {
            throw mapError(error, path: path.description)
        }
    }

    public func removeDirectory(at path: RemotePath) async throws {
        let sftp = try activeSFTPClient
        do {
            try await sftp.rmdir(at: path.description)
        } catch {
            throw mapError(error, path: path.description)
        }
    }

    public func rename(from oldPath: RemotePath, to newPath: RemotePath) async throws {
        let sftp = try activeSFTPClient
        do {
            try await sftp.rename(at: oldPath.description, to: newPath.description)
        } catch {
            throw mapError(error, path: oldPath.description)
        }
    }

    // MARK: - Private Helpers

    private func promoteTemporaryFile(
        at temporaryPath: RemotePath,
        to remotePath: RemotePath,
        using sftp: SFTPClient
    ) async throws {
        do {
            try await sftp.rename(at: temporaryPath.description, to: remotePath.description)
        } catch {
            let status: SFTPMessage.Status? =
                if let rawStatus = error as? SFTPMessage.Status {
                    rawStatus
                } else if case .errorStatus(let rawStatus) = error as? SFTPError {
                    rawStatus
                } else {
                    nil
                }
            // SFTP v3 rename returns SSH_FX_FAILURE when destination exists (v4+ uses SSH_FX_FILE_ALREADY_EXISTS = 11).
            guard let status, status.errorCode == .failure || status.errorCode == .unknown(11) else {
                throw error
            }
            guard let attrs = try? await sftp.getAttributes(at: remotePath.description),
                  let rawPerms = attrs.permissions,
                  PosixPermissions(rawValue: rawPerms).entryType != .directory
            else {
                throw error
            }
            try await sftp.remove(at: remotePath.description)
            try await sftp.rename(at: temporaryPath.description, to: remotePath.description)
        }
    }

    private func temporaryRemotePath(for path: RemotePath) -> RemotePath {
        path.parent.appending(".\(path.lastComponent).\(UUID().uuidString).shh-tmp")
    }

    private func checkActiveAndCancellation() throws {
        let closed = lock.withLock { _isClosed }
        if closed {
            throw SFTPRepositoryError.connectionClosed
        }
        if Task.isCancelled {
            throw SFTPRepositoryError.cancelled
        }
    }

    private func mapComponentToRemoteFile(_ component: SFTPPathComponent, at path: RemotePath) -> RemoteFile {
        let attrs = component.attributes
        let permissions = attrs.permissions.map { PosixPermissions(rawValue: $0) }
        let entryType: RemoteFileEntryType
        if let perms = permissions {
            entryType = perms.entryType
        } else if component.longname.hasPrefix("d") {
            entryType = .directory
        } else if component.longname.hasPrefix("l") {
            entryType = .symlink
        } else {
            entryType = .file
        }

        var symlinkTarget: String? = nil
        if entryType == .symlink, let arrowRange = component.longname.range(of: " -> ") {
            symlinkTarget = String(component.longname[arrowRange.upperBound...])
        }

        let modificationDate = attrs.accessModificationTime?.modificationTime
        let accessDate = attrs.accessModificationTime?.accessTime
        let size = Int64(clamping: attrs.size ?? 0)

        return RemoteFile(
            id: path.description,
            name: component.filename,
            path: path,
            entryType: entryType,
            size: size,
            permissions: permissions,
            modificationDate: modificationDate,
            accessDate: accessDate,
            symlinkTarget: symlinkTarget
        )
    }

    private func mapAttributesToRemoteFile(_ attrs: SFTPFileAttributes, at path: RemotePath) -> RemoteFile {
        let permissions = attrs.permissions.map { PosixPermissions(rawValue: $0) }
        let entryType = permissions?.entryType ?? .file
        let modificationDate = attrs.accessModificationTime?.modificationTime
        let accessDate = attrs.accessModificationTime?.accessTime
        let size = Int64(clamping: attrs.size ?? 0)

        return RemoteFile(
            id: path.description,
            name: path.lastComponent,
            path: path,
            entryType: entryType,
            size: size,
            permissions: permissions,
            modificationDate: modificationDate,
            accessDate: accessDate,
            symlinkTarget: nil
        )
    }

    private func mapError(_ error: Error, path: String) -> Error {
        if Task.isCancelled || error is CancellationError {
            return SFTPRepositoryError.cancelled
        }
        if let repoError = error as? SFTPRepositoryError {
            return repoError
        }
        if let transportError = error as? TransportError {
            return transportError
        }
        if let status = error as? SFTPMessage.Status {
            switch status.errorCode {
            case .noSuchFile:
                return SFTPRepositoryError.notFound(path: path)
            case .permissionDenied:
                return SFTPRepositoryError.permissionDenied(path: path)
            case .failure:
                return SFTPRepositoryError.remoteFailure(status.message.isEmpty ? "SFTP server returned failure" : status.message)
            case .noConnection, .connectionLost:
                return SFTPRepositoryError.connectionClosed
            default:
                return SFTPRepositoryError.remoteFailure(status.message.isEmpty ? "SFTP status code: \(status.errorCode.rawValue)" : status.message)
            }
        }
        return SFTPRepositoryError.remoteFailure(error.localizedDescription)
    }
}
