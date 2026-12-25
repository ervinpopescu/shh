import XCTest

@testable import ShhCore

final class ShhCoreTests: XCTestCase {
    func testHostRejectsMissingRequiredFields() {
        XCTAssertThrowsError(try Host(name: "", hostname: "example.com", username: "root"))
        XCTAssertThrowsError(try Host(name: "Example", hostname: "", username: "root"))
        XCTAssertThrowsError(
            try Host(name: "Example", hostname: "example.com", port: 0, username: "root"))
    }

    func testHostFallbackEndpointsValidateAndRoundTripWithoutChangingPrimary() throws {
        let fallback = try SSHFallbackEndpoint(hostname: "backup.example.com", port: 2222)
        let paddedFallback = try SSHFallbackEndpoint(hostname: " backup.example.com \n", port: 2222)
        XCTAssertEqual(paddedFallback, fallback)
        XCTAssertEqual(paddedFallback.hostname, "backup.example.com")
        let host = try Host(name: "Example", hostname: "example.com", username: "root", fallbackEndpoints: [paddedFallback])
        let decoded = try JSONDecoder().decode(Host.self, from: JSONEncoder().encode(host))
        XCTAssertEqual(decoded.id, host.id)
        XCTAssertEqual(decoded.hostname, "example.com")
        XCTAssertEqual(decoded.port, 22)
        XCTAssertEqual(decoded.fallbackEndpoints, [fallback])
        XCTAssertThrowsError(try SSHFallbackEndpoint(hostname: "  ", port: 22))
        XCTAssertThrowsError(try SSHFallbackEndpoint(hostname: "backup.example.com", port: 0))
        XCTAssertThrowsError(try Host(name: "Duplicate", hostname: "EXAMPLE.com.", username: "root", fallbackEndpoints: [try SSHFallbackEndpoint(hostname: "example.COM", port: 22)]))
        XCTAssertThrowsError(try Host(name: "Duplicate", hostname: "example.com", username: "root", fallbackEndpoints: [fallback, try SSHFallbackEndpoint(hostname: "BACKUP.example.com.", port: 2222)]))
        XCTAssertThrowsError(try Host(name: "Mosh", hostname: "example.com", username: "root", connection: .mosh(MoshOptions()), fallbackEndpoints: [fallback]))
    }

    func testLegacyHostDecodesWithNoFallbackEndpoints() throws {
        let host = try Host(name: "Legacy", hostname: "example.com", username: "root")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object.removeValue(forKey: "fallbackEndpoints")
        let decoded = try JSONDecoder().decode(Host.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.fallbackEndpoints, [])
    }

    func testSSHRoutePolicyClassifiesOnlyTypedReachabilityFailures() {
        XCTAssertTrue(SSHRouteAttemptPolicy.mayRetry(TransportError.dnsFailure("host")))
        XCTAssertTrue(SSHRouteAttemptPolicy.mayRetry(TransportError.connectionRefused))
        XCTAssertTrue(SSHRouteAttemptPolicy.mayRetry(TransportError.networkUnavailable))
        XCTAssertTrue(SSHRouteAttemptPolicy.mayRetry(TransportError.timeout))
        XCTAssertFalse(SSHRouteAttemptPolicy.mayRetry(TransportError.authenticationRequired))
        XCTAssertFalse(SSHRouteAttemptPolicy.mayRetry(TransportError.hostKeyApprovalRequired(
            HostKeyChallenge(hostname: "host", port: 22, algorithm: "ed25519", fingerprint: "pin"))))
        XCTAssertFalse(SSHRouteAttemptPolicy.mayRetry(TransportError.fallbackHostKeyMismatch))
        XCTAssertFalse(SSHRouteAttemptPolicy.mayRetry(CancellationError()))
    }

    func testSSHRoutePolicyUsesFullRemainingDeadlineAfterAlternateAuthentication() async throws {
        let first = try SSHFallbackEndpoint(hostname: "first.example.com", port: 22)
        let second = try SSHFallbackEndpoint(hostname: "second.example.com", port: 22)
        let eligibility = RouteFallbackEligibility()
        let result = try await SSHRouteAttemptPolicy.connect(
            primaryHostname: "primary.example.com", primaryPort: 22,
            fallbacks: [first, second],
            fallbackPins: [HostKeyPin(algorithm: "ssh-ed25519", fingerprint: "pin")],
            totalBudget: 0.8,
            fallbackEligible: { eligibility.isEligible }
        ) { endpoint, _, _ in
            if endpoint.hostname == "primary.example.com" {
                throw TransportError.connectionRefused
            }
            eligibility.disable()
            try await Task.sleep(nanoseconds: 500_000_000)
            return endpoint.hostname
        }
        XCTAssertEqual(result.endpoint, first)
    }

    func testSSHRoutePolicyUsesFullDeadlineAfterFallbackBecomesIneligible() async throws {
        let fallback = try SSHFallbackEndpoint(hostname: "backup.example.com", port: 22)
        let result = try await SSHRouteAttemptPolicy.connect(
            primaryHostname: "primary.example.com",
            primaryPort: 22,
            fallbacks: [fallback],
            fallbackPins: [HostKeyPin(algorithm: "ssh-ed25519", fingerprint: "SHA256:pin")],
            totalBudget: 0.6,
            fallbackEligible: { false }
        ) { endpoint, _, _ in
            try await Task.sleep(nanoseconds: 360_000_000)
            return endpoint.hostname
        }
        XCTAssertEqual(result.value, "primary.example.com")
    }

    func testSSHRoutePolicyUsesOrderedRoutesAndOneBudgetOnlyWithPrimaryPin() async throws {
        let fallback = try SSHFallbackEndpoint(hostname: "backup.example.com", port: 2222)
        let pin = HostKeyPin(algorithm: "ssh-ed25519", fingerprint: "SHA256:pin")
        let seen = RouteAttemptRecorder()
        let result = try await SSHRouteAttemptPolicy.connect(
            primaryHostname: "primary.example.com", primaryPort: 22,
            fallbacks: [fallback], fallbackPins: [pin], totalBudget: 1.0
        ) { endpoint, remaining, expectedPins in
            await seen.append(endpoint.id, remaining, expectedPins)
            if endpoint.hostname == "primary.example.com" { throw TransportError.connectionRefused }
            return "connected"
        }
        XCTAssertEqual(result.value, "connected")
        let routes = await seen.routes
        XCTAssertEqual(routes, ["primary.example.com:22", fallback.id])
        let values = await seen.values
        XCTAssertNil(values.first?.pin)
        XCTAssertEqual(values.last?.pin, [pin])
        XCTAssertTrue(values.allSatisfy { $0.remaining < 1.0 })

        let primaryOnly = RouteAttemptRecorder()
        do {
            _ = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: "primary.example.com", primaryPort: 22,
                fallbacks: [fallback], fallbackPins: [], totalBudget: 1.0
            ) { endpoint, _, _ in
                await primaryOnly.append(endpoint.id, 0, nil)
                throw TransportError.connectionRefused
            } as (value: String, endpoint: SSHFallbackEndpoint)
            XCTFail("Expected primary failure")
        } catch { XCTAssertEqual(error as? TransportError, .connectionRefused) }
        let primaryRoutes = await primaryOnly.routes
        XCTAssertEqual(primaryRoutes, ["primary.example.com:22"])
    }

    func testSSHRoutePolicyNonpositiveBudgetAttemptsOnlyPrimaryWithoutTimer() async throws {
        let fallback = try SSHFallbackEndpoint(hostname: "backup.example.com", port: 2222)
        let pin = HostKeyPin(algorithm: "ssh-ed25519", fingerprint: "SHA256:pin")
        for budget: TimeInterval in [0, -1] {
            let seen = RouteAttemptRecorder()
            let result = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: "primary.example.com", primaryPort: 22,
                fallbacks: [fallback], fallbackPins: [pin], totalBudget: budget
            ) { endpoint, attemptBudget, _ in
                await seen.append(endpoint.id, attemptBudget, nil)
                return "primary"
            }
            XCTAssertEqual(result.endpoint.hostname, "primary.example.com")
            let routes = await seen.routes
            XCTAssertEqual(routes, ["primary.example.com:22"])
        }
    }

    func testSSHRoutePolicyDiscardsSuccessThatLosesToTotalDeadline() async throws {
        let discarded = RouteAttemptRecorder()
        do {
            _ = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: "primary.example.com", primaryPort: 22,
                fallbacks: [], fallbackPins: [], totalBudget: 0.02,
                discard: { _ in await discarded.markDiscarded() }
            ) { _, _, _ in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.04) {
                        continuation.resume(returning: "late")
                    }
                }
            } as (value: String, endpoint: SSHFallbackEndpoint)
            XCTFail("Late success must not escape the total deadline")
        } catch { XCTAssertEqual(error as? TransportError, .timeout) }
        let wasDiscarded = await discarded.wasDiscarded
        XCTAssertTrue(wasDiscarded)
    }

    func testSSHRoutePolicyKeepsPrimaryOnlyWhenFallbackDisabled() async throws {
        let fallback = try SSHFallbackEndpoint(hostname: "backup.example.com", port: 22)
        let attempts = RouteAttemptRecorder()
        do {
            _ = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: "primary.example.com", primaryPort: 22,
                fallbacks: [fallback],
                fallbackPins: [HostKeyPin(algorithm: "ssh-ed25519", fingerprint: "pin")],
                totalBudget: 1, fallbackEnabled: false
            ) { endpoint, _, _ in
                await attempts.append(endpoint.id, 0, nil)
                throw TransportError.connectionRefused
            } as (value: String, endpoint: SSHFallbackEndpoint)
            XCTFail("Expected primary failure")
        } catch { XCTAssertEqual(error as? TransportError, .connectionRefused) }
        let routes = await attempts.routes
        XCTAssertEqual(routes, ["primary.example.com:22"])
    }

    func testSSHRoutePolicyUsesFiniteDeadlineForNonfiniteBudget() async throws {
        for budget in [Double.infinity, Double.nan] {
            let result = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: "primary.example.com", primaryPort: 22,
                fallbacks: [], fallbackPins: [], totalBudget: budget
            ) { _, attemptBudget, _ in
                XCTAssertTrue(attemptBudget.isFinite && attemptBudget > 0)
                return "primary"
            }
            XCTAssertEqual(result.value, "primary")
        }
    }

    func testSSHRoutePolicyPreservesHardFailureNearAttemptDeadline() async throws {
        let fallback = try SSHFallbackEndpoint(hostname: "backup.example.com", port: 22)
        let attempts = RouteAttemptRecorder()
        do {
            _ = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: "primary.example.com", primaryPort: 22,
                fallbacks: [fallback],
                fallbackPins: [HostKeyPin(algorithm: "ssh-ed25519", fingerprint: "pin")],
                totalBudget: 0.08
            ) { endpoint, _, _ in
                await attempts.append(endpoint.id, 0, nil)
                if endpoint.hostname == "primary.example.com" {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    throw TransportError.fallbackHostKeyMismatch
                }
                return "unexpected"
            } as (value: String, endpoint: SSHFallbackEndpoint)
            XCTFail("Expected host-key failure")
        } catch { XCTAssertEqual(error as? TransportError, .fallbackHostKeyMismatch) }
        let routes = await attempts.routes
        XCTAssertEqual(routes, ["primary.example.com:22"])
    }

    func testSSHRoutePolicyPreservesAttemptCancellationWithoutWaitingOrRetrying() async throws {
        let fallback = try SSHFallbackEndpoint(hostname: "backup.example.com", port: 22)
        for cancellationError in [TransportError.cancelled as Error, CancellationError() as Error] {
            let attempts = RouteAttemptRecorder()
            let started = Date()
            do {
                _ = try await SSHRouteAttemptPolicy.connect(
                    primaryHostname: "primary.example.com", primaryPort: 22,
                    fallbacks: [fallback],
                    fallbackPins: [HostKeyPin(algorithm: "ssh-ed25519", fingerprint: "pin")],
                    totalBudget: 2.0
                ) { endpoint, _, _ in
                    await attempts.append(endpoint.id, 0, nil)
                    throw cancellationError
                } as (value: String, endpoint: SSHFallbackEndpoint)
                XCTFail("Expected cancellation")
            } catch {
                XCTAssertEqual(error as? TransportError, .cancelled)
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
            let routes = await attempts.routes
            XCTAssertEqual(routes, ["primary.example.com:22"])
        }
    }

    func testSSHRoutePolicyBoundsTotalAttemptTime() async throws {
        let started = Date()
        do {
            _ = try await SSHRouteAttemptPolicy.connect(
                primaryHostname: "primary.example.com", primaryPort: 22,
                fallbacks: [], fallbackPins: [], totalBudget: 0.02
            ) { _, _, _ in
                try await Task.sleep(nanoseconds: 200_000_000)
                return "late"
            } as (value: String, endpoint: SSHFallbackEndpoint)
            XCTFail("Expected timeout")
        } catch { XCTAssertEqual(error as? TransportError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.15)
    }

    func testPermanentTrustPinsIncludeEveryStoredPrimaryAlgorithm() async {
        let store = InMemoryTrustStore(records: [
            TrustRecord(hostname: "primary.example.com.", port: 22,
                keyAlgorithm: "SSH-ED25519", sha256Fingerprint: "SHA256:primary"),
            TrustRecord(hostname: "primary.example.com", port: 22,
                keyAlgorithm: "SSH-RSA", sha256Fingerprint: "SHA256:rsa")
        ])
        let pins = await store.permanentPins(hostname: "PRIMARY.example.com", port: 22)
        XCTAssertEqual(pins.count, 2)
        XCTAssertTrue(pins.contains(HostKeyPin(
            algorithm: "ssh-ed25519", fingerprint: "SHA256:primary")))
        XCTAssertTrue(pins.contains(HostKeyPin(
            algorithm: "ssh-rsa", fingerprint: "SHA256:rsa")))
        let emptyStore = InMemoryTrustStore()
        let missingPin = await emptyStore.permanentPin(hostname: "primary.example.com", port: 22)
        XCTAssertNil(missingPin)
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

private final class RouteFallbackEligibility: @unchecked Sendable {
    private let lock = NSLock()
    private var eligible = true
    var isEligible: Bool { lock.withLock { eligible } }
    func disable() { lock.withLock { eligible = false } }
}

private actor RouteAttemptRecorder {
    struct Value: Sendable {
        let remaining: TimeInterval
        let pin: [HostKeyPin]?
    }
    private(set) var routes: [String] = []
    private(set) var values: [Value] = []
    private(set) var wasDiscarded = false
    func markDiscarded() { wasDiscarded = true }
    func append(_ route: String, _ remaining: TimeInterval, _ pin: [HostKeyPin]?) {
        routes.append(route)
        values.append(Value(remaining: remaining, pin: pin))
    }
}
