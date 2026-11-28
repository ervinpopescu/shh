import ShhCore
import ShhSSH
import SwiftUI
import UIKit
import XCTest

@testable import Shh

actor TestGate {
    private var isOpen = false
    private var hasStarted = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        hasStarted = true
        for waiter in startWaiters {
            waiter.resume()
        }
        startWaiters.removeAll()
    }

    func wait() async {
        markStarted()
        if isOpen { return }
        await withCheckedContinuation { continuation in
            openWaiters.append(continuation)
        }
    }

    func waitForStart() async {
        if hasStarted { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        for waiter in openWaiters {
            waiter.resume()
        }
        openWaiters.removeAll()
    }
}

final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initialValue: Value) {
        storage = initialValue
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    @discardableResult
    func withLock<Result>(_ transform: (inout Value) -> Result) -> Result {
        lock.withLock { transform(&storage) }
    }
}

extension LockedValue where Value == Int {
    @discardableResult
    func increment() -> Int {
        withLock { value in
            value += 1
            return value
        }
    }
}

struct ConnectedMockSession {
    let container: AppContainer
    let connection: MockSSHConnection
    let host: Host
}

extension XCTestCase {
    @MainActor
    @discardableResult
    func eventually(
        timeout: TimeInterval = 2.0,
        pollIntervalNanoseconds: UInt64 = 10_000_000,
        failOnTimeout: Bool = true,
        message: @autoclosure () -> String = "Condition was not met before timeout",
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @MainActor () -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                if failOnTimeout {
                    XCTFail(message(), file: file, line: line)
                }
                return false
            }
            try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
        }
        return true
    }

    @MainActor
    func makeConnectedMockContainer(
        host: Host? = nil,
        hostName: String = "Test Host",
        hostname: String = "test.invalid",
        username: String = "user",
        restorationStore: (any SessionRestorationStore)? = nil,
        reachability: any ReachabilityMonitoring = MockReachabilityMonitor(isReachable: true),
        sftpRepository: (any SFTPRepository)? = nil,
        portForwardingManager: (any PortForwardingManaging)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> ConnectedMockSession {
        let targetHost = try host ?? Host(name: hostName, hostname: hostname, username: username)
        let mock = MockSSHConnection()
        let transport = ControllableTransport()
        transport.onConnect = { _ in mock }
        let container = AppContainer(
            transport: transport,
            restorationStore: restorationStore ?? InMemorySessionRestorationStore(),
            reachabilityMonitor: reachability,
            reconnectCoordinator: ReconnectCoordinator(
                clock: { _ in },
                jitter: ReconnectCoordinator.zeroJitter
            ),
            sftpRepository: sftpRepository,
            portForwardingManager: portForwardingManager
        )
        await container.connect(to: targetHost)
        XCTAssertEqual(container.activeSession?.state, .connected, file: file, line: line)
        return ConnectedMockSession(container: container, connection: mock, host: targetHost)
    }

    @MainActor
    func makeConnectedDemoContainer(
        host: Host? = nil,
        hostName: String = "Demo Host",
        hostname: String = "demo.local",
        username: String = "dev",
        fingerprint: String = "SHA256:demo-fingerprint",
        catalog: InMemoryCatalog = InMemoryCatalog(),
        restorationStore: (any SessionRestorationStore)? = nil,
        sftpRepository: (any SFTPRepository)? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> (container: AppContainer, host: Host) {
        let targetHost = try host ?? Host(name: hostName, hostname: hostname, username: username)
        let container = AppContainer.demo(
            catalog: catalog,
            restorationStore: restorationStore ?? InMemorySessionRestorationStore(),
            sftpRepository: sftpRepository
        )
        let challenge = HostKeyChallenge(
            hostname: targetHost.hostname,
            port: targetHost.port,
            algorithm: "ssh-ed25519",
            fingerprint: fingerprint
        )
        await container.trustStore.save(challenge)
        await container.connect(to: targetHost)
        XCTAssertEqual(container.activeSession?.state, .connected, file: file, line: line)
        return (container, targetHost)
    }

    @MainActor
    @discardableResult
    func assertViewLoads<Content: View>(
        _ view: Content,
        size: CGSize? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> UIHostingController<Content> {
        let controller = UIHostingController(rootView: view)
        if let size {
            controller.view.frame = CGRect(origin: .zero, size: size)
        }
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()
        XCTAssertNotNil(controller.view, file: file, line: line)
        return controller
    }

    @MainActor
    @discardableResult
    func hostInWindow<Content: View>(
        _ view: Content,
        size: CGSize = CGSize(width: 393, height: 852)
    ) -> (window: UIWindow, controller: UIHostingController<Content>) {
        let controller = UIHostingController(rootView: view)
        controller.loadViewIfNeeded()
        let frame = CGRect(origin: .zero, size: size)
        controller.view.frame = frame
        let window = UIWindow(frame: frame)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        addTeardownBlock {
            await MainActor.run {
                window.endEditing(true)
                window.resignKey()
                window.isHidden = true
                window.rootViewController = nil
            }
        }
        return (window, controller)
    }

    func makeTemporaryDirectory(prefix: String = "ShhTest") throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }
}
