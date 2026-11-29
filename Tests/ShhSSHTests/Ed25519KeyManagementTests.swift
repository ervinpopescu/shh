import Citadel
import Crypto
import NIOCore
import NIOSSH
import ShhCore
import XCTest

@testable import ShhSSH

final class Ed25519KeyManagementTests: XCTestCase {
    private func pemBoundary(labelWords: [String], side: String) -> String {
        "-----\(side) \(labelWords.joined(separator: " "))-----"
    }

    private func fixturePKCS8PEM() -> String {
        let key = Curve25519.Signing.PrivateKey()
        var der = Data([
            0x30, 0x2e, 0x02, 0x01, 0x00,
            0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
            0x04, 0x22, 0x04, 0x20,
        ])
        der.append(key.rawRepresentation)
        let labelWords = ["PRIVATE", "KEY"]
        return
            "\(pemBoundary(labelWords: labelWords, side: "BEGIN"))\n\(der.base64EncodedString())\n\(pemBoundary(labelWords: labelWords, side: "END"))"
    }

    private func fixtureUnsupportedPEM(labelWords: [String]) -> String {
        let body = Data((UUID().uuidString + UUID().uuidString).utf8).base64EncodedString()
        return
            "\(pemBoundary(labelWords: labelWords, side: "BEGIN"))\n\(body)\n\(pemBoundary(labelWords: labelWords, side: "END"))"
    }

    func testGenerateKeyPairProducesValidKeysAndFingerprint() {
        let generated = Ed25519Parser.generateKeyPair(comment: "test@device")

        XCTAssertTrue(
            generated.openSSHPrivateKey.contains(
                pemBoundary(labelWords: ["OPENSSH", "PRIVATE", "KEY"], side: "BEGIN")))
        XCTAssertTrue(
            generated.openSSHPrivateKey.contains(
                pemBoundary(labelWords: ["OPENSSH", "PRIVATE", "KEY"], side: "END")))

        XCTAssertTrue(generated.openSSHPublicKey.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"))
        XCTAssertTrue(generated.openSSHPublicKey.hasSuffix("test@device"))

        XCTAssertTrue(generated.fingerprint.hasPrefix("SHA256:"))
        // Base64 SHA256 digest without = padding is 43 characters; plus 7 for "SHA256:" is 50
        XCTAssertEqual(generated.fingerprint.count, 50)

        // Parse the generated private key back
        XCTAssertNoThrow(try Ed25519Parser.parse(from: generated.openSSHPrivateKey))
    }

    func testOpenSSHPublicKeyFormattingAndFingerprintCalculation() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKey = privateKey.publicKey

        // Generate public key without comment
        let pubWithoutComment = Ed25519Parser.openSSHPublicKeyString(from: publicKey, comment: nil)
        XCTAssertTrue(pubWithoutComment.hasPrefix("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"))
        let components = pubWithoutComment.split(separator: " ")
        XCTAssertEqual(components.count, 2)
        XCTAssertEqual(components[0], "ssh-ed25519")

        // Generate public key with comment
        let pubWithComment = Ed25519Parser.openSSHPublicKeyString(
            from: publicKey, comment: "user@hostname")
        XCTAssertEqual(pubWithComment, "\(pubWithoutComment) user@hostname")

        // Fingerprint calculation matches NIOSSH wire digest
        let nioPublicKey = try NIOSSHPublicKey.ed25519(publicKey)
        var buffer = ByteBufferAllocator().buffer(capacity: 128)
        _ = nioPublicKey.write(to: &buffer)
        let bytes = buffer.readBytes(length: buffer.readableBytes)!
        let expectedDigest = SHA256.hash(data: bytes)
        let expectedFingerprint =
            "SHA256:"
            + Data(expectedDigest).base64EncodedString().trimmingCharacters(
                in: CharacterSet(charactersIn: "="))

        let computedFingerprint = Ed25519Parser.fingerprint(from: publicKey)
        XCTAssertEqual(computedFingerprint, expectedFingerprint)
    }

    func testImportOpenSSHPrivateKey() throws {
        let originalKey = Curve25519.Signing.PrivateKey()
        let openSSHRepresentation = originalKey.makeSSHRepresentation(comment: "imported-key")

        let parsedKey = try Ed25519Parser.parse(from: openSSHRepresentation)
        XCTAssertEqual(parsedKey.rawRepresentation, originalKey.rawRepresentation)
        XCTAssertEqual(
            parsedKey.publicKey.rawRepresentation, originalKey.publicKey.rawRepresentation)
        XCTAssertEqual(
            try Ed25519Parser.parse(from: Data(openSSHRepresentation.utf8)).rawRepresentation,
            originalKey.rawRepresentation)
    }

    func testImportMalformedOpenSSHPrivateKeyThrows() {
        var buffer = ByteBuffer()
        buffer.writeString("openssh-key-v1\0")
        for value in ["none", "", ""] {
            buffer.writeInteger(UInt32(value.utf8.count))
            buffer.writeString(value)
        }
        buffer.writeInteger(UInt32(1))
        for value in ["", ""] {
            buffer.writeInteger(UInt32(value.utf8.count))
            buffer.writeString(value)
        }
        let body = Data(buffer.readBytes(length: buffer.readableBytes)!).base64EncodedString()
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(body)\n-----END OPENSSH PRIVATE KEY-----"
        assertInvalidPrivateKey(
            pem,
            detail:
                "Could not parse Ed25519 private key. Ensure the entire key block is included."
        )
    }

    func testImportTruncatedOpenSSHPrivateKeyHeadersThrows() {
        let expectedDetail =
            "Could not parse Ed25519 private key. Ensure the entire key block is included."
        let labelWords = ["OPENSSH", "PRIVATE", "KEY"]
        let begin = pemBoundary(labelWords: labelWords, side: "BEGIN")
        let end = pemBoundary(labelWords: labelWords, side: "END")

        var missingCipher = ByteBuffer()
        missingCipher.writeString("openssh-key-v1\0")
        let missingCipherBody = Data(missingCipher.readBytes(length: missingCipher.readableBytes)!)
            .base64EncodedString()
        assertInvalidPrivateKey("\(begin)\n\(missingCipherBody)\n\(end)", detail: expectedDetail)

        var truncatedAfterCipher = ByteBuffer()
        truncatedAfterCipher.writeString("openssh-key-v1\0")
        truncatedAfterCipher.writeInteger(UInt32(4))
        truncatedAfterCipher.writeString("none")
        let truncatedAfterCipherBody = Data(
            truncatedAfterCipher.readBytes(length: truncatedAfterCipher.readableBytes)!
        ).base64EncodedString()
        assertInvalidPrivateKey(
            "\(begin)\n\(truncatedAfterCipherBody)\n\(end)", detail: expectedDetail)
    }

    func testImportOpenSSHPrivateKeyWithVariousCommentLengths() throws {
        for comment in [
            "", "a", "ab", "abc", "abcd", "abcde", "abcdef", "imported@ipad",
            "a-very-long-comment-for-ssh-key@device",
        ] {
            let originalKey = Curve25519.Signing.PrivateKey()
            let openSSH = originalKey.makeSSHRepresentation(comment: comment)
            let parsed = try Ed25519Parser.parse(from: openSSH)
            XCTAssertEqual(
                parsed.rawRepresentation, originalKey.rawRepresentation,
                "Failed for comment: '\(comment)'")
        }
    }

    func testImportPKCS8PEMPrivateKey() throws {
        let pkcs8Pem = fixturePKCS8PEM()

        let parsedKey = try Ed25519Parser.parse(from: pkcs8Pem)
        let fp = Ed25519Parser.fingerprint(from: parsedKey.publicKey)
        XCTAssertTrue(fp.hasPrefix("SHA256:"))
        XCTAssertEqual(parsedKey.rawRepresentation.count, 32)
    }

    func testImportPKCS8PEMPrivateKeyWithNestedOctetString() throws {
        let originalKey = Curve25519.Signing.PrivateKey()
        var der = Data(repeating: 0, count: 49)
        der.append(contentsOf: [0x04, 0x20])
        der.append(originalKey.rawRepresentation)
        let pem =
            "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----"

        let parsedKey = try Ed25519Parser.parse(from: pem)
        XCTAssertEqual(parsedKey.rawRepresentation, originalKey.rawRepresentation)
        XCTAssertEqual(parsedKey.publicKey.rawRepresentation, originalKey.publicKey.rawRepresentation)
    }

    func testImportRawBase64PrivateKey() throws {
        let originalKey = Curve25519.Signing.PrivateKey()
        let base64 = originalKey.rawRepresentation.base64EncodedString()

        let parsedKey = try Ed25519Parser.parse(from: base64)
        XCTAssertEqual(parsedKey.rawRepresentation, originalKey.rawRepresentation)
    }

    func testImportRawHexPrivateKey() throws {
        let originalKey = Curve25519.Signing.PrivateKey()
        let hex = originalKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()

        let parsedKey = try Ed25519Parser.parse(from: hex)
        XCTAssertEqual(parsedKey.rawRepresentation, originalKey.rawRepresentation)
    }

    private func assertInvalidPrivateKey(
        _ input: String,
        detail expectedDetail: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try Ed25519Parser.parse(from: input), file: file, line: line) {
            error in
            XCTAssertEqual(
                error as? TransportError,
                .invalidPrivateKey(detail: expectedDetail),
                file: file,
                line: line
            )
        }
    }

    func testImportInvalidPrivateKeyThrows() {
        let expectedDetail =
            "Could not parse Ed25519 private key. Ensure the entire key block is included."
        assertInvalidPrivateKey("not-a-valid-key", detail: expectedDetail)
        assertInvalidPrivateKey("", detail: expectedDetail)
    }

    func testImportMalformedPKCS8KeyThrows() {
        let pem = "-----BEGIN PRIVATE KEY-----\nAQIDBA==\n-----END PRIVATE KEY-----"
        assertInvalidPrivateKey(
            pem,
            detail:
                "Could not parse Ed25519 private key. Ensure the entire key block is included."
        )
    }

    func testImportRSAPrivateKeyThrowsInformativeError() {
        let expectedDetail =
            "RSA private keys are not currently supported. Please use an Ed25519 key or password."
        let rsaPem = fixtureUnsupportedPEM(labelWords: ["RSA", "PRIVATE", "KEY"])
        assertInvalidPrivateKey(rsaPem, detail: expectedDetail)

        let sshRsa = "ssh-rsa \(Data(UUID().uuidString.utf8).base64EncodedString()) user@example"
        assertInvalidPrivateKey(sshRsa, detail: expectedDetail)
    }

    func testImportECDSAPrivateKeyThrowsInformativeError() {
        let expectedDetail =
            "ECDSA private keys are not currently supported. Please use an Ed25519 key or password."
        let ecPem = fixtureUnsupportedPEM(labelWords: ["EC", "PRIVATE", "KEY"])
        assertInvalidPrivateKey(ecPem, detail: expectedDetail)

        let ecdsaKey =
            "ecdsa-sha2-nistp256 \(Data(UUID().uuidString.utf8).base64EncodedString()) user@example"
        assertInvalidPrivateKey(ecdsaKey, detail: expectedDetail)
    }

    func testImportEncryptedOpenSSHPrivateKeyThrowsInformativeError() {
        var buffer = ByteBuffer()
        buffer.writeString("openssh-key-v1\0")
        let cipher = "aes256-ctr"
        buffer.writeInteger(UInt32(cipher.utf8.count))
        buffer.writeString(cipher)
        let kdf = "bcrypt"
        buffer.writeInteger(UInt32(kdf.utf8.count))
        buffer.writeString(kdf)
        buffer.writeInteger(UInt32(0))
        buffer.writeInteger(UInt32(1))
        let dummyBytes = buffer.readBytes(length: buffer.readableBytes)!
        let base64 = Data(dummyBytes).base64EncodedString()
        let labelWords = ["OPENSSH", "PRIVATE", "KEY"]
        let encryptedKey =
            "\(pemBoundary(labelWords: labelWords, side: "BEGIN"))\n\(base64)\n\(pemBoundary(labelWords: labelWords, side: "END"))"
        assertInvalidPrivateKey(
            encryptedKey,
            detail:
                "Passphrase-encrypted OpenSSH keys are not yet supported. Please import an unencrypted Ed25519 key."
        )
    }
}
