import AVFoundation
import Foundation
import XCTest

@testable import ShhCore
@testable import ShhVoice

final class AudioCaptureRecorderTests: XCTestCase {

    // MARK: - Mocks

    final class MockAudioSessionManager: AudioSessionManaging, @unchecked Sendable {
        var recordPermission: AudioRecordPermission = .granted
        var shouldGrantOnRequest: Bool = true
        var activateCallCount: Int = 0
        var deactivateCallCount: Int = 0
        var activateError: Error?

        func requestRecordPermission() async -> Bool {
            shouldGrantOnRequest
        }

        func activateSession() throws {
            activateCallCount += 1
            if let activateError {
                throw activateError
            }
        }

        func deactivateSession() throws {
            deactivateCallCount += 1
        }
    }

    final class MockAudioRecordingEngine: AudioRecordingEngine, @unchecked Sendable {
        var isRecording: Bool = false
        var currentTime: TimeInterval = 1.0
        var recordResult: Bool = true
        var recordCallCount: Int = 0
        var stopCallCount: Int = 0

        func record() -> Bool {
            recordCallCount += 1
            if recordResult {
                isRecording = true
                return true
            }
            return false
        }

        func stop() {
            stopCallCount += 1
            isRecording = false
        }
    }

    final class MockAudioRecordingEngineFactory: AudioRecordingEngineFactory, @unchecked Sendable {
        let engine: MockAudioRecordingEngine
        var errorToThrow: Error?

        init(engine: MockAudioRecordingEngine) {
            self.engine = engine
        }

        func makeEngine(url: URL, settings: [String: Any]) throws -> any AudioRecordingEngine {
            if let errorToThrow {
                throw errorToThrow
            }
            return engine
        }
    }

    final class MockAudioLifecycleNotifier: AudioLifecycleNotifier, @unchecked Sendable {
        private let lock = NSLock()
        private var interruptionHandler: (@Sendable (AudioInterruptionEvent) -> Void)?
        private var routeChangeHandler: (@Sendable (AudioRouteChangeEvent) -> Void)?
        private var backgroundHandler: (@Sendable () -> Void)?

        func observe(
            onInterruption: @escaping @Sendable (AudioInterruptionEvent) -> Void,
            onRouteChange: @escaping @Sendable (AudioRouteChangeEvent) -> Void,
            onBackground: @escaping @Sendable () -> Void
        ) -> [Any] {
            lock.lock()
            defer { lock.unlock() }
            self.interruptionHandler = onInterruption
            self.routeChangeHandler = onRouteChange
            self.backgroundHandler = onBackground
            return ["token_1"]
        }

        func removeObservers(_ tokens: [Any]) {
            lock.lock()
            defer { lock.unlock() }
            self.interruptionHandler = nil
            self.routeChangeHandler = nil
            self.backgroundHandler = nil
        }

        func fireInterruption(_ event: AudioInterruptionEvent) {
            lock.lock()
            let handler = interruptionHandler
            lock.unlock()
            handler?(event)
        }

        func fireRouteChange(_ reason: AudioRouteChangeEvent) {
            lock.lock()
            let handler = routeChangeHandler
            lock.unlock()
            handler?(reason)
        }

        func fireBackground() {
            lock.lock()
            let handler = backgroundHandler
            lock.unlock()
            handler?()
        }
    }

    final class ControlledAudioRecorderSleeper: AudioRecorderSleeper, @unchecked Sendable {
        private let lock = NSLock()
        private let startedContinuation: AsyncStream<Void>.Continuation
        private var releaseContinuation: CheckedContinuation<Void, Error>?
        private var releaseRequested = false
        let started: AsyncStream<Void>

        init() {
            let (started, continuation) = AsyncStream<Void>.makeStream()
            self.started = started
            self.startedContinuation = continuation
        }

        func sleep(for _: TimeInterval) async throws {
            startedContinuation.yield(())
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if releaseRequested {
                    lock.unlock()
                    continuation.resume()
                } else {
                    releaseContinuation = continuation
                    lock.unlock()
                }
            }
        }

        func waitUntilStarted() async {
            for await _ in started {
                return
            }
        }

        func release() {
            lock.lock()
            let continuation = releaseContinuation
            releaseContinuation = nil
            if continuation == nil {
                releaseRequested = true
            }
            lock.unlock()
            continuation?.resume()
        }
    }

    private func eventually(
        timeoutNanoseconds: UInt64 = 1_000_000_000,
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return await condition()
    }

    private struct RecorderFixture {
        let recorder: AudioCaptureRecorder
        let session: MockAudioSessionManager
        let engine: MockAudioRecordingEngine
        let notifier: MockAudioLifecycleNotifier
        let createdHandle: Box<AudioRecordingHandle?>
    }

    private func makeRecorder(
        maxDuration: TimeInterval = 300.0,
        minDuration: TimeInterval = 0.0,
        wavDuration: TimeInterval? = 0.5,
        timeoutSleeper: any AudioRecorderSleeper = TaskAudioRecorderSleeper(),
        configureSession: (MockAudioSessionManager) -> Void = { _ in },
        configureEngine: (MockAudioRecordingEngine) -> Void = { _ in },
        onInterruption: (@Sendable () -> Void)? = nil
    ) -> RecorderFixture {
        let session = MockAudioSessionManager()
        configureSession(session)
        let engine = MockAudioRecordingEngine()
        configureEngine(engine)
        let factory = MockAudioRecordingEngineFactory(engine: engine)
        let notifier = MockAudioLifecycleNotifier()
        let createdHandle = Box<AudioRecordingHandle?>(nil)
        let recorder = AudioCaptureRecorder(
            maxDuration: maxDuration,
            minDuration: minDuration,
            sessionManager: session,
            engineFactory: factory,
            lifecycleNotifier: notifier,
            timeoutSleeper: timeoutSleeper,
            tempFileFactory: {
                let handle: AudioRecordingHandle
                if let wavDuration {
                    handle = try makeTempWavHandle(duration: wavDuration)
                } else {
                    handle = try AudioRecordingHandle.createTemporary(fileExtension: "wav")
                }
                createdHandle.value = handle
                return handle
            },
            onInterruption: onInterruption
        )
        return RecorderFixture(
            recorder: recorder,
            session: session,
            engine: engine,
            notifier: notifier,
            createdHandle: createdHandle
        )
    }

    private func assertAudioRecorderError(
        _ expected: AudioRecorderError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> some Any
    ) async {
        await assertAudioRecorderError(
            file: file,
            line: line,
            operation: operation,
            verify: { error in
                XCTAssertEqual(error, expected, file: file, line: line)
            }
        )
    }

    private func assertAudioRecorderError(
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: () async throws -> some Any,
        verify: (AudioRecorderError) -> Void
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected AudioRecorderError", file: file, line: line)
        } catch let err as AudioRecorderError {
            verify(err)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    // MARK: - Lifecycle & Deletion Tests

    func testHappyPathRecordingLifecycleAndGuaranteedCleanup() async throws {
        let fixture = makeRecorder(maxDuration: 10.0, minDuration: 0.05)

        try await fixture.recorder.start()
        let isRec = await fixture.recorder.isRecording
        XCTAssertTrue(isRec)
        XCTAssertEqual(fixture.session.activateCallCount, 1)
        XCTAssertEqual(fixture.engine.recordCallCount, 1)
        XCTAssertNotNil(fixture.createdHandle.value)
        XCTAssertTrue(fixture.createdHandle.value!.exists)

        try await Task.sleep(nanoseconds: 60_000_000)  // 60ms to exceed minDuration

        let stopHandle = try await fixture.recorder.stop()
        let isRecAfter = await fixture.recorder.isRecording
        XCTAssertFalse(isRecAfter)
        XCTAssertEqual(fixture.session.deactivateCallCount, 1)
        XCTAssertEqual(fixture.engine.stopCallCount, 1)
        XCTAssertTrue(stopHandle.exists)
        XCTAssertGreaterThan(stopHandle.duration ?? 0, 0)

        // Verify guaranteed deletion when caller cleans up handle
        stopHandle.cleanup()
        XCTAssertFalse(stopHandle.exists)
    }

    func testStopWhenNotRecordingThrows() async {
        let recorder = AudioCaptureRecorder()
        await assertAudioRecorderError(.notRecording) {
            try await recorder.stop()
        }
    }

    func testStartWhenAlreadyRecordingThrows() async throws {
        let fixture = makeRecorder()

        try await fixture.recorder.start()
        defer {
            Task { await fixture.recorder.cancel() }
            fixture.createdHandle.value?.cleanup()
        }

        await assertAudioRecorderError(.alreadyRecording) {
            try await fixture.recorder.start()
        }
    }

    func testPermissionDeniedRejectsRecordingWithoutTempFileLeak() async {
        let fixture = makeRecorder(configureSession: { session in
            session.recordPermission = .denied
        })

        await assertAudioRecorderError(.permissionDenied) {
            try await fixture.recorder.start()
        }
        XCTAssertNil(
            fixture.createdHandle.value,
            "Temporary file must not be created when permission is denied"
        )
        XCTAssertEqual(fixture.engine.recordCallCount, 0)
    }

    func testUndeterminedPermissionRefusedThrowsPermissionDenied() async {
        let fixture = makeRecorder(configureSession: { session in
            session.recordPermission = .undetermined
            session.shouldGrantOnRequest = false
        })

        await assertAudioRecorderError(.permissionDenied) {
            try await fixture.recorder.start()
        }
    }

    func testAudioSessionActivationFailureCleansUp() async {
        let fixture = makeRecorder(configureSession: { session in
            session.activateError = NSError(
                domain: "AVAudioSession",
                code: -50,
                userInfo: [NSLocalizedDescriptionKey: "Failed"]
            )
        })

        await assertAudioRecorderError(
            operation: {
                try await fixture.recorder.start()
            },
            verify: { err in
                guard case .deviceUnavailable = err else {
                    XCTFail("Expected deviceUnavailable, got \(err)")
                    return
                }
            }
        )
    }

    func testEngineRecordRefusalCleansUpTemporaryFileAndSession() async throws {
        let fixture = makeRecorder(
            wavDuration: nil,
            configureEngine: { engine in
                engine.recordResult = false
            })

        await assertAudioRecorderError(
            operation: {
                try await fixture.recorder.start()
            },
            verify: { err in
                guard case .captureFailed = err else {
                    XCTFail("Expected captureFailed, got \(err)")
                    return
                }
            }
        )
        XCTAssertEqual(fixture.session.deactivateCallCount, 1)
        XCTAssertNotNil(fixture.createdHandle.value)
        XCTAssertFalse(
            fixture.createdHandle.value!.exists,
            "Temporary file must be deleted on capture failure"
        )
    }

    func testCancellationGuaranteesFileDeletion() async throws {
        let fixture = makeRecorder()

        try await fixture.recorder.start()
        XCTAssertTrue(fixture.createdHandle.value!.exists)

        await fixture.recorder.cancel()
        let isRec = await fixture.recorder.isRecording
        XCTAssertFalse(isRec)
        XCTAssertEqual(fixture.session.deactivateCallCount, 1)
        XCTAssertEqual(fixture.engine.stopCallCount, 1)
        XCTAssertFalse(
            fixture.createdHandle.value!.exists,
            "File must be immediately deleted upon cancellation"
        )
    }

    // MARK: - Interruption, Route Change & Background Tests

    func testAudioInterruptionBeganImmediatelyCancelsAndDeletesFile() async throws {
        let fixture = makeRecorder()

        try await fixture.recorder.start()
        XCTAssertTrue(fixture.createdHandle.value!.exists)

        fixture.notifier.fireInterruption(.began)
        try await Task.sleep(nanoseconds: 50_000_000)

        let isRec = await fixture.recorder.isRecording
        XCTAssertFalse(isRec)
        XCTAssertFalse(
            fixture.createdHandle.value!.exists,
            "Interruption must delete temporary file"
        )
        XCTAssertEqual(fixture.session.deactivateCallCount, 1)
    }

    func testRouteChangeOldDeviceUnavailableCancelsAndDeletesFile() async throws {
        let fixture = makeRecorder()

        try await fixture.recorder.start()
        XCTAssertTrue(fixture.createdHandle.value!.exists)

        fixture.notifier.fireRouteChange(.oldDeviceUnavailable)
        try await Task.sleep(nanoseconds: 50_000_000)

        let isRec = await fixture.recorder.isRecording
        XCTAssertFalse(isRec)
        XCTAssertFalse(
            fixture.createdHandle.value!.exists,
            "Route disconnection must delete temporary file"
        )
        XCTAssertEqual(fixture.session.deactivateCallCount, 1)
    }

    func testAppBackgroundCancelsAndDeletesFileImmediately() async throws {
        let fixture = makeRecorder()

        try await fixture.recorder.start()
        XCTAssertTrue(fixture.createdHandle.value!.exists)

        fixture.notifier.fireBackground()
        try await Task.sleep(nanoseconds: 50_000_000)

        let isRec = await fixture.recorder.isRecording
        XCTAssertFalse(isRec)
        XCTAssertFalse(
            fixture.createdHandle.value!.exists,
            "Backgrounding must immediately delete temporary file"
        )
        XCTAssertEqual(fixture.session.deactivateCallCount, 1)
    }

    func testMaxDurationTimeoutCancelsAndCleansUp() async throws {
        let sleeper = ControlledAudioRecorderSleeper()
        let fixture = makeRecorder(maxDuration: 0.05, timeoutSleeper: sleeper)

        try await fixture.recorder.start()
        XCTAssertTrue(fixture.createdHandle.value!.exists)

        // Release the injected timer only after the timeout task is known to be waiting.
        await sleeper.waitUntilStarted()
        sleeper.release()

        let cleanupCompleted = await eventually {
            let isRecording = await fixture.recorder.isRecording
            let timeoutTaskIsActive = await fixture.recorder.hasActiveMaxDurationTask
            return !isRecording && !fixture.createdHandle.value!.exists && !timeoutTaskIsActive
        }
        XCTAssertTrue(cleanupCompleted, "Timeout cleanup did not complete before the hard deadline")
        let isRecordingAfterTimeout = await fixture.recorder.isRecording
        XCTAssertFalse(isRecordingAfterTimeout)
        XCTAssertFalse(
            fixture.createdHandle.value!.exists, "Exceeding max duration must clean up file")
        XCTAssertEqual(fixture.engine.stopCallCount, 1, "Timeout must stop recording exactly once")
        XCTAssertEqual(
            fixture.session.deactivateCallCount, 1, "Timeout must deactivate audio exactly once")
        let timeoutTaskIsActiveAfterCleanup = await fixture.recorder.hasActiveMaxDurationTask
        XCTAssertFalse(timeoutTaskIsActiveAfterCleanup, "Timeout task must be torn down")
    }

    func testRecordingTooShortThrowsAndDeletesFile() async throws {
        let fixture = makeRecorder(minDuration: 5.0, wavDuration: 0.1)

        try await fixture.recorder.start()
        XCTAssertTrue(fixture.createdHandle.value!.exists)

        await assertAudioRecorderError(.recordingTooShort) {
            try await fixture.recorder.stop()
        }
        XCTAssertFalse(
            fixture.createdHandle.value!.exists,
            "Too short recording must delete temporary file"
        )
    }

    func testInterruptionInvokesOnInterruptionCallback() async throws {
        let callbackBox = Box<Bool>(false)
        let fixture = makeRecorder(
            wavDuration: nil,
            onInterruption: {
                callbackBox.value = true
            })

        try await fixture.recorder.start()
        fixture.notifier.fireInterruption(.began)

        try await Task.sleep(nanoseconds: 50_000_000)

        let isRec = await fixture.recorder.isRecording
        XCTAssertFalse(isRec)
        XCTAssertTrue(
            callbackBox.value,
            "onInterruption callback must be invoked when audio interruption begins"
        )
    }

    func testRouteChangeInvokesOnInterruptionCallback() async throws {
        let callbackBox = Box<Bool>(false)
        let fixture = makeRecorder(
            wavDuration: nil,
            onInterruption: {
                callbackBox.value = true
            })

        try await fixture.recorder.start()
        fixture.notifier.fireRouteChange(.oldDeviceUnavailable)

        try await Task.sleep(nanoseconds: 50_000_000)

        let isRec = await fixture.recorder.isRecording
        XCTAssertFalse(isRec)
        XCTAssertTrue(
            callbackBox.value,
            "onInterruption callback must be invoked when audio route disconnects"
        )
    }
}
