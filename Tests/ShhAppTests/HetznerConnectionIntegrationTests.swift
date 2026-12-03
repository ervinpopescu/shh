import ShhCore
import ShhSSH
import XCTest

@testable import Shh

@MainActor
final class HetznerConnectionIntegrationTests: XCTestCase {
    private struct HetznerFixture {
        let host: Host
        let identity: IdentityDescriptor
        let trustStore: InMemoryTrustStore
        let credentialStore: KeychainCredentialStore
    }

    private func loadHetznerFixture() throws -> HetznerFixture {
        let helper = FileProviderManagerHelper.shared
        guard let snapshot = helper.loadSharedSnapshot(),
            let hetznerHost = snapshot.hosts.first(where: { $0.name == "Hetzner" }),
            let idID = hetznerHost.identityID,
            let hetznerIdentity = snapshot.identities.first(where: { $0.id == idID })
        else {
            throw XCTSkip("No saved Hetzner host found in simulator shared container")
        }

        let credentialStore = KeychainCredentialStore(
            accessGroup: KeychainCredentialStore.defaultSharedAccessGroup)
        let trustStore = InMemoryTrustStore(records: helper.loadSharedTrustRecords() ?? [])
        return HetznerFixture(
            host: hetznerHost,
            identity: hetznerIdentity,
            trustStore: trustStore,
            credentialStore: credentialStore
        )
    }

    func testSavedHetznerHostLoadsAndConnectsSuccessfully() async throws {
        // 1. Verify shared snapshot exists and contains Hetzner
        let fixture = try loadHetznerFixture()

        // 2. Initialize AppContainer with production transport and real keychain

        let testCatalog = InMemoryCatalog(seedDemoData: false)
        try await testCatalog.save(fixture.identity)
        try await testCatalog.save(fixture.host)

        let container = AppContainer(
            catalog: testCatalog,
            trustStore: fixture.trustStore,
            credentialStore: fixture.credentialStore,
            transport: LiveSSHTransport(credentialStore: fixture.credentialStore)
        )

        // 3. First connection attempt: should encounter TOFU host key challenge if untrusted
        await container.connect(to: fixture.host)

        if let challenge = container.pendingTrustChallenge {
            XCTAssertEqual(challenge.algorithm, "ssh-ed25519")
            XCTAssertFalse(challenge.fingerprint.isEmpty)

            // Approve host key permanently
            await container.approvePendingHostKey(permanently: true)
        }

        // 4. Verify terminal/session connected state
        guard let session = container.activeSession else {
            return XCTFail("Expected active session for host")
        }

        XCTAssertEqual(session.hostID, fixture.host.id)
        XCTAssertEqual(session.state, .connected)
        XCTAssertNil(container.lastConnectionFailure)

        // Wait for SFTP setup to complete
        try await eventually(
            timeout: 5.0,
            pollIntervalNanoseconds: 100_000_000,
            failOnTimeout: false
        ) {
            container.sftpRepository != nil || container.sftpErrorMessage != nil
        }
        XCTAssertNil(container.sftpErrorMessage)
        XCTAssertNotNil(container.sftpRepository)

        // Clean up connection
        await container.disconnect()
    }

    func testSavedHetznerHostSFTPConnectAndListDirectory() async throws {
        let fixture = try loadHetznerFixture()

        let sftp = try await LiveSFTPRepository.connect(
            host: fixture.host,
            identity: fixture.identity,
            trustEvaluator: fixture.trustStore,
            credentialStore: fixture.credentialStore
        )
        defer {
            Task { await sftp.close() }
        }

        let contents = try await sftp.listDirectory(at: RemotePath("/"))
        XCTAssertFalse(
            contents.isEmpty, "SFTP initial directory listing should contain root entries")
        XCTAssertTrue(
            contents.contains(where: {
                $0.name == "etc" || $0.name == "var" || $0.name == "home" || $0.name == "usr"
                    || $0.name == "bin"
            }))
    }

    func testSavedHetznerHostTmuxProbeAndParseSessions() async throws {
        let fixture = try loadHetznerFixture()

        let transport = LiveSSHTransport(credentialStore: fixture.credentialStore)
        let connection = try await transport.connect(
            host: fixture.host,
            identity: fixture.identity,
            trustEvaluator: fixture.trustStore
        )
        defer {
            Task { await connection.close() }
        }

        guard let executor = connection as? (any SSHCommandExecuting) else {
            XCTFail("Connection does not conform to SSHCommandExecuting")
            return
        }

        let versionRes = try await executor.executeCommand(TmuxCommand.probe())
        XCTAssertEqual(versionRes.exitCode, 0)
        let availability = TmuxAvailability.parse(result: versionRes)
        XCTAssertTrue(availability.isAvailable)

        let listRes = try await executor.executeCommand(TmuxCommand.listSessions)
        XCTAssertEqual(listRes.exitCode, 0)

        let parsedSessions = try TmuxListSessionsParser.parse(listRes.stdout)
        XCTAssertFalse(parsedSessions.isEmpty, "Expected at least one tmux session on remote host")
        for session in parsedSessions {
            XCTAssertTrue(session.sessionID.hasPrefix("$"))
            XCTAssertFalse(session.name.isEmpty)
            XCTAssertGreaterThanOrEqual(session.windowsCount, 1)
        }
    }
}
