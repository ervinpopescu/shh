import XCTest

@testable import ShhCore

final class EncryptedVaultBackupTests: XCTestCase {
    private let service = EncryptedVaultService()
    private let testOptions = VaultExportOptions(iterations: 10_000, saltLength: 32)

    private func fixturePassphrase() -> String {
        "fixture-\(UUID().uuidString)-\(UUID().uuidString)"
    }

    private func fixturePEM(labelWords: [String]) -> String {
        let label = labelWords.joined(separator: " ")
        let body = UUID().uuidString + UUID().uuidString
        return "-----BEGIN \(label)-----\n\(body)\n-----END \(label)-----"
    }

    private func fixtureMarker(labelWords: [String]) -> String {
        (["BEGIN"] + labelWords).joined(separator: " ")
    }

    private func makeExportedBackup(
        passphrase: String? = nil
    ) async throws -> (backup: EncryptedVaultBackup, passphrase: String) {
        let snapshot = await InMemoryCatalog(seedDemoData: true).snapshot()
        let resolvedPassphrase = passphrase ?? fixturePassphrase()
        let backup = try service.exportBackup(
            catalog: snapshot,
            passphrase: resolvedPassphrase,
            options: testOptions
        )
        return (backup, resolvedPassphrase)
    }

    private func assertRestoreFails(
        backup: EncryptedVaultBackup,
        passphrase: String,
        expectedError: VaultBackupError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        assertRestoreFails(backup: backup, passphrase: passphrase, file: file, line: line) {
            error in
            XCTAssertEqual(error, expectedError, file: file, line: line)
        }
    }

    private func assertRestoreFails(
        backup: EncryptedVaultBackup,
        passphrase: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        verify: (VaultBackupError) -> Void
    ) {
        XCTAssertThrowsError(
            try service.restoreBackup(backup: backup, passphrase: passphrase),
            file: file,
            line: line
        ) { error in
            guard let vaultError = error as? VaultBackupError else {
                XCTFail("Expected VaultBackupError, got \(error)", file: file, line: line)
                return
            }
            verify(vaultError)
        }
    }

    func testVaultBackupPreservesOrderedSSHFallbackRoutes() async throws {
        let routes = [
            try SSHFallbackEndpoint(hostname: "backup-a.example.com", port: 2222),
            try SSHFallbackEndpoint(hostname: "backup-b.example.com", port: 2200),
        ]
        let host = try Host(
            name: "Multi-route", hostname: "primary.example.com", username: "user",
            fallbackEndpoints: routes)
        let snapshot = CatalogSnapshot(hosts: [host])
        let passphrase = fixturePassphrase()
        let backup = try service.exportBackup(
            catalog: snapshot, passphrase: passphrase, options: testOptions)
        let restored = try service.restoreBackup(backup: backup, passphrase: passphrase)
        XCTAssertEqual(restored.catalog.hosts.first?.fallbackEndpoints, routes)
    }

    func testVaultRoundTripEncryptionAndDecryption() async throws {
        let catalog = InMemoryCatalog(seedDemoData: true)
        let snapshot = await catalog.snapshot()

        var preferences = VaultPreferences()
        preferences.defaultTerminalFont = "Menlo-Regular"
        preferences.defaultTerminalFontSize = 14.0
        preferences.voiceProvider = "apple-speech"
        preferences.customSettings["theme"] = "dark"
        preferences.appearance = .dark
        preferences.terminalTheme = .dracula

        let passphrase = fixturePassphrase()
        let backup = try service.exportBackup(
            catalog: snapshot,
            preferences: preferences,
            passphrase: passphrase,
            options: testOptions
        )

        XCTAssertEqual(backup.format, EncryptedVaultBackup.currentFormat)
        XCTAssertEqual(backup.version, EncryptedVaultBackup.currentVersion)
        XCTAssertEqual(backup.kdf.iterations, 10_000)
        XCTAssertFalse(backup.checksum.isEmpty)

        let restored = try service.restoreBackup(backup: backup, passphrase: passphrase)

        XCTAssertEqual(restored.catalog.hosts.count, snapshot.hosts.count)
        XCTAssertEqual(restored.catalog.groups.count, snapshot.groups.count)
        XCTAssertEqual(restored.catalog.identities.count, snapshot.identities.count)
        XCTAssertEqual(restored.catalog.snippets.count, snapshot.snippets.count)
        XCTAssertTrue(preferences.voiceAutoPunctuation)
        XCTAssertEqual(restored.preferences.voiceAutoPunctuation, true)
        XCTAssertEqual(restored.preferences.defaultTerminalFont, "Menlo-Regular")
        XCTAssertEqual(restored.preferences.defaultTerminalFontSize, 14.0)
        XCTAssertEqual(restored.preferences.customSettings["theme"], "dark")
        XCTAssertEqual(restored.preferences.appearance, .dark)
        XCTAssertEqual(restored.preferences.terminalTheme, .dracula)

        XCTAssertTrue(service.verifyPassphrase(backup: backup, passphrase: passphrase))
    }

    func testVaultRandomSaltsAndNonces() async throws {
        let catalog = InMemoryCatalog(seedDemoData: true)
        let snapshot = await catalog.snapshot()
        let passphrase = fixturePassphrase()

        let backup1 = try service.exportBackup(
            catalog: snapshot, passphrase: passphrase, options: testOptions)
        let backup2 = try service.exportBackup(
            catalog: snapshot, passphrase: passphrase, options: testOptions)

        XCTAssertNotEqual(backup1.kdf.salt, backup2.kdf.salt)
        XCTAssertNotEqual(backup1.cipher.nonce, backup2.cipher.nonce)
        XCTAssertNotEqual(backup1.cipher.ciphertext, backup2.cipher.ciphertext)
        XCTAssertNotEqual(backup1.cipher.tag, backup2.cipher.tag)
        XCTAssertNotEqual(backup1.checksum, backup2.checksum)
    }

    func testVaultWrongPassphraseRejection() async throws {
        let (backup, _) = try await makeExportedBackup()
        let wrongPassphrase = fixturePassphrase()

        assertRestoreFails(
            backup: backup,
            passphrase: wrongPassphrase,
            expectedError: .authenticationFailed
        )

        XCTAssertFalse(service.verifyPassphrase(backup: backup, passphrase: wrongPassphrase))
    }

    func testVaultTamperDetectionCiphertext() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        var tampered = backup
        var ciphertextBytes = Array(tampered.cipher.ciphertext)
        ciphertextBytes[0] ^= 0xFF
        tampered.cipher.ciphertext = Data(ciphertextBytes)

        assertRestoreFails(
            backup: tampered,
            passphrase: passphrase,
            expectedError: .authenticationFailed
        )
    }

    func testVaultTamperDetectionTag() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        var tampered = backup
        var tagBytes = Array(tampered.cipher.tag)
        tagBytes[0] ^= 0xAA
        tampered.cipher.tag = Data(tagBytes)

        assertRestoreFails(
            backup: tampered,
            passphrase: passphrase,
            expectedError: .authenticationFailed
        )
    }

    func testVaultTamperDetectionSalt() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        var tampered = backup
        var saltBytes = Array(tampered.kdf.salt)
        saltBytes[0] ^= 0x55
        tampered.kdf.salt = Data(saltBytes)

        assertRestoreFails(
            backup: tampered,
            passphrase: passphrase,
            expectedError: .authenticationFailed
        )
    }

    func testVaultTamperDetectionChecksum() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        var tampered = backup
        tampered.checksum = UUID().uuidString + UUID().uuidString

        assertRestoreFails(
            backup: tampered,
            passphrase: passphrase,
            expectedError: .authenticationFailed
        )
    }

    func testVaultUnsupportedVersionAndFormatRejection() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        var invalidVersion = backup
        invalidVersion.version = 999
        assertRestoreFails(
            backup: invalidVersion,
            passphrase: passphrase,
            expectedError: .unsupportedVersion(999)
        )

        var invalidFormat = backup
        invalidFormat.format = "unsupported-format-v9"
        assertRestoreFails(
            backup: invalidFormat,
            passphrase: passphrase,
            expectedError: .unsupportedFormat("unsupported-format-v9")
        )
    }

    func testVaultInsufficientIterationsRejection() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        var lowIterations = backup
        lowIterations.kdf.iterations = 500
        assertRestoreFails(
            backup: lowIterations,
            passphrase: passphrase,
            expectedError: .insufficientIterations(500)
        )
    }

    func testVaultEmptyPassphraseRejection() async throws {
        let catalog = InMemoryCatalog(seedDemoData: true)
        let snapshot = await catalog.snapshot()

        XCTAssertThrowsError(
            try service.exportBackup(catalog: snapshot, passphrase: "   ", options: testOptions)
        ) { error in
            XCTAssertEqual(error as? VaultBackupError, .emptyPassphrase)
        }
    }

    func testVaultAbsenceOfSecrets() async throws {
        let catalog = InMemoryCatalog(seedDemoData: true)
        let snapshot = await catalog.snapshot()
        let passphrase = fixturePassphrase()
        let backupData = try service.exportBackupData(
            catalog: snapshot, passphrase: passphrase, options: testOptions)

        let jsonString = String(data: backupData, encoding: .utf8)!
        XCTAssertFalse(
            jsonString.contains(fixtureMarker(labelWords: ["OPENSSH", "PRIVATE", "KEY"])))
        XCTAssertFalse(jsonString.contains(fixtureMarker(labelWords: ["RSA", "PRIVATE", "KEY"])))
        XCTAssertFalse(jsonString.contains(fixtureMarker(labelWords: ["EC", "PRIVATE", "KEY"])))

        // Create an invalid snapshot containing a raw private key string in a snippet body
        var dirtySnapshot = snapshot
        let leakedSnippet = try Snippet(
            name: "Leaked",
            body: fixturePEM(labelWords: ["OPENSSH", "PRIVATE", "KEY"])
        )
        dirtySnapshot.snippets.append(leakedSnippet)

        XCTAssertThrowsError(
            try service.exportBackup(
                catalog: dirtySnapshot, passphrase: passphrase, options: testOptions)
        ) { error in
            guard let vaultError = error as? VaultBackupError else {
                XCTFail("Expected VaultBackupError, got \(error)")
                return
            }
            guard case .credentialsDisallowed = vaultError else {
                XCTFail("Expected credentialsDisallowed, got \(vaultError)")
                return
            }
        }
    }

    func testVaultMaximumIterationsRejection() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        // Iterations above maximum (5_000_000)
        var highIterations = backup
        highIterations.kdf.iterations = 5_000_001
        assertRestoreFails(
            backup: highIterations,
            passphrase: passphrase,
            expectedError: .insufficientIterations(5_000_001)
        )

        // Extremely large iterations (64-bit integer overflow guard)
        var overflowIterations = backup
        overflowIterations.kdf.iterations = Int.max
        assertRestoreFails(
            backup: overflowIterations,
            passphrase: passphrase,
            expectedError: .insufficientIterations(Int.max)
        )

        // Negative iterations
        var negativeIterations = backup
        negativeIterations.kdf.iterations = -100
        assertRestoreFails(
            backup: negativeIterations,
            passphrase: passphrase,
            expectedError: .insufficientIterations(-100)
        )
    }

    func testVaultMaximumDataSizeBound() async throws {
        // Exact boundary (50 MB) passes the size check and proceeds to JSON decoding
        let exactLimitData = Data(repeating: 0x20, count: EncryptedVaultService.maximumBackupSizeBytes)
        XCTAssertThrowsError(
            try service.restoreBackup(data: exactLimitData, passphrase: fixturePassphrase())
        ) { error in
            XCTAssertEqual(
                error as? VaultBackupError,
                .corruptedPayload("Failed to parse backup envelope JSON.")
            )
        }

        // Construct simulated oversized payload exceeding 50 MB
        let oversizedData = Data(count: 51 * 1024 * 1024)
        XCTAssertThrowsError(
            try service.restoreBackup(data: oversizedData, passphrase: fixturePassphrase())
        ) { error in
            guard case .corruptedPayload(let details)? = error as? VaultBackupError else {
                XCTFail("Expected corruptedPayload, got \(error)")
                return
            }
            XCTAssertTrue(details.contains("50MB") || details.contains("exceeds"))
        }
    }

    func testVaultPrematurePBKDF2PreventionOnMalformedSaltNonceTag() async throws {
        let (backup, passphrase) = try await makeExportedBackup()

        // Short salt (< 16 bytes)
        var badSalt = backup
        badSalt.kdf.salt = Data(repeating: 1, count: 15)
        assertRestoreFails(backup: badSalt, passphrase: passphrase) { error in
            guard case .corruptedPayload(let details) = error else {
                XCTFail("Expected corruptedPayload for short salt, got \(error)")
                return
            }
            XCTAssertTrue(details.contains("Salt length"))
        }

        // Invalid nonce (!= 12 bytes)
        var badNonce = backup
        badNonce.cipher.nonce = Data(repeating: 2, count: 16)
        assertRestoreFails(backup: badNonce, passphrase: passphrase) { error in
            guard case .corruptedPayload(let details) = error else {
                XCTFail("Expected corruptedPayload for invalid nonce, got \(error)")
                return
            }
            XCTAssertTrue(details.contains("nonce"))
        }

        // Invalid tag (!= 16 bytes)
        var badTag = backup
        badTag.cipher.tag = Data(repeating: 3, count: 8)
        assertRestoreFails(backup: badTag, passphrase: passphrase) { error in
            guard case .corruptedPayload(let details) = error else {
                XCTFail("Expected corruptedPayload for invalid tag, got \(error)")
                return
            }
            XCTAssertTrue(details.contains("tag"))
        }
    }

    func testVaultSecretDetectionInPreferencesAndPuTTY() async throws {
        let catalog = InMemoryCatalog(seedDemoData: true)
        let snapshot = await catalog.snapshot()

        // Secret hidden in customSettings preferences
        var preferencesWithSecret = VaultPreferences()
        preferencesWithSecret.customSettings["api_key"] = fixturePEM(labelWords: [
            "RSA", "PRIVATE", "KEY",
        ])
        XCTAssertThrowsError(
            try service.exportBackup(
                catalog: snapshot,
                preferences: preferencesWithSecret,
                passphrase: fixturePassphrase(),
                options: testOptions
            )
        ) { error in
            XCTAssertEqual(
                error as? VaultBackupError,
                .credentialsDisallowed("Prohibited private key pattern detected in vault payload."))
        }

        // PKCS#8 encrypted private key
        var preferencesWithPKCS8 = VaultPreferences()
        preferencesWithPKCS8.customSettings["key"] = fixturePEM(labelWords: [
            "ENCRYPTED", "PRIVATE", "KEY",
        ])
        XCTAssertThrowsError(
            try service.exportBackup(
                catalog: snapshot,
                preferences: preferencesWithPKCS8,
                passphrase: fixturePassphrase(),
                options: testOptions
            )
        ) { error in
            XCTAssertEqual(
                error as? VaultBackupError,
                .credentialsDisallowed("Prohibited private key pattern detected in vault payload."))
        }

        // PuTTY private key format
        var preferencesWithPuTTY = VaultPreferences()
        let puttyPrefix = "PuTTY" + "-User-Key-File-2: ssh-rsa" + "\nEncryption:"
        preferencesWithPuTTY.customSettings["putty"] = puttyPrefix + UUID().uuidString
        XCTAssertThrowsError(
            try service.exportBackup(
                catalog: snapshot,
                preferences: preferencesWithPuTTY,
                passphrase: fixturePassphrase(),
                options: testOptions
            )
        ) { error in
            XCTAssertEqual(
                error as? VaultBackupError,
                .credentialsDisallowed("Prohibited private key pattern detected in vault payload."))
        }
    }

    func testVaultRawPassphraseDataOverload() async throws {
        let catalog = InMemoryCatalog(seedDemoData: true)
        let snapshot = await catalog.snapshot()
        var passphraseBytes = Data(fixturePassphrase().utf8)

        let backup = try service.exportBackup(
            catalog: snapshot,
            passphraseData: passphraseBytes,
            options: testOptions
        )

        let restored = try service.restoreBackup(backup: backup, passphraseData: passphraseBytes)
        XCTAssertEqual(restored.catalog.hosts.count, snapshot.hosts.count)

        // Zero out passphrase bytes
        passphraseBytes.resetBytes(in: 0..<passphraseBytes.count)
        XCTAssertEqual(passphraseBytes, Data(repeating: 0, count: passphraseBytes.count))
    }

    func testVaultPreferencesLegacyDecodeDefaultsVoiceAutoPunctuation() throws {
        let decoded = try JSONDecoder().decode(VaultPreferences.self, from: Data("{}".utf8))
        XCTAssertTrue(decoded.voiceAutoPunctuation)
    }

    func testSyncRecordDefaultsIsDeletedToFalse() {
        let record = SyncRecord(type: .host, encryptedData: Data([0x01, 0x02]))
        XCTAssertFalse(record.isDeleted)
    }

    func testVaultBoundarySaltLengthAndMaximumIterations() async throws {
        let clampedOptions = VaultExportOptions(
            iterations: VaultExportOptions.maximumIterations + 1,
            saltLength: 16
        )
        XCTAssertEqual(clampedOptions.iterations, VaultExportOptions.maximumIterations)
        XCTAssertEqual(clampedOptions.saltLength, 16)

        let snapshot = await InMemoryCatalog(seedDemoData: true).snapshot()
        let passphrase = fixturePassphrase()

        let minSaltOptions = VaultExportOptions(
            iterations: testOptions.iterations,
            saltLength: 16
        )
        let minSaltBackup = try service.exportBackup(
            catalog: snapshot,
            passphrase: passphrase,
            options: minSaltOptions
        )
        XCTAssertEqual(minSaltBackup.kdf.salt.count, 16)
        let minSaltRestored = try service.restoreBackup(
            backup: minSaltBackup,
            passphrase: passphrase
        )
        XCTAssertEqual(minSaltRestored.catalog.hosts.count, snapshot.hosts.count)

        var maxIterationsProbe = minSaltBackup
        maxIterationsProbe.kdf.iterations = VaultExportOptions.maximumIterations
        maxIterationsProbe.checksum = "invalid-checksum"
        assertRestoreFails(
            backup: maxIterationsProbe,
            passphrase: passphrase,
            expectedError: .authenticationFailed
        )
    }
}
