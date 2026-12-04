import XCTest

@testable import ShhCore

final class ReconnectAndRestorationTests: XCTestCase {

    // MARK: - Host Backward Decoding & Preferences

    private func encodeHostDictionary(_ host: ShhCore.Host) throws -> [String: Any] {
        let data = try JSONEncoder().encode(host)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func decodeHost(from dictionary: [String: Any]) throws -> ShhCore.Host {
        let data = try JSONSerialization.data(withJSONObject: dictionary)
        return try JSONDecoder().decode(ShhCore.Host.self, from: data)
    }

    func testHostBackwardDecodingWithoutTmuxPreferences() throws {
        let original = try Host(
            name: "Legacy Host",
            hostname: "legacy.invalid",
            username: "admin"
        )
        var jsonObject = try encodeHostDictionary(original)

        // Strip modern fields to simulate legacy payload
        jsonObject.removeValue(forKey: "tmuxPreferences")
        jsonObject.removeValue(forKey: "defaultTmuxSession")
        jsonObject.removeValue(forKey: "autoAttachTmux")

        let host = try decodeHost(from: jsonObject)

        XCTAssertEqual(host.name, "Legacy Host")
        XCTAssertEqual(host.hostname, "legacy.invalid")
        XCTAssertEqual(host.username, "admin")
        XCTAssertNil(host.defaultTmuxSession)
        XCTAssertFalse(host.autoAttachTmux)
        XCTAssertNil(host.tmuxPreferences.defaultSession)
        XCTAssertFalse(host.tmuxPreferences.autoAttach)
    }

    func testHostDecodingWithTmuxPreferencesObject() throws {
        let original = try Host(
            name: "Tmux Host",
            hostname: "tmux.invalid",
            username: "dev"
        )
        var jsonObject = try encodeHostDictionary(original)

        // Inject structured tmuxPreferences object
        jsonObject.removeValue(forKey: "defaultTmuxSession")
        jsonObject.removeValue(forKey: "autoAttachTmux")
        jsonObject["tmuxPreferences"] = [
            "defaultSession": "$2",
            "autoAttach": true,
        ]

        let host = try decodeHost(from: jsonObject)

        XCTAssertEqual(host.defaultTmuxSession, "$2")
        XCTAssertTrue(host.autoAttachTmux)
        XCTAssertEqual(host.tmuxPreferences.defaultSession, "$2")
        XCTAssertTrue(host.tmuxPreferences.autoAttach)
    }

    func testHostDecodingWithFlattenedTmuxKeys() throws {
        let original = try Host(
            name: "Flat Tmux Host",
            hostname: "flat.invalid",
            username: "user"
        )
        var jsonObject = try encodeHostDictionary(original)

        // Inject flat tmux keys
        jsonObject.removeValue(forKey: "tmuxPreferences")
        jsonObject["defaultTmuxSession"] = "workbox"
        jsonObject["autoAttachTmux"] = true

        let host = try decodeHost(from: jsonObject)

        XCTAssertEqual(host.defaultTmuxSession, "workbox")
        XCTAssertTrue(host.autoAttachTmux)
        XCTAssertEqual(host.tmuxPreferences.defaultSession, "workbox")
        XCTAssertTrue(host.tmuxPreferences.autoAttach)
    }

    func testHostEncodingAndRoundTripWithTmuxPreferences() throws {
        let host = try Host(
            name: "RoundTrip Host",
            hostname: "rt.invalid",
            port: 22,
            username: "tester",
            defaultTmuxSession: "main",
            autoAttachTmux: true
        )

        let encodedObject = try encodeHostDictionary(host)
        let decoded = try decodeHost(from: encodedObject)

        XCTAssertEqual(decoded.id, host.id)
        XCTAssertEqual(decoded.name, "RoundTrip Host")
        XCTAssertNil(decoded.defaultTmuxSession)
        XCTAssertTrue(decoded.autoAttachTmux)
        XCTAssertNil(encodedObject["defaultTmuxSession"])
        XCTAssertNil(encodedObject["autoAttachTmux"])
        XCTAssertNil((encodedObject["tmuxPreferences"] as? [String: Any])?["defaultSession"])
    }

    func testLegacyDefaultTargetDecodesButIsNotReemitted() throws {
        let host = try Host(name: "Legacy Target", hostname: "legacy.invalid", username: "user")
        var legacy = try encodeHostDictionary(host)
        legacy["defaultTmuxSession"] = "legacy-main"
        legacy["autoAttachTmux"] = true
        legacy.removeValue(forKey: "tmuxPreferences")
        let decoded = try decodeHost(from: legacy)
        XCTAssertEqual(decoded.defaultTmuxSession, "legacy-main")
        XCTAssertTrue(decoded.autoAttachTmux)
        let reencoded = try encodeHostDictionary(decoded)
        XCTAssertNil(reencoded["defaultTmuxSession"])
        XCTAssertNil(reencoded["autoAttachTmux"])
        XCTAssertNil((reencoded["tmuxPreferences"] as? [String: Any])?["defaultSession"])
    }

    // MARK: - Reconnect Coordinator: Backoff & Jitter Bounds

    func testReconnectCoordinatorBaseBackoffProgression() {
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: -1), 0.0)
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 0), 0.0)
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 1), 1.0)
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 2), 2.0)
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 3), 4.0)
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 4), 8.0)
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 5), 16.0)
        // Capped at 32 seconds
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 6), 32.0)
        XCTAssertEqual(ReconnectCoordinator.baseDelay(for: 7), 32.0)
    }

    func testReconnectCoordinatorJitterBounds() {
        XCTAssertEqual(ReconnectCoordinator.defaultJitter(-1.0), 0.0)
        XCTAssertEqual(ReconnectCoordinator.defaultJitter(0.0), 0.0)

        let expectedBases: [TimeInterval] = [1.0, 2.0, 4.0, 8.0, 16.0]
        var sawPositiveJitter = false

        for (index, base) in expectedBases.enumerated() {
            let attempt = index + 1
            for _ in 0..<200 {
                let jitterOffset = ReconnectCoordinator.defaultJitter(base)
                if jitterOffset > 0.0 {
                    sawPositiveJitter = true
                }
                XCTAssertGreaterThanOrEqual(jitterOffset, 0.0, "Jitter must never be negative")
                let maxAllowedJitter = min(1.0, base * 0.25)
                XCTAssertLessThanOrEqual(
                    jitterOffset, maxAllowedJitter,
                    "Jitter must be bounded by min(1.0, base * 0.25)")

                let totalDelay = ReconnectCoordinator.delay(
                    for: attempt, jitter: ReconnectCoordinator.defaultJitter)
                XCTAssertGreaterThanOrEqual(
                    totalDelay, base, "Total delay must be at least base delay")
                XCTAssertLessThanOrEqual(totalDelay, 32.0, "Total delay must never exceed 32s cap")
            }
        }
        XCTAssertTrue(sawPositiveJitter)
    }

    // MARK: - Reconnect Coordinator: Max Attempts & Retries

    func testReconnectCoordinatorMaxAttemptsExhaustion() async {
        let coordinator = ReconnectCoordinator(
            clock: { _ in },
            jitter: ReconnectCoordinator.zeroJitter
        )

        let attemptsRecorded = ManagedAtomicIntArray()

        let expectation = expectation(description: "Coordinator reaches exhausted")
        await coordinator.setStateChangeHandler { state in
            if case .exhausted(let attempts) = state {
                XCTAssertEqual(attempts, ReconnectCoordinator.maxAttempts)
                expectation.fulfill()
            }
        }

        let run = await coordinator.start { attempt in
            await attemptsRecorded.append(attempt)
            throw TransportError.networkUnavailable
        }
        await run.value

        await fulfillment(of: [expectation], timeout: 2.0)

        let history = await attemptsRecorded.get()
        XCTAssertEqual(
            history, Array(1...ReconnectCoordinator.maxAttempts),
            "Coordinator must execute the configured attempts before exhausting")
        let finalState = await coordinator.state
        XCTAssertEqual(finalState, .exhausted(attempts: ReconnectCoordinator.maxAttempts))
    }

    func testReconnectCoordinatorSuccessHaltsRetries() async {
        let coordinator = ReconnectCoordinator(
            clock: { _ in },
            jitter: ReconnectCoordinator.zeroJitter
        )

        let attemptsRecorded = ManagedAtomicIntArray()

        let expectation = expectation(description: "Coordinator succeeds on attempt 3")
        await coordinator.setStateChangeHandler { state in
            if state == .connected {
                expectation.fulfill()
            }
        }

        let run = await coordinator.start { attempt in
            await attemptsRecorded.append(attempt)
            if attempt < 3 {
                throw TransportError.timeout
            }
            // Attempt 3 succeeds!
        }
        await run.value

        await fulfillment(of: [expectation], timeout: 2.0)

        let history = await attemptsRecorded.get()
        XCTAssertEqual(history, [1, 2, 3], "Retries must stop once connection succeeds")
        let finalState = await coordinator.state
        XCTAssertEqual(finalState, .connected)
    }

    // MARK: - Reconnect Coordinator: Cancellation

    func testReconnectCoordinatorCancellation() async throws {
        let resumeGate = TestGate()
        let coordinator = ReconnectCoordinator(
            clock: { _ in
                await resumeGate.wait()
            },
            jitter: ReconnectCoordinator.zeroJitter
        )

        let cancelledExpectation = expectation(description: "Coordinator enters cancelled state")
        await coordinator.setStateChangeHandler { state in
            if state == .cancelled {
                cancelledExpectation.fulfill()
            }
        }

        await coordinator.start { _ in }

        // Allow start loop to transition into waiting
        try await Task.sleep(nanoseconds: 20_000_000)

        await coordinator.cancel()

        await fulfillment(of: [cancelledExpectation], timeout: 2.0)
        let state = await coordinator.state
        XCTAssertEqual(state, .cancelled)

        // Opening gate after cancellation must not resume retries
        await resumeGate.open()
        try await Task.sleep(nanoseconds: 20_000_000)
        let finalState = await coordinator.state
        XCTAssertEqual(finalState, .cancelled)
    }

    // MARK: - Reconnect Coordinator: Stale Generation Guards

    func testReconnectCoordinatorStaleGenerationGuards() async throws {
        let connectGate = TestGate()
        let startedGate = TestGate()
        let coordinator = ReconnectCoordinator(
            clock: { _ in },
            jitter: ReconnectCoordinator.zeroJitter
        )

        await coordinator.start { attempt in
            await startedGate.open()
            await connectGate.wait()
            // Delayed completion after generation change
        }

        // Wait until connect action has started
        await startedGate.wait()

        // Cancel while connect action is suspended inside connectGate
        await coordinator.cancel()
        let cancelledState = await coordinator.state
        XCTAssertEqual(cancelledState, .cancelled)

        // Now resume the suspended connect action from generation 1
        await connectGate.open()
        try await Task.sleep(nanoseconds: 30_000_000)

        // State must NOT be mutated to .connected by the stale attempt
        let stateAfterStaleCompletion = await coordinator.state
        XCTAssertEqual(
            stateAfterStaleCompletion, .cancelled,
            "Stale attempt completion must be ignored by generation guard")
    }

    func testReconnectCoordinatorCancellationErrorHaltsImmediately() async {
        let coordinator = ReconnectCoordinator(
            clock: { _ in },
            jitter: ReconnectCoordinator.zeroJitter
        )
        let attemptsRecorded = ManagedAtomicIntArray()
        let cancelledExpectation = expectation(description: "Coordinator stays cancelled")

        await coordinator.setStateChangeHandler { state in
            if state == .cancelled {
                cancelledExpectation.fulfill()
            }
        }

        await coordinator.start { attempt in
            await attemptsRecorded.append(attempt)
            throw TransportError.cancelled
        }

        await fulfillment(of: [cancelledExpectation], timeout: 2.0)
        let attempts = await attemptsRecorded.get()
        let finalState = await coordinator.state
        XCTAssertEqual(attempts, [1])
        XCTAssertEqual(finalState, .cancelled)
    }

    func testReconnectCoordinatorNonRetryableErrorHaltsImmediately() async {
        let coordinator = ReconnectCoordinator(
            clock: { _ in },
            jitter: ReconnectCoordinator.zeroJitter
        )

        let attemptsRecorded = ManagedAtomicIntArray()
        let failedExpectation = expectation(
            description: "Coordinator fails immediately on non-retryable error")

        await coordinator.setStateChangeHandler { state in
            if case .failed = state {
                failedExpectation.fulfill()
            }
        }

        await coordinator.start { attempt in
            await attemptsRecorded.append(attempt)
            throw TransportError.hostKeyChanged(old: "SHA256:old", new: "SHA256:new")
        }

        await fulfillment(of: [failedExpectation], timeout: 2.0)

        let history = await attemptsRecorded.get()
        XCTAssertEqual(
            history, [1], "Non-retryable error must halt retries immediately after attempt 1")
    }

    func testReconnectCoordinatorBeforeRunInvokedBeforeFirstStateEmission() async {
        let coordinator = ReconnectCoordinator(
            maxAttempts: 1,
            clock: { _ in },
            jitter: ReconnectCoordinator.zeroJitter
        )
        final class ObservationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var assignedGeneration: Int?
            private var beforeRunPrecededWaiting: Bool?

            func recordAssigned(_ generation: Int) {
                lock.withLock { assignedGeneration = generation }
            }

            func recordWaiting(_ generation: Int) {
                lock.withLock {
                    if beforeRunPrecededWaiting == nil {
                        beforeRunPrecededWaiting = (assignedGeneration == generation)
                    }
                }
            }

            var result: Bool? {
                lock.withLock { beforeRunPrecededWaiting }
            }
        }

        let box = ObservationBox()
        await coordinator.setGenerationStateChangeHandler { state, generation in
            if case .waiting = state {
                box.recordWaiting(generation)
            }
        }

        let task = await coordinator.start(
            beforeRun: { generation in
                box.recordAssigned(generation)
            },
            connect: { _ in }
        )
        await task.value

        XCTAssertEqual(box.result, true)
        XCTAssertTrue(ReconnectCoordinator.isRetryableError(TransportError.networkUnavailable))
        XCTAssertTrue(ReconnectCoordinator.isRetryableError(TransportError.timeout))
        XCTAssertFalse(ReconnectCoordinator.isRetryableError(TransportError.cancelled))
        XCTAssertFalse(ReconnectCoordinator.isRetryableError(TransportError.authenticationRequired))

        struct GenericError: Error {}
        XCTAssertTrue(ReconnectCoordinator.isRetryableError(GenericError()))
    }

    func testReconnectCoordinatorClockFailureCancelsCurrentGeneration() async {
        let coordinator = ReconnectCoordinator(
            maxAttempts: 3,
            clock: { _ in
                throw CancellationError()
            },
            jitter: ReconnectCoordinator.zeroJitter
        )
        let attemptsRecorded = ManagedAtomicIntArray()

        let task = await coordinator.start { attempt in
            await attemptsRecorded.append(attempt)
        }
        await task.value

        let attempts = await attemptsRecorded.get()
        let finalState = await coordinator.state
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertEqual(finalState, .cancelled)
    }

    func testReconnectCoordinatorStaleFinishDoesNotClearNewerActiveTask() async {
        let gen1StartedGate = TestGate()
        let gen1FinishGate = TestGate()
        let gen2StartedGate = TestGate()
        let gen2FinishGate = TestGate()
        let attemptCounter = ManagedAtomicIntArray()
        let gen2CancelledBox = ManagedAtomicBoolBox()

        let coordinator = ReconnectCoordinator(
            maxAttempts: 1,
            clock: { _ in
                let count = await attemptCounter.get().count
                if count >= 1 {
                    await gen2StartedGate.open()
                    await gen2FinishGate.wait()
                    await gen2CancelledBox.set(Task.isCancelled)
                }
            },
            jitter: ReconnectCoordinator.zeroJitter
        )

        let task1 = await coordinator.start { _ in
            await attemptCounter.append(1)
            await gen1StartedGate.open()
            await gen1FinishGate.wait()
        }
        await gen1StartedGate.wait()

        let task2 = await coordinator.start { _ in }
        await gen2StartedGate.wait()

        // Finish generation 1 while generation 2 is suspended; stale finish must not clear activeTask
        await gen1FinishGate.open()
        await task1.value

        await coordinator.cancel()
        await gen2FinishGate.open()
        await task2.value

        let wasCancelled = await gen2CancelledBox.get()
        let finalState = await coordinator.state
        XCTAssertEqual(wasCancelled, true)
        XCTAssertEqual(finalState, .cancelled)
    }

    func testReconnectCoordinatorZeroMaxAttemptsPerformsNoAttempts() async {
        let coordinator = ReconnectCoordinator(
            maxAttempts: 0,
            clock: { _ in },
            jitter: ReconnectCoordinator.zeroJitter
        )
        let attemptsRecorded = ManagedAtomicIntArray()

        let task = await coordinator.start { attempt in
            await attemptsRecorded.append(attempt)
            throw TransportError.networkUnavailable
        }
        await task.value

        let attempts = await attemptsRecorded.get()
        let finalState = await coordinator.state
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertEqual(finalState, .idle)
    }

    // MARK: - Restoration Metadata & In-Memory Store

    func testSessionRestorationMetadataAndInMemoryStore() async throws {
        let hostID = UUID()
        let sessionID = UUID()
        let now = Date()

        let metadata = SessionRestorationMetadata(
            hostID: hostID,
            sessionID: sessionID,
            tmuxSessionID: "$0",
            timestamp: now
        )

        let store = InMemorySessionRestorationStore()
        let initialLoad = try await store.load()
        XCTAssertNil(initialLoad)

        try await store.save(metadata)
        let loaded = try await store.load()
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.hostID, hostID)
        XCTAssertEqual(loaded?.sessionID, sessionID)
        XCTAssertEqual(loaded?.tmuxSessionID, "$0")
        XCTAssertEqual(loaded?.timestamp, now)

        try await store.clear()
        let clearedLoad = try await store.load()
        XCTAssertNil(clearedLoad)
    }
}

// MARK: - Test Helpers

private actor ManagedAtomicIntArray {
    private var values: [Int] = []

    func append(_ value: Int) {
        values.append(value)
    }

    func get() -> [Int] {
        values
    }
}

private actor ManagedAtomicBoolBox {
    private var value: Bool?

    func set(_ newValue: Bool) {
        value = newValue
    }

    func get() -> Bool? {
        value
    }
}

private actor TestGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { cont in
            continuations.append(cont)
        }
    }

    func open() {
        isOpen = true
        for cont in continuations {
            cont.resume()
        }
        continuations.removeAll()
    }
}
