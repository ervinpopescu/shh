import Foundation
import XCTest

@testable import ShhCore
@testable import ShhVoice

final class WhisperModelManagerTests: XCTestCase {

    var tempModelsDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempModelsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShhTestModels_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempModelsDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: tempModelsDir.path) {
            try? FileManager.default.removeItem(at: tempModelsDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Mocks

    struct MockDeviceChecker: DeviceResourceChecking {
        var freeDiskBytes: Int64 = 10_000_000_000  // 10 GB
        var memoryBytes: UInt64 = 8_000_000_000  // 8 GB
        var diskSpaceError: Error? = nil

        func availableDiskSpace(at url: URL) throws -> Int64 {
            if let diskSpaceError {
                throw diskSpaceError
            }
            return freeDiskBytes
        }

        var physicalMemoryBytes: UInt64 {
            memoryBytes
        }
    }

    final class MutableModelValidator: WhisperModelValidating, @unchecked Sendable {
        var result: Bool = true
        func validateModel(at url: URL, tier: WhisperModelTier) throws -> Bool {
            result
        }
    }

    final class MockModelDownloader: WhisperModelDownloading, @unchecked Sendable {
        var delayNanos: UInt64 = 0
        var simulateCorruptDownload: Bool = false

        func download(
            tier: WhisperModelTier,
            downloadBase: URL,
            progress: (@Sendable (Double) -> Void)?
        ) async throws -> URL {
            if delayNanos > 0 {
                try await Task.sleep(nanoseconds: delayNanos)
            }

            progress?(0.25)
            progress?(0.50)
            progress?(0.75)
            progress?(1.0)

            let modelDir = downloadBase.appendingPathComponent(
                tier.defaultModelID, isDirectory: true)
            try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)

            if simulateCorruptDownload {
                // Create an empty corrupt file (0 bytes)
                FileManager.default.createFile(
                    atPath: modelDir.appendingPathComponent("config.json").path, contents: Data())
            } else {
                // Create valid non-empty files
                let configData = "{\"model_type\": \"whisper\"}".data(using: .utf8)!
                FileManager.default.createFile(
                    atPath: modelDir.appendingPathComponent("config.json").path,
                    contents: configData)
                let weightsData = Data(repeating: 0x42, count: 1024)
                FileManager.default.createFile(
                    atPath: modelDir.appendingPathComponent("model.mil").path, contents: weightsData
                )
            }

            return modelDir
        }
    }

    private func makeManager(
        freeDiskBytes: Int64 = 10_000_000_000,
        memoryBytes: UInt64 = 8_000_000_000,
        delayNanos: UInt64 = 0,
        simulateCorruptDownload: Bool = false
    ) -> WhisperModelManager {
        let checker = MockDeviceChecker(freeDiskBytes: freeDiskBytes, memoryBytes: memoryBytes)
        let downloader = MockModelDownloader()
        downloader.delayNanos = delayNanos
        downloader.simulateCorruptDownload = simulateCorruptDownload
        return WhisperModelManager(
            modelsDirectory: tempModelsDir,
            deviceChecker: checker,
            downloader: downloader
        )
    }

    private func huggingFaceModelDirectory(for tier: WhisperModelTier) -> URL {
        tempModelsDir
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("argmaxinc", isDirectory: true)
            .appendingPathComponent("whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(tier.defaultModelID, isDirectory: true)
    }

    // MARK: - Storage & Backup Exclusion Tests

    func testStorageDirectoryCreatedWithBackupExclusion() async throws {
        _ = makeManager()

        XCTAssertTrue(FileManager.default.fileExists(atPath: tempModelsDir.path))

        let values = try tempModelsDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(
            values.isExcludedFromBackup, true,
            "Models directory must be excluded from iCloud backups")
    }

    func testSupportedTiersAndIdentityMatching() {
        XCTAssertEqual(WhisperModelTier.match(identifier: "tiny"), .tiny)
        XCTAssertEqual(WhisperModelTier.match(identifier: "openai_whisper-tiny"), .tiny)
        XCTAssertEqual(WhisperModelTier.match(identifier: "base"), .base)
        XCTAssertEqual(WhisperModelTier.match(identifier: "openai_whisper-base"), .base)
        XCTAssertEqual(WhisperModelTier.match(identifier: "small"), .small)
        XCTAssertEqual(WhisperModelTier.match(identifier: "openai_whisper-small"), .small)

        // Reject invalid / unapproved models
        XCTAssertNil(WhisperModelTier.match(identifier: "large"))
        XCTAssertNil(WhisperModelTier.match(identifier: "medium"))
        XCTAssertNil(WhisperModelTier.match(identifier: "huggingface/external-model"))
        XCTAssertNil(WhisperModelTier.match(identifier: ""))
    }

    // MARK: - Download, Progress, and Installation Tests

    func testModelDownloadHappyPathProgressAndStateTransition() async throws {
        let manager = makeManager()

        let initial = await manager.state(for: .tiny)
        XCTAssertEqual(initial, .notInstalled)

        let reportedProgressBox = Box<[Double]>([])
        let modelURL = try await manager.downloadModel(
            .tiny,
            progress: { fraction in
                reportedProgressBox.value.append(fraction)
            })

        XCTAssertTrue(FileManager.default.fileExists(atPath: modelURL.path))
        XCTAssertFalse(reportedProgressBox.value.isEmpty)
        XCTAssertEqual(reportedProgressBox.value.last, 1.0)

        let postState = await manager.state(for: .tiny)
        guard case .installed = postState else {
            XCTFail("Expected .installed state, got \(postState)")
            return
        }

        let resolvedURL = try await manager.localModelURL(for: "openai_whisper-tiny")
        XCTAssertEqual(resolvedURL.path, modelURL.path)
    }

    func testDownloadCancellationCleansUpPartialFiles() async throws {
        let manager = makeManager(delayNanos: 200_000_000)

        let downloadTask = Task {
            try await manager.downloadModel(.tiny)
        }

        // Wait slightly then cancel
        try await Task.sleep(nanoseconds: 30_000_000)
        await manager.cancelDownload(.tiny)

        do {
            _ = try await downloadTask.value
            XCTFail("Expected download task to fail or cancel")
        } catch {
            // Expected cancellation or error
        }

        let state = await manager.state(for: .tiny)
        XCTAssertEqual(state, .notInstalled)

        let expectedPath = tempModelsDir.appendingPathComponent(
            WhisperModelTier.tiny.defaultModelID
        ).path
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: expectedPath),
            "Partial files must be cleaned up on cancellation")
    }

    func testModelDeletionRemovesAssetsAndResetsState() async throws {
        let manager = makeManager()

        _ = try await manager.downloadModel(.base)
        let installedState = await manager.state(for: .base)
        guard case .installed = installedState else {
            XCTFail("Expected model to be installed")
            return
        }

        try await manager.deleteModel(.base)
        let stateAfter = await manager.state(for: .base)
        XCTAssertEqual(stateAfter, .notInstalled)

        let expectedPath = tempModelsDir.appendingPathComponent(
            WhisperModelTier.base.defaultModelID
        ).path
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: expectedPath), "Assets must be deleted from disk"
        )
    }

    // MARK: - Resource Guards Tests

    func testLowDiskSpaceGuardRejectsDownloadWithoutWriting() async throws {
        let manager = makeManager(freeDiskBytes: 10_000_000)

        await assertTranscriptionError(
            operation: {
                try await manager.downloadModel(.tiny)
            },
            verify: { err in
                if case .transcriptionFailed(let reason) = err {
                    XCTAssertTrue(reason.contains("Insufficient disk space"), "Reason: \(reason)")
                } else {
                    XCTFail("Expected transcriptionFailed with disk space message, got \(err)")
                }
            }
        )

        let state = await manager.state(for: .tiny)
        XCTAssertEqual(state, .notInstalled)
    }

    func testLowRAMGuardRejectsSmallModelDownload() async throws {
        let manager = makeManager(memoryBytes: 1_500_000_000)

        await assertTranscriptionError(
            operation: {
                try await manager.downloadModel(.small)
            },
            verify: { err in
                if case .transcriptionFailed(let reason) = err {
                    XCTAssertTrue(reason.contains("Insufficient RAM"), "Reason: \(reason)")
                } else {
                    XCTFail("Expected transcriptionFailed with RAM message, got \(err)")
                }
            }
        )
    }

    // MARK: - Integrity & Corruption Tests

    func testCorruptedDownloadedModelRejectedAndRemoved() async throws {
        let manager = makeManager(simulateCorruptDownload: true)

        await assertTranscriptionError(
            operation: {
                try await manager.downloadModel(.tiny)
            },
            verify: { err in
                if case .transcriptionFailed(let reason) = err {
                    XCTAssertTrue(reason.contains("integrity"), "Reason: \(reason)")
                } else {
                    XCTFail("Expected transcriptionFailed with integrity message, got \(err)")
                }
            }
        )

        let state = await manager.state(for: .tiny)
        XCTAssertEqual(state, .notInstalled)

        let expectedPath = tempModelsDir.appendingPathComponent(
            WhisperModelTier.tiny.defaultModelID
        ).path
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: expectedPath),
            "Corrupt model must be removed from disk")
    }

    func testUninstalledModelAccessThrowsModelNotInstalled() async throws {
        let manager = makeManager()

        await assertTranscriptionError(
            operation: {
                try await manager.localModelURL(for: .tiny)
            },
            verify: { err in
                if case .modelNotInstalled(let id) = err {
                    XCTAssertEqual(id, WhisperModelTier.tiny.defaultModelID)
                } else {
                    XCTFail("Expected modelNotInstalled, got \(err)")
                }
            }
        )
    }

    func testListModelsReportsAllTiersWithDescriptors() async {
        let manager = makeManager()

        let models = await manager.listModels()
        XCTAssertEqual(models.count, 3)
        XCTAssertTrue(models.contains { $0.id == "openai_whisper-tiny" })
        XCTAssertTrue(models.contains { $0.id == "openai_whisper-base" })
        XCTAssertTrue(models.contains { $0.id == "openai_whisper-small" })
        for model in models {
            XCTAssertEqual(model.providerID, "localWhisper")
            XCTAssertEqual(model.state, .notInstalled)
        }
    }

    // MARK: - Directory Resolution Tests

    func testResolvedModelDirectoryFindsHuggingFaceAndDirectModels() async throws {
        let manager = makeManager()

        // 1. Initially neither exists: should return direct path as default
        let defaultURL = await manager.resolvedModelDirectory(for: .small)
        let expectedDirect = tempModelsDir.appendingPathComponent(
            WhisperModelTier.small.defaultModelID, isDirectory: true)
        XCTAssertEqual(defaultURL.path, expectedDirect.path)

        // 2. HuggingFace directory hierarchy exists: should resolve to HF path
        let hfPath = huggingFaceModelDirectory(for: .small)
        try FileManager.default.createDirectory(at: hfPath, withIntermediateDirectories: true)

        let resolvedHFURL = await manager.resolvedModelDirectory(for: .small)
        XCTAssertEqual(resolvedHFURL.path, hfPath.path)

        // 3. Direct directory exists: direct path takes precedence if both exist
        let directPath = tempModelsDir.appendingPathComponent(
            WhisperModelTier.small.defaultModelID, isDirectory: true)
        try FileManager.default.createDirectory(at: directPath, withIntermediateDirectories: true)

        let resolvedDirectURL = await manager.resolvedModelDirectory(for: .small)
        XCTAssertEqual(resolvedDirectURL.path, directPath.path)
    }

    func testHuggingFaceModelHierarchyDetectedAsInstalledOnLaunch() async throws {
        // Setup HuggingFace directory structure simulating WhisperKit download
        let hfPath = huggingFaceModelDirectory(for: .small)
        try FileManager.default.createDirectory(at: hfPath, withIntermediateDirectories: true)

        // Populate with WhisperKit assets: config.json and .mlmodelc directories
        let configData = "{\"model_type\": \"whisper\"}".data(using: .utf8)!
        FileManager.default.createFile(
            atPath: hfPath.appendingPathComponent("config.json").path, contents: configData)
        let mlmodelcDir = hfPath.appendingPathComponent("AudioEncoder.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: mlmodelcDir, withIntermediateDirectories: true)

        // New manager initialized pointing to the directory with HuggingFace assets
        let manager = makeManager()

        let state = await manager.state(for: .small)
        guard case .installed = state else {
            XCTFail("Expected .installed state for HuggingFace model, got \(state)")
            return
        }

        let localURL = try await manager.localModelURL(for: .small)
        XCTAssertEqual(localURL.path, hfPath.path)
    }

    func testDiskSpaceQueryFailureThrowsTranscriptionFailed() async {
        let checker = MockDeviceChecker(
            diskSpaceError: NSError(
                domain: "DiskCheck", code: 42,
                userInfo: [NSLocalizedDescriptionKey: "statfs failed"]
            ))
        let manager = WhisperModelManager(
            modelsDirectory: tempModelsDir,
            deviceChecker: checker,
            downloader: MockModelDownloader()
        )

        await assertTranscriptionError(
            operation: {
                try await manager.downloadModel(.tiny)
            },
            verify: { err in
                if case .transcriptionFailed(let reason) = err {
                    XCTAssertTrue(reason.contains("Failed to query available disk space"))
                } else {
                    XCTFail("Expected transcriptionFailed, got \(err)")
                }
            }
        )
    }

    func testLocalModelURLRejectsCorruptInstalledModel() async throws {
        let validator = MutableModelValidator()
        let manager = WhisperModelManager(
            modelsDirectory: tempModelsDir,
            deviceChecker: MockDeviceChecker(),
            validator: validator,
            downloader: MockModelDownloader()
        )

        _ = try await manager.downloadModel(.tiny)
        validator.result = false

        await assertTranscriptionError(
            operation: {
                try await manager.localModelURL(for: .tiny)
            },
            verify: { err in
                if case .transcriptionFailed(let reason) = err {
                    XCTAssertTrue(reason.contains("incomplete or corrupt"))
                } else {
                    XCTFail("Expected transcriptionFailed, got \(err)")
                }
            }
        )
        let postState = await manager.state(for: .tiny)
        XCTAssertEqual(postState, .notInstalled)
    }
}
