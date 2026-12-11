import NIOCore
import NIOPosix
import XCTest

@testable import ShhCore
@testable import ShhSSH

final class LiveSSHTransportTests: XCTestCase {

    func testErrorTextNeverMakesProtocolErrorsRetryableAndHugeTimeoutIsClamped() {
        let protocolError = NSError(
            domain: "SSHProtocol", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "peer sent unsupported banner: timeout"])
        XCTAssertEqual(LiveSSHTransport.mapError(protocolError), .remoteFailure("SSH connection failed."))
        XCTAssertEqual(LiveSSHTransport.connectTimeoutMilliseconds(1e16), 9_000_000_000_000_000_000)
    }

    func testConnectToUnreachableHostThrowsTransportErrorWithoutCrashing() async throws {
        let credStore = InMemoryCredentialStore()
        let trustStore = InMemoryTrustStore()
        let transport = LiveSSHTransport(credentialStore: credStore)

        let unreachableHost = try ShhCore.Host(
            name: "Unreachable",
            hostname: "127.0.0.1",
            port: 1,
            username: "testuser",
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2))
        )

        do {
            _ = try await transport.connect(
                host: unreachableHost,
                identity: nil,
                trustEvaluator: trustStore
            )
            XCTFail("Connecting to unreachable host 127.0.0.1:1 should throw TransportError")
        } catch let error as TransportError {
            switch error {
            case .connectionRefused, .networkUnavailable, .timeout, .remoteFailure:
                break
            default:
                XCTFail("Unexpected TransportError: \(error)")
            }
        } catch {
            XCTFail("Expected TransportError, got: \(error)")
        }
    }

    func testConnectToInvalidHostnameThrowsTransportErrorWithoutCrashing() async throws {
        let credStore = InMemoryCredentialStore()
        let trustStore = InMemoryTrustStore()
        let transport = LiveSSHTransport(credentialStore: credStore)

        let invalidHost = try ShhCore.Host(
            name: "InvalidHost",
            hostname: "invalid.hostname.that.does.not.exist.test",
            port: 22,
            username: "testuser",
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2))
        )

        do {
            _ = try await transport.connect(
                host: invalidHost,
                identity: nil,
                trustEvaluator: trustStore
            )
            XCTFail("Connecting to invalid host should throw TransportError")
        } catch let error as TransportError {
            switch error {
            case .dnsFailure, .networkUnavailable, .timeout, .remoteFailure:
                break
            default:
                XCTFail("Unexpected TransportError: \(error)")
            }
        } catch {
            XCTFail("Expected TransportError, got: \(error)")
        }
    }

    func testProxyJumpWithUnreachableBastionThrowsTransportErrorWithoutCrashing() async throws {
        let credStore = InMemoryCredentialStore()
        let trustStore = InMemoryTrustStore()
        let transport = LiveSSHTransport(credentialStore: credStore)

        let unreachableBastion = try ShhCore.Host(
            name: "UnreachableBastion",
            hostname: "127.0.0.1",
            port: 1,
            username: "bastionuser",
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2))
        )

        let targetHost = try ShhCore.Host(
            name: "TargetHost",
            hostname: "10.0.0.2",
            port: 22,
            username: "targetuser",
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2))
        )

        do {
            _ = try await transport.connectProxyJump(
                hops: [(unreachableBastion, nil)],
                target: targetHost,
                targetIdentity: nil,
                trustEvaluator: trustStore
            )
            XCTFail("Connecting via unreachable bastion should throw TransportError")
        } catch let error as TransportError {
            switch error {
            case .connectionRefused, .networkUnavailable, .timeout, .remoteFailure:
                break
            default:
                XCTFail("Unexpected TransportError: \(error)")
            }
        } catch {
            XCTFail("Expected TransportError, got: \(error)")
        }
    }

    func testLiveSSHHandshakeHandlerDeinitFailsPromiseIfUnfulfilled() async throws {
        try await assertHandlerDeinitCancels { promise in
            LiveSSHHandshakeHandler(promise: promise)
        }
    }

    func testLiveSSHExecChannelHandlerDeinitFailsPromiseIfUnfulfilled() async throws {
        try await assertHandlerDeinitCancels { promise in
            LiveSSHExecChannelHandler(
                allocator: ByteBufferAllocator(),
                promise: promise,
                maxOutputBytes: 1024
            )
        }
    }

    private func assertHandlerDeinitCancels<Result: Sendable>(
        makeHandler: (EventLoopPromise<Result>) -> AnyObject,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer {
            Task {
                try? await group.shutdownGracefully()
            }
        }

        let promise = group.next().makePromise(of: Result.self)

        // Allocate and immediately drop handler without completing
        do {
            _ = makeHandler(promise)
        }

        // The promise should be failed by deinit instead of leaking and asserting
        do {
            _ = try await promise.futureResult.get()
            XCTFail(
                "Unfulfilled promise should have been failed on handler deinit",
                file: file,
                line: line
            )
        } catch let error as TransportError {
            XCTAssertEqual(error, .cancelled, file: file, line: line)
        } catch {
            XCTFail("Expected TransportError.cancelled, got \(error)", file: file, line: line)
        }
    }

    func testConnectTargetBranchesViaInProcessServer() async throws {
        let server = SSHTestServer()
        server.authDelegate.expectedUsername = "testuser"
        server.authDelegate.expectedPassword = "testpassword"
        let port = try await server.start()
        addTeardownBlock { try await server.stop() }

        let credStore = InMemoryCredentialStore()
        try await credStore.save(Data("testpassword".utf8), reference: "pass-ref")
        try await credStore.save(Data("cf-secret-token".utf8), reference: "cf-secret-ref")

        let identity = try IdentityDescriptor(
            name: "Password",
            kind: .password,
            publicFingerprint: "fp",
            keychainReference: "pass-ref"
        )

        let trustStore = InMemoryTrustStore()
        await trustStore.save(
            HostKeyChallenge(
                hostname: "127.0.0.1",
                port: port,
                algorithm: "ssh-ed25519",
                fingerprint: server.fingerprint
            ))

        let transport = LiveSSHTransport(credentialStore: credStore)

        let cfHost = try ShhCore.Host(
            name: "CF",
            hostname: "placeholder.example",
            port: port,
            username: "testuser",
            identityID: identity.id,
            connection: .cloudflareAccess(
                CloudflareAccessOptions(
                    clientID: "cid",
                    clientSecretKeychainRef: "cf-secret-ref",
                    tunnelDomain: "127.0.0.1"
                ))
        )
        let cfConn = try await transport.connect(
            host: cfHost,
            identity: identity,
            trustEvaluator: trustStore
        )
        let exec = try XCTUnwrap(cfConn as? any SSHCommandExecuting)
        let result = try await exec.executeCommand("echo cf-ok")
        XCTAssertEqual(result.exitCode, 0)
        await cfConn.close()

        let tsHost = try ShhCore.Host(
            name: "TS",
            hostname: "placeholder.example",
            port: port,
            username: "testuser",
            identityID: identity.id,
            connection: .tailscale(
                TailscaleOptions(tailscaleHostname: "127.0.0.1", checkHostKey: true))
        )
        let tsConn = try await transport.connect(
            host: tsHost,
            identity: identity,
            trustEvaluator: trustStore
        )
        await tsConn.close()

        let emptyJumpHost = try ShhCore.Host(
            name: "EmptyJump",
            hostname: "127.0.0.1",
            port: port,
            username: "testuser",
            identityID: identity.id,
            connection: .proxyJump(
                ProxyJumpOptions(
                    hopHostIDs: [],
                    sshOptions: SSHOptions(
                        connectTimeoutSeconds: 0, strictHostKeyChecking: .trustedOnly)
                ))
        )
        let emptyJumpConn = try await transport.connect(
            host: emptyJumpHost,
            identity: identity,
            trustEvaluator: trustStore
        )
        await emptyJumpConn.close()

        for target in [emptyJumpHost, tsHost, cfHost] {
            let conn = try await transport.connectProxyJump(
                hops: [],
                target: target,
                targetIdentity: identity,
                trustEvaluator: trustStore
            )
            await conn.close()
        }
    }
}
