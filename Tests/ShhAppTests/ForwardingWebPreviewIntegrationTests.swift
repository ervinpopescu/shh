import NIOCore
import NIOPosix
import ShhCore
import ShhTerminal
import SwiftUI
import UIKit
import WebKit
import XCTest

@testable import Shh
@testable import ShhSSH

@MainActor
final class ForwardingWebPreviewIntegrationTests: XCTestCase {
    func testWebKitRendersThroughSSHForwardAndInvalidatesReplacement() async throws {
        let destinationHTTPServer = PreviewHTTPFixture()
        addTeardownBlock { try await destinationHTTPServer.stop() }
        let destinationPort = try await destinationHTTPServer.start()

        let httpServer = PreviewHTTPFixture(
            redirectURL: URL(string: "http://127.0.0.1:\(destinationPort)/blocked")!)
        addTeardownBlock { try await httpServer.stop() }
        let httpPort = try await httpServer.start()

        let sshServer = SSHTestServer()
        addTeardownBlock { try await sshServer.stop() }
        let sshPort = try await sshServer.start()

        let credentialStore = InMemoryCredentialStore()
        try await credentialStore.save(Data("testpassword".utf8), reference: "preview-password")
        let identity = try IdentityDescriptor(
            name: "Preview test", kind: .password, keychainReference: "preview-password")
        let host = try Host(
            name: "Preview fixture", hostname: "127.0.0.1", port: sshPort,
            username: "testuser", identityID: identity.id)
        let trustStore = InMemoryTrustStore()
        await trustStore.save(
            HostKeyChallenge(
                hostname: host.hostname, port: sshPort, algorithm: "ssh-ed25519",
                fingerprint: sshServer.fingerprint))
        let transport = LiveSSHTransport(credentialStore: credentialStore)
        let connection = try await transport.connect(
            host: host, identity: identity, trustEvaluator: trustStore)
        addTeardownBlock { await connection.close() }
        let liveConnection = try XCTUnwrap(connection as? LiveSSHConnection)
        let manager = PortForwardingManager(connection: liveConnection)
        addTeardownBlock { await manager.stopAll() }
        XCTAssertTrue(ForwardingWebPreview.hasLiveListener(using: manager))
        let rule = try PortForwardingRule(
            name: "Preview fixture", type: .local, localHost: "127.0.0.1", localPort: 0,
            remoteHost: "127.0.0.1", remotePort: httpPort)
        let runtimeHost = try Host(
            name: host.name, hostname: host.hostname, port: host.port,
            username: host.username, forwardingRules: [rule])
        let runtimeTransport = ControllableTransport()
        runtimeTransport.onConnect = { _ in MockSSHConnection() }
        let container = AppContainer(
            transport: runtimeTransport, portForwardingManager: manager)
        await container.connect(to: runtimeHost)
        let session = try await container.startForwarding(rule: rule)
        let runtimeID = try XCTUnwrap(container.activeSession?.id)
        let preview = try XCTUnwrap(
            ForwardingWebPreview(rule: rule, session: session, runtimeID: runtimeID))

        XCTAssertTrue(
            preview.remainsCurrent(in: [session], runtimeID: runtimeID, connected: true))

        let hostingController = UIHostingController(
            rootView: ForwardingWebPreviewSheet(preview: preview).environmentObject(container))
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        hostingController.view.frame = window.bounds
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let webView = try await waitForWebView(in: hostingController.view)
        XCTAssertFalse(webView.allowsLinkPreview)
        try await waitForTitle("Forwarded Page", in: webView, fixture: httpServer)
        XCTAssertEqual(webView.url?.port, Int(session.boundPort ?? 0))
        let iframeTitle = try await waitForIframeTitle(in: webView)
        XCTAssertEqual(iframeTitle, "Same-Origin Frame")

        webView.load(URLRequest(url: preview.url.appending(path: "redirect")))
        try await waitForNavigationToSettle(in: webView)
        XCTAssertEqual(webView.title, "Forwarded Page")
        let redirectRequestCount = httpServer.requestCount(for: "/redirect")
        XCTAssertEqual(redirectRequestCount, 1, "The source fixture must serve the redirect")
        let destinationRequestCount = destinationHTTPServer.requestCount(for: "/blocked")
        XCTAssertEqual(destinationRequestCount, 0)

        webView.load(URLRequest(url: preview.url.appending(path: "attachment")))
        try await waitForNavigationToSettle(in: webView)
        XCTAssertEqual(webView.title, "Forwarded Page")

        webView.load(URLRequest(url: preview.url.appending(path: "slow")))
        try await waitForRequest("/slow", in: httpServer)
        XCTAssertTrue(webView.isLoading)

        let cleanupGate = PreviewCloseGate()
        addTeardownBlock { await cleanupGate.release() }
        await manager.setStopCleanupBarrier { await cleanupGate.wait() }
        let stopTask = Task { await container.stopForwarding(ruleID: rule.id) }
        await cleanupGate.waitForStart()
        XCTAssertFalse(preview.allowsNavigation(to: preview.url))
        try await waitForStoppedLoading(webView)
        try await waitForWebViewRemoval(from: hostingController.view)
        let cleanupIsReleased = await cleanupGate.isReleased
        XCTAssertFalse(cleanupIsReleased)
        await cleanupGate.release()
        await stopTask.value
        await manager.setStopCleanupBarrier(nil)
        XCTAssertEqual(
            container.forwardingSessions.first(where: { $0.ruleID == rule.id })?.status,
            .stopped)
        XCTAssertFalse(preview.allowsNavigation(to: preview.url))
    }

    func testDisconnectRemovesHostedWebViewBeforeConnectionCleanupFinishes() async throws {
        let destinationHTTPServer = PreviewHTTPFixture()
        addTeardownBlock { try await destinationHTTPServer.stop() }
        let destinationPort = try await destinationHTTPServer.start()
        let sshServer = SSHTestServer()
        addTeardownBlock { try await sshServer.stop() }
        let sshPort = try await sshServer.start()
        let credentialStore = InMemoryCredentialStore()
        try await credentialStore.save(Data("testpassword".utf8), reference: "preview-password")
        let identity = try IdentityDescriptor(
            name: "Preview test", kind: .password, keychainReference: "preview-password")
        let host = try Host(
            name: "Preview fixture", hostname: "127.0.0.1", port: sshPort,
            username: "testuser", identityID: identity.id)
        let rule = try PortForwardingRule(
            name: "Preview fixture", type: .local, localHost: "127.0.0.1", localPort: 0,
            remoteHost: "127.0.0.1", remotePort: destinationPort)
        let runtimeHost = try Host(
            name: host.name, hostname: host.hostname, port: host.port,
            username: host.username, forwardingRules: [rule])
        let trustStore = InMemoryTrustStore()
        await trustStore.save(
            HostKeyChallenge(
                hostname: host.hostname, port: sshPort, algorithm: "ssh-ed25519",
                fingerprint: sshServer.fingerprint))
        let transport = LiveSSHTransport(credentialStore: credentialStore)
        let forwardingConnection = try await transport.connect(
            host: host, identity: identity, trustEvaluator: trustStore)
        addTeardownBlock { await forwardingConnection.close() }
        let manager = PortForwardingManager(
            connection: try XCTUnwrap(forwardingConnection as? LiveSSHConnection))
        addTeardownBlock { await manager.stopAll() }
        let runtimeConnection = MockSSHConnection()
        let cleanupGate = PreviewCloseGate()
        runtimeConnection.onClose = { await cleanupGate.wait() }
        let runtimeTransport = ControllableTransport()
        runtimeTransport.onConnect = { _ in runtimeConnection }
        let container = AppContainer(
            trustStore: trustStore, credentialStore: credentialStore,
            transport: runtimeTransport, portForwardingManager: manager)
        await container.connect(to: runtimeHost)
        let session = try await container.startForwarding(rule: rule)
        let runtimeID: UUID = try XCTUnwrap(container.activeSession?.id)
        let preview = try XCTUnwrap(
            ForwardingWebPreview(rule: rule, session: session, runtimeID: runtimeID))
        let hostingController = UIHostingController(
            rootView: ForwardingWebPreviewSheet(preview: preview).environmentObject(container))
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        window.rootViewController = hostingController
        window.makeKeyAndVisible()
        hostingController.view.frame = window.bounds
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        _ = try await waitForWebView(in: hostingController.view)

        let disconnectTask = Task { await container.disconnect() }
        await cleanupGate.waitForStart()
        try await waitForWebViewRemoval(from: hostingController.view)
        let cleanupIsReleased = await cleanupGate.isReleased
        XCTAssertFalse(cleanupIsReleased)
        await cleanupGate.release()
        await disconnectTask.value
    }

    private func waitForWebView(in view: UIView) async throws -> WKWebView {
        for _ in 0..<100 {
            if let webView = findWebView(in: view) { return webView }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return try XCTUnwrap(nil as WKWebView?, "Expected the preview to create a WKWebView")
    }

    private func waitForIframeTitle(in webView: WKWebView) async throws -> String? {
        for _ in 0..<100 {
            if let title = try await webView.evaluateJavaScript(
                "document.querySelector('iframe')?.contentDocument?.title") as? String,
                !title.isEmpty
            {
                return title
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Expected same-origin iframe content to render")
        return nil
    }

    private func waitForRequest(_ path: String, in server: PreviewHTTPFixture) async throws {
        for _ in 0..<100 {
            if server.requestCount(for: path) > 0 { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected forwarded request for \(path)")
    }

    private func waitForStoppedLoading(_ webView: WKWebView) async throws {
        for _ in 0..<100 {
            if !webView.isLoading { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Expected stop to cancel the active WebKit navigation")
    }

    private func waitForNavigationToSettle(in webView: WKWebView) async throws {
        var sawLoading = false
        for _ in 0..<250 {
            sawLoading = sawLoading || webView.isLoading
            if sawLoading && !webView.isLoading { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Expected WKWebView navigation to settle")
    }

    private func waitForTitle(
        _ title: String, in webView: WKWebView, fixture: PreviewHTTPFixture
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if webView.title == title { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        if webView.title == title { return }
        XCTFail(
            "Expected WKWebView to render the forwarded page "
                + "(root requests: \(fixture.requestCount(for: "/")), "
                + "root response write: \(fixture.rootResponseWriteStatus()), "
                + "/frame requests: \(fixture.requestCount(for: "/frame")), "
                + "isLoading: \(webView.isLoading))")
    }

    private func waitForWebViewRemoval(from view: UIView) async throws {
        for _ in 0..<100 {
            if findWebView(in: view) == nil { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Expected the replaced listener to tear down its WKWebView")
    }

    private func findWebView(in view: UIView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for child in view.subviews {
            if let webView = findWebView(in: child) { return webView }
        }
        return nil
    }
}

private final class PreviewHTTPFixture: @unchecked Sendable {
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let requestCounter = PreviewRequestCounter()
    private let redirectURL: URL?
    private var channel: Channel?

    init(redirectURL: URL? = nil) {
        self.redirectURL = redirectURL
    }

    func start() async throws -> UInt16 {
        let requestCounter = self.requestCounter
        let redirectURL = self.redirectURL
        let bootstrap = ServerBootstrap(group: group).childChannelInitializer { channel in
            channel.pipeline.addHandler(
                PreviewHTTPHandler(requestCounter: requestCounter, redirectURL: redirectURL))
        }
        let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        self.channel = channel
        return UInt16(try XCTUnwrap(channel.localAddress?.port))
    }

    func requestCount(for path: String) -> Int {
        requestCounter.count(for: path)
    }

    func rootResponseWriteStatus() -> String {
        requestCounter.rootResponseWriteStatus
    }

    func stop() async throws {
        _ = try? await channel?.close().get()
        try await group.shutdownGracefully()
    }
}

private actor PreviewCloseGate {
    private var released = false
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    var isReleased: Bool { released }

    func wait() async {
        started = true
        for waiter in startWaiters { waiter.resume() }
        startWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForStart() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private final class PreviewRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var rootResponseWrite = "pending"

    func record(_ path: String) {
        lock.withLock { counts[path, default: 0] += 1 }
    }

    func recordRootResponseWrite(succeeded: Bool) {
        lock.withLock { rootResponseWrite = succeeded ? "success" : "failure" }
    }

    func count(for path: String) -> Int {
        lock.withLock { counts[path, default: 0] }
    }

    var rootResponseWriteStatus: String {
        lock.withLock { rootResponseWrite }
    }
}

private final class PreviewHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let requestCounter: PreviewRequestCounter
    private let redirectURL: URL?
    private var request = ""

    init(requestCounter: PreviewRequestCounter, redirectURL: URL?) {
        self.requestCounter = requestCounter
        self.redirectURL = redirectURL
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        request += buffer.readString(length: buffer.readableBytes) ?? ""
        guard request.contains("\r\n\r\n"),
            let path = request.components(separatedBy: " ").dropFirst().first
        else { return }

        let response: String
        switch path {
        case "/frame":
            let body = "<html><title>Same-Origin Frame</title><p>Frame rendered</p></html>"
            response =
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        case "/redirect":
            response =
                "HTTP/1.1 302 Found\r\nContent-Type: text/html\r\n"
                + "Content-Length: 0\r\nLocation: \(redirectURL!.absoluteString)\r\n"
                + "Connection: close\r\n\r\n"
        case "/attachment":
            let body = "<html><title>Should not download</title></html>"
            response =
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                + "Content-Disposition: attachment; filename=page.html\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        default:
            let body = "<html><title>Forwarded Page</title><iframe src=\"/frame\"></iframe></html>"
            response =
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        }

        requestCounter.record(path)
        let requestCounter = self.requestCounter
        let channel = context.channel
        let writeResponse: @Sendable () -> Void = {
            var responseBuffer = channel.allocator.buffer(capacity: response.utf8.count)
            responseBuffer.writeString(response)
            channel.writeAndFlush(responseBuffer).whenComplete { result in
                if path == "/" {
                    switch result {
                    case .success:
                        requestCounter.recordRootResponseWrite(succeeded: true)
                    case .failure:
                        requestCounter.recordRootResponseWrite(succeeded: false)
                    }
                }
                channel.close(promise: nil)
            }
        }
        if path == "/redirect" {
            context.eventLoop.scheduleTask(in: .milliseconds(100), writeResponse)
        } else if path == "/slow" {
            context.eventLoop.scheduleTask(in: .seconds(5), writeResponse)
        } else {
            context.eventLoop.execute(writeResponse)
        }
    }
}
