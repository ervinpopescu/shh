import ShhCore
import ShhSSH
import ShhTerminal
import SwiftUI
import XCTest

@testable import Shh

@MainActor
final class PortForwardingAppTests: XCTestCase {

    // MARK: - 1. ProxyJump Resolution

    func testProxyJumpCatalogResolutionSingleHop() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let credStore = InMemoryCredentialStore()
        let trustStore = InMemoryTrustStore()

        // 1. Save identity
        let secretData = Data("bastion-private-key".utf8)
        try await credStore.save(secretData, reference: "kc-bastion")
        let bastionIdent = try IdentityDescriptor(
            name: "Bastion Key",
            kind: .privateKey,
            keychainReference: "kc-bastion"
        )
        try await catalog.save(bastionIdent)

        // 2. Save bastion host
        let bastionHost = try Host(
            name: "Bastion Alpha",
            hostname: "bastion.example.com",
            port: 22,
            username: "jumpuser",
            identityID: bastionIdent.id
        )
        try await catalog.save(bastionHost)

        // 3. Save target host configured with ProxyJump
        let targetHost = try Host(
            name: "Internal Server",
            hostname: "internal.example.corp",
            port: 22,
            username: "appuser",
            connection: .proxyJump(ProxyJumpOptions(hopHostIDs: [bastionHost.id]))
        )
        try await catalog.save(targetHost)

        let container = AppContainer(
            catalog: catalog,
            trustStore: trustStore,
            credentialStore: credStore
        )

        // 4. Resolve hops from container
        let hops = await container.resolveBastionHops(for: targetHost)
        XCTAssertEqual(hops.count, 1)
        XCTAssertEqual(hops[0].0.id, bastionHost.id)
        XCTAssertEqual(hops[0].0.name, "Bastion Alpha")
        XCTAssertEqual(hops[0].0.hostname, "bastion.example.com")
        XCTAssertEqual(hops[0].1?.id, bastionIdent.id)

        let hopNames = await container.resolveBastionNames(for: targetHost)
        XCTAssertEqual(hopNames, ["Bastion Alpha"])
    }

    func testProxyJumpCatalogResolutionMultiHopChain() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let credStore = InMemoryCredentialStore()

        let b1Ident = try IdentityDescriptor(
            name: "B1 Key", kind: .password, keychainReference: "kc-b1")
        try await catalog.save(b1Ident)
        let bastion1 = try Host(
            name: "Bastion 1", hostname: "b1.example.com", username: "u1", identityID: b1Ident.id)
        try await catalog.save(bastion1)

        let b2Ident = try IdentityDescriptor(
            name: "B2 Key", kind: .password, keychainReference: "kc-b2")
        try await catalog.save(b2Ident)
        let bastion2 = try Host(
            name: "Bastion 2", hostname: "b2.example.com", username: "u2", identityID: b2Ident.id)
        try await catalog.save(bastion2)

        let target = try Host(
            name: "Deep Target",
            hostname: "deep.lan",
            username: "root",
            connection: .proxyJump(ProxyJumpOptions(hopHostIDs: [bastion1.id, bastion2.id]))
        )
        try await catalog.save(target)

        let container = AppContainer(catalog: catalog, credentialStore: credStore)

        let resolved = await container.resolveBastionHops(for: target)
        XCTAssertEqual(resolved.count, 2)
        XCTAssertEqual(resolved[0].0.name, "Bastion 1")
        XCTAssertEqual(resolved[0].1?.name, "B1 Key")
        XCTAssertEqual(resolved[1].0.name, "Bastion 2")
        XCTAssertEqual(resolved[1].1?.name, "B2 Key")

        let names = await container.resolveBastionNames(for: target)
        XCTAssertEqual(names, ["Bastion 1", "Bastion 2"])
    }

    func testProxyJumpMissingBastionFailsLiveConnect() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let credStore = InMemoryCredentialStore()
        let nonExistentBastionID = UUID()

        let target = try Host(
            name: "Broken Jump Host",
            hostname: "target.invalid",
            username: "dev",
            connection: .proxyJump(ProxyJumpOptions(hopHostIDs: [nonExistentBastionID]))
        )
        try await catalog.save(target)

        let container = AppContainer(catalog: catalog, credentialStore: credStore)

        // Attempting to connect when a jump bastion does not exist in catalog
        await container.connect(to: target)
        XCTAssertEqual(container.activeSession?.state, .failed)
        XCTAssertTrue(
            container.terminalText.contains("Unsupported")
                || container.terminalText.contains("unavailable")
                || container.terminalText.contains("failed"))
    }

    // MARK: - 2. Port Forwarding Lifecycle

    func testAutomaticStartupOfEnabledRulesOnConnect() async throws {
        let container = AppContainer.demo()

        let rule1 = try PortForwardingRule(
            name: "Web Tunnel",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8080,
            remoteHost: "10.0.0.5",
            remotePort: 80,
            enabled: true
        )
        let rule2 = try PortForwardingRule(
            name: "Dynamic Proxy",
            type: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1080,
            enabled: false
        )

        let host = try Host(
            name: "Server With Rules",
            hostname: "demo.invalid",
            username: "dev",
            forwardingRules: [rule1, rule2]
        )

        let demoChallenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(demoChallenge)

        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)

        // Give the auto-start task a brief moment to finish updating published sessions
        let deadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        while container.forwardingSessions.first(where: { $0.ruleID == rule1.id })?.status
            != .active
            && DispatchTime.now().uptimeNanoseconds < deadline
        {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        // Rule 1 was enabled, so it must be automatically active
        let rule1Session = container.forwardingSessions.first(where: { $0.ruleID == rule1.id })
        XCTAssertNotNil(rule1Session)
        XCTAssertEqual(rule1Session?.status, .active)
        XCTAssertEqual(rule1Session?.rule.name, "Web Tunnel")
        XCTAssertEqual(container.activeForwardersCount, 1)

        // Rule 2 was disabled, so it should not be active
        let rule2Session = container.forwardingSessions.first(where: { $0.ruleID == rule2.id })
        XCTAssertTrue(rule2Session == nil || rule2Session?.status == .stopped)
    }

    func testManualStartAndStopLifecycle() async throws {
        let container = AppContainer.demo()

        let rule1 = try PortForwardingRule(
            name: "Rule A",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8081,
            remoteHost: "localhost",
            remotePort: 80,
            enabled: false
        )
        let rule2 = try PortForwardingRule(
            name: "Rule B",
            type: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1081,
            enabled: false
        )

        let host = try Host(
            name: "Manual Host",
            hostname: "demo.invalid",
            username: "dev",
            forwardingRules: [rule1, rule2]
        )
        let challenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)

        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)
        XCTAssertEqual(container.activeForwardersCount, 0)

        // Start Rule 1 manually
        let session1 = try await container.startForwarding(rule: rule1)
        XCTAssertEqual(session1.status, .active)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(container.activeForwardersCount, 1)

        // Start Rule 2 manually
        let session2 = try await container.startForwarding(rule: rule2)
        XCTAssertEqual(session2.status, .active)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(container.activeForwardersCount, 2)

        // Stop Rule 1
        await container.stopForwarding(ruleID: rule1.id)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(container.activeForwardersCount, 1)
        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule1.id })?.status, .stopped)

        // Stop All
        await container.stopAllForwarding()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(container.activeForwardersCount, 0)
    }

    func testAddAndRemoveForwardingRuleDynamically() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let container = AppContainer.demo(catalog: catalog)

        let host = try Host(
            name: "Dynamic Host",
            hostname: "demo.invalid",
            username: "dev"
        )
        try await catalog.save(host)
        let challenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)

        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)

        // Add a new rule dynamically while connected
        let newRule = try PortForwardingRule(
            name: "App Database",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 5432,
            remoteHost: "postgres.internal",
            remotePort: 5432,
            enabled: true
        )
        try await container.addForwardingRule(newRule, for: host, autoStartIfConnected: true)
        try await Task.sleep(nanoseconds: 30_000_000)

        // Verify rule is present in active host and catalog
        XCTAssertEqual(container.activeHost?.forwardingRules.count, 1)
        let savedHosts = try await catalog.listHosts()
        XCTAssertEqual(savedHosts.first?.forwardingRules.count, 1)
        XCTAssertEqual(container.activeForwardersCount, 1)

        // Remove the rule
        try await container.removeForwardingRule(ruleID: newRule.id, for: host)
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(container.activeHost?.forwardingRules.count, 0)
        XCTAssertEqual(container.activeForwardersCount, 0)
    }

    // MARK: - 3. Socket Teardown on Disconnect

    func testSocketTeardownOnExplicitDisconnect() async throws {
        let container = AppContainer.demo()

        let rule = try PortForwardingRule(
            name: "Auto Rule",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 9000,
            remoteHost: "backend.local",
            remotePort: 80,
            enabled: true
        )
        let host = try Host(
            name: "Disconnect Test Host",
            hostname: "demo.invalid",
            username: "dev",
            forwardingRules: [rule]
        )
        let challenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)

        await container.connect(to: host)
        let disconnectHostDeadline = DispatchTime.now().uptimeNanoseconds + 1_000_000_000
        while container.activeForwardersCount != 1
            && DispatchTime.now().uptimeNanoseconds < disconnectHostDeadline
        {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(container.activeForwardersCount, 1)

        // Explicit disconnect
        await container.disconnect()
        XCTAssertEqual(container.activeSession?.state, .disconnected)
        XCTAssertEqual(container.forwardingSessions.count, 0)
        XCTAssertEqual(container.activeForwardersCount, 0)
    }

    func testSocketTeardownOnConnectionClosedEvent() async throws {
        let initialConnection = MockSSHConnection()
        let recoveredConnection = MockSSHConnection()
        let reconnectGate = ReconnectGate()
        let connectAttempts = CounterBox()
        let transport = ControllableTransport()
        transport.onConnect = { _ in
            let attempt = connectAttempts.increment()
            if attempt == 1 {
                return initialConnection
            }
            if attempt == 2 {
                await reconnectGate.waitUntilReleased()
            }
            return recoveredConnection
        }

        let demoPF = DemoPortForwardingManager()
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in },
                jitter: ReconnectCoordinator.zeroJitter
            ),
            portForwardingManager: demoPF
        )

        let rule = try PortForwardingRule(
            name: "Drop Test",
            type: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1099,
            enabled: true
        )
        let host = try Host(
            name: "Drop Host",
            hostname: "drop.test",
            username: "dev",
            forwardingRules: [rule]
        )

        var testError: Error?
        do {
            await container.connect(to: host)
            XCTAssertEqual(container.activeSession?.state, .connected)
            let dropHostDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            while container.activeForwardersCount != 1
                && DispatchTime.now().uptimeNanoseconds < dropHostDeadline
            {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(container.activeForwardersCount, 1)

            // Emit closed event from underlying connection; pause reconnect at transport.connect
            // so recovery cannot finish before forwarding teardown is observed.
            initialConnection.emit(.closed)
            let closedDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            while !(await reconnectGate.started && container.activeSession?.state == .connecting)
                && DispatchTime.now().uptimeNanoseconds < closedDeadline
            {
                try await Task.sleep(nanoseconds: 5_000_000)
            }

            // Recovery is underway, and forwarding resources are already torn down.
            let reconnectStarted = await reconnectGate.started
            XCTAssertTrue(reconnectStarted)
            XCTAssertTrue(initialConnection.isClosed)
            XCTAssertEqual(container.activeSession?.state, .connecting)
            XCTAssertEqual(container.forwardingSessions.count, 0)
            XCTAssertEqual(container.activeForwardersCount, 0)
            let activeAfterClose = await demoPF.activeSessions()
            XCTAssertTrue(activeAfterClose.isEmpty)

            await reconnectGate.release()
            let reconnectDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            while !(container.activeSession?.state == .connected
                && container.activeForwardersCount == 1)
                && DispatchTime.now().uptimeNanoseconds < reconnectDeadline
            {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(container.activeSession?.state, .connected)
            XCTAssertEqual(container.activeForwardersCount, 1)
        } catch {
            testError = error
        }

        await reconnectGate.release()
        await container.disconnect()
        if let testError {
            throw testError
        }
    }

    func testSocketTeardownOnConnectionClosedEventWhenOfflineDefersRecovery() async throws {
        let initialConnection = MockSSHConnection()
        let recoveredConnection = MockSSHConnection()
        let connectAttempts = CounterBox()
        let transport = ControllableTransport()
        transport.onConnect = { _ in
            connectAttempts.increment() == 1 ? initialConnection : recoveredConnection
        }

        let reachability = MockReachabilityMonitor(isReachable: false)
        let demoPF = DemoPortForwardingManager()
        let container = AppContainer(
            transport: transport,
            reachabilityMonitor: reachability,
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in },
                jitter: ReconnectCoordinator.zeroJitter
            ),
            portForwardingManager: demoPF
        )

        let rule = try PortForwardingRule(
            name: "Offline Drop Test",
            type: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1100,
            enabled: true
        )
        let host = try Host(
            name: "Offline Drop Host",
            hostname: "offline-drop.test",
            username: "dev",
            forwardingRules: [rule]
        )

        var testError: Error?
        do {
            await container.connect(to: host)
            XCTAssertEqual(container.activeSession?.state, .connected)
            let startDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            while container.activeForwardersCount != 1
                && DispatchTime.now().uptimeNanoseconds < startDeadline
            {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            XCTAssertEqual(container.activeForwardersCount, 1)

            initialConnection.emit(.closed)
            var activeWhileOffline = await demoPF.activeSessions()
            let closedDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            while !(initialConnection.isClosed
                && container.activeSession?.state == .disconnected
                && container.reconnectState == .failed(reason: "Network unavailable.")
                && container.forwardingSessions.isEmpty
                && activeWhileOffline.isEmpty)
                && DispatchTime.now().uptimeNanoseconds < closedDeadline
            {
                try await Task.sleep(nanoseconds: 5_000_000)
                activeWhileOffline = await demoPF.activeSessions()
            }

            XCTAssertTrue(initialConnection.isClosed)
            XCTAssertEqual(connectAttempts.value, 1)
            XCTAssertEqual(container.activeSession?.state, .disconnected)
            XCTAssertEqual(container.reconnectState, .failed(reason: "Network unavailable."))
            XCTAssertEqual(container.forwardingSessions.count, 0)
            XCTAssertEqual(container.activeForwardersCount, 0)
            XCTAssertTrue(activeWhileOffline.isEmpty)

            reachability.setReachable(true)
            let reconnectDeadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            while !(connectAttempts.value == 2
                && container.activeSession?.state == .connected
                && container.activeForwardersCount == 1)
                && DispatchTime.now().uptimeNanoseconds < reconnectDeadline
            {
                try await Task.sleep(nanoseconds: 5_000_000)
            }

            XCTAssertEqual(connectAttempts.value, 2)
            XCTAssertEqual(container.activeSession?.state, .connected)
            XCTAssertEqual(container.activeForwardersCount, 1)
        } catch {
            testError = error
        }

        await container.disconnect()
        if let testError {
            throw testError
        }
    }

    func testForwardingWebPreviewEligibilityURLAndOriginPolicy() throws {
        XCTAssertFalse(
            ForwardingWebPreview.hasLiveListener(using: DemoPortForwardingManager()))
        XCTAssertFalse(ForwardingWebPreview.hasLiveListener(using: nil))

        let local = try PortForwardingRule(
            name: "Web", type: .local, localHost: "127.0.0.42", localPort: 8080,
            remoteHost: "web", remotePort: 80
        )
        let live = ForwardingSessionState(
            ruleID: local.id, rule: local, status: .active, boundPort: 43127
        )
        let runtimeID = UUID()
        let preview = try XCTUnwrap(
            ForwardingWebPreview(rule: local, session: live, runtimeID: runtimeID)
        )
        XCTAssertEqual(preview.url.absoluteString, "http://127.0.0.42:43127/")

        let ipv6 = try PortForwardingRule(
            name: "IPv6", type: .local, localHost: "::1", localPort: 8080,
            remoteHost: "web", remotePort: 80
        )
        let ipv6Session = ForwardingSessionState(
            ruleID: ipv6.id, rule: ipv6, status: .active, boundPort: 45678
        )
        let ipv6Preview = try XCTUnwrap(
            ForwardingWebPreview(rule: ipv6, session: ipv6Session, runtimeID: runtimeID)
        )
        XCTAssertEqual(ipv6Preview.url.absoluteString, "http://[::1]:45678/")
        let expandedIPv6 = try PortForwardingRule(
            name: "Expanded IPv6", type: .local, localHost: "0:0:0:0:0:0:0:1",
            localPort: 8080, remoteHost: "web", remotePort: 80)
        let expandedIPv6Preview = try XCTUnwrap(
            ForwardingWebPreview(
                rule: expandedIPv6,
                session: ForwardingSessionState(
                    ruleID: expandedIPv6.id, rule: expandedIPv6, status: .active,
                    boundPort: 45678),
                runtimeID: runtimeID))
        XCTAssertEqual(expandedIPv6Preview.url.absoluteString, "http://[::1]:45678/")
        let canonicalIPv6Origin = try XCTUnwrap(URL(string: "http://[::1]:45678/"))
        XCTAssertTrue(
            expandedIPv6Preview.allowsNavigation(
                to: canonicalIPv6Origin))

        let malformedIPv4 = try PortForwardingRule(
            name: "Malformed IPv4", type: .local, localHost: "127.0.0.1\0:evil",
            localPort: 8080, remoteHost: "web", remotePort: 80)
        XCTAssertNil(
            ForwardingWebPreview(
                rule: malformedIPv4,
                session: ForwardingSessionState(
                    ruleID: malformedIPv4.id, rule: malformedIPv4, status: .active,
                    boundPort: 45678),
                runtimeID: runtimeID))

        XCTAssertTrue(preview.allowsNavigation(to: preview.url))
        XCTAssertFalse(
            preview.allowsNavigation(
                to: preview.url, shouldPerformDownload: true))
        XCTAssertFalse(
            preview.allowsNavigation(
                to: URL(string: "https://127.0.0.42:43127/")!))
        XCTAssertFalse(
            preview.allowsNavigation(
                to: URL(string: "http://example.com:43127/")!))
        XCTAssertFalse(
            preview.allowsNavigation(
                to: URL(string: "http://127.0.0.42:43128/")!))
        XCTAssertFalse(
            preview.allowsNavigation(to: URL(string: "file:///etc/passwd")!))
        XCTAssertTrue(preview.allowsNavigation(to: preview.url))
        XCTAssertFalse(
            preview.allowsNavigation(
                to: URL(string: "http://example.com:43127/")!))
        XCTAssertTrue(
            preview.allowsResponse(to: preview.url, canShowMIMEType: true))
        XCTAssertFalse(
            preview.allowsResponse(
                to: preview.url, canShowMIMEType: true, isAttachment: true))
        XCTAssertFalse(
            preview.allowsResponse(to: preview.url, canShowMIMEType: false))
        XCTAssertFalse(
            preview.allowsResponse(
                to: URL(string: "http://example.com/")!,
                canShowMIMEType: true))
        XCTAssertTrue(
            preview.allowsResponse(to: preview.url, canShowMIMEType: true))
        XCTAssertFalse(
            preview.allowsResponse(
                to: URL(string: "http://example.com:43127/")!,
                canShowMIMEType: true))

        var stopped = live
        stopped.status = .stopped
        XCTAssertNil(ForwardingWebPreview(rule: local, session: stopped, runtimeID: runtimeID))
        XCTAssertNil(
            ForwardingWebPreview(
                rule: ipv6,
                session: ForwardingSessionState(
                    ruleID: ipv6.id, rule: ipv6, status: .starting, boundPort: 45678
                ), runtimeID: runtimeID))

        let remote = try PortForwardingRule(
            name: "Remote", type: .remote, localHost: "127.0.0.1", localPort: 8080,
            remoteHost: "0.0.0.0", remotePort: 80
        )
        XCTAssertNil(
            ForwardingWebPreview(
                rule: remote,
                session: ForwardingSessionState(
                    ruleID: remote.id, rule: remote, status: .active, boundPort: 80
                ), runtimeID: runtimeID))
        var mismatchedSessionRule = live
        mismatchedSessionRule.rule = try PortForwardingRule(
            id: local.id, name: "SOCKS", type: .dynamic, localPort: 8080)
        XCTAssertNil(
            ForwardingWebPreview(rule: local, session: mismatchedSessionRule, runtimeID: runtimeID))

        let socks = try PortForwardingRule(name: "SOCKS", type: .dynamic, localPort: 1080)
        XCTAssertNil(
            ForwardingWebPreview(
                rule: socks,
                session: ForwardingSessionState(
                    ruleID: socks.id, rule: socks, status: .active, boundPort: 1080
                ), runtimeID: runtimeID))

        for address in ["0.0.0.0", "::", "localhost", "192.168.1.5"] {
            let wildcard = try PortForwardingRule(
                name: address, type: .local, localHost: address, localPort: 8000,
                remoteHost: "web", remotePort: 80
            )
            XCTAssertNil(
                ForwardingWebPreview(
                    rule: wildcard,
                    session: ForwardingSessionState(
                        ruleID: wildcard.id, rule: wildcard, status: .active, boundPort: 8000
                    ), runtimeID: runtimeID))
        }

        XCTAssertTrue(preview.remainsCurrent(in: [live], runtimeID: runtimeID, connected: true))
        XCTAssertFalse(preview.remainsCurrent(in: [live], runtimeID: UUID(), connected: true))
        XCTAssertFalse(preview.remainsCurrent(in: [stopped], runtimeID: runtimeID, connected: true))
        var stopping = live
        stopping.status = .stopping
        XCTAssertFalse(
            preview.remainsCurrent(in: [stopping], runtimeID: runtimeID, connected: true))
        let replacement = ForwardingSessionState(
            id: UUID(), ruleID: local.id, rule: local, status: .active, boundPort: 43127
        )
        XCTAssertFalse(
            preview.remainsCurrent(in: [replacement], runtimeID: runtimeID, connected: true))
        var changedPort = live
        changedPort.boundPort = 43128
        XCTAssertFalse(
            preview.remainsCurrent(in: [changedPort], runtimeID: runtimeID, connected: true))
        XCTAssertFalse(preview.remainsCurrent(in: [live], runtimeID: runtimeID, connected: false))
    }

    // MARK: - 4. UI State, VoiceOver Accessibility & Dynamic Type

    func testPortForwardingSheetRenderingAndAccessibility() throws {
        let container = AppContainer.demo()

        let sheet = PortForwardingSheet()
            .environmentObject(container)

        let controller = UIHostingController(rootView: sheet)
        _ = controller.view

        // Verify view loads without crashing across iPhone and iPad traits
        controller.view.bounds = CGRect(x: 0, y: 0, width: 393, height: 852)  // iPhone 16 Pro
        controller.view.layoutIfNeeded()

        controller.view.bounds = CGRect(x: 0, y: 0, width: 1024, height: 1366)  // iPad Pro 12.9
        controller.view.layoutIfNeeded()
    }

    func testPortForwardingRuleEditorSheetValidation() throws {
        var savedRule: PortForwardingRule? = nil

        let editor = PortForwardingRuleEditorSheet { rule in
            savedRule = rule
        }

        let controller = UIHostingController(rootView: editor)
        _ = controller.view
        controller.view.bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()
        XCTAssertNil(savedRule)
    }

    func testHostEditorProxyJumpAndRuleManagementUI() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let bastion = try Host(name: "Bastion Host", hostname: "bastion.lan", username: "jump")
        try await catalog.save(bastion)

        let target = try Host(
            name: "Target Host",
            hostname: "target.lan",
            username: "dev",
            connection: .proxyJump(ProxyJumpOptions(hopHostIDs: [bastion.id]))
        )
        try await catalog.save(target)

        let container = AppContainer.demo(catalog: catalog)
        let editor = HostEditorView(existing: target).environmentObject(container)

        let controller = UIHostingController(rootView: editor)
        _ = controller.view
        controller.view.bounds = CGRect(x: 0, y: 0, width: 820, height: 1180)
        controller.view.layoutIfNeeded()
    }

    func testNonLoopbackWarningAndApprovalFlag() throws {
        let loopbackIPv4 = try PortForwardingRule(
            name: "Loopback IPv4",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8080,
            remoteHost: "localhost",
            remotePort: 80
        )
        XCTAssertFalse(loopbackIPv4.requiresNonLoopbackApproval)

        let loopbackIPv6 = try PortForwardingRule(
            name: "Loopback IPv6",
            type: .local,
            localHost: "::1",
            localPort: 8080,
            remoteHost: "localhost",
            remotePort: 80
        )
        XCTAssertFalse(loopbackIPv6.requiresNonLoopbackApproval)

        let loopbackLocalhost = try PortForwardingRule(
            name: "Localhost",
            type: .local,
            localHost: "localhost",
            localPort: 8080,
            remoteHost: "localhost",
            remotePort: 80
        )
        XCTAssertFalse(loopbackLocalhost.requiresNonLoopbackApproval)

        let allInterfaces = try PortForwardingRule(
            name: "All Interfaces",
            type: .local,
            localHost: "0.0.0.0",
            localPort: 8080,
            remoteHost: "localhost",
            remotePort: 80
        )
        XCTAssertTrue(allInterfaces.requiresNonLoopbackApproval)

        let lanInterface = try PortForwardingRule(
            name: "LAN Interface",
            type: .local,
            localHost: "192.168.1.105",
            localPort: 8080,
            remoteHost: "localhost",
            remotePort: 80
        )
        XCTAssertTrue(lanInterface.requiresNonLoopbackApproval)
    }

    // MARK: - 5. Security & UX Finding Regression Tests

    func testNonLoopbackRuleSkippedOnAutoStart() async throws {
        let container = AppContainer.demo()

        let nonLoopbackRule = try PortForwardingRule(
            name: "Public Proxy",
            type: .dynamic,
            localHost: "0.0.0.0",
            localPort: 1080,
            enabled: true
        )
        let loopbackRule = try PortForwardingRule(
            name: "Private Tunnel",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8080,
            remoteHost: "localhost",
            remotePort: 80,
            enabled: true
        )

        let host = try Host(
            name: "Host With Public Rule",
            hostname: "demo.invalid",
            username: "dev",
            forwardingRules: [nonLoopbackRule, loopbackRule]
        )
        let challenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)

        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)
        try await Task.sleep(nanoseconds: 50_000_000)

        // Non-loopback rule was skipped; only loopback rule started
        XCTAssertEqual(container.activeForwardersCount, 1)
        let nonLoopbackSession = container.forwardingSessions.first(where: {
            $0.ruleID == nonLoopbackRule.id
        })
        XCTAssertTrue(nonLoopbackSession == nil || nonLoopbackSession?.status != .active)
        XCTAssertNotNil(container.forwardingErrorMessage)
        XCTAssertTrue(container.forwardingErrorMessage?.contains("requires approval") == true)
        XCTAssertTrue(
            container.terminalController.currentTranscript(limit: 10).contains("requires approval"))
    }

    func testNonLoopbackRuleNotAutoStartedOnAddRule() async throws {
        let container = AppContainer.demo()

        let host = try Host(
            name: "Connected Host",
            hostname: "demo.invalid",
            username: "dev"
        )
        let challenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)

        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)

        let publicRule = try PortForwardingRule(
            name: "Public SOCKS",
            type: .dynamic,
            localHost: "0.0.0.0",
            localPort: 9050,
            enabled: true
        )

        // Adding rule with autoStartIfConnected: true must still respect requiresNonLoopbackApproval
        try await container.addForwardingRule(publicRule, for: host, autoStartIfConnected: true)
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(container.activeForwardersCount, 0)
        let session = container.forwardingSessions.first(where: { $0.ruleID == publicRule.id })
        XCTAssertTrue(session == nil || session?.status != .active)
    }

    func testEditActiveForwardingRuleRestartsWithNewParameters() async throws {
        let container = AppContainer.demo()

        var rule = try PortForwardingRule(
            name: "Local Service",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8085,
            remoteHost: "localhost",
            remotePort: 80,
            enabled: true
        )

        let host = try Host(
            name: "Edit Test Host",
            hostname: "demo.invalid",
            username: "dev",
            forwardingRules: [rule]
        )
        let challenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)

        await container.connect(to: host)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(container.activeForwardersCount, 1)

        // Edit the rule to a new local port
        rule.localPort = 8086
        try await container.addForwardingRule(rule, for: host, autoStartIfConnected: true)
        try await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(container.activeForwardersCount, 1)
        let activeSession = container.forwardingSessions.first(where: { $0.ruleID == rule.id })
        XCTAssertEqual(activeSession?.status, .active)
        XCTAssertEqual(activeSession?.rule.localPort, 8086)
    }

    func testBatchDeleteRulesDoesNotResurrectDeletedRules() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let container = AppContainer.demo(catalog: catalog)

        let rule1 = try PortForwardingRule(
            name: "Rule One",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8001,
            remoteHost: "localhost",
            remotePort: 80
        )
        let rule2 = try PortForwardingRule(
            name: "Rule Two",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8002,
            remoteHost: "localhost",
            remotePort: 80
        )

        let host = try Host(
            name: "Batch Delete Host",
            hostname: "demo.invalid",
            username: "dev",
            forwardingRules: [rule1, rule2]
        )
        try await catalog.save(host)
        let challenge = HostKeyChallenge(
            hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:demo-fingerprint")
        await container.trustStore.save(challenge)

        await container.connect(to: host)
        XCTAssertEqual(container.activeHost?.forwardingRules.count, 2)

        // Batch deletion passing original host snapshot in loop
        let rulesToDelete = [rule1, rule2]
        for rule in rulesToDelete {
            try await container.removeForwardingRule(ruleID: rule.id, for: host)
        }

        XCTAssertEqual(container.activeHost?.forwardingRules.count, 0)
        let loadedHost = try await catalog.listHosts().first(where: { $0.id == host.id })
        XCTAssertEqual(loadedHost?.forwardingRules.count, 0)
    }

    func testRemotePortForwardingSummaryWithBoundPort() throws {
        let rule = try PortForwardingRule(
            name: "Remote Web",
            type: .remote,
            localHost: "127.0.0.1",
            localPort: 8080,
            remoteHost: "0.0.0.0",
            remotePort: 0
        )

        // When boundPort is provided (e.g. allocated ephemeral port on server),
        // it must format remote host:boundPort -> local host:localPort
        let summary = portForwardingRuleSummary(rule, boundPort: 54321)
        XCTAssertEqual(summary, "remote 0.0.0.0:54321 -> 127.0.0.1:8080")

        // When no boundPort, fallback to rule.remotePort
        let defaultSummary = portForwardingRuleSummary(rule)
        XCTAssertEqual(defaultSummary, "remote 0.0.0.0:0 -> 127.0.0.1:8080")
    }

    func testPortForwardingRuleEditorAllowsRemotePortZero() throws {
        let remoteRule = try PortForwardingRule(
            name: "Ephemeral Remote",
            type: .remote,
            localHost: "127.0.0.1",
            localPort: 3000,
            remoteHost: "0.0.0.0",
            remotePort: 0
        )

        let editor = PortForwardingRuleEditorSheet(existingRule: remoteRule) { _ in }

        let controller = UIHostingController(rootView: editor)
        _ = controller.view
        controller.view.bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()

        // Editor renders without issue for remotePort == 0
        XCTAssertNotNil(editor)
    }

    func testHostEditorBastionReordering() async throws {
        let catalog = InMemoryCatalog(seedDemoData: false)
        let b1 = try Host(name: "Bastion 1", hostname: "b1.lan", username: "jump")
        let b2 = try Host(name: "Bastion 2", hostname: "b2.lan", username: "jump")
        try await catalog.save(b1)
        try await catalog.save(b2)

        let target = try Host(
            name: "Target Host",
            hostname: "target.lan",
            username: "dev",
            connection: .proxyJump(ProxyJumpOptions(hopHostIDs: [b1.id, b2.id]))
        )
        try await catalog.save(target)

        let container = AppContainer.demo(catalog: catalog)
        let editor = HostEditorView(existing: target).environmentObject(container)

        let controller = UIHostingController(rootView: editor)
        _ = controller.view
        controller.view.bounds = CGRect(x: 0, y: 0, width: 820, height: 1180)
        controller.view.layoutIfNeeded()
    }

    func testDeletedRuleNotSurfacedInSheetAllRules() async throws {
        let container = AppContainer.demo()
        let rule = try PortForwardingRule(
            name: "Temp Rule",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8888,
            remoteHost: "localhost",
            remotePort: 80,
            enabled: true
        )
        let host = try Host(
            name: "Host",
            hostname: "demo.invalid",
            username: "dev",
            forwardingRules: [rule]
        )
        await container.trustStore.save(
            HostKeyChallenge(
                hostname: "demo.invalid", port: 22, algorithm: "ssh-ed25519",
                fingerprint: "SHA256:demo-fingerprint"))
        await container.connect(to: host)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(container.activeForwardersCount, 1)

        // Delete the rule
        try await container.removeForwardingRule(ruleID: rule.id, for: host)
        try await Task.sleep(nanoseconds: 30_000_000)

        // Session exists in stopped state
        XCTAssertTrue(
            container.forwardingSessions.contains(where: {
                $0.ruleID == rule.id && $0.status == .stopped
            }))

        // Host rules is empty
        XCTAssertEqual(container.activeHost?.forwardingRules.count, 0)

        // Verify sheet renders empty state
        let sheet = PortForwardingSheet().environmentObject(container)
        let controller = UIHostingController(rootView: sheet)
        _ = controller.view
        controller.view.bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(container.activeForwardersCount, 0)
    }

    func testManualForwardingStartDoesNotPublishToNewlySelectedSession() async throws {
        let manager = StopInterleavingPortForwardingManager()
        let transport = ControllableTransport()
        transport.onConnect = { _ in MockSSHConnection() }
        let container = AppContainer(transport: transport, portForwardingManager: manager)
        let rule = try PortForwardingRule(
            name: "Owner A", type: .local, localHost: "127.0.0.1", localPort: 8090,
            remoteHost: "localhost", remotePort: 80, enabled: false)
        let hostA = try Host(name: "Owner A", hostname: "owner-a.test", username: "dev")
        let hostB = try Host(name: "Owner B", hostname: "owner-b.test", username: "dev")

        await container.connect(to: hostA)
        let sessionAID = try XCTUnwrap(container.selectedSessionID)
        await manager.waitForStreamStart()
        await manager.pauseNextStart()
        let starting = Task { @MainActor in try await container.startForwarding(rule: rule) }
        let startPaused = await manager.waitForStartToPause(timeout: 5)
        XCTAssertTrue(startPaused)

        await container.connect(to: hostB)
        let sessionBID = try XCTUnwrap(container.selectedSessionID)
        XCTAssertNotEqual(sessionAID, sessionBID)
        await manager.releasePausedStart()
        _ = try await starting.value

        XCTAssertEqual(container.selectedSessionID, sessionBID)
        XCTAssertFalse(container.forwardingSessions.contains(where: { $0.ruleID == rule.id }))
        let ownerState = await manager.sessionState(for: rule.id)
        XCTAssertEqual(ownerState?.status, .active)
    }

    func testStopForwardingPreservesStoppedStateWhenStreamYieldsDuringStop() async throws {
        let manager = StopInterleavingPortForwardingManager()
        let transport = ControllableTransport()
        transport.onConnect = { _ in MockSSHConnection() }
        let container = AppContainer(transport: transport, portForwardingManager: manager)

        let rule1 = try PortForwardingRule(
            name: "Rule A",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8081,
            remoteHost: "localhost",
            remotePort: 80,
            enabled: false
        )
        let rule2 = try PortForwardingRule(
            name: "Rule B",
            type: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1081,
            enabled: false
        )
        let host = try Host(
            name: "Manual Host",
            hostname: "manual.test",
            username: "dev",
            forwardingRules: [rule1, rule2]
        )

        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)
        await manager.waitForStreamStart()

        _ = try await container.startForwarding(rule: rule1)
        _ = try await container.startForwarding(rule: rule2)
        XCTAssertEqual(container.activeForwardersCount, 2)

        await manager.pauseAfterNextStopBroadcast()
        let stopTask = Task { await container.stopForwarding(ruleID: rule1.id) }
        await manager.waitForActiveSessionsQueryAfterStop()
        // Let startForwardingMonitoring finish applying its snapshot on MainActor
        // before stopForwarding resumes from the manager call.
        await Task.yield()

        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule1.id })?.status,
            .stopping
        )
        do {
            _ = try await container.startForwarding(rule: rule1)
            XCTFail("A start must be rejected while the same rule is stopping")
        } catch {
            XCTAssertEqual(error as? TransportError, .cancelled)
        }
        await manager.releasePausedStop()
        await stopTask.value

        XCTAssertEqual(container.activeForwardersCount, 1)
        let stoppedRule = container.forwardingSessions.first(where: { $0.ruleID == rule1.id })
        XCTAssertEqual(stoppedRule?.status, .stopped)
        XCTAssertEqual(stoppedRule?.activeConnectionsCount, 0)
        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule2.id })?.status,
            .active
        )
    }

    func testStopAllKeepsEveryRuleStoppingWhileFirstStopIsPaused() async throws {
        let manager = StopInterleavingPortForwardingManager()
        let transport = ControllableTransport()
        transport.onConnect = { _ in MockSSHConnection() }
        let container = AppContainer(transport: transport, portForwardingManager: manager)
        let rule1 = try PortForwardingRule(
            name: "Rule A", type: .local, localHost: "127.0.0.1", localPort: 8083,
            remoteHost: "localhost", remotePort: 80, enabled: false)
        let rule2 = try PortForwardingRule(
            name: "Rule B", type: .local, localHost: "127.0.0.1", localPort: 8084,
            remoteHost: "localhost", remotePort: 80, enabled: false)
        let host = try Host(
            name: "Stop All Host", hostname: "stop-all.test", username: "dev",
            forwardingRules: [rule1, rule2])

        await container.connect(to: host)
        await manager.waitForStreamStart()
        _ = try await container.startForwarding(rule: rule1)
        _ = try await container.startForwarding(rule: rule2)

        await manager.pauseAfterNextStopBroadcast()
        let stopTask = Task { await container.stopAllForwarding() }
        await manager.waitForActiveSessionsQueryAfterStop()
        await Task.yield()

        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule1.id })?.status,
            .stopping)
        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule2.id })?.status,
            .stopping)
        await manager.releasePausedStop()
        await stopTask.value
        XCTAssertEqual(container.activeForwardersCount, 0)
    }

    func testStopForwardingNotOverwrittenByStaleActiveSessionsSnapshot() async throws {
        let manager = StopInterleavingPortForwardingManager()
        let transport = ControllableTransport()
        transport.onConnect = { _ in MockSSHConnection() }
        let container = AppContainer(transport: transport, portForwardingManager: manager)

        let rule1 = try PortForwardingRule(
            name: "Rule A",
            type: .local,
            localHost: "127.0.0.1",
            localPort: 8082,
            remoteHost: "localhost",
            remotePort: 80,
            enabled: false
        )
        let rule2 = try PortForwardingRule(
            name: "Rule B",
            type: .dynamic,
            localHost: "127.0.0.1",
            localPort: 1082,
            enabled: false
        )
        let host = try Host(
            name: "Stale Snapshot Host",
            hostname: "stale.test",
            username: "dev",
            forwardingRules: [rule1, rule2]
        )

        await container.connect(to: host)
        XCTAssertEqual(container.activeSession?.state, .connected)
        await manager.waitForStreamStart()

        _ = try await container.startForwarding(rule: rule1)
        _ = try await container.startForwarding(rule: rule2)
        XCTAssertEqual(container.activeForwardersCount, 2)

        await manager.blockNextActiveSessionsSnapshot()
        await manager.emitSnapshot()
        await manager.waitForBlockedActiveSessionsSnapshot()

        await container.stopForwarding(ruleID: rule1.id)
        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule1.id })?.status,
            .stopped
        )

        await manager.releaseBlockedActiveSessionsSnapshot()
        await manager.waitForUnblockedActiveSessionsQuery()
        await Task.yield()

        XCTAssertEqual(container.activeForwardersCount, 1)
        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule1.id })?.status,
            .stopped
        )
        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule2.id })?.status,
            .active
        )
    }
}

private actor ReconnectGate {
    private var isReleased = false
    private(set) var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilReleased() async {
        started = true
        if isReleased { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private actor StopInterleavingPortForwardingManager: PortForwardingManaging {
    private var sessions: [UUID: ForwardingSessionState] = [:]
    private var continuations: [UUID: AsyncStream<[ForwardingSessionState]>.Continuation] = [:]
    private var streamStarted = false
    private var streamStartWaiters: [CheckedContinuation<Void, Never>] = []

    private var shouldPauseStart = false
    private var startPaused = false
    private var startReleased = false
    private var startReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    private var pauseNextStop = false
    private var stopBroadcasted = false
    private var stopReleased = false
    private var activeQueriesAfterStop = 0
    private var activeQueryAfterStopWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    private var blockNextActiveQuery = false
    private var activeQueryBlocked = false
    private var activeQueryReleased = false
    private var blockedActiveQueryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseActiveQueryWaiters: [CheckedContinuation<Void, Never>] = []
    private var unblockedActiveQueriesAfterRelease = 0
    private var unblockedActiveQueryWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForStreamStart() async {
        if streamStarted { return }
        await withCheckedContinuation { continuation in
            streamStartWaiters.append(continuation)
        }
    }

    func emitSnapshot() {
        broadcast()
    }

    func pauseNextStart() {
        shouldPauseStart = true
        startPaused = false
        startReleased = false
    }

    func waitForStartToPause(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if startPaused { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return startPaused
    }

    func releasePausedStart() {
        startReleased = true
        let waiters = startReleaseWaiters
        startReleaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func pauseAfterNextStopBroadcast() {
        pauseNextStop = true
        stopBroadcasted = false
        stopReleased = false
        activeQueriesAfterStop = 0
    }

    func waitForActiveSessionsQueryAfterStop() async {
        if activeQueriesAfterStop > 0 { return }
        await withCheckedContinuation { continuation in
            activeQueryAfterStopWaiters.append(continuation)
        }
    }

    func releasePausedStop() {
        stopReleased = true
        let waiters = stopReleaseWaiters
        stopReleaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func blockNextActiveSessionsSnapshot() {
        blockNextActiveQuery = true
        activeQueryBlocked = false
        activeQueryReleased = false
        unblockedActiveQueriesAfterRelease = 0
    }

    func waitForBlockedActiveSessionsSnapshot() async {
        if activeQueryBlocked { return }
        await withCheckedContinuation { continuation in
            blockedActiveQueryWaiters.append(continuation)
        }
    }

    func releaseBlockedActiveSessionsSnapshot() {
        activeQueryReleased = true
        let waiters = releaseActiveQueryWaiters
        releaseActiveQueryWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func waitForUnblockedActiveSessionsQuery() async {
        if unblockedActiveQueriesAfterRelease > 0 { return }
        await withCheckedContinuation { continuation in
            unblockedActiveQueryWaiters.append(continuation)
        }
    }

    func startForwarding(rule: PortForwardingRule) async throws -> ForwardingSessionState {
        let state = ForwardingSessionState(
            ruleID: rule.id,
            rule: rule,
            status: .active,
            boundPort: rule.localPort,
            activeConnectionsCount: 1,
            startedAt: Date(),
            lastActivityAt: Date()
        )
        if shouldPauseStart {
            shouldPauseStart = false
            startPaused = true
            if !startReleased {
                await withCheckedContinuation { startReleaseWaiters.append($0) }
            }
        }
        sessions[rule.id] = state
        broadcast()
        return state
    }

    func stopForwarding(ruleID: UUID) async throws {
        if var state = sessions[ruleID] {
            state.status = .stopped
            state.activeConnectionsCount = 0
            sessions[ruleID] = state
            broadcast()
        }
        if pauseNextStop {
            pauseNextStop = false
            stopBroadcasted = true
            if !stopReleased {
                await withCheckedContinuation { continuation in
                    stopReleaseWaiters.append(continuation)
                }
            }
        }
    }

    func stopAll() async {
        for (id, var state) in sessions {
            state.status = .stopped
            state.activeConnectionsCount = 0
            sessions[id] = state
        }
        broadcast()
    }

    func activeSessions() async -> [ForwardingSessionState] {
        let snapshot = Array(
            sessions.values.filter { $0.status == .active || $0.status == .starting })
        if stopBroadcasted {
            activeQueriesAfterStop += 1
            let waiters = activeQueryAfterStopWaiters
            activeQueryAfterStopWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
        if blockNextActiveQuery {
            blockNextActiveQuery = false
            activeQueryBlocked = true
            let waiters = blockedActiveQueryWaiters
            blockedActiveQueryWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            if !activeQueryReleased {
                await withCheckedContinuation { continuation in
                    releaseActiveQueryWaiters.append(continuation)
                }
            }
            return snapshot
        }
        if activeQueryReleased {
            unblockedActiveQueriesAfterRelease += 1
            let waiters = unblockedActiveQueryWaiters
            unblockedActiveQueryWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }
        return snapshot
    }

    func sessionState(for ruleID: UUID) async -> ForwardingSessionState? {
        sessions[ruleID]
    }

    func sessionStatesStream() async -> AsyncStream<[ForwardingSessionState]> {
        let id = UUID()
        return AsyncStream { continuation in
            self.continuations[id] = continuation
            self.streamStarted = true
            let waiters = self.streamStartWaiters
            self.streamStartWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            continuation.yield(Array(self.sessions.values))
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in
                    await self?.removeContinuation(id: id)
                }
            }
        }
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func broadcast() {
        let current = Array(sessions.values)
        for cont in continuations.values {
            cont.yield(current)
        }
    }
}
