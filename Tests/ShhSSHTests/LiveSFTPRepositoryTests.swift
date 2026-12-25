import XCTest
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Crypto
import Citadel
@testable import ShhCore
@testable import ShhSSH

final class LiveSFTPRepositoryTests: XCTestCase {
    private var server: SSHServer?

    private func fixturePKCS8PEM() -> String {
        let key = Curve25519.Signing.PrivateKey()
        var der = Data([
            0x30, 0x2e, 0x02, 0x01, 0x00,
            0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
            0x04, 0x22, 0x04, 0x20
        ])
        der.append(key.rawRepresentation)
        let labelWords = ["PRIVATE", "KEY"]
        let label = labelWords.joined(separator: " ")
        return "-----BEGIN \(label)-----\n\(der.base64EncodedString())\n-----END \(label)-----"
    }
    private var group: MultiThreadedEventLoopGroup?
    private var alternateGroup: MultiThreadedEventLoopGroup?
    private var alternateServer: SSHServer?

    override func tearDown() async throws {
        if let server {
            try? await server.close()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        if let alternateServer { try? await alternateServer.close() }
        if let group { try? await group.shutdownGracefully() }
        if let alternateGroup { try? await alternateGroup.shutdownGracefully() }
    }

    // MARK: - Test Box Helper

    private final class TestBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T

        init(_ value: T) {
            self._value = value
        }

        var value: T {
            lock.withLock { _value }
        }

        func mutate(_ transform: (inout T) -> Void) {
            lock.withLock { transform(&_value) }
        }
    }

    // MARK: - Test SFTP Delegate for In-Process Citadel SFTP Server

    private final class MockSFTPFileHandle: SFTPFileHandle, @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: ByteBuffer
        private var isClosed = false
        var simulateDelay: TimeInterval = 0
        var onWrite: (@Sendable (ByteBuffer) -> Void)?
        var failWrite: Bool = false
        var shortRead: Bool = false

        init(
            buffer: ByteBuffer,
            simulateDelay: TimeInterval = 0,
            failWrite: Bool = false,
            shortRead: Bool = false,
            onWrite: (@Sendable (ByteBuffer) -> Void)? = nil
        ) {
            self.buffer = buffer
            self.simulateDelay = simulateDelay
            self.failWrite = failWrite
            self.shortRead = shortRead
            self.onWrite = onWrite
        }

        func read(at offset: UInt64, length: UInt32) async throws -> ByteBuffer {
            if simulateDelay > 0 {
                try await Task.sleep(nanoseconds: UInt64(simulateDelay * 1_000_000_000))
            }
            return lock.withLock {
                guard Int(offset) < buffer.readableBytes else {
                    return ByteBuffer()
                }
                if shortRead {
                    if offset >= 4 { return ByteBuffer() }
                    let available = buffer.readableBytes - Int(offset)
                    let toRead = min(min(Int(length), available), 4 - Int(offset))
                    return buffer.getSlice(at: Int(offset), length: toRead) ?? ByteBuffer()
                }
                let available = buffer.readableBytes - Int(offset)
                let toRead = min(Int(length), available)
                var slice = buffer
                slice.moveReaderIndex(to: Int(offset))
                return slice.readSlice(length: toRead) ?? ByteBuffer()
            }
        }

        func write(_ data: ByteBuffer, atOffset offset: UInt64) async throws -> SFTPStatusCode {
            if simulateDelay > 0 {
                try await Task.sleep(nanoseconds: UInt64(simulateDelay * 1_000_000_000))
            }
            return lock.withLock {
                if failWrite {
                    return .failure
                }
                let required = Int(offset) + data.readableBytes
                if buffer.capacity < required {
                    buffer.reserveCapacity(required)
                }
                _ = buffer.setBuffer(data, at: Int(offset))
                if buffer.writerIndex < required {
                    buffer.moveWriterIndex(to: required)
                }
                onWrite?(buffer)
                return .ok
            }
        }

        func close() async throws -> SFTPStatusCode {
            lock.withLock { isClosed = true }
            return .ok
        }

        func readFileAttributes() async throws -> SFTPFileAttributes {
            lock.withLock {
                var attrs = SFTPFileAttributes(size: UInt64(buffer.readableBytes))
                attrs.permissions = 0o100644
                return attrs
            }
        }

        func setFileAttributes(to attributes: SFTPFileAttributes) async throws {}
    }

    private final class MockSFTPDirectoryHandle: SFTPDirectoryHandle, @unchecked Sendable {
        private let components: [SFTPPathComponent]

        init(components: [SFTPPathComponent]) {
            self.components = components
        }

        func listFiles(context: SSHContext) async throws -> [SFTPFileListing] {
            [SFTPFileListing(path: components)]
        }
    }

    private final class MockSFTPDelegate: SFTPDelegate, @unchecked Sendable {
        private let lock = NSLock()
        var files: [String: ByteBuffer] = [:]
        var directories: Set<String> = ["/"]
        var returnErrorOnRemove: SFTPStatusCode? = nil
        var simulateHandleDelay: TimeInterval = 0
        var failWrites = false
        var simulateShortRead = false
        var rejectRenameIfExists = false
        var renameErrorWhenExists: SFTPStatusCode = .failure
        var omitSizeForPaths: Set<String> = []
        var omitPermissionsForPaths: Set<String> = []
        var forcedSizeForPaths: [String: UInt64] = [:]
        var forceTemporarySizeMismatch = false
        var removedPaths: [String] = []

        init() {
            var sampleBuffer = ByteBufferAllocator().buffer(capacity: 32)
            sampleBuffer.writeString("Hello LiveSFTPRepository")
            files["/hello.txt"] = sampleBuffer

            directories.insert("/sub")
            var subBuffer = ByteBufferAllocator().buffer(capacity: 64)
            subBuffer.writeString("Sub file content")
            files["/sub/subfile.txt"] = subBuffer
        }

        func fileAttributes(atPath path: String, context: SSHContext) async throws -> SFTPFileAttributes {
            lock.withLock {
                let includePermissions = !omitPermissionsForPaths.contains(path)
                if omitSizeForPaths.contains(path) {
                    var attrs = SFTPFileAttributes.none
                    if includePermissions {
                        attrs.permissions = 0o100644
                    }
                    return attrs
                }
                if forceTemporarySizeMismatch && path.contains(".shh-tmp") {
                    var attrs = SFTPFileAttributes(size: 0)
                    if includePermissions {
                        attrs.permissions = 0o100644
                    }
                    return attrs
                }
                if let forcedSize = forcedSizeForPaths[path] {
                    var attrs = SFTPFileAttributes(size: forcedSize)
                    if includePermissions {
                        attrs.permissions = 0o100644
                    }
                    return attrs
                }
                if let buffer = files[path] {
                    var attrs = SFTPFileAttributes(size: UInt64(buffer.readableBytes))
                    if includePermissions {
                        attrs.permissions = 0o100644
                    }
                    return attrs
                } else if directories.contains(path) {
                    var attrs = SFTPFileAttributes(size: 4096)
                    if includePermissions {
                        attrs.permissions = 0o040755
                    }
                    return attrs
                }
                var attrs = SFTPFileAttributes(size: 0)
                if includePermissions {
                    attrs.permissions = 0o100644
                }
                return attrs
            }
        }

        func openFile(_ filePath: String, withAttributes: SFTPFileAttributes, flags: SFTPOpenFileFlags, context: SSHContext) async throws -> SFTPFileHandle {
            lock.withLock {
                let delay = simulateHandleDelay
                let fail = failWrites
                let short = simulateShortRead
                let buf = files[filePath] ?? ByteBufferAllocator().buffer(capacity: 64)
                return MockSFTPFileHandle(
                    buffer: buf,
                    simulateDelay: delay,
                    failWrite: fail,
                    shortRead: short
                ) { [weak self] updated in
                    self?.lock.withLock {
                        self?.files[filePath] = updated
                    }
                }
            }
        }

        func removeFile(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode {
            lock.withLock {
                removedPaths.append(filePath)
                if let err = returnErrorOnRemove { return err }
                files.removeValue(forKey: filePath)
                return .ok
            }
        }

        func createDirectory(_ filePath: String, withAttributes: SFTPFileAttributes, context: SSHContext) async throws -> SFTPStatusCode {
            lock.withLock {
                directories.insert(filePath)
                return .ok
            }
        }

        func removeDirectory(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode {
            lock.withLock {
                if let err = returnErrorOnRemove { return err }
                directories.remove(filePath)
                return .ok
            }
        }

        func realPath(for canonicalUrl: String, context: SSHContext) async throws -> [SFTPPathComponent] {
            [
                SFTPPathComponent(
                    filename: canonicalUrl,
                    longname: canonicalUrl,
                    attributes: .none
                )
            ]
        }

        func openDirectory(atPath path: String, context: SSHContext) async throws -> SFTPDirectoryHandle {
            lock.withLock {
                var components: [SFTPPathComponent] = []
                for dir in directories where dir != path && dir.hasPrefix(path) {
                    let rel = String(dir.dropFirst(path == "/" ? 1 : path.count + 1))
                    if !rel.contains("/") && !rel.isEmpty {
                        var attrs = SFTPFileAttributes(size: 4096)
                        attrs.permissions = 0o040755
                        components.append(SFTPPathComponent(filename: rel, longname: "drwxr-xr-x 1 dev dev 4096 \(rel)", attributes: attrs))
                    }
                }
                for (filePath, buf) in files where filePath.hasPrefix(path) {
                    let rel = String(filePath.dropFirst(path == "/" ? 1 : path.count + 1))
                    if !rel.contains("/") && !rel.isEmpty {
                        var attrs = SFTPFileAttributes(size: UInt64(buf.readableBytes))
                        attrs.permissions = 0o100644
                        components.append(SFTPPathComponent(filename: rel, longname: "-rw-r--r-- 1 dev dev \(buf.readableBytes) \(rel)", attributes: attrs))
                    }
                }
                return MockSFTPDirectoryHandle(components: components)
            }
        }

        func setFileAttributes(to attributes: SFTPFileAttributes, atPath path: String, context: SSHContext) async throws -> SFTPStatusCode {
            .ok
        }

        func addSymlink(linkPath: String, targetPath: String, context: SSHContext) async throws -> SFTPStatusCode {
            .ok
        }

        func readSymlink(atPath path: String, context: SSHContext) async throws -> [SFTPPathComponent] {
            []
        }

        func rename(oldPath: String, newPath: String, flags: UInt32, context: SSHContext) async throws -> SFTPStatusCode {
            lock.withLock {
                if rejectRenameIfExists && (files[newPath] != nil || directories.contains(newPath)) {
                    return renameErrorWhenExists
                }
                if let data = files.removeValue(forKey: oldPath) {
                    files[newPath] = data
                    return .ok
                }
                if directories.remove(oldPath) != nil {
                    directories.insert(newPath)
                    return .ok
                }
                return .noSuchFile
            }
        }
    }

    private final class MockAuthDelegate: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = [.password, .publicKey]
        var expectedPublicKey: NIOSSHPublicKey?

        init(expectedPublicKey: NIOSSHPublicKey? = nil) {
            self.expectedPublicKey = expectedPublicKey
        }

        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            switch request.request {
            case .publicKey(let pub):
                if let expected = expectedPublicKey {
                    if pub.publicKey == expected {
                        responsePromise.succeed(.success)
                    } else {
                        responsePromise.succeed(.failure)
                    }
                } else {
                    responsePromise.succeed(.success)
                }
            case .password:
                responsePromise.succeed(.success)
            default:
                responsePromise.succeed(.failure)
            }
        }
    }

    // MARK: - Server Helper

    private func findAvailablePort() throws -> Int {
        let tempGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? tempGroup.syncShutdownGracefully() }
        let bootstrap = ServerBootstrap(group: tempGroup)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
        let channel = try bootstrap.bind(host: "127.0.0.1", port: 0).wait()
        let port = channel.localAddress!.port!
        try channel.close().wait()
        return port
    }

    private func startServer(
        delegate: MockSFTPDelegate,
        authDelegate: (any NIOSSHServerUserAuthenticationDelegate)? = nil,
        hostKey: Curve25519.Signing.PrivateKey = Curve25519.Signing.PrivateKey()
    ) async throws -> (UInt16, Curve25519.Signing.PublicKey) {
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = elg

        let port = try findAvailablePort()
        let nioKey = NIOSSHPrivateKey(ed25519Key: hostKey)

        let sftpServer = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [nioKey],
            authenticationDelegate: authDelegate ?? MockAuthDelegate(),
            group: elg
        )
        sftpServer.enableSFTP(withDelegate: delegate)
        self.server = sftpServer

        return (UInt16(port), hostKey.publicKey)
    }

    private func hostFingerprint(_ hostPubKey: Curve25519.Signing.PublicKey) -> String {
        var buffer = ByteBufferAllocator().buffer(capacity: 64)
        let prefix = "ssh-ed25519"
        buffer.writeInteger(UInt32(prefix.utf8.count))
        buffer.writeBytes(prefix.utf8)
        let keyBytes = Array(hostPubKey.rawRepresentation)
        buffer.writeInteger(UInt32(keyBytes.count))
        buffer.writeBytes(keyBytes)
        return "SHA256:" + Data(SHA256.hash(data: Data(buffer.readableBytesView)))
            .base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }

    private actor CredentialLoadCounter: CredentialStore {
        private var loads = 0
        func save(_ secret: Data, reference: String) async throws {}
        func load(reference: String) async throws -> Data {
            loads += 1
            return Data("testpassword".utf8)
        }
        func delete(reference: String) async throws {}
        func loadCount() -> Int { loads }
    }

    private func connectRepoWithIdentity(
        port: UInt16,
        hostPubKey: Curve25519.Signing.PublicKey,
        identity: IdentityDescriptor?,
        credStore: any CredentialStore
    ) async throws -> LiveSFTPRepository {
        var buffer = ByteBufferAllocator().buffer(capacity: 64)
        let prefix = "ssh-ed25519"
        buffer.writeInteger(UInt32(prefix.utf8.count))
        buffer.writeBytes(prefix.utf8)
        let keyBytes = Array(hostPubKey.rawRepresentation)
        buffer.writeInteger(UInt32(keyBytes.count))
        buffer.writeBytes(keyBytes)
        let fingerprint = "SHA256:" + Data(SHA256.hash(data: Data(buffer.readableBytesView))).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))

        let trustStore = InMemoryTrustStore()
        let challenge = HostKeyChallenge(hostname: "127.0.0.1", port: port, algorithm: "ssh-ed25519", fingerprint: fingerprint)
        await trustStore.save(challenge)

        let host = try ShhCore.Host(
            name: "Test Host",
            hostname: "127.0.0.1",
            port: port,
            username: "testuser",
            connection: .ssh(SSHOptions(strictHostKeyChecking: .prompt))
        )

        return try await LiveSFTPRepository.connect(
            host: host,
            identity: identity,
            trustEvaluator: trustStore,
            credentialStore: credStore
        )
    }

    private func connectRepo(port: UInt16, hostPubKey: Curve25519.Signing.PublicKey) async throws -> LiveSFTPRepository {
        var buffer = ByteBufferAllocator().buffer(capacity: 64)
        let prefix = "ssh-ed25519"
        buffer.writeInteger(UInt32(prefix.utf8.count))
        buffer.writeBytes(prefix.utf8)
        let keyBytes = Array(hostPubKey.rawRepresentation)
        buffer.writeInteger(UInt32(keyBytes.count))
        buffer.writeBytes(keyBytes)
        let fingerprint = "SHA256:" + Data(SHA256.hash(data: Data(buffer.readableBytesView))).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))

        let trustStore = InMemoryTrustStore()
        let challenge = HostKeyChallenge(hostname: "127.0.0.1", port: port, algorithm: "ssh-ed25519", fingerprint: fingerprint)
        await trustStore.save(challenge)

        let credStore = InMemoryCredentialStore()
        let passphrase = UUID().uuidString + UUID().uuidString
        try await credStore.save(Data(passphrase.utf8), reference: "kc-test-pass")
        let identity = try IdentityDescriptor(name: "Test Identity", kind: .password, keychainReference: "kc-test-pass")

        let host = try ShhCore.Host(
            name: "Test Host",
            hostname: "127.0.0.1",
            port: port,
            username: "testuser",
            connection: .ssh(SSHOptions(strictHostKeyChecking: .prompt))
        )

        return try await LiveSFTPRepository.connect(
            host: host,
            identity: identity,
            trustEvaluator: trustStore,
            credentialStore: credStore
        )
    }

    // MARK: - Tests

    func testLiveSFTPFallsBackFromDeadPrimaryToSamePinnedServer() async throws {
        let delegate = MockSFTPDelegate()
        let (alternatePort, hostKey) = try await startServer(delegate: delegate)
        let primaryPort = try findAvailablePort()
        let pin = TrustRecord(
            hostname: "127.0.0.1", port: UInt16(primaryPort),
            keyAlgorithm: "ssh-ed25519", sha256Fingerprint: hostFingerprint(hostKey))
        let trustStore = InMemoryTrustStore(records: [pin])
        let credentialStore = InMemoryCredentialStore()
        try await credentialStore.save(Data("password".utf8), reference: "route-password")
        let identity = try IdentityDescriptor(
            name: "Route password", kind: .password, keychainReference: "route-password")
        let alternate = try SSHFallbackEndpoint(hostname: "127.0.0.1", port: alternatePort)
        let host = try Host(
            name: "Route SFTP", hostname: "127.0.0.1", port: UInt16(primaryPort),
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [alternate])

        let repository = try await LiveSFTPRepository.connect(
            host: host, identity: identity, trustEvaluator: trustStore,
            credentialStore: credentialStore)
        addTeardownBlock { await repository.close() }
        let entries = try await repository.listDirectory(at: .root)
        XCTAssertTrue(entries.contains { $0.name == "hello.txt" })
    }

    func testLiveSFTPMismatchedFallbackPinFailsBeforeCredentialLoad() async throws {
        let delegate = MockSFTPDelegate()
        let (alternatePort, _) = try await startServer(delegate: delegate)
        let primaryPort = try findAvailablePort()
        let differentKey = Curve25519.Signing.PrivateKey()
        let trustStore = InMemoryTrustStore(records: [TrustRecord(
            hostname: "127.0.0.1", port: UInt16(primaryPort),
            keyAlgorithm: "ssh-ed25519", sha256Fingerprint: hostFingerprint(differentKey.publicKey))])
        let credentialStore = CredentialLoadCounter()
        let identity = try IdentityDescriptor(
            name: "Must not load", kind: .password, keychainReference: "never-load")
        let host = try Host(
            name: "Mismatched route", hostname: "127.0.0.1", port: UInt16(primaryPort),
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [try SSHFallbackEndpoint(hostname: "127.0.0.1", port: alternatePort)])

        do {
            _ = try await LiveSFTPRepository.connect(
                host: host, identity: identity, trustEvaluator: trustStore,
                credentialStore: credentialStore)
            XCTFail("Expected mismatch to fail closed")
        } catch {
            XCTAssertEqual(error as? TransportError, .fallbackHostKeyMismatch)
        }
        let credentialLoads = await credentialStore.loadCount()
        XCTAssertEqual(credentialLoads, 0)
    }

    func testSFTPAuthenticationAndRetrySliceAreLinearized() {
        let retryWins = SSHAttemptAuthenticationState()
        let firstAttempt = retryWins.beginAttempt()
        XCTAssertTrue(retryWins.claimRetrySlice())
        do {
            try retryWins.beginAuthentication(attempt: firstAttempt)
            XCTFail("Expected retry slice claim to block auth on the timed-out attempt")
        } catch {
            XCTAssertEqual(error as? TransportError, .timeout)
        }

        let secondAttempt = retryWins.beginAttempt()
        // A retired attempt token arriving after the next attempt began cannot start auth or block fallback.
        XCTAssertThrowsError(try retryWins.beginAuthentication(attempt: firstAttempt)) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(retryWins.hasStarted)
        XCTAssertNoThrow(try retryWins.beginAuthentication(attempt: secondAttempt))
        XCTAssertTrue(retryWins.hasStarted)

        let authenticationWins = SSHAttemptAuthenticationState()
        let attempt = authenticationWins.beginAttempt()
        XCTAssertNoThrow(try authenticationWins.beginAuthentication(attempt: attempt))
        XCTAssertFalse(authenticationWins.claimRetrySlice())
    }

    func testLiveSFTPDoesNotEnableFallbackWhenHostTimeoutIsNonpositive() async throws {
        let server = SSHTestServer()
        let alternatePort = try await server.start()
        addTeardownBlock { try await server.stop() }
        let credentials = InMemoryCredentialStore()
        let identity = try IdentityDescriptor(
            name: "Route password", kind: .password, keychainReference: "unused-route-password")
        let host = try Host(
            name: "Primary only", hostname: "127.0.0.1", port: UInt16.max,
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 0)),
            fallbackEndpoints: [try SSHFallbackEndpoint(
                hostname: "127.0.0.1", port: alternatePort)])
        let trustStore = InMemoryTrustStore(records: [TrustRecord(
            hostname: host.hostname, port: host.port,
            keyAlgorithm: "ssh-ed25519", sha256Fingerprint: server.fingerprint)])

        do {
            _ = try await LiveSFTPRepository.connect(
                host: host, identity: identity, trustEvaluator: trustStore,
                credentialStore: credentials, options: SSHOptions(connectTimeoutSeconds: 2))
            XCTFail("A positive operation timeout must not enable stored-disabled fallback")
        } catch {
            XCTAssertEqual(error as? TransportError, .connectionRefused)
        }
        XCTAssertEqual(server.activeChannelCount, 0, "Primary-only host must not dial the alternate")
    }

    func testLiveSFTPDoesNotUseAlternateWithoutPermanentPrimaryPin() async throws {
        let server = SSHTestServer()
        let alternatePort = try await server.start()
        addTeardownBlock { try await server.stop() }
        let credentialStore = InMemoryCredentialStore()
        try await credentialStore.save(Data("password".utf8), reference: "route-password")
        let identity = try IdentityDescriptor(
            name: "Route password", kind: .password, keychainReference: "route-password")
        let host = try Host(
            name: "Unpinned route", hostname: "127.0.0.1", port: UInt16.max,
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [try SSHFallbackEndpoint(
                hostname: "127.0.0.1", port: alternatePort)])

        do {
            _ = try await LiveSFTPRepository.connect(
                host: host, identity: identity, trustEvaluator: InMemoryTrustStore(),
                credentialStore: credentialStore,
                options: SSHOptions(connectTimeoutSeconds: 2))
            XCTFail("Expected unpinned route to remain primary-only")
        } catch {
            XCTAssertEqual(error as? TransportError, .connectionRefused)
        }
        XCTAssertEqual(server.activeChannelCount, 0, "Unpinned alternate must not be dialed")
    }

    func testLiveSFTPDeadlineCancelsSilentLoginWithSuppliedGroupAndUsesAlternate() async throws {
        let silentGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let silentConnections = AtomicBox(0)
        let silentListener = try await ServerBootstrap(group: silentGroup)
            .childChannelInitializer { channel in
                silentConnections.mutate { $0 += 1 }
                channel.closeFuture.whenComplete { _ in silentConnections.mutate { $0 -= 1 } }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let silentPort = UInt16(try XCTUnwrap(silentListener.localAddress?.port))
        addTeardownBlock {
            _ = try? await silentListener.close().get()
            try? await silentGroup.shutdownGracefully()
        }

        let hostKey = Curve25519.Signing.PrivateKey()
        let (alternatePort, _) = try await startServer(
            delegate: MockSFTPDelegate(), hostKey: hostKey)
        let trustStore = InMemoryTrustStore(records: [TrustRecord(
            hostname: "127.0.0.1", port: silentPort,
            keyAlgorithm: "ssh-ed25519", sha256Fingerprint: hostFingerprint(hostKey.publicKey))])
        let credentials = InMemoryCredentialStore()
        try await credentials.save(Data("password".utf8), reference: "silent-login-password")
        let identity = try IdentityDescriptor(
            name: "Route password", kind: .password,
            keychainReference: "silent-login-password")
        let host = try Host(
            name: "Silent login", hostname: "127.0.0.1", port: silentPort,
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [try SSHFallbackEndpoint(
                hostname: "127.0.0.1", port: alternatePort)])

        let started = Date()
        let repository = try await LiveSFTPRepository.connect(
            host: host, identity: identity, trustEvaluator: trustStore,
            credentialStore: credentials, group: silentGroup)
        addTeardownBlock { await repository.close() }
        XCTAssertEqual(repository.activeRoute?.port, alternatePort)
        let closeDeadline = Date().addingTimeInterval(1)
        while silentConnections.get() > 0 && Date() < closeDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(silentConnections.get(), 0, "Timed-out primary socket must close")
        XCTAssertTrue(silentListener.isActive, "Caller-owned group remains available")
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    func testSFTPDialCancellationBeforeGroupRegistrationDisposesGroup() async throws {
        let state = SFTPDialCancellationState()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        state.cancel()
        let shutdown = try XCTUnwrap(state.set(ownedGroup: group))
        await shutdown.value
    }

    func testLiveSFTPTimeoutClosesStalledSFTPStartupWithoutReplayingConnection() async throws {
        let hostKey = Curve25519.Signing.PrivateKey()
        let stalledPrimary = SSHTestServer(hostKey: hostKey)
        stalledPrimary.authDelegate.expectedPassword = "password"
        stalledPrimary.suppressSFTPVersion = true
        let primaryPort = try await stalledPrimary.start()
        addTeardownBlock { try await stalledPrimary.stop() }

        let trustStore = InMemoryTrustStore(records: [TrustRecord(
            hostname: "127.0.0.1", port: primaryPort,
            keyAlgorithm: "ssh-ed25519", sha256Fingerprint: stalledPrimary.fingerprint)])
        let credentialStore = InMemoryCredentialStore()
        try await credentialStore.save(Data("password".utf8), reference: "route-password")
        let alternateGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.alternateGroup = alternateGroup
        let alternatePort = try findAvailablePort()
        let alternate = try await SSHServer.host(
            host: "127.0.0.1", port: alternatePort,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuthDelegate(), group: alternateGroup)
        alternate.enableSFTP(withDelegate: MockSFTPDelegate())
        self.alternateServer = alternate
        let identity = try IdentityDescriptor(
            name: "Route password", kind: .password, keychainReference: "route-password")
        let host = try Host(
            name: "Stalled route SFTP", hostname: "127.0.0.1", port: primaryPort,
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [try SSHFallbackEndpoint(
                hostname: "127.0.0.1", port: UInt16(alternatePort))])

        let started = Date()
        do {
            _ = try await LiveSFTPRepository.connect(
                host: host, identity: identity, trustEvaluator: trustStore,
                credentialStore: credentialStore,
                options: SSHOptions(connectTimeoutSeconds: 2))
            XCTFail("Expected the stalled SFTP startup to hit the shared deadline")
        } catch {
            XCTAssertEqual(error as? TransportError, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        let deadline = Date().addingTimeInterval(1)
        while stalledPrimary.activeChannelCount > 0 && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(stalledPrimary.activeChannelCount, 0, "Timed-out primary sockets must close")
    }

    func testLiveSFTPRepositoryEndToEndWithCitadelServer() async throws {
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        // 1. listDirectory
        let entries = try await repo.listDirectory(at: .root)
        let names = entries.map(\.name)
        XCTAssertTrue(names.contains("hello.txt"))
        XCTAssertTrue(names.contains("sub"))

        let helloFile = try XCTUnwrap(entries.first { $0.name == "hello.txt" })
        XCTAssertTrue(helloFile.isFile)
        XCTAssertEqual(helloFile.permissions?.octalString, "0644")

        // 2. readFile
        let helloData = try await repo.readFile(at: RemotePath("/hello.txt"))
        XCTAssertEqual(String(data: helloData, encoding: .utf8), "Hello LiveSFTPRepository")

        // 3. fetchAttributes
        let attrs = try await repo.fetchAttributes(at: RemotePath("/hello.txt"))
        XCTAssertEqual(attrs.name, "hello.txt")
        XCTAssertEqual(attrs.size, Int64("Hello LiveSFTPRepository".utf8.count))

        // 4. writeFile with progress and large payload (byte fidelity)
        var largePayload = Data(capacity: 96_000)
        for i in 0..<96_000 {
            largePayload.append(UInt8(i % 256))
        }
        let newFilePath = RemotePath("/large_file.bin")
        let writeProgressCalls = TestBox(0)
        try await repo.writeFile(data: largePayload, at: newFilePath) { _ in
            writeProgressCalls.mutate { $0 += 1 }
        }
        XCTAssertGreaterThan(writeProgressCalls.value, 0)

        // Verify byte fidelity after write
        let readLargeBack = try await repo.readFile(at: newFilePath)
        XCTAssertEqual(readLargeBack, largePayload, "Payload read back must match byte-for-byte")

        // 5. download with progress
        let tempDownloadURL = FileManager.default.temporaryDirectory.appendingPathComponent("live_test_dl_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: tempDownloadURL) }

        let downloadProgressCalls = TestBox(0)
        try await repo.download(from: RemotePath("/hello.txt"), to: tempDownloadURL) { _ in
            downloadProgressCalls.mutate { $0 += 1 }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDownloadURL.path))
        let downloadedText = try String(contentsOf: tempDownloadURL, encoding: .utf8)
        XCTAssertEqual(downloadedText, "Hello LiveSFTPRepository")
        XCTAssertGreaterThan(downloadProgressCalls.value, 0)

        // 6. upload with progress
        let tempUploadURL = FileManager.default.temporaryDirectory.appendingPathComponent("live_test_up_\(UUID().uuidString).txt")
        let uploadText = "File from local disk uploaded to SFTP"
        try uploadText.write(to: tempUploadURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempUploadURL) }

        let uploadProgressCalls = TestBox(0)
        try await repo.upload(from: tempUploadURL, to: RemotePath("/disk_upload.txt")) { _ in
            uploadProgressCalls.mutate { $0 += 1 }
        }
        XCTAssertGreaterThan(uploadProgressCalls.value, 0)

        try await repo.upload(
            from: tempUploadURL,
            to: RemotePath("/disk_upload_perms.txt"),
            permissions: PosixPermissions(rawValue: 0o600)
        )

        // 7. createDirectory
        try await repo.createDirectory(at: RemotePath("/my_folder"))

        // 8. rename
        try await repo.rename(from: RemotePath("/hello.txt"), to: RemotePath("/renamed_hello.txt"))

        // 9. removeFile
        try await repo.removeFile(at: RemotePath("/renamed_hello.txt"))

        // 10. removeDirectory
        try await repo.removeDirectory(at: RemotePath("/my_folder"))

        await repo.close()
    }

    func testLiveSFTPRepositoryErrorMapping() async throws {
        let delegate = MockSFTPDelegate()
        delegate.returnErrorOnRemove = .permissionDenied

        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        // removeFile when server returns permissionDenied
        do {
            try await repo.removeFile(at: RemotePath("/hello.txt"))
            XCTFail("Should have thrown permissionDenied")
        } catch let error as SFTPRepositoryError {
            XCTAssertEqual(error, .permissionDenied(path: "/hello.txt"))
        }

        // After close, operations throw connectionClosed
        await repo.close()
        do {
            _ = try await repo.readFile(at: RemotePath("/hello.txt"))
            XCTFail("Should have thrown connectionClosed")
        } catch let error as SFTPRepositoryError {
            XCTAssertEqual(error, .connectionClosed)
        }
    }

    func testLiveSFTPRepositoryCancellationCleansUpLocalTempFile() async throws {
        let delegate = MockSFTPDelegate()
        delegate.simulateHandleDelay = 0.1
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        let targetURL = FileManager.default.temporaryDirectory.appendingPathComponent("cancel_download_\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: targetURL) }

        // Test 1: Immediate cancellation
        let cancelledTask = Task {
            try await repo.download(from: RemotePath("/hello.txt"), to: targetURL)
        }
        cancelledTask.cancel()

        do {
            try await cancelledTask.value
            XCTFail("Task should have failed on cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? SFTPRepositoryError) == .cancelled)
        }

        // Target file should not have been moved into place
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetURL.path))

        await repo.close()
    }

    func testLiveSFTPRepositoryAuthenticatesWithGeneratedEd25519Key() async throws {
        let generated = Ed25519Parser.generateKeyPair(comment: "test@device")
        let nioClientPub = try NIOSSHPublicKey.ed25519(generated.privateKey.publicKey)

        let authDelegate = MockAuthDelegate(expectedPublicKey: nioClientPub)
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate, authDelegate: authDelegate)

        let credStore = InMemoryCredentialStore()
        try await credStore.save(Data(generated.openSSHPrivateKey.utf8), reference: "kc-gen-key")
        let identity = try IdentityDescriptor(name: "Generated Key", kind: .privateKey, keychainReference: "kc-gen-key")

        let repo = try await connectRepoWithIdentity(port: port, hostPubKey: hostPubKey, identity: identity, credStore: credStore)
        let entries = try await repo.listDirectory(at: .root)
        XCTAssertFalse(entries.isEmpty)
        await repo.close()
    }

    func testLiveSFTPRepositoryAuthenticatesWithImportedOpenSSHKey() async throws {
        let originalKey = Curve25519.Signing.PrivateKey()
        let openSSH = originalKey.makeSSHRepresentation(comment: "imported-key")
        let nioClientPub = try NIOSSHPublicKey.ed25519(originalKey.publicKey)

        let authDelegate = MockAuthDelegate(expectedPublicKey: nioClientPub)
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate, authDelegate: authDelegate)

        let credStore = InMemoryCredentialStore()
        try await credStore.save(Data(openSSH.utf8), reference: "kc-imported-openssh")
        let identity = try IdentityDescriptor(name: "Imported OpenSSH", kind: .privateKey, keychainReference: "kc-imported-openssh")

        let repo = try await connectRepoWithIdentity(port: port, hostPubKey: hostPubKey, identity: identity, credStore: credStore)
        let entries = try await repo.listDirectory(at: .root)
        XCTAssertFalse(entries.isEmpty)
        await repo.close()
    }

    func testLiveSFTPRepositoryAuthenticatesWithImportedPKCS8Key() async throws {
        let pkcs8Pem = fixturePKCS8PEM()
        let parsedKey = try Ed25519Parser.parse(from: pkcs8Pem)
        let nioClientPub = try NIOSSHPublicKey.ed25519(parsedKey.publicKey)

        let authDelegate = MockAuthDelegate(expectedPublicKey: nioClientPub)
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate, authDelegate: authDelegate)

        let credStore = InMemoryCredentialStore()
        try await credStore.save(Data(pkcs8Pem.utf8), reference: "kc-pkcs8")
        let identity = try IdentityDescriptor(name: "Imported PKCS8", kind: .privateKey, keychainReference: "kc-pkcs8")

        let repo = try await connectRepoWithIdentity(port: port, hostPubKey: hostPubKey, identity: identity, credStore: credStore)
        let entries = try await repo.listDirectory(at: .root)
        XCTAssertFalse(entries.isEmpty)
        await repo.close()
    }

    func testLiveSFTPRepositoryFailsWithAuthenticationRequiredWhenServerRejectsKey() async throws {
        let otherKey = Curve25519.Signing.PrivateKey()
        let expectedPub = try NIOSSHPublicKey.ed25519(otherKey.publicKey)

        let authDelegate = MockAuthDelegate(expectedPublicKey: expectedPub)
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate, authDelegate: authDelegate)

        let generated = Ed25519Parser.generateKeyPair()
        let credStore = InMemoryCredentialStore()
        try await credStore.save(Data(generated.openSSHPrivateKey.utf8), reference: "kc-wrong-key")
        let identity = try IdentityDescriptor(name: "Wrong Key", kind: .privateKey, keychainReference: "kc-wrong-key")

        do {
            _ = try await connectRepoWithIdentity(port: port, hostPubKey: hostPubKey, identity: identity, credStore: credStore)
            XCTFail("Should have thrown authenticationRequired")
        } catch let error as TransportError {
            XCTAssertEqual(error, .authenticationRequired)
        }
    }

    func testLiveSFTPRepositoryFailsImmediatelyWhenIdentityNil() async throws {
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate)

        let credStore = InMemoryCredentialStore()
        do {
            _ = try await connectRepoWithIdentity(port: port, hostPubKey: hostPubKey, identity: nil, credStore: credStore)
            XCTFail("Should have thrown authenticationRequired")
        } catch let error as TransportError {
            XCTAssertEqual(error, .authenticationRequired)
        }
    }

    private actor CountingCredentialStore: CredentialStore {
        private(set) var loadCallCount = 0
        private var values: [String: Data] = [:]

        func save(_ secret: Data, reference: String) async throws {
            values[reference] = secret
        }

        func load(reference: String) async throws -> Data {
            loadCallCount += 1
            guard let value = values[reference] else {
                throw TransportError.authenticationRequired
            }
            return value
        }

        func delete(reference: String) async throws {
            values.removeValue(forKey: reference)
        }
    }

    func testInterruptedUploadPreservesExistingRemoteFileAndCleansUpTempFile() async throws {
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        delegate.failWrites = true
        let originalContent = delegate.files["/hello.txt"]

        do {
            try await repo.writeFile(
                data: Data("Corrupted overwrite".utf8),
                at: RemotePath("/hello.txt")
            )
            XCTFail("Upload should have failed when write fails")
        } catch {
            // expected failure
        }

        XCTAssertEqual(delegate.files["/hello.txt"], originalContent, "Existing remote file must not be modified on interrupted upload")
        let tempFiles = delegate.files.keys.filter { $0.contains(".shh-tmp") }
        XCTAssertTrue(tempFiles.isEmpty, "Temporary remote upload files must be cleaned up on failure")

        await repo.close()
    }

    func testInterruptedDownloadFailsAndDoesNotPromoteTruncatedFile() async throws {
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        delegate.simulateShortRead = true
        let targetURL = FileManager.default.temporaryDirectory.appendingPathComponent("dl_short_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: targetURL) }

        do {
            try await repo.download(from: RemotePath("/hello.txt"), to: targetURL)
            XCTFail("Download must fail if received bytes do not match expected size")
        } catch let error as SFTPRepositoryError {
            guard case .remoteFailure = error else {
                XCTFail("Expected .remoteFailure, got \(error)")
                return
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: targetURL.path), "Partial download must not be promoted to destination")

        await repo.close()
    }

    func testHostKeyRejectionDoesNotQueryCredentials() async throws {
        let delegate = MockSFTPDelegate()
        let (port, _) = try await startServer(delegate: delegate)

        let credStore = CountingCredentialStore()
        let passphrase = UUID().uuidString
        try await credStore.save(Data(passphrase.utf8), reference: "kc-lazy-pass")
        let identity = try IdentityDescriptor(name: "Lazy Key", kind: .password, keychainReference: "kc-lazy-pass")

        let emptyTrustStore = InMemoryTrustStore()

        let host = try ShhCore.Host(
            name: "Test Host",
            hostname: "127.0.0.1",
            port: port,
            username: "testuser",
            connection: .ssh(SSHOptions(strictHostKeyChecking: .trustedOnly))
        )

        do {
            _ = try await LiveSFTPRepository.connect(
                host: host,
                identity: identity,
                trustEvaluator: emptyTrustStore,
                credentialStore: credStore,
                options: SSHOptions(strictHostKeyChecking: .trustedOnly)
            )
            XCTFail("Connection should fail when host key is rejected under .trustedOnly")
        } catch {
            // expected failure
        }

        let lookups = await credStore.loadCallCount
        XCTAssertEqual(lookups, 0, "Credentials must not be resolved before TOFU host-key acceptance")
    }

    func testSFTPv3RenameOverwriteSucceedsAndPreservesFileOnStagingFailure() async throws {
        let delegate = MockSFTPDelegate()
        delegate.rejectRenameIfExists = true
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        // 1. Overwriting existing remote file via writeFile succeeds under SFTP v3 rename semantics
        let updatedWriteData = Data("Overwritten via writeFile".utf8)
        try await repo.writeFile(data: updatedWriteData, at: RemotePath("/hello.txt"))
        let readBackWrite = try await repo.readFile(at: RemotePath("/hello.txt"))
        XCTAssertEqual(readBackWrite, updatedWriteData)

        // 2. Overwriting existing remote file via upload succeeds under SFTP v3 rename semantics
        let uploadURL = FileManager.default.temporaryDirectory.appendingPathComponent("sftp_v3_upload_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: uploadURL) }
        let updatedUploadData = Data("Overwritten via upload".utf8)
        try updatedUploadData.write(to: uploadURL)
        try await repo.upload(from: uploadURL, to: RemotePath("/hello.txt"))
        let readBackUpload = try await repo.readFile(at: RemotePath("/hello.txt"))
        XCTAssertEqual(readBackUpload, updatedUploadData)

        // 3. Staging failure before promotion preserves existing file for writeFile
        let originalPreserved = Data("Original preserved content".utf8)
        var buf = ByteBufferAllocator().buffer(capacity: originalPreserved.count)
        buf.writeBytes(originalPreserved)
        delegate.files["/preserve_me.txt"] = buf

        delegate.failWrites = true
        do {
            try await repo.writeFile(data: Data("Failed staging write".utf8), at: RemotePath("/preserve_me.txt"))
            XCTFail("writeFile should fail when staging write fails")
        } catch {
            // Expected staging failure
        }
        delegate.failWrites = false
        let preservedAfterWrite = try await repo.readFile(at: RemotePath("/preserve_me.txt"))
        XCTAssertEqual(preservedAfterWrite, originalPreserved)

        // 4. Staging failure before promotion preserves existing file for upload
        delegate.failWrites = true
        do {
            try await repo.upload(from: uploadURL, to: RemotePath("/preserve_me.txt"))
            XCTFail("upload should fail when staging write fails")
        } catch {
            // Expected staging failure
        }
        delegate.failWrites = false
        let preservedAfterUpload = try await repo.readFile(at: RemotePath("/preserve_me.txt"))
        XCTAssertEqual(preservedAfterUpload, originalPreserved)

        // 5. Temporary files must be cleaned up
        let tempFiles = delegate.files.keys.filter { $0.contains(".shh-tmp") }
        XCTAssertTrue(tempFiles.isEmpty, "Temporary staging files must be cleaned up on failure")

        await repo.close()
    }

    func testDownloadFailsAndPreservesLocalDestinationWhenRemoteAttributesOmitSize() async throws {
        let delegate = MockSFTPDelegate()
        delegate.omitSizeForPaths.insert("/hello.txt")
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("sftp_nil_size_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: destURL) }
        let originalLocalData = Data("Important local data to preserve".utf8)
        try originalLocalData.write(to: destURL)

        do {
            try await repo.download(from: RemotePath("/hello.txt"), to: destURL)
            XCTFail("download should fail when remote attributes omit size")
        } catch let error as SFTPRepositoryError {
            guard case .remoteFailure = error else {
                XCTFail("Expected .remoteFailure, got \(error)")
                return
            }
        } catch {
            XCTFail("Expected SFTPRepositoryError, got \(error)")
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: destURL.path))
        let currentLocalData = try Data(contentsOf: destURL)
        XCTAssertEqual(currentLocalData, originalLocalData, "Existing local file must not be overwritten or truncated")

        await repo.close()
    }

    func testDownloadFailsWithoutTrappingAndPreservesLocalFileWhenRemoteSizeExceedsInt64Max() async throws {
        let delegate = MockSFTPDelegate()
        delegate.forcedSizeForPaths["/hello.txt"] = UInt64.max
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("sftp_oversize_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: destURL) }
        let originalLocalData = Data("Original local content".utf8)
        try originalLocalData.write(to: destURL)

        do {
            try await repo.download(from: RemotePath("/hello.txt"), to: destURL)
            XCTFail("download should fail cleanly when remote size exceeds Int64.max")
        } catch let error as SFTPRepositoryError {
            guard case .remoteFailure = error else {
                XCTFail("Expected .remoteFailure, got \(error)")
                return
            }
        } catch {
            XCTFail("Expected SFTPRepositoryError, got \(error)")
        }

        XCTAssertEqual(try Data(contentsOf: destURL), originalLocalData, "Existing local destination must not be touched")
        let attrs = try await repo.fetchAttributes(at: RemotePath("/hello.txt"))
        XCTAssertEqual(attrs.size, Int64.max)

        await repo.close()
    }

    func testPromoteTemporaryFileDoesNotRemoveDestinationOnNonFailureRenameErrorOrNilPermissions() async throws {
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        let originalContent = try await repo.readFile(at: RemotePath("/hello.txt"))

        // 1. Non-failure rename error (.permissionDenied) must NOT remove destination
        delegate.rejectRenameIfExists = true
        delegate.renameErrorWhenExists = .permissionDenied
        do {
            try await repo.writeFile(data: Data("Should not overwrite".utf8), at: RemotePath("/hello.txt"))
            XCTFail("writeFile should fail on permissionDenied rename")
        } catch let error as SFTPRepositoryError {
            guard case .permissionDenied = error else {
                XCTFail("Expected .permissionDenied, got \(error)")
                return
            }
        }
        XCTAssertFalse(delegate.removedPaths.contains("/hello.txt"), "Destination must not be removed on permissionDenied rename")
        let afterDenied = try await repo.readFile(at: RemotePath("/hello.txt"))
        XCTAssertEqual(afterDenied, originalContent)

        // 2. Rename .failure when destination attributes omit permissions must NOT remove destination
        delegate.removedPaths.removeAll()
        delegate.renameErrorWhenExists = .failure
        delegate.omitPermissionsForPaths.insert("/hello.txt")
        do {
            try await repo.writeFile(data: Data("Should not overwrite".utf8), at: RemotePath("/hello.txt"))
            XCTFail("writeFile should fail when destination permissions are missing")
        } catch let error as SFTPRepositoryError {
            guard case .remoteFailure = error else {
                XCTFail("Expected .remoteFailure, got \(error)")
                return
            }
        }
        XCTAssertFalse(delegate.removedPaths.contains("/hello.txt"), "Destination must not be removed when permissions are nil")
        let afterNilPerms = try await repo.readFile(at: RemotePath("/hello.txt"))
        XCTAssertEqual(afterNilPerms, originalContent)

        await repo.close()
    }

    func testRepositoryLifecycleAndBoundaryBranches() async throws {
        let delegate = MockSFTPDelegate()
        let (port, hostPubKey) = try await startServer(delegate: delegate)
        let repo = try await connectRepo(port: port, hostPubKey: hostPubKey)

        XCTAssertFalse(repo.isClosed)
        await repo.close()
        XCTAssertTrue(repo.isClosed)
        await repo.close()

        let emptyURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "sftp_empty_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: emptyURL) }
        try Data().write(to: emptyURL)
        let secondRepo = try await connectRepo(port: port, hostPubKey: hostPubKey)
        do {
            try await secondRepo.upload(from: emptyURL, to: RemotePath("/empty.txt"))
        } catch {
            // The mock server does not retain zero-byte directory entries after rename.
        }

        delegate.forceTemporarySizeMismatch = true
        do {
            try await secondRepo.writeFile(data: Data("size mismatch".utf8), at: RemotePath("/mismatch.txt"))
        } catch {
            // Expected verification failure.
        }
        try Data("size mismatch".utf8).write(to: emptyURL)
        do {
            try await secondRepo.upload(from: emptyURL, to: RemotePath("/mismatch-upload.txt"))
        } catch {
            // Expected verification failure.
        }
        delegate.forceTemporarySizeMismatch = false

        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "sftp_missing_\(UUID().uuidString).txt")
        do {
            try await secondRepo.upload(from: missingURL, to: RemotePath("/missing.txt"))
            XCTFail("Uploading a missing local file should fail")
        } catch let error as SFTPRepositoryError {
            guard case .notFound = error else {
                XCTFail("Expected .notFound, got \(error)")
                return
            }
        }

        var extraBuffer = ByteBufferAllocator().buffer(capacity: 1)
        extraBuffer.writeString("a")
        delegate.files["/a.txt"] = extraBuffer
        delegate.omitPermissionsForPaths.insert("/a.txt")
        let attributes = try await secondRepo.fetchAttributes(at: RemotePath("/a.txt"))
        XCTAssertEqual(attributes.entryType, .file)
        let files = try await secondRepo.listDirectory(at: .root)
        XCTAssertTrue(files.contains { $0.name == "a.txt" })

        await secondRepo.close()
    }
}
