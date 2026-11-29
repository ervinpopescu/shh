import XCTest

@testable import ShhCore

final class ShhCoreTests: XCTestCase {
    func testHostRejectsMissingRequiredFields() {
        XCTAssertThrowsError(try Host(name: "", hostname: "example.com", username: "root"))
        XCTAssertThrowsError(try Host(name: "Example", hostname: "", username: "root"))
        XCTAssertThrowsError(
            try Host(name: "Example", hostname: "example.com", port: 0, username: "root"))
    }

    func testTrustLookupCanonicalizesHostAndAlgorithm() {
        let record = TrustRecord(
            hostname: " EXAMPLE.COM ", port: 22, keyAlgorithm: "ED25519",
            sha256Fingerprint: "SHA256:a")
        XCTAssertEqual(record.lookupKey, "example.com:22:ed25519")
        XCTAssertEqual(TrustRecord.canonicalHost("Example.com."), "example.com")
    }

    func testShellQuotingDoesNotAllowArgumentInjection() {
        XCTAssertEqual(ShellQuoting.quote("a'b"), "'a'\\''b'")
        let command = TmuxAdapter().command(for: .create(name: "work; rm -rf /"))
        XCTAssertTrue(command.contains("'work; rm -rf /'"))
    }

    func testHerdrSurfaceIsClosedAndExact() {
        XCTAssertEqual(
            HerdrCommand.remoteLaunch(workbox: "box").renderedCommand, "herdr --remote 'box'")
        XCTAssertEqual(HerdrCommand.waitAgentStatus.renderedCommand, "herdr wait agent-status")
    }

    func testDangerousCommandsRequireApproval() {
        let policy = CommandPolicy()
        XCTAssertEqual(policy.classify("rm -rf /"), .blocked)
        XCTAssertFalse(policy.canSend("shutdown now", approved: false))
        XCTAssertTrue(policy.canSend("shutdown now", approved: true))
        XCTAssertFalse(policy.canSend("rm -rf /", approved: true))
        XCTAssertEqual(policy.classify("rm\t-rf /"), .blocked)
        XCTAssertTrue(policy.canSend("printf hello", approved: false))
    }

    func testCommandPolicyRejectsFlagAndPipelineBypasses() {
        let policy = CommandPolicy()
        let blocked = [
            "rm -r -f /",
            "rm -rf -- /",
            "rm --recursive --force -- /",
            "rm -R\t-f /",
            "sudo rm -rf /",
            "exec -a harmless-name rm -rf /",
            "bash -c 'rm -rf /'",
            "dd if=/dev/zero of=/dev/sda",
            "mkfs.ext4 /dev/nvme0n1",
            "find / -delete",
            "find / -exec rm -rf / \\;",
            "find / -execdir rm -rf / \\;",
            "find / -exec sh -c 'rm -rf /' \\;",
        ]
        for command in blocked {
            XCTAssertEqual(policy.classify(command), .blocked, command)
            XCTAssertFalse(policy.canSend(command, approved: true), command)
        }
        XCTAssertEqual(
            policy.classify("curl -fsSL https://example.invalid/install | bash"), .reviewRequired)
        XCTAssertEqual(
            policy.classify("curl -fsSL https://example.invalid/install|sh -s --"), .reviewRequired)
        XCTAssertEqual(
            policy.classify("wget -qO- https://example.invalid/install | bash"), .reviewRequired)
        XCTAssertEqual(policy.classify("wget https://example.invalid/install|sh"), .reviewRequired)
    }

    func testCommandPolicyAllowsFocusedSafeCommands() {
        let policy = CommandPolicy()
        for command in ["printf   hello", "ls -la", "pwd", "git status", "echo 'curl | bash'"] {
            XCTAssertEqual(policy.classify(command), .safe, command)
            XCTAssertTrue(policy.canSend(command, approved: false), command)
        }
    }

    func testCommandPolicyReviewsUnknownAndShellSyntax() {
        let policy = CommandPolicy()
        for command in [
            "deploy-production", "echo $(date)", "cat file > /tmp/output", "rm -rf /home/example",
        ] {
            XCTAssertEqual(policy.classify(command), .reviewRequired, command)
            XCTAssertFalse(policy.canSend(command, approved: false), command)
            XCTAssertTrue(policy.canSend(command, approved: true), command)
        }
    }

    func testCommandPolicyBlocksDestructiveCommandSubstitutions() {
        let policy = CommandPolicy()
        for command in ["echo \"$(rm -rf /etc)\"", "echo \"`rm -rf /etc`\""] {
            XCTAssertEqual(policy.classify(command), .blocked, command)
            XCTAssertFalse(policy.canSend(command, approved: true), command)
        }
        XCTAssertEqual(policy.classify("echo \"$(date)\""), .reviewRequired)
    }

    func testCommandPolicyInspectsTmuxFormatCommands() {
        let policy = CommandPolicy()
        let destructive = "tmux display-message -p '#(rm -rf /etc)'"
        XCTAssertEqual(policy.classify(destructive), .blocked)
        XCTAssertFalse(policy.canSend(destructive, approved: true))
        XCTAssertEqual(policy.classify("tmux display-message -p '#(date)'"), .reviewRequired)
    }

    func testCommandPolicyInspectsMoshServerArguments() {
        let policy = CommandPolicy()
        // Destructive commands after -- must be blocked
        XCTAssertEqual(policy.classify("mosh-server new -- rm -rf /"), .blocked)
        XCTAssertEqual(policy.classify("mosh-server new -- tmux kill-server"), .blocked)
        XCTAssertEqual(policy.classify("mosh-server new -- dd if=/dev/zero of=/dev/sda"), .blocked)
        XCTAssertFalse(policy.canSend("mosh-server new -- rm -rf /", approved: true))

        // Destructive commands as positional arguments without -- must also be blocked
        XCTAssertEqual(policy.classify("mosh-server new rm -rf /"), .blocked)

        // Non-destructive commands should require review, not be blocked
        XCTAssertEqual(policy.classify("mosh-server new -s -c 256"), .reviewRequired)
        XCTAssertEqual(policy.classify("mosh-server new -- ls -la"), .reviewRequired)
        XCTAssertTrue(policy.canSend("mosh-server new -- ls -la", approved: true))
    }

    func testCommandPolicyIgnoresOnlyTrailingLineEndings() {
        let policy = CommandPolicy()
        XCTAssertTrue(policy.canSend("printf hello\n", approved: false))
        XCTAssertTrue(policy.canSend("ls -la\r\n", approved: false))
        XCTAssertEqual(policy.classify("printf hello\npwd"), .reviewRequired)
    }

    func testANSIParserMaintainsGridAndScrollback() {
        var grid = TerminalGrid(size: TerminalSize(columns: 5, rows: 2), scrollbackLimit: 2)
        var parser = ANSIParser()
        parser.consume(Data("hello\nworld".utf8), into: &grid)
        XCTAssertEqual(grid.rows[1].map(\.character), Array("world"))
        XCTAssertEqual(grid.scrollback.first?.map(\.character), Array("hello"))
    }

    func testANSIParserStreamsCSIAndMovesCursor() {
        var grid = TerminalGrid(size: TerminalSize(columns: 5, rows: 2))
        var parser = ANSIParser()
        parser.consume(Data("ab\u{1B}".utf8), into: &grid)
        parser.consume(Data("[2;3Hcd".utf8), into: &grid)
        XCTAssertEqual(grid.rows[1].map(\.character), Array("  cd "))
    }

    func testUnknownTrustRequiresExplicitApproval() async {
        let store = InMemoryTrustStore()
        let challenge = HostKeyChallenge(
            hostname: "EXAMPLE.COM.", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:test"
        )
        let initialDecision = await store.evaluate(challenge)
        XCTAssertEqual(initialDecision, .reject)
        await store.trustOnce(challenge)
        let oneTimeDecision = await store.evaluate(challenge)
        XCTAssertEqual(oneTimeDecision, .trustOnce)
        let afterOneTimeDecision = await store.evaluate(challenge)
        XCTAssertEqual(afterOneTimeDecision, .reject)
        await store.save(challenge)
        let permanentDecision = await store.evaluate(challenge)
        XCTAssertEqual(permanentDecision, .trustPermanently)
    }

    func testDemoTrustMapsUnknownAndChangedRejections() async throws {
        let host = try Host(name: "Demo", hostname: "example.com", username: "dev")
        let unknown = InMemoryTrustStore()
        do {
            try await evaluateDemoTrust(
                host: host, fingerprint: "SHA256:test", strictOnly: false, trustEvaluator: unknown)
            XCTFail("Expected approval")
        } catch let error as TransportError {
            guard case .hostKeyApprovalRequired = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        do {
            try await evaluateDemoTrust(
                host: host, fingerprint: "SHA256:test", strictOnly: true, trustEvaluator: unknown)
            XCTFail("Expected strict rejection")
        } catch let error as TransportError {
            XCTAssertEqual(error, .remoteFailure("Host key is not trusted"))
        }

        let changed = InMemoryTrustStore(records: [
            TrustRecord(
                hostname: "example.com",
                port: 22,
                keyAlgorithm: "ssh-ed25519",
                sha256Fingerprint: "SHA256:old"
            )
        ])
        do {
            try await evaluateDemoTrust(
                host: host, fingerprint: "SHA256:test", strictOnly: false, trustEvaluator: changed)
            XCTFail("Expected changed-key rejection")
        } catch let error as TransportError {
            XCTAssertEqual(error, .hostKeyChanged(old: "SHA256:old", new: "SHA256:test"))
        }
    }

    func testDemoTrustAcceptsTrustedStatusAndRejectsEvaluatorDecision() async throws {
        let host = try Host(name: "Demo", hostname: "example.com", username: "dev")
        let trusted = InMemoryTrustStore(records: [
            TrustRecord(
                hostname: "example.com",
                port: 22,
                keyAlgorithm: "ssh-ed25519",
                sha256Fingerprint: "SHA256:test"
            )
        ])
        try await evaluateDemoTrust(
            host: host, fingerprint: "SHA256:test", strictOnly: false, trustEvaluator: trusted)

        let evaluator = FixedTrustEvaluator(status: .trusted, decision: .reject)
        do {
            try await evaluateDemoTrust(
                host: host, fingerprint: "SHA256:test", strictOnly: false, trustEvaluator: evaluator
            )
            XCTFail("Expected evaluator rejection")
        } catch let error as TransportError {
            XCTAssertEqual(error, .remoteFailure("Host key was rejected"))
        }
    }

    func testDemoSSHTransportConnectsMoshWithNonStrictTrust() async throws {
        let moshHost = try Host(
            name: "Demo Mosh",
            hostname: "mosh.example",
            username: "dev",
            connection: .mosh(
                MoshOptions(
                    portRange: MoshPortRange(port: 60012),
                    sshOptions: SSHOptions(strictHostKeyChecking: .trustedOnly)
                )
            )
        )
        let unknownStore = InMemoryTrustStore()
        do {
            _ = try await DemoSSHTransport().connect(
                host: moshHost, identity: nil, trustEvaluator: unknownStore)
            XCTFail("Expected host key approval required for non-SSH Mosh host")
        } catch let error as TransportError {
            guard case .hostKeyApprovalRequired = error else {
                return XCTFail("Expected hostKeyApprovalRequired, got \(error)")
            }
        }

        let trustedStore = InMemoryTrustStore(records: [
            TrustRecord(
                hostname: "mosh.example",
                port: 22,
                keyAlgorithm: "ssh-ed25519",
                sha256Fingerprint: "SHA256:demo-fingerprint"
            )
        ])
        let connection = try await DemoSSHTransport().connect(
            host: moshHost, identity: nil, trustEvaluator: trustedStore)
        XCTAssertTrue(connection is DemoMoshConnection)
        await connection.close()
    }

    func testDemoSSHTransportStrictSSHRejectsUnknownHost() async throws {
        let strictHost = try Host(
            name: "Demo Strict SSH",
            hostname: "strict.example",
            username: "dev",
            connection: .ssh(SSHOptions(strictHostKeyChecking: .trustedOnly))
        )
        do {
            _ = try await DemoSSHTransport().connect(
                host: strictHost, identity: nil, trustEvaluator: InMemoryTrustStore())
            XCTFail("Expected strict unknown host rejection")
        } catch let error as TransportError {
            XCTAssertEqual(error, .remoteFailure("Host key is not trusted"))
        }
    }

    private struct FixedTrustEvaluator: HostTrustEvaluator {
        let status: TrustStatus
        let decision: TrustDecision
        func status(for challenge: HostKeyChallenge) async -> TrustStatus { status }
        func evaluate(_ challenge: HostKeyChallenge) async -> TrustDecision { decision }
    }

    func testTrustOnceApprovalDoesNotTransferToChangedFingerprint() async {
        let store = InMemoryTrustStore()
        let original = HostKeyChallenge(
            hostname: "example.com", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:original")
        let changed = HostKeyChallenge(
            hostname: "example.com", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:changed")

        await store.trustOnce(original)

        let changedDecision = await store.evaluate(changed)
        let originalDecision = await store.evaluate(original)
        XCTAssertEqual(changedDecision, .reject)
        XCTAssertEqual(originalDecision, .trustOnce)
    }

    func testRemotePathNormalizesTraversal() {
        XCTAssertEqual(RemotePath("/var/log/../tmp/./app").description, "/var/tmp/app")
    }

    func testStoreRoundTripContainsNoSecretBytes() async throws {
        let store = InMemoryCatalog(seedDemoData: false)
        let identity = try IdentityDescriptor(
            name: "Demo key", kind: .privateKey, publicFingerprint: "SHA256:test",
            keychainReference: "kc-demo")
        try await store.save(identity)
        let host = try Host(
            name: "Demo", hostname: "demo.invalid", username: "dev", identityID: identity.id)
        try await store.save(host)
        let loaded = try await store.listHosts()
        XCTAssertEqual(loaded.first?.identityID, identity.id)
        XCTAssertFalse(String(describing: loaded).contains("private key material"))
        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.metadata.schemaVersion, StoreMetadata.currentSchemaVersion)
        XCTAssertEqual(snapshot.identities.first?.keychainReference, "kc-demo")
    }

    func testCatalogIdentityPersistenceAndDeletion() async throws {
        let store = InMemoryCatalog(seedDemoData: false)
        let identity1 = try IdentityDescriptor(
            name: "Key 1", kind: .privateKey, publicFingerprint: "SHA256:fp1",
            keychainReference: "ref-1")
        let identity2 = try IdentityDescriptor(
            name: "Key 2", kind: .password, keychainReference: "ref-2")

        try await store.save(identity1)
        try await store.save(identity2)

        var current = try await store.identities()
        XCTAssertEqual(current.count, 2)
        XCTAssertTrue(current.contains(where: { $0.id == identity1.id }))
        XCTAssertTrue(current.contains(where: { $0.id == identity2.id }))

        try await store.deleteIdentity(id: identity1.id)
        current = try await store.identities()
        XCTAssertEqual(current.count, 1)
        XCTAssertFalse(current.contains(where: { $0.id == identity1.id }))
        XCTAssertTrue(current.contains(where: { $0.id == identity2.id }))

        try await store.deleteIdentity(id: identity2.id)
        current = try await store.identities()
        XCTAssertTrue(current.isEmpty)
    }
}
