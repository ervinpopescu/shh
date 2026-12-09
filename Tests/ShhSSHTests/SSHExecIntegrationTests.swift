import XCTest
import Crypto
import NIOCore
@preconcurrency import NIOSSH
@testable import ShhSSH
@testable import ShhCore

private actor ExecCredentialLoadCounter: CredentialStore {
    private(set) var loadCount = 0

    func save(_ secret: Data, reference: String) async throws {}

    func load(reference: String) async throws -> Data {
        loadCount += 1
        return Data("must-not-be-read".utf8)
    }

    func delete(reference: String) async throws {}
}

final class SSHExecIntegrationTests: XCTestCase {

    private func makeConnectedClient(
        server: SSHTestServer,
        redactor: Redactor = Redactor(),
        keepaliveInterval: TimeInterval = 30.0,
        keepaliveTimeout: TimeInterval = 8.0,
        cloudflareSecret: String? = nil
    ) async throws -> (LiveSSHTransport, LiveSSHConnection) {
        let credStore = InMemoryCredentialStore()
        try await credStore.save(Data("testpassword".utf8), reference: "ref-pass")
        if let cloudflareSecret {
            try await credStore.save(Data(cloudflareSecret.utf8), reference: "ref-cf-secret")
        }
        let identity = try IdentityDescriptor(name: "Test Pass", kind: .password, keychainReference: "ref-pass")

        let trustStore = InMemoryTrustStore()
        let challenge = HostKeyChallenge(
            hostname: "127.0.0.1",
            port: server.port,
            algorithm: "ssh-ed25519",
            fingerprint: server.fingerprint
        )
        await trustStore.save(challenge)

        let transport = LiveSSHTransport(
            credentialStore: credStore,
            keepaliveInterval: keepaliveInterval,
            keepaliveTimeout: keepaliveTimeout
        )
        let profile: HostConnectionType
        if cloudflareSecret != nil {
            profile = .cloudflareAccess(
                CloudflareAccessOptions(
                    clientID: "test-client-id",
                    clientSecretKeychainRef: "ref-cf-secret",
                    tunnelDomain: "127.0.0.1"))
        } else {
            profile = .ssh(
                SSHOptions(connectTimeoutSeconds: 5, strictHostKeyChecking: .trustedOnly))
        }
        let host = try ShhCore.Host(
            name: "Localhost",
            hostname: "127.0.0.1",
            port: server.port,
            username: "testuser",
            identityID: identity.id,
            connection: profile
        )

        let rawConnection = try await transport.connect(host: host, identity: identity, trustEvaluator: trustStore)
        guard let connection = rawConnection as? LiveSSHConnection else {
            XCTFail("Expected LiveSSHConnection")
            throw TransportError.remoteFailure("Cast failed")
        }
        if !redactor.secrets.isEmpty {
            connection.setRedactor(redactor)
        }
        return (transport, connection)
    }

    // MARK: - 1. Success

    func testIdleKeepaliveDoesNotPolluteTerminalOutput() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(
            server: server,
            keepaliveInterval: 0.01,
            keepaliveTimeout: 0.2
        )
        addTeardownBlock { await connection.close() }
        let events = await connection.events()
        let output = AtomicBox<Data>(Data())
        let task = Task {
            for try await event in events {
                if case .bytes(let bytes) = event {
                    var current = output.get()
                    current.append(bytes)
                    output.set(current)
                }
            }
        }
        // Drain the normal shell banner before checking probe traffic.
        try await Task.sleep(nanoseconds: 50_000_000)
        output.set(Data())
        try await Task.sleep(nanoseconds: 400_000_000)
        task.cancel()

        XCTAssertGreaterThan(server.globalRequestCount, 0, "Idle SSH must send a protocol liveness probe")
        XCTAssertTrue(output.get().isEmpty, "Keepalive packets must never enter PTY output")
        let result = try await connection.executeCommand("tmux -V")
        XCTAssertTrue(result.isSuccess, "An idle session must remain usable after keepalive probes")
    }

    func testExecFallsBackToLiveAlternateWithPrimaryPermanentPin() async throws {
        let server = SSHTestServer()
        let alternatePort = try await server.start()
        addTeardownBlock { try await server.stop() }
        let ptySize = AtomicBox<(Int, Int)?>(nil)
        let receivedPTYInput = AtomicBox<Data>(Data())
        let executedCommands = AtomicBox<[String]>([])
        server.sessionHandler.onPTY = { width, height in ptySize.set((width, height)) }
        server.sessionHandler.onData = { receivedPTYInput.set($0) }
        server.execHandler = { command in
            var commands = executedCommands.get()
            commands.append(command)
            executedCommands.set(commands)
            return command == "started-command"
                ? SSHCommandTestResponse(stdout: "partial output", omitExitStatus: true, closeAfterData: true)
                : SSHCommandTestResponse(stdout: "tmux 3.4\n")
        }

        let credentialStore = InMemoryCredentialStore()
        try await credentialStore.save(Data("testpassword".utf8), reference: "route-password")
        let identity = try IdentityDescriptor(
            name: "Route password", kind: .password, keychainReference: "route-password")
        let trustStore = InMemoryTrustStore(records: [TrustRecord(
            hostname: "127.0.0.1", port: UInt16.max, keyAlgorithm: "ssh-ed25519",
            sha256Fingerprint: server.fingerprint)])
        let host = try Host(
            name: "Routed SSH", hostname: "127.0.0.1", port: UInt16.max,
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [try SSHFallbackEndpoint(
                hostname: "127.0.0.1", port: alternatePort)])
        let connection = try await LiveSSHTransport(credentialStore: credentialStore).connect(
            host: host, identity: identity, trustEvaluator: trustStore)
        addTeardownBlock { await connection.close() }

        XCTAssertEqual(connection.activeRoute?.hostname, "127.0.0.1")
        XCTAssertEqual(connection.activeRoute?.port, alternatePort)
        let liveConnection = try XCTUnwrap(connection as? LiveSSHConnection)
        try await liveConnection.send(Data("route-pty-input".utf8))
        let result = try await liveConnection.executeCommand("tmux -V")
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.stdout, "tmux 3.4\n")
        XCTAssertEqual(ptySize.get()?.0, 80)
        XCTAssertEqual(receivedPTYInput.get(), Data("route-pty-input".utf8))
        XCTAssertEqual(executedCommands.get(), ["tmux -V"])
        do {
            _ = try await liveConnection.executeCommand("started-command")
            XCTFail("Expected an error after the alternate started the command")
        } catch { }
        XCTAssertEqual(executedCommands.get(), ["tmux -V", "started-command"])
    }

    func testMismatchedFallbackHostKeyStopsBeforeCredentialLookup() async throws {
        let server = SSHTestServer()
        let alternatePort = try await server.start()
        addTeardownBlock { try await server.stop() }
        let credentials = ExecCredentialLoadCounter()
        let identity = try IdentityDescriptor(
            name: "Must not load", kind: .password, keychainReference: "unused")
        let trustStore = InMemoryTrustStore(records: [TrustRecord(
            hostname: "127.0.0.1", port: UInt16.max, keyAlgorithm: "ssh-ed25519",
            sha256Fingerprint: "SHA256:primary-pin")])
        let host = try Host(
            name: "Mismatched route", hostname: "127.0.0.1", port: UInt16.max,
            username: "testuser", identityID: identity.id,
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [try SSHFallbackEndpoint(
                hostname: "127.0.0.1", port: alternatePort)])

        do {
            _ = try await LiveSSHTransport(credentialStore: credentials).connect(
                host: host, identity: identity, trustEvaluator: trustStore)
            XCTFail("Expected the alternate host-key mismatch to fail closed")
        } catch {
            XCTAssertEqual(error as? TransportError, .fallbackHostKeyMismatch)
        }
        let loadCount = await credentials.loadCount
        XCTAssertEqual(loadCount, 0)
    }

    func testExecDoesNotUseAlternateWithoutPermanentPrimaryPin() async throws {
        let server = SSHTestServer()
        let alternatePort = try await server.start()
        addTeardownBlock { try await server.stop() }
        let host = try Host(
            name: "Unpinned routed SSH", hostname: "127.0.0.1", port: UInt16.max,
            username: "testuser",
            connection: .ssh(SSHOptions(connectTimeoutSeconds: 2)),
            fallbackEndpoints: [try SSHFallbackEndpoint(
                hostname: "127.0.0.1", port: alternatePort)])
        do {
            _ = try await LiveSSHTransport(credentialStore: InMemoryCredentialStore()).connect(
                host: host, identity: nil, trustEvaluator: InMemoryTrustStore())
            XCTFail("Expected the refused primary endpoint to remain primary-only")
        } catch {
            XCTAssertEqual(error as? TransportError, .connectionRefused)
        }
    }

    func testExecSuccess() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        let result = try await connection.executeCommand("tmux -V")
        XCTAssertTrue(result.isSuccess)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, "tmux 3.4\n")
        XCTAssertTrue(result.stderr.isEmpty)

        let availability = TmuxAvailability.parse(result: result)
        XCTAssertTrue(availability.isAvailable)
        XCTAssertEqual(availability.version, "tmux 3.4")
    }

    // MARK: - 2. Nonzero Exit

    func testExecNonzeroExit() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        let result = try await connection.executeCommand("exit 42")
        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.exitCode, 42)
        XCTAssertTrue(result.stderr.contains("code 42"))
    }

    // MARK: - 3. No Sessions

    func testExecNoSessions() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        let result = try await connection.executeCommand("tmux list-sessions no-sessions")
        XCTAssertFalse(result.isSuccess)
        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.stderr.contains("no server running"))

        let availability = TmuxAvailability.parse(result: result)
        XCTAssertFalse(availability.isAvailable)
        if case .unavailable(let reason) = availability {
            XCTAssertTrue(reason.contains("no server running"))
        } else {
            XCTFail("Expected unavailable")
        }
    }

    // MARK: - 4. Timeout

    func testExecTimeout() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        do {
            _ = try await connection.executeCommand("timeout-delay", timeout: 0.05)
            XCTFail("Expected timeout error")
        } catch let error as TransportError {
            XCTAssertEqual(error, TransportError.timeout)
        }

        // Connection should remain usable after command timeout
        let followUp = try await connection.executeCommand("tmux -V")
        XCTAssertTrue(followUp.isSuccess)
    }

    // MARK: - 5. Cancellation

    func testExecCancellation() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        let task = Task {
            try await connection.executeCommand("delayed", timeout: 10.0)
        }

        // Allow child channel creation and outbound exec request to dispatch
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation error")
        } catch let error as TransportError {
            XCTAssertEqual(error, TransportError.cancelled)
        } catch is CancellationError {
            // Also acceptable Swift cancellation representation
        }
    }

    // MARK: - 6. Missing Exit Status

    func testExecMissingExitStatus() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        do {
            _ = try await connection.executeCommand("missing-exit-status")
            XCTFail("Expected missing exit status error")
        } catch let TransportError.remoteFailure(message) {
            XCTAssertTrue(message.contains("without exit status"), "Error message should identify missing exit status: \(message)")
        }
    }

    // MARK: - 7. Output Bound

    func testExecOutputBound() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        do {
            _ = try await connection.executeCommand("large-output", timeout: 5.0, maxOutputBytes: 1024)
            XCTFail("Expected output bound exceeded error")
        } catch let TransportError.remoteFailure(message) {
            XCTAssertTrue(message.contains("exceeded"), "Message should mention exceeded limit: \(message)")
        }
    }

    // MARK: - 8. Concurrent PTY + Exec

    func testConcurrentPTYAndExec() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        // Start listening to interactive terminal stream
        let events = await connection.events()
        let receivedBytes = AtomicBox<[Data]>([])
        let streamTask = Task {
            do {
                for try await event in events {
                    if case .bytes(let data) = event {
                        var list = receivedBytes.get()
                        list.append(data)
                        receivedBytes.set(list)
                    }
                }
            } catch {}
        }
        addTeardownBlock { streamTask.cancel() }

        // Send interactive keystrokes
        try await connection.send(Data("hello-pty\n".utf8))

        // Concurrently execute multiple exec commands
        async let r1 = connection.executeCommand("tmux -V")
        async let r2 = connection.executeCommand("tmux list-sessions")
        async let r3 = connection.executeCommand("echo concurrent-command")

        let (res1, res2, res3) = try await (r1, r2, r3)

        XCTAssertTrue(res1.isSuccess)
        XCTAssertEqual(res1.stdout, "tmux 3.4\n")

        XCTAssertTrue(res2.isSuccess)
        let sessions = try TmuxListSessionsParser.parse(res2.stdout)
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].sessionID, "$0")
        XCTAssertEqual(sessions[0].name, "main")
        XCTAssertEqual(sessions[1].sessionID, "$1")
        XCTAssertEqual(sessions[1].name, "dev")

        XCTAssertTrue(res3.isSuccess)
        XCTAssertTrue(res3.stdout.contains("concurrent-command"))

        // Send additional interactive keystrokes to verify PTY remains alive
        try await connection.send(Data("more-pty\n".utf8))
        try await Task.sleep(nanoseconds: 50_000_000)

        let combinedData = receivedBytes.get().reduce(Data(), +)
        let interactiveText = String(decoding: combinedData, as: UTF8.self)
        XCTAssertTrue(interactiveText.contains("hello-pty"))
        XCTAssertTrue(interactiveText.contains("more-pty"))
    }

    // MARK: - 9. Zero Terminal Pollution

    func testZeroTerminalPollution() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        let events = await connection.events()
        let receivedChunks = AtomicBox<[Data]>([])
        let streamTask = Task {
            do {
                for try await event in events {
                    if case .bytes(let data) = event {
                        var current = receivedChunks.get()
                        current.append(data)
                        receivedChunks.set(current)
                    }
                }
            } catch {}
        }
        addTeardownBlock { streamTask.cancel() }

        // Execute distinct exec commands
        let execUniqueMarker = "EXEC_CHANNEL_EXCLUSIVE_SECRET_DATA_12345"
        let r1 = try await connection.executeCommand("echo \(execUniqueMarker)")
        XCTAssertTrue(r1.isSuccess)
        XCTAssertTrue(r1.stdout.contains(execUniqueMarker))

        let r2 = try await connection.executeCommand("tmux -V")
        XCTAssertTrue(r2.isSuccess)
        XCTAssertTrue(r2.stdout.contains("tmux 3.4"))

        // Send interactive data
        let ptyMarker = "INTERACTIVE_TERMINAL_ECHO_TOKEN_67890"
        try await connection.send(Data("\(ptyMarker)\n".utf8))

        // Wait for interactive data echo to be collected
        var attempts = 0
        while attempts < 20 {
            let text = String(decoding: receivedChunks.get().reduce(Data(), +), as: UTF8.self)
            if text.contains(ptyMarker) { break }
            try await Task.sleep(nanoseconds: 25_000_000)
            attempts += 1
        }

        let allInteractiveBytes = receivedChunks.get().reduce(Data(), +)
        let interactiveStreamText = String(decoding: allInteractiveBytes, as: UTF8.self)

        // Verify interactive data arrived
        XCTAssertTrue(interactiveStreamText.contains(ptyMarker), "Interactive stream must contain interactive echoed data")

        // CRITICAL: Guarantee zero bytes leaked from exec into interactive terminal stream
        XCTAssertFalse(
            interactiveStreamText.contains(execUniqueMarker),
            "ZERO BYTES LEAK GUARANTEE: interactive stream must not contain exec command output"
        )
        XCTAssertFalse(
            interactiveStreamText.contains("tmux 3.4"),
            "ZERO BYTES LEAK GUARANTEE: interactive stream must not contain tmux probe output"
        )
    }

    // MARK: - 10. Redacted Errors

    func testCloudflareClientSecretIsRedactedFromExecOutput() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let secret = "cloudflare-exec-secret-0123456789"
        let (_, connection) = try await makeConnectedClient(
            server: server,
            cloudflareSecret: secret)
        addTeardownBlock { await connection.close() }
        server.execHandler = { _ in
            SSHCommandTestResponse(
                exitCode: 1,
                stdout: "",
                stderr: "cloudflare client secret: \(secret)\\n")
        }

        let result = try await connection.executeCommand("print-secret")
        XCTAssertFalse(result.stderr.contains(secret))
        XCTAssertTrue(result.stderr.contains("[REDACTED]"))
    }

    func testRedactedErrors() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let secretToken = "super-secret-password-xyz"
        let redactor = Redactor(secrets: [secretToken])
        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        // SessionRuntime uses this existing installation path after loading the
        // session-scoped secret from the credential store.
        connection.setRedactor(redactor)

        // Configure server to emit an error mentioning the secret
        server.execHandler = { cmd in
            SSHCommandTestResponse(
                exitCode: 1,
                stdout: "",
                stderr: "fatal: authentication failure for token \(secretToken) on remote host\n"
            )
        }

        let result = try await connection.executeCommand("failing-cmd")
        XCTAssertFalse(result.isSuccess)
        XCTAssertFalse(result.stderr.contains(secretToken), "Secret must be redacted from stderr")
        XCTAssertTrue(result.stderr.contains("[REDACTED]"), "Redacted placeholder must appear in stderr")

        // Also test thrown remote failure redaction
        server.execHandler = { cmd in
            SSHCommandTestResponse(
                rejectExec: true
            )
        }

        // Test thrown remoteFailure when exec is rejected
        do {
            _ = try await connection.executeCommand("rejected-cmd")
            XCTFail("Expected exec rejection error")
        } catch let TransportError.remoteFailure(message) {
            XCTAssertFalse(message.contains(secretToken))
        }
    }

    // MARK: - 11. Deterministic Server Behaviors

    func testDeterministicServerTmuxBehaviors() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(server: server)
        addTeardownBlock { await connection.close() }

        // has-session existing
        let hasZero = try await connection.executeCommand(TmuxCommand.hasSession(id: "$0"))
        XCTAssertTrue(hasZero.isSuccess)
        XCTAssertEqual(hasZero.exitCode, 0)

        // has-session missing
        let has99 = try await connection.executeCommand(TmuxCommand.hasSession(id: "$99"))
        XCTAssertFalse(has99.isSuccess)
        XCTAssertEqual(has99.exitCode, 1)
        XCTAssertTrue(has99.stderr.contains("can't find session"))

        // A tmux binary available only after login-PATH initialization must be
        // discoverable and reusable through its absolute path.
        server.execMode = .loginPathOnly
        let directProbe = try await connection.executeCommand(TmuxCommand.probe())
        XCTAssertEqual(directProbe.exitCode, 127)
        let loginPath = try await connection.executeCommand(TmuxExecutableDiscovery.loginPathCommand)
        XCTAssertEqual(
            loginPath.stdout,
            "\(TmuxExecutableDiscovery.beginSentinel)\n/home/testuser/.local/bin/tmux\n\(TmuxExecutableDiscovery.endSentinel)\n"
        )
        let resolvedProbe = try await connection.executeCommand(
            TmuxCommand.probe(executable: "/home/testuser/.local/bin/tmux")
        )
        XCTAssertTrue(resolvedProbe.isSuccess)
        let resolvedList = try await connection.executeCommand(
            TmuxCommand.listSessions(executable: "/home/testuser/.local/bin/tmux")
        )
        XCTAssertTrue(resolvedList.isSuccess)
        XCTAssertTrue(
            TmuxCommand.listSessions(executable: "/home/testuser/.local/bin/tmux")
                .contains("'/home/testuser/.local/bin/tmux' list-sessions")
        )

        // not-installed mode
        server.execMode = .notInstalled
        let notInstalledResult = try await connection.executeCommand("tmux -V")
        XCTAssertFalse(notInstalledResult.isSuccess)
        XCTAssertEqual(notInstalledResult.exitCode, 127)
        let unavailable = TmuxAvailability.parse(result: notInstalledResult)
        XCTAssertFalse(unavailable.isAvailable)
        if case .unavailable(let reason) = unavailable {
            XCTAssertTrue(reason.contains("not found"))
        } else {
            XCTFail("Expected unavailable")
        }

        // malformed output mode
        server.execMode = .malformed
        let malformedResult = try await connection.executeCommand(TmuxCommand.listSessions)
        XCTAssertTrue(malformedResult.isSuccess)
        XCTAssertThrowsError(try TmuxListSessionsParser.parse(malformedResult.stdout)) { error in
            XCTAssertTrue(error is TmuxParseError)
        }

        // no-server mode
        server.execMode = .noServer
        let noServerResult = try await connection.executeCommand(TmuxCommand.listSessions)
        XCTAssertFalse(noServerResult.isSuccess)
        XCTAssertEqual(noServerResult.exitCode, 1)
        XCTAssertTrue(noServerResult.stderr.contains("no server running"))
    }

    // MARK: - 12. Demo SSH Connection

    func testDemoSSHConnectionExecution() async throws {
        let demo = DemoSSHConnection()

        // Probe
        let probeResult = try await demo.executeCommand(TmuxCommand.probe())
        XCTAssertTrue(probeResult.isSuccess)
        XCTAssertEqual(probeResult.stdout, "tmux 3.4\n")

        // List
        let listResult = try await demo.executeCommand(TmuxCommand.listSessions)
        XCTAssertTrue(listResult.isSuccess)
        let sessions = try TmuxListSessionsParser.parse(listResult.stdout)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].sessionID, "$0")

        // Has session existing
        let has0 = try await demo.executeCommand(TmuxCommand.hasSession(id: "$0"))
        XCTAssertTrue(has0.isSuccess)

        // Has session missing
        let has99 = try await demo.executeCommand(TmuxCommand.hasSession(id: "$99"))
        XCTAssertFalse(has99.isSuccess)
        XCTAssertEqual(has99.exitCode, 1)

        // Output bound limit
        do {
            _ = try await demo.executeCommand("echo test", timeout: nil, maxOutputBytes: 3)
            XCTFail("Expected output bound error")
        } catch let TransportError.remoteFailure(msg) {
            XCTAssertTrue(msg.contains("exceeded"))
        }

        // Custom handler
        await demo.setCommandHandler { cmd in
            SSHCommandResult(exitCode: 7, stdout: "custom", stderr: "custom-err")
        }
        let customRes = try await demo.executeCommand("anything")
        XCTAssertEqual(customRes.exitCode, 7)
        XCTAssertEqual(customRes.stdout, "custom")
        XCTAssertEqual(customRes.stderr, "custom-err")

        await demo.close()
    }

    func testResponsivenessOnLiveConnection() async throws {
        let server = SSHTestServer()
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(
            server: server,
            keepaliveInterval: 10.0,
            keepaliveTimeout: 1.0
        )
        addTeardownBlock { await connection.close() }

        let responsive = await connection.testResponsiveness(timeout: 2.0)
        XCTAssertTrue(responsive)

        await connection.close()
        let afterClose = await connection.testResponsiveness(timeout: 1.0)
        XCTAssertFalse(afterClose)
    }

    func testResponsivenessReturnsFalseWhenConnectionSevered() async throws {
        let server = SSHTestServer()
        _ = try await server.start()

        let (_, connection) = try await makeConnectedClient(
            server: server,
            keepaliveInterval: 10.0,
            keepaliveTimeout: 1.0
        )
        addTeardownBlock { await connection.close() }

        try await server.stop()
        let responsive = await connection.testResponsiveness(timeout: 1.0)
        XCTAssertFalse(responsive)
    }

    func testResponsivenessTreatsForwardingPolicyRejectionAsLiveSSH() async throws {
        let server = SSHTestServer()
        server.rejectTCPForwardingRequests = true
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(
            server: server,
            keepaliveInterval: 10.0,
            keepaliveTimeout: 1.0
        )
        addTeardownBlock { await connection.close() }

        let responsive = await connection.testResponsiveness(timeout: 1.0)
        XCTAssertTrue(
            responsive,
            "A request failure proves the SSH peer is responsive even when forwarding is disabled"
        )
    }

    func testResponsivenessTimeoutIsBoundedWhenPeerNeverReplies() async throws {
        let server = SSHTestServer()
        server.suppressTCPForwardingResponses = true
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(
            server: server,
            keepaliveInterval: 10.0,
            keepaliveTimeout: 1.0
        )
        addTeardownBlock { await connection.close() }

        let responsive = await connection.testResponsiveness(timeout: 0.1)
        XCTAssertFalse(
            responsive,
            "Foreground recovery must not hang on a black-holed SSH response"
        )
    }

    func testKeepaliveTimeoutPublishesUnhealthyTransportEvent() async throws {
        let server = SSHTestServer()
        server.suppressTCPForwardingResponses = true
        _ = try await server.start()
        addTeardownBlock { try await server.stop() }

        let (_, connection) = try await makeConnectedClient(
            server: server,
            // Keep the first probe after the event stream subscription. The
            // keepalive task starts during connect, so a shorter interval can
            // close the connection before the listener is registered.
            keepaliveInterval: 0.5,
            keepaliveTimeout: 0.1
        )
        addTeardownBlock { await connection.close() }
        let events = await connection.events()
        let observedError = AtomicBox<TransportError?>(nil)
        let errorExpectation = expectation(description: "Keepalive timeout is published")
        let eventTask = Task {
            do {
                for try await event in events {
                    if case .error(let error) = event {
                        observedError.set(error)
                        errorExpectation.fulfill()
                        return
                    }
                }
            } catch {
                if let transportError = error as? TransportError {
                    observedError.set(transportError)
                    errorExpectation.fulfill()
                }
            }
        }

        await fulfillment(of: [errorExpectation], timeout: 2.0)
        await connection.close()
        _ = await eventTask.result

        XCTAssertEqual(
            observedError.get(),
            .timeout,
            "A black-holed keepalive must publish an unhealthy transport event"
        )
    }
}
