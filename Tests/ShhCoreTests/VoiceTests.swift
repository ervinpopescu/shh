import XCTest

@testable import ShhCore

final class VoiceTests: XCTestCase {

    // MARK: - Mock Helpers

    actor MockAudioRecorder: AudioRecorder {
        var startCallCount = 0
        var stopCallCount = 0
        var cancelCallCount = 0
        var handleToReturn: AudioRecordingHandle?
        var startError: Error?

        func setHandleToReturn(_ handle: AudioRecordingHandle?) {
            self.handleToReturn = handle
        }

        func start() async throws {
            startCallCount += 1
            if let startError { throw startError }
        }

        func setStartError(_ error: Error?) {
            startError = error
        }

        func stop() async throws -> AudioRecordingHandle {
            stopCallCount += 1
            if let handle = handleToReturn { return handle }
            return try AudioRecordingHandle.createTemporary()
        }

        func cancel() async {
            cancelCallCount += 1
        }
    }

    actor MockTranscriber: LocalTranscriber {
        var textToReturn: String = "echo hello"
        var delaySeconds: TimeInterval = 0
        var holdAfterProgress = false
        var progressValue: Double?
        var progressWaiters: [CheckedContinuation<Double, Never>] = []
        var releaseContinuation: CheckedContinuation<Void, Never>?

        func setTextToReturn(_ text: String) {
            self.textToReturn = text
        }

        func setDelaySeconds(_ delay: TimeInterval) {
            self.delaySeconds = delay
        }

        func setHoldAfterProgress(_ hold: Bool) {
            self.holdAfterProgress = hold
        }

        func waitForProgress() async -> Double {
            if let progressValue { return progressValue }
            return await withCheckedContinuation { continuation in
                progressWaiters.append(continuation)
            }
        }

        func releaseHeldTranscription() {
            releaseContinuation?.resume()
            releaseContinuation = nil
        }

        private func recordProgress(_ value: Double) {
            progressValue = value
            let waiters = progressWaiters
            progressWaiters.removeAll()
            for waiter in waiters {
                waiter.resume(returning: value)
            }
        }

        func transcribe(
            recording: AudioRecordingHandle,
            progress: (@Sendable (Double) -> Void)?
        ) async throws -> String {
            if delaySeconds > 0 {
                try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            }
            progress?(0.5)
            recordProgress(0.5)
            if holdAfterProgress {
                await withCheckedContinuation { continuation in
                    releaseContinuation = continuation
                }
            }
            progress?(1.0)
            return textToReturn
        }

        func transcribe(audio: Data) async throws -> String {
            return textToReturn
        }
    }

    // MARK: - 1. State Transitions

    func testSpeechComposerStateTransitions() {
        var state: SpeechComposerState = .idle
        XCTAssertEqual(state, .idle)
        XCTAssertFalse(state.isRecording)
        XCTAssertFalse(state.isTranscribing)
        XCTAssertNil(state.previewState)
        XCTAssertNil(state.previewText)

        state = .recording
        XCTAssertTrue(state.isRecording)
        XCTAssertFalse(state.isTranscribing)

        state = .recordingWithDuration(3.5)
        XCTAssertTrue(state.isRecording)

        state = .transcribing
        XCTAssertFalse(state.isRecording)
        XCTAssertTrue(state.isTranscribing)

        state = .transcribingWithProgress(fractionCompleted: 0.85)
        XCTAssertTrue(state.isTranscribing)

        let preview = VoicePreviewState(originalTranscript: "ls -la")
        state = .preview(preview)
        XCTAssertFalse(state.isRecording)
        XCTAssertFalse(state.isTranscribing)
        XCTAssertEqual(state.previewText, "ls -la")
        XCTAssertEqual(state.previewState?.decision, .manualSendRequired(command: "ls -la"))

        state = .cancelled
        XCTAssertFalse(state.isRecording)

        state = .unavailable
        XCTAssertEqual(state, .unavailable)

        state = .unavailableWithReason("Microphone disabled")
        XCTAssertEqual(state, .unavailableWithReason("Microphone disabled"))

        state = .failed(.cancelled)
        XCTAssertEqual(state, .failed(.cancelled))

        // Backward compatibility factory method
        let compatState = SpeechComposerState.preview(text: "uname -a")
        XCTAssertEqual(compatState.previewText, "uname -a")
    }

    func testVoiceModelStateTransitions() {
        var modelState: VoiceModelState = .notInstalled
        XCTAssertFalse(modelState.isReady)

        modelState = .downloading(fractionCompleted: 0.45)
        XCTAssertFalse(modelState.isReady)

        let date = Date()
        modelState = .installed(installedAt: date)
        XCTAssertTrue(modelState.isReady)

        modelState = .degraded(reason: "Low disk space")
        XCTAssertFalse(modelState.isReady)

        modelState = .unavailable(reason: "Network offline")
        XCTAssertFalse(modelState.isReady)
    }

    func testVoiceProviderStateTransitions() {
        var providerState: VoiceProviderState = .uninitialized
        XCTAssertFalse(providerState.isReady)

        providerState = .ready
        XCTAssertTrue(providerState.isReady)

        providerState = .busy
        XCTAssertFalse(providerState.isReady)

        providerState = .unavailable(reason: "Whisper framework not linked")
        XCTAssertFalse(providerState.isReady)

        providerState = .failed(.modelUnavailable)
        XCTAssertFalse(providerState.isReady)
    }

    func testVoiceSessionCoordinatorPublishesTranscriptionProgress() async throws {
        let recorder = MockAudioRecorder()
        let transcriber = MockTranscriber()
        await transcriber.setHoldAfterProgress(true)
        let coordinator = VoiceSessionCoordinator(recorder: recorder, transcriber: transcriber)
        let host = try Host(
            name: "ProgressBox", hostname: "progress.invalid", username: "dev",
            voicePolicy: .enabled
        )

        try await coordinator.startRecording(host: host, mode: .shellCommand)
        let transcriptionTask = Task {
            try await coordinator.stopRecordingAndTranscribe(host: host, mode: .shellCommand)
        }
        defer {
            Task { await transcriber.releaseHeldTranscription() }
        }

        let emittedProgress = await transcriber.waitForProgress()
        XCTAssertEqual(emittedProgress, 0.5)

        var progressState = await coordinator.state
        for _ in 0..<1000 {
            if case .transcribingWithProgress = progressState { break }
            await Task.yield()
            progressState = await coordinator.state
        }
        XCTAssertEqual(progressState, .transcribingWithProgress(fractionCompleted: 0.5))

        await transcriber.releaseHeldTranscription()
        _ = try await transcriptionTask.value
    }

    func testVoiceSessionCoordinatorHappyPathLifecycle() async throws {
        let recorder = MockAudioRecorder()
        let transcriber = MockTranscriber()
        await transcriber.setTextToReturn("git status")
        let coordinator = VoiceSessionCoordinator(recorder: recorder, transcriber: transcriber)

        let host = try Host(
            name: "TestBox", hostname: "box.invalid", username: "dev", voicePolicy: .enabled)

        let initialState = await coordinator.state
        XCTAssertEqual(initialState, .idle)

        // 1. Start recording
        try await coordinator.startRecording(host: host, mode: .shellCommand)
        let recordingState = await coordinator.state
        XCTAssertEqual(recordingState, .recording)
        let startCalls = await recorder.startCallCount
        XCTAssertEqual(startCalls, 1)

        // 2. Stop recording and transcribe
        let preview = try await coordinator.stopRecordingAndTranscribe(
            host: host, mode: .shellCommand)

        let stopCalls = await recorder.stopCallCount
        XCTAssertEqual(stopCalls, 1)
        XCTAssertEqual(preview.originalTranscript, "git status")
        XCTAssertEqual(preview.text, "git status")
        XCTAssertEqual(preview.decision, .manualSendRequired(command: "git status"))
        XCTAssertFalse(preview.isEdited)

        let finalState = await coordinator.state
        XCTAssertEqual(finalState.previewText, "git status")

        // 3. Reset
        await coordinator.reset()
        let resetState = await coordinator.state
        XCTAssertEqual(resetState, .idle)
    }

    // MARK: - 2. Mode Routing & No Auto-Execution Invariant

    func testShellCommandRouting() throws {
        struct RoutingCase {
            let transcript: String
            let expected: VoiceRoutingDecision
            let isReview: Bool
            let isBlocked: Bool
        }

        let router = VoiceCommandRouter()
        let policy = HostVoicePolicy.enabled
        let blockedReason = "Command is blocked by safety policy"
        let cases: [RoutingCase] = [
            RoutingCase(
                transcript: "ls -la",
                expected: .manualSendRequired(command: "ls -la"),
                isReview: false,
                isBlocked: false
            ),
            RoutingCase(
                transcript: "git status",
                expected: .manualSendRequired(command: "git status"),
                isReview: false,
                isBlocked: false
            ),
            RoutingCase(
                transcript: "reboot",
                expected: .reviewRequired(command: "reboot"),
                isReview: true,
                isBlocked: false
            ),
            RoutingCase(
                transcript: "rm notes.txt",
                expected: .reviewRequired(command: "rm notes.txt"),
                isReview: true,
                isBlocked: false
            ),
            RoutingCase(
                transcript: "cat file | grep pattern",
                expected: .reviewRequired(command: "cat file | grep pattern"),
                isReview: true,
                isBlocked: false
            ),
            RoutingCase(
                transcript: "rm -rf /",
                expected: .blocked(reason: blockedReason),
                isReview: false,
                isBlocked: true
            ),
            RoutingCase(
                transcript: ":(){ :|:& };:",
                expected: .blocked(reason: blockedReason),
                isReview: false,
                isBlocked: true
            ),
            RoutingCase(
                transcript: "tmux kill-server",
                expected: .blocked(reason: blockedReason),
                isReview: false,
                isBlocked: true
            ),
        ]

        for testCase in cases {
            let decision = router.route(
                transcript: testCase.transcript, mode: .shellCommand, hostPolicy: policy)
            XCTAssertEqual(decision, testCase.expected)
            XCTAssertFalse(decision.allowsAutomaticExecution)
            XCTAssertEqual(decision.requiresReview, testCase.isReview)
            XCTAssertEqual(decision.isBlocked, testCase.isBlocked)
            if !testCase.isReview && !testCase.isBlocked {
                XCTAssertTrue(decision.requiresManualAction)
            }
        }
    }

    func testInsertOnlyRoutingNeverExecutes() {
        let router = VoiceCommandRouter()
        let policy = HostVoicePolicy.enabled

        // Normal text
        let insert1 = router.route(
            transcript: "def calculate_total():", mode: .insertOnly, hostPolicy: policy)
        XCTAssertEqual(insert1, .insertPendingConfirmation(text: "def calculate_total():"))
        XCTAssertFalse(insert1.allowsAutomaticExecution)
        XCTAssertTrue(insert1.requiresManualAction)

        // Text that would be dangerous shell commands is preserved as raw text insertion, NOT blocked or run
        let dangerousText = "rm -rf / && reboot"
        let insert2 = router.route(transcript: dangerousText, mode: .insertOnly, hostPolicy: policy)
        XCTAssertEqual(insert2, .insertPendingConfirmation(text: dangerousText))
        XCTAssertFalse(insert2.allowsAutomaticExecution)
        XCTAssertFalse(insert2.isBlocked)
    }

    func testAgentMessageRoutingNeverExecutesShell() {
        let router = VoiceCommandRouter()
        let policy = HostVoicePolicy.enabled

        // Normal prompt
        let prompt = "Explain the failing test in ReconnectCoordinator"
        let decision1 = router.route(transcript: prompt, mode: .agentMessage, hostPolicy: policy)
        XCTAssertEqual(decision1, .agentDispatchPendingConfirmation(message: prompt))
        XCTAssertFalse(decision1.allowsAutomaticExecution)
        XCTAssertTrue(decision1.requiresManualAction)

        // Shell-like text in agentMessage mode is staged for agent dispatch, NOT executed in shell
        let shellPrompt = "run tests for me"
        let decision2 = router.route(
            transcript: shellPrompt, mode: .agentMessage, hostPolicy: policy)
        XCTAssertEqual(decision2, .agentDispatchPendingConfirmation(message: shellPrompt))
        XCTAssertFalse(decision2.allowsAutomaticExecution)
    }

    func testEmptyTranscriptRoutingIsRejected() {
        let router = VoiceCommandRouter()
        let policy = HostVoicePolicy.enabled

        let emptyDecision = router.route(transcript: "", mode: .shellCommand, hostPolicy: policy)
        XCTAssertEqual(emptyDecision, .rejected(reason: "Voice transcript is empty"))
        XCTAssertFalse(emptyDecision.allowsAutomaticExecution)
        XCTAssertTrue(emptyDecision.isRejected)

        let whitespaceDecision = router.route(
            transcript: "   \n\t  ", mode: .insertOnly, hostPolicy: policy)
        XCTAssertEqual(whitespaceDecision, .rejected(reason: "Voice transcript is empty"))
    }

    func testAllRoutingDecisionsForbidAutoExecution() {
        // Exhaustive assertion: No case of VoiceRoutingDecision ever allows automatic execution
        let decisions: [VoiceRoutingDecision] = [
            .blocked(reason: "Safety"),
            .reviewRequired(command: "reboot"),
            .manualSendRequired(command: "ls"),
            .insertPendingConfirmation(text: "hello"),
            .agentDispatchPendingConfirmation(message: "help"),
            .rejected(reason: "Disabled"),
        ]

        for decision in decisions {
            XCTAssertFalse(
                decision.allowsAutomaticExecution,
                "Invariant violated: Decision \(decision) must not allow automatic execution"
            )
        }
    }

    // MARK: - 3. Production Policy & Host Enforcement

    func testDisabledHostVoicePolicyRejectsRoutingAndStart() async throws {
        let router = VoiceCommandRouter()
        let disabledPolicy = HostVoicePolicy.disabled

        let decision = router.route(
            transcript: "ls -la", mode: .shellCommand, hostPolicy: disabledPolicy)
        XCTAssertEqual(decision, .rejected(reason: "Voice input is disabled for this host"))
        XCTAssertFalse(decision.allowsAutomaticExecution)
        XCTAssertTrue(decision.isRejected)

        // Test coordinator rejects startRecording immediately before touching microphone
        let recorder = MockAudioRecorder()
        let transcriber = MockTranscriber()
        let coordinator = VoiceSessionCoordinator(recorder: recorder, transcriber: transcriber)

        let host = try Host(
            name: "Prod Host", hostname: "prod.invalid", username: "root", voicePolicy: .disabled)
        XCTAssertFalse(host.isVoiceEnabled)

        do {
            try await coordinator.startRecording(host: host, mode: .shellCommand)
            XCTFail("startRecording should have thrown on disabled host")
        } catch let err as TranscriptionError {
            XCTAssertEqual(err, .hostPolicyDisabled(hostID: host.id))
        }

        let startCalls = await recorder.startCallCount
        XCTAssertEqual(
            startCalls, 0, "Microphone must never be engaged when host voice policy is disabled")
        let state = await coordinator.state
        XCTAssertEqual(state, .failed(.hostPolicyDisabled(hostID: host.id)))
    }

    func testHostPolicyRestrictedModes() async throws {
        let router = VoiceCommandRouter()
        // Allow insertOnly ONLY
        let restrictedPolicy = HostVoicePolicy(isEnabled: true, allowedModes: [.insertOnly])

        // insertOnly is permitted
        let insertDecision = router.route(
            transcript: "echo hello", mode: .insertOnly, hostPolicy: restrictedPolicy)
        XCTAssertEqual(insertDecision, .insertPendingConfirmation(text: "echo hello"))

        // shellCommand is rejected
        let shellDecision = router.route(
            transcript: "echo hello", mode: .shellCommand, hostPolicy: restrictedPolicy)
        XCTAssertEqual(
            shellDecision,
            .rejected(reason: "Voice mode 'shellCommand' is not permitted by host policy"))

        // agentMessage is rejected
        let agentDecision = router.route(
            transcript: "help", mode: .agentMessage, hostPolicy: restrictedPolicy)
        XCTAssertEqual(
            agentDecision,
            .rejected(reason: "Voice mode 'agentMessage' is not permitted by host policy"))

        // Coordinator rejects starting in forbidden mode
        let recorder = MockAudioRecorder()
        let coordinator = VoiceSessionCoordinator(recorder: recorder)
        let host = try Host(
            name: "Restricted", hostname: "res.invalid", username: "dev",
            voicePolicy: restrictedPolicy)

        do {
            try await coordinator.startRecording(host: host, mode: .shellCommand)
            XCTFail("Should reject start in shellCommand mode")
        } catch let err as TranscriptionError {
            if case .transcriptionFailed(let reason) = err {
                XCTAssertTrue(reason.contains("shellCommand"))
            } else {
                XCTFail("Unexpected error: \(err)")
            }
        }
        let startCalls = await recorder.startCallCount
        XCTAssertEqual(startCalls, 0)
    }

    // MARK: - 4. Cancellation & File Cleanup

    func testStartRecordingFailurePublishesFailedState() async throws {
        let recorder = MockAudioRecorder()
        await recorder.setStartError(AudioRecorderError.permissionDenied)
        let coordinator = VoiceSessionCoordinator(recorder: recorder)
        let host = try Host(
            name: "Box", hostname: "b.invalid", username: "dev", voicePolicy: .enabled)

        do {
            try await coordinator.startRecording(host: host, mode: .shellCommand)
            XCTFail("Expected recorder failure")
        } catch let error as TranscriptionError {
            XCTAssertEqual(error, .recorderError(.permissionDenied))
        }
        let state = await coordinator.state
        XCTAssertEqual(state, .failed(.recorderError(.permissionDenied)))
    }

    func testCancelDuringRecordingCleansUp() async throws {
        let recorder = MockAudioRecorder()
        let coordinator = VoiceSessionCoordinator(recorder: recorder)
        let host = try Host(
            name: "Box", hostname: "b.invalid", username: "dev", voicePolicy: .enabled)

        try await coordinator.startRecording(host: host, mode: .shellCommand)
        let recState = await coordinator.state
        XCTAssertEqual(recState, .recording)

        await coordinator.cancel()
        let cancelCalls = await recorder.cancelCallCount
        XCTAssertEqual(cancelCalls, 1)
        let cancelState = await coordinator.state
        XCTAssertEqual(cancelState, .cancelled)
    }

    func testCancelDuringTranscribingCleansUpTemporaryFile() async throws {
        let recorder = MockAudioRecorder()
        let tempHandle = try AudioRecordingHandle.createTemporary()
        await recorder.setHandleToReturn(tempHandle)
        try Data("dummy audio".utf8).write(to: tempHandle.fileURL)
        XCTAssertTrue(tempHandle.exists)

        let transcriber = MockTranscriber()
        await transcriber.setDelaySeconds(0.5)  // Long enough to cancel mid-flight

        let coordinator = VoiceSessionCoordinator(recorder: recorder, transcriber: transcriber)
        let host = try Host(
            name: "Box", hostname: "b.invalid", username: "dev", voicePolicy: .enabled)

        try await coordinator.startRecording(host: host, mode: .shellCommand)

        let task = Task {
            try await coordinator.stopRecordingAndTranscribe(host: host, mode: .shellCommand)
        }

        // Give it a moment to enter transcribing
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        await coordinator.cancel()

        do {
            _ = try await task.value
            XCTFail("Task should throw cancelled error")
        } catch {
            // Expected cancellation error
        }

        let finalState = await coordinator.state
        XCTAssertEqual(finalState, .cancelled)
        XCTAssertFalse(
            tempHandle.exists, "Temporary audio recording file must be cleaned up on cancellation")
    }

    func testWithTemporaryHandleGuaranteesCleanupOnThrow() async {
        var recordedURL: URL?
        do {
            try await AudioRecordingHandle.withTemporaryHandle { handle in
                recordedURL = handle.url
                XCTAssertTrue(handle.exists)
                throw AudioRecorderError.captureFailed(reason: "intentional error")
            }
            XCTFail("Should have thrown")
        } catch {
            // Expected
        }

        if let recordedURL {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: recordedURL.path),
                "File must be cleaned up even if body throws")
        }
    }

    // MARK: - 5. Audio Recording Handle Security & Operations

    func testAudioRecordingHandleSecurePermissionsAndOperations() throws {
        let handle = try AudioRecordingHandle.createTemporary(fileExtension: "m4a")
        XCTAssertTrue(handle.exists)
        XCTAssertEqual(handle.url, handle.fileURL)

        // Verify POSIX permissions 0600 (owner read/write only)
        let attrs = try FileManager.default.attributesOfItem(atPath: handle.url.path)
        let posixPerms = attrs[.posixPermissions] as? NSNumber
        XCTAssertEqual(
            posixPerms?.intValue, 0o600,
            "Secure temporary recording handle must have 0600 permissions")

        #if !targetEnvironment(simulator) && !os(Linux)
        let protection = attrs[.protectionKey] as? FileProtectionType
        XCTAssertTrue(
            protection == .complete || protection == .completeUntilFirstUserAuthentication,
            "Recording file must have secure file protection (complete or completeUntilFirstUserAuthentication), got \(String(describing: protection))"
        )
        #endif

        // Write test data
        let testBytes = Data("test-audio-content".utf8)
        try testBytes.write(to: handle.fileURL)

        XCTAssertEqual(handle.sizeBytes, Int64(testBytes.count))
        let readBack = try handle.readData()
        XCTAssertEqual(readBack, testBytes)

        // Deletion
        try handle.delete()
        XCTAssertFalse(handle.exists)
        XCTAssertNil(handle.sizeBytes)

        // Multiple delete calls should not throw
        XCTAssertNoThrow(try handle.delete())
        XCTAssertNoThrow(handle.cleanup())
    }

    // MARK: - 6. Codable Backward Compatibility

    func testLegacyHostJSONDecodingDefaultsVoiceToDisabled() throws {
        // 1. Raw JSON without voicePolicy key
        let legacyJSON = """
            {
                "id": "\(UUID().uuidString)",
                "name": "Production Database",
                "hostname": "db.internal.corp",
                "port": 22,
                "username": "postgres"
            }
            """

        let decoder = JSONDecoder()
        let host = try decoder.decode(Host.self, from: Data(legacyJSON.utf8))

        XCTAssertEqual(host.name, "Production Database")
        XCTAssertEqual(host.hostname, "db.internal.corp")
        XCTAssertEqual(
            host.voicePolicy, .disabled, "No host silently enables voice after decoding old data")
        XCTAssertFalse(host.isVoiceEnabled)
        XCTAssertTrue(host.voicePolicy.allowedModes.isEmpty)

        // 2. Encoded full Host with voicePolicy explicitly stripped from JSON payload
        let original = try Host(
            name: "Stripped Host",
            hostname: "legacy.internal",
            username: "admin",
            voicePolicy: .enabled
        )
        let encoded = try JSONEncoder().encode(original)
        var jsonObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        jsonObject.removeValue(forKey: "voicePolicy")

        let strippedData = try JSONSerialization.data(withJSONObject: jsonObject)
        let decodedStripped = try decoder.decode(Host.self, from: strippedData)
        XCTAssertEqual(decodedStripped.name, "Stripped Host")
        XCTAssertEqual(
            decodedStripped.voicePolicy, .disabled,
            "Stripped payload must decode to disabled voice policy")
        XCTAssertFalse(decodedStripped.isVoiceEnabled)
    }

    func testHostDecodingWithBooleanVoicePolicy() throws {
        let jsonEnabled = """
            {
                "id": "\(UUID().uuidString)",
                "name": "Enabled Host",
                "hostname": "box.invalid",
                "port": 22,
                "username": "user",
                "voicePolicy": true
            }
            """
        let hostEnabled = try JSONDecoder().decode(Host.self, from: Data(jsonEnabled.utf8))
        XCTAssertTrue(hostEnabled.isVoiceEnabled)
        XCTAssertEqual(hostEnabled.voicePolicy.allowedModes, Set(VoiceInputMode.allCases))

        let jsonDisabled = """
            {
                "id": "\(UUID().uuidString)",
                "name": "Disabled Host",
                "hostname": "box.invalid",
                "port": 22,
                "username": "user",
                "voicePolicy": false
            }
            """
        let hostDisabled = try JSONDecoder().decode(Host.self, from: Data(jsonDisabled.utf8))
        XCTAssertFalse(hostDisabled.isVoiceEnabled)
        XCTAssertTrue(hostDisabled.voicePolicy.allowedModes.isEmpty)
    }

    func testHostDecodingWithStringVoicePolicy() throws {
        let jsonEnabled = """
            {
                "id": "\(UUID().uuidString)",
                "name": "Enabled Host",
                "hostname": "box.invalid",
                "port": 22,
                "username": "user",
                "voicePolicy": "enabled"
            }
            """
        let hostEnabled = try JSONDecoder().decode(Host.self, from: Data(jsonEnabled.utf8))
        XCTAssertTrue(hostEnabled.isVoiceEnabled)

        let jsonDisabled = """
            {
                "id": "\(UUID().uuidString)",
                "name": "Disabled Host",
                "hostname": "box.invalid",
                "port": 22,
                "username": "user",
                "voicePolicy": "disabled"
            }
            """
        let hostDisabled = try JSONDecoder().decode(Host.self, from: Data(jsonDisabled.utf8))
        XCTAssertFalse(hostDisabled.isVoiceEnabled)
    }

    func testHostDecodingWithStructuredVoicePolicy() throws {
        let jsonStructured = """
            {
                "id": "\(UUID().uuidString)",
                "name": "Structured Host",
                "hostname": "box.invalid",
                "port": 22,
                "username": "user",
                "voicePolicy": {
                    "isEnabled": true,
                    "allowedModes": ["shellCommand", "insertOnly"]
                }
            }
            """
        let host = try JSONDecoder().decode(Host.self, from: Data(jsonStructured.utf8))
        XCTAssertTrue(host.isVoiceEnabled)
        XCTAssertEqual(host.voicePolicy.allowedModes, [.shellCommand, .insertOnly])
        XCTAssertTrue(host.voicePolicy.allows(mode: .shellCommand))
        XCTAssertTrue(host.voicePolicy.allows(mode: .insertOnly))
        XCTAssertFalse(host.voicePolicy.allows(mode: .agentMessage))
    }

    func testHostVoicePolicyRoundTrip() throws {
        let host = try Host(
            name: "RoundTrip",
            hostname: "rt.invalid",
            username: "admin",
            voicePolicy: HostVoicePolicy(isEnabled: true, allowedModes: [.shellCommand])
        )

        let encoded = try JSONEncoder().encode(host)
        let decoded = try JSONDecoder().decode(Host.self, from: encoded)

        XCTAssertEqual(decoded.name, "RoundTrip")
        XCTAssertEqual(decoded.voicePolicy, host.voicePolicy)
        XCTAssertTrue(decoded.isVoiceEnabled)
        XCTAssertEqual(decoded.voicePolicy.allowedModes, [.shellCommand])
    }

    func testVoiceDescriptorsAndStatesCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 1. VoicePreviewState
        let preview = VoicePreviewState(
            originalTranscript: "echo test",
            text: "echo test modified",
            mode: .shellCommand,
            decision: .manualSendRequired(command: "echo test modified"),
            duration: 2.4
        )
        let previewData = try encoder.encode(preview)
        let decodedPreview = try decoder.decode(VoicePreviewState.self, from: previewData)
        XCTAssertEqual(decodedPreview.originalTranscript, preview.originalTranscript)
        XCTAssertEqual(decodedPreview.text, preview.text)
        XCTAssertEqual(decodedPreview.mode, preview.mode)
        XCTAssertEqual(decodedPreview.decision, preview.decision)
        XCTAssertEqual(decodedPreview.duration, preview.duration)
        XCTAssertTrue(decodedPreview.isEdited)

        // 2. VoiceModelDescriptor
        let model = VoiceModelDescriptor(
            id: "whisper.base.en",
            providerID: "local.whisper",
            name: "Whisper Base English",
            sizeBytes: 142_000_000,
            state: .installed(installedAt: Date(timeIntervalSince1970: 1_700_000_000)),
            supportedLanguages: ["en"]
        )
        let modelData = try encoder.encode(model)
        let decodedModel = try decoder.decode(VoiceModelDescriptor.self, from: modelData)
        XCTAssertEqual(decodedModel.id, model.id)
        XCTAssertEqual(decodedModel.sizeBytes, model.sizeBytes)
        XCTAssertEqual(decodedModel.state, model.state)

        // 3. VoiceProviderDescriptor
        let provider = VoiceProviderDescriptor(
            id: "local.whisper",
            name: "Whisper On-Device",
            kind: .localWhisper,
            supportedModes: [.shellCommand, .insertOnly, .agentMessage],
            isAvailable: true,
            isLocalOnly: true,
            providerDescription: "Local quantized whisper model"
        )
        let providerData = try encoder.encode(provider)
        let decodedProvider = try decoder.decode(VoiceProviderDescriptor.self, from: providerData)
        XCTAssertEqual(decodedProvider.id, provider.id)
        XCTAssertEqual(decodedProvider.kind, provider.kind)
        XCTAssertEqual(decodedProvider.supportedModes, provider.supportedModes)

        // 4. VoiceProgress
        let progress = VoiceProgress(
            phase: .transcribing, fractionCompleted: 0.65, message: "Processing audio")
        let progressData = try encoder.encode(progress)
        let decodedProgress = try decoder.decode(VoiceProgress.self, from: progressData)
        XCTAssertEqual(decodedProgress, progress)
    }

    // MARK: - 7. Preview Editing & Recalculation

    func testVoicePreviewStateEditingRecalculatesDecision() {
        var preview = VoicePreviewState(originalTranscript: "ls -la", mode: .shellCommand)
        XCTAssertEqual(preview.decision, .manualSendRequired(command: "ls -la"))
        XCTAssertFalse(preview.isEdited)

        // Edit from safe command to dangerous command
        preview.updateText("rm -rf /")
        XCTAssertTrue(preview.isEdited)
        XCTAssertEqual(preview.decision, .blocked(reason: "Command is blocked by safety policy"))

        // Edit to risky command
        preview.updateText("reboot")
        XCTAssertEqual(preview.decision, .reviewRequired(command: "reboot"))

        // Switch mode to insertOnly
        preview.updateMode(.insertOnly)
        XCTAssertEqual(preview.decision, .insertPendingConfirmation(text: "reboot"))

        // Switch mode to agentMessage
        preview.updateMode(.agentMessage)
        XCTAssertEqual(preview.decision, .agentDispatchPendingConfirmation(message: "reboot"))
    }

    // MARK: - 8. Transcriber Protocol Default Bridging

    struct LegacyDataOnlyTranscriber: LocalTranscriber {
        func transcribe(audio: Data) async throws -> String {
            return "legacy-data: \(String(decoding: audio, as: UTF8.self))"
        }
    }

    struct HandleOnlyTranscriber: LocalTranscriber {
        func transcribe(
            recording: AudioRecordingHandle,
            progress: (@Sendable (Double) -> Void)?
        ) async throws -> String {
            let data = try recording.readData()
            return "handle-based: \(String(decoding: data, as: UTF8.self))"
        }
    }

    func testLegacyDataTranscriberBridgesFromHandle() async throws {
        let legacy = LegacyDataOnlyTranscriber()
        try await AudioRecordingHandle.withTemporaryHandle { handle in
            try Data("hello world".utf8).write(to: handle.fileURL)
            let result = try await legacy.transcribe(recording: handle)
            XCTAssertEqual(result, "legacy-data: hello world")
        }
    }

    func testHandleTranscriberBridgesFromData() async throws {
        let handleBased = HandleOnlyTranscriber()
        let result = try await handleBased.transcribe(audio: Data("from data buffer".utf8))
        XCTAssertEqual(result, "handle-based: from data buffer")
    }

    func testUnavailableImplementationsThrowModelUnavailable() async {
        let recorder = UnavailableAudioRecorder()
        await assertThrowsModelUnavailable { try await recorder.start() }
        await assertThrowsModelUnavailable { _ = try await recorder.stop() }

        let transcriber = UnavailableTranscriber()
        await assertThrowsModelUnavailable { _ = try await transcriber.transcribe(audio: Data()) }
    }

    private func assertThrowsModelUnavailable(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Should throw modelUnavailable", file: file, line: line)
        } catch let err as TranscriptionError {
            XCTAssertEqual(err, .modelUnavailable, file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    // MARK: - 9. Rich Errors Coverage

    func testRichErrorCasesAndDescriptions() {
        let recorderErrors: [AudioRecorderError] = [
            .permissionDenied,
            .deviceUnavailable(reason: "No input found"),
            .alreadyRecording,
            .notRecording,
            .temporaryFileError(reason: "Disk full"),
            .captureFailed(reason: "Buffer overflow"),
            .recordingTooShort,
            .cancelled,
        ]
        XCTAssertEqual(recorderErrors.count, 8)

        for err in recorderErrors {
            let desc = err.localizedDescription
            let errDesc = err.errorDescription
            XCTAssertNotNil(errDesc)
            XCTAssertFalse(desc.isEmpty)
            XCTAssertFalse(
                desc.contains("error 0"),
                "Localized description must not be raw error code: \(desc)")
            XCTAssertFalse(
                desc.contains("error 6"),
                "Localized description must not be raw error code: \(desc)")
            XCTAssertFalse(
                desc.contains("The operation couldn’t be completed"),
                "Must have meaningful localizedDescription: \(desc)")
        }

        XCTAssertTrue(
            AudioRecorderError.permissionDenied.localizedDescription.contains(
                "Microphone access denied"))
        XCTAssertTrue(
            AudioRecorderError.recordingTooShort.localizedDescription.contains("too short"))

        let hostID = UUID()
        let transcriptionErrors: [TranscriptionError] = [
            .modelUnavailable,
            .cancelled,
            .modelNotInstalled(modelID: "whisper.large"),
            .recorderError(.permissionDenied),
            .audioFileUnreadable(reason: "Missing file"),
            .unsupportedAudioFormat(reason: "Invalid sample rate"),
            .transcriptionFailed(reason: "Model crashed"),
            .hostPolicyDisabled(hostID: hostID),
            .timeout,
            .unsupported,
        ]
        XCTAssertEqual(transcriptionErrors.count, 10)

        for err in transcriptionErrors {
            let desc = err.localizedDescription
            let errDesc = err.errorDescription
            XCTAssertNotNil(errDesc)
            XCTAssertFalse(desc.isEmpty)
            XCTAssertFalse(
                desc.contains("The operation couldn’t be completed"),
                "Must have meaningful localizedDescription: \(desc)")
        }

        XCTAssertTrue(
            TranscriptionError.modelNotInstalled(modelID: "tiny").localizedDescription.contains(
                "not installed"))
        XCTAssertTrue(
            TranscriptionError.hostPolicyDisabled(hostID: hostID).localizedDescription.contains(
                "disabled by host policy"))
    }
}
