import CryptoKit
import QuartzCore
import ShhCore
import ShhSSH
import ShhTerminal
import SwiftUI
import UIKit
import XCTest

@testable import Shh

/// Measures the production connect and output paths against a real `sshd`.
///
/// Skipped unless `SHH_BENCH_CONFIG` names the file that
/// `fixtures/shell-bench/serve.py` writes. Build with the Release configuration;
/// Debug numbers mostly measure unoptimized Swift.
@MainActor
final class ShellPerformanceTests: XCTestCase {
    private struct Config: Decodable {
        let username: String
        let ports: [String: UInt16]
        let hostKey: String
        let clientKey: String
    }

    private struct TimedTransport: SSHTransport {
        let base: LiveSSHTransport
        let clock: Clock

        func connect(
            host: Host, identity: IdentityDescriptor?, trustEvaluator: any HostTrustEvaluator,
            initialSize: TerminalSize
        ) async throws -> any SSHConnection {
            clock.mark("transport start")
            defer { clock.mark("transport end") }
            return try await base.connect(
                host: host, identity: identity, trustEvaluator: trustEvaluator,
                initialSize: initialSize)
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var marks: [String: CFTimeInterval] = [:]
        func mark(_ name: String) { lock.withLock { marks[name] = CACurrentMediaTime() } }
        func milliseconds(_ from: String, _ to: String) -> Double {
            lock.withLock { ((marks[to] ?? .nan) - (marks[from] ?? .nan)) * 1_000 }
        }
    }

    /// Counts display refreshes the main thread could not serve.
    private final class FrameMeter: NSObject {
        private var link: CADisplayLink?
        private var last: CFTimeInterval = 0
        private(set) var missed = 0
        private(set) var worst: CFTimeInterval = 0

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() { link?.invalidate() }

        @objc private func tick(_ link: CADisplayLink) {
            let now = CACurrentMediaTime()
            if last > 0 {
                missed += max(0, Int(((now - last) / link.duration).rounded()) - 1)
                worst = max(worst, now - last)
            }
            last = now
        }
    }

    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func loadConfig() throws -> Config {
        guard let path = ProcessInfo.processInfo.environment["SHH_BENCH_CONFIG"] else {
            throw XCTSkip("Set SHH_BENCH_CONFIG to run shell benchmarks.")
        }
        return try JSONDecoder().decode(
            Config.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    private func makeContainer(
        config: Config, rtt: String, clock: Clock
    ) async throws -> (AppContainer, Host) {
        let port = try XCTUnwrap(config.ports[rtt])
        let identity = try IdentityDescriptor(
            name: "bench", kind: .privateKey, keychainReference: "bench")
        let host = try Host(
            name: "bench", hostname: "127.0.0.1", port: port, username: config.username,
            identityID: identity.id)
        let credentials = InMemoryCredentialStore()
        try await credentials.save(Data(config.clientKey.utf8), reference: "bench")
        let blob = try XCTUnwrap(
            Data(base64Encoded: String(config.hostKey.split(separator: " ")[1])))
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString()
        let trust = InMemoryTrustStore(records: [
            TrustRecord(
                hostname: "127.0.0.1", port: port, keyAlgorithm: "ssh-ed25519",
                sha256Fingerprint: "SHA256:" + digest.trimmingCharacters(in: ["="]))
        ])
        let container = AppContainer(
            catalog: InMemoryCatalog(
                snapshot: CatalogSnapshot(hosts: [host], identities: [identity])),
            trustStore: trust,
            credentialStore: credentials,
            transport: TimedTransport(
                base: LiveSSHTransport(credentialStore: credentials), clock: clock)
        )
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: SessionView().environmentObject(container))
        window.makeKeyAndVisible()
        self.window = window
        try await Task.sleep(for: .milliseconds(300))
        return (container, host)
    }

    private func waitForText(
        _ text: String, in container: AppContainer, pollEvery interval: Duration = .milliseconds(1)
    ) async throws {
        let deadline = CACurrentMediaTime() + 120
        while !container.terminalController.currentTranscript(limit: 50).contains(text) {
            guard CACurrentMediaTime() < deadline else {
                return XCTFail("Timed out waiting for \(text)")
            }
            try await Task.sleep(for: interval)
        }
    }

    private func median(_ values: [Double]) -> Double {
        values.sorted()[values.count / 2]
    }

    private func report(_ name: String, _ fields: [(String, Double)]) {
        let body = fields.map { "\"\($0.0)\": \(String(format: "%.2f", $0.1))" }
        print("SHH-BENCH {\"case\": \"\(name)\", \(body.joined(separator: ", "))}")
    }

    func testConnectLatency() async throws {
        let config = try loadConfig()
        for rtt in config.ports.keys.sorted() {
            var total: [Double] = []
            var before: [Double] = []
            var transport: [Double] = []
            var after: [Double] = []
            for _ in 0..<7 {
                let clock = Clock()
                let (container, host) = try await makeContainer(
                    config: config, rtt: rtt, clock: clock)
                clock.mark("tap")
                let connect = Task { await container.connect(to: host) }
                try await waitForText("SHH-READY", in: container)
                clock.mark("prompt")
                await connect.value
                total.append(clock.milliseconds("tap", "prompt"))
                before.append(clock.milliseconds("tap", "transport start"))
                transport.append(clock.milliseconds("transport start", "transport end"))
                after.append(clock.milliseconds("transport end", "prompt"))
                await container.disconnect()
            }
            report(
                "connect-rtt\(rtt)",
                [
                    ("total_ms", median(total)), ("before_transport_ms", median(before)),
                    ("transport_ms", median(transport)), ("after_transport_ms", median(after)),
                ])
        }
    }

    func testOutputThroughput() async throws {
        let config = try loadConfig()
        let megabytes = Int(ProcessInfo.processInfo.environment["SHH_BENCH_MB"] ?? "") ?? 5
        let rtt = ProcessInfo.processInfo.environment["SHH_BENCH_RTT"] ?? "0"
        let (container, host) = try await makeContainer(config: config, rtt: rtt, clock: Clock())
        await container.connect(to: host)
        try await waitForText("SHH-READY", in: container)

        let size = megabytes << 20
        let baseline = Self.footprint()
        let peak = PeakFootprint()
        let meter = FrameMeter()
        meter.start()
        let cpu = Self.mainThreadCPU()
        let start = CACurrentMediaTime()
        _ = await container.sendRawInteractive(Data("flood \(size)\r".utf8))
        try await waitForText(
            "SHH-END-\(size)", in: container, pollEvery: .milliseconds(25))
        let seconds = CACurrentMediaTime() - start
        let mainSeconds = Self.mainThreadCPU() - cpu
        meter.stop()
        report(
            "output-\(megabytes)MB-rtt\(rtt)",
            [
                ("seconds", seconds), ("mb_per_s", Double(megabytes) / seconds),
                ("main_ms_per_mb", mainSeconds * 1_000 / Double(megabytes)),
                ("main_busy_pct", mainSeconds / seconds * 100),
                ("missed_frames", Double(meter.missed)), ("worst_frame_ms", meter.worst * 1_000),
                ("peak_growth_mb", (peak.stop() - baseline) / 1_048_576),
            ])
        await container.disconnect()
    }

    private static func mainThreadCPU() -> Double {
        dispatchPrecondition(condition: .onQueue(.main))
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
    }

    nonisolated private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) : 0
    }

    private final class PeakFootprint: @unchecked Sendable {
        private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "footprint"))
        private var peak = 0.0

        init() {
            timer.schedule(deadline: .now(), repeating: .milliseconds(10))
            timer.setEventHandler { [unowned self] in
                peak = max(peak, ShellPerformanceTests.footprint())
            }
            timer.activate()
        }

        func stop() -> Double {
            timer.cancel()
            return peak
        }
    }
}
