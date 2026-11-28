#if canImport(XCTest)
import XCTest
@testable import ShhSSH
import ShhCore
import Crypto
import NIOCore
import NIOPosix

final class LiveSSHTransportErrorMappingTests: XCTestCase {
    private func assertMapped(
        _ error: Error,
        to expected: TransportError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(LiveSSHTransport.mapError(error), expected, file: file, line: line)
    }

    private func connectExpectingError(
        host: String,
        port: Int,
        expected: TransportError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }

        do {
            _ = try ClientBootstrap(group: group).connect(host: host, port: port).wait()
            XCTFail("Expected connection to fail", file: file, line: line)
        } catch {
            XCTAssertTrue(error is NIOConnectionError, file: file, line: line)
            assertMapped(error, to: expected, file: file, line: line)
        }
    }

    func testTypedNIOSocketErrorsMapToTransportErrors() {
        assertMapped(
            IOError(errnoCode: POSIXErrorCode.ECONNREFUSED.rawValue, reason: "connect failed"),
            to: .connectionRefused
        )
        assertMapped(
            IOError(errnoCode: POSIXErrorCode.ETIMEDOUT.rawValue, reason: "connect timed out"),
            to: .timeout
        )
        assertMapped(
            IOError(errnoCode: POSIXErrorCode.ENETUNREACH.rawValue, reason: "network unavailable"),
            to: .networkUnavailable
        )
        assertMapped(
            IOError(errnoCode: POSIXErrorCode.EHOSTUNREACH.rawValue, reason: "host unreachable"),
            to: .networkUnavailable
        )
        assertMapped(
            IOError(errnoCode: POSIXErrorCode.ENETDOWN.rawValue, reason: "network down"),
            to: .networkUnavailable
        )
    }

    func testDirectTransportErrorsAndCancellationMapDirectly() {
        assertMapped(TransportError.authenticationRequired, to: .authenticationRequired)
        assertMapped(TransportError.connectionRefused, to: .connectionRefused)
        assertMapped(TransportError.timeout, to: .timeout)
        assertMapped(TransportError.networkUnavailable, to: .networkUnavailable)
        assertMapped(TransportError.dnsFailure("unresolvable"), to: .dnsFailure("unresolvable"))
        assertMapped(CancellationError(), to: .cancelled)
    }

    func testChannelErrorMapping() {
        assertMapped(ChannelError.connectTimeout(.seconds(5)), to: .timeout)
        assertMapped(ChannelError.alreadyClosed, to: .remoteFailure("SSH connection failed."))
    }

    func testPOSIXSocketErrorsMapToTransportErrors() {
        assertMapped(POSIXError(.ECONNREFUSED), to: .connectionRefused)
        assertMapped(POSIXError(.ETIMEDOUT), to: .timeout)
        assertMapped(POSIXError(.ENETUNREACH), to: .networkUnavailable)
        assertMapped(POSIXError(.EHOSTUNREACH), to: .networkUnavailable)
        assertMapped(POSIXError(.ENETDOWN), to: .networkUnavailable)
        assertMapped(POSIXError(.EINVAL), to: .remoteFailure("SSH connection failed."))
    }

    func testFallbackErrorDescriptionMatching() {
        struct MockDescribedError: LocalizedError, CustomStringConvertible {
            let errorDescription: String?
            var description: String { errorDescription ?? "" }
        }

        let cases: [(String, TransportError)] = [
            ("operation timed out", .timeout),
            ("request timeout occurred", .timeout),
            ("connection refused by target", .connectionRefused),
            (
                "nodename nor servname provided, or not known",
                .dnsFailure("DNS resolution failed for hostname")
            ),
            ("unknownhost error", .dnsFailure("DNS resolution failed for hostname")),
            ("hostname could not be resolved", .dnsFailure("DNS resolution failed for hostname")),
            ("name resolution failed", .dnsFailure("DNS resolution failed for hostname")),
            ("eai_again", .dnsFailure("DNS resolution failed for hostname")),
            (
                "no address associated with nodename",
                .dnsFailure("DNS resolution failed for hostname")
            ),
            ("network is down", .networkUnavailable),
            ("network unreachable", .networkUnavailable),
            ("host unreachable", .networkUnavailable),
            ("permission denied (publickey)", .authenticationRequired),
            ("auth failed", .authenticationRequired),
            ("authentication rejected", .authenticationRequired),
            ("something completely generic", .remoteFailure("SSH connection failed.")),
        ]
        for (description, expected) in cases {
            assertMapped(MockDescribedError(errorDescription: description), to: expected)
        }
    }

    func testConnectionFailureMappingDoesNotExposeRawErrorDetails() {
        assertMapped(
            IOError(
                errnoCode: POSIXErrorCode.EIO.rawValue,
                reason: "secret-password should not be surfaced"),
            to: .remoteFailure("SSH connection failed.")
        )
    }

    func testNIOConnectionErrorSingleStackIPv4DoesNotMaskConnectionRefusedAsDNSFailure() {
        connectExpectingError(host: "127.0.0.1", port: 1, expected: .connectionRefused)
    }

    func testNIOConnectionErrorPureDNSFailureMapsToDNSFailure() {
        connectExpectingError(
            host: "nonexistent.test.invalid",
            port: 22,
            expected: .dnsFailure("DNS resolution failed for hostname")
        )
    }

    func testMissingCredentialThrowsMissingCredentialError() async throws {
        let emptyStore = InMemoryCredentialStore()
        let identity = try IdentityDescriptor(
            name: "Missing Key",
            kind: .privateKey,
            keychainReference: "non-existent-ref"
        )

        do {
            _ = try await LiveSSHTransport.resolveAuthenticationCredential(
                identity: identity,
                credentialStore: emptyStore
            )
            XCTFail("Expected missingCredential error")
        } catch let error as TransportError {
            guard case .missingCredential(let ref) = error else {
                return XCTFail("Expected .missingCredential, got: \(error)")
            }
            XCTAssertEqual(ref, "non-existent-ref")
        }
    }

    func testInvalidPrivateKeyDataThrowsInvalidPrivateKeyError() async throws {
        let store = InMemoryCredentialStore()
        try await store.save(Data("invalid-corrupt-key-bytes".utf8), reference: "bad-key-ref")
        let identity = try IdentityDescriptor(
            name: "Bad Key",
            kind: .privateKey,
            keychainReference: "bad-key-ref"
        )

        do {
            _ = try await LiveSSHTransport.resolveAuthenticationCredential(
                identity: identity,
                credentialStore: store
            )
            XCTFail("Expected invalidPrivateKey error")
        } catch let error as TransportError {
            guard case .invalidPrivateKey = error else {
                return XCTFail("Expected .invalidPrivateKey, got: \(error)")
            }
        }
    }

    func testValidEd25519KeyRoundTripsSuccessfully() async throws {
        let store = InMemoryCredentialStore()
        let generated = Ed25519Parser.generateKeyPair(comment: "test@device")
        try await store.save(Data(generated.openSSHPrivateKey.utf8), reference: "good-key-ref")
        let identity = try IdentityDescriptor(
            name: "Good Key",
            kind: .privateKey,
            keychainReference: "good-key-ref"
        )

        let cred = try await LiveSSHTransport.resolveAuthenticationCredential(
            identity: identity,
            credentialStore: store
        )
        guard case .privateKey = cred else {
            return XCTFail("Expected .privateKey credential")
        }
    }

    func testValidPasswordRoundTripsSuccessfully() async throws {
        let store = InMemoryCredentialStore()
        try await store.save(Data("secret-pass".utf8), reference: "good-pass-ref")
        let identity = try IdentityDescriptor(
            name: "Password ID",
            kind: .password,
            keychainReference: "good-pass-ref"
        )

        let cred = try await LiveSSHTransport.resolveAuthenticationCredential(
            identity: identity,
            credentialStore: store
        )
        guard case .password(let pass) = cred else {
            return XCTFail("Expected .password credential")
        }
        XCTAssertEqual(pass, "secret-pass")
    }
}
#endif
