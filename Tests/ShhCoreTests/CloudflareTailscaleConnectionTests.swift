import XCTest

@testable import ShhCore

final class CloudflareTailscaleConnectionTests: XCTestCase {

    func testCloudflareAccessOptionsInitAndProperties() {
        let clientID = "client.access"
        let keychainReference = "keychain-reference"
        let options = CloudflareAccessOptions(
            clientID: clientID,
            clientSecretKeychainRef: keychainReference,
            tunnelDomain: "ssh.company.internal"
        )

        XCTAssertEqual(options.clientID, clientID)
        XCTAssertEqual(options.clientSecretKeychainRef, keychainReference)
        XCTAssertEqual(options.tunnelDomain, "ssh.company.internal")
        XCTAssertEqual(
            options,
            CloudflareAccessOptions(
                clientID: clientID,
                clientSecretKeychainRef: keychainReference,
                tunnelDomain: "ssh.company.internal"
            ))
    }

    func testTailscaleOptionsInitAndProperties() {
        let defaultOptions = TailscaleOptions(tailscaleHostname: "webserver.tailscale.net")
        XCTAssertEqual(defaultOptions.tailscaleHostname, "webserver.tailscale.net")
        XCTAssertFalse(defaultOptions.checkHostKey)

        let strictOptions = TailscaleOptions(
            tailscaleHostname: "db.magicdns.net",
            checkHostKey: true
        )
        XCTAssertEqual(strictOptions.tailscaleHostname, "db.magicdns.net")
        XCTAssertTrue(strictOptions.checkHostKey)
    }

    func testHostWithCloudflareAccessCodableRoundTrip() throws {
        let clientID = "client.access"
        let keychainReference = "keychain-reference"
        let cfOpts = CloudflareAccessOptions(
            clientID: clientID,
            clientSecretKeychainRef: keychainReference,
            tunnelDomain: "bastion.corp.net"
        )
        let host = try Host(
            name: "Cloudflare Bastion",
            hostname: "bastion.corp.net",
            port: 22,
            username: "accessuser",
            connection: .cloudflareAccess(cfOpts)
        )

        let data = try JSONEncoder().encode(host)
        let decoded = try JSONDecoder().decode(Host.self, from: data)

        XCTAssertEqual(decoded.id, host.id)
        XCTAssertEqual(decoded.name, "Cloudflare Bastion")
        XCTAssertEqual(decoded.hostname, "bastion.corp.net")
        XCTAssertEqual(decoded.username, "accessuser")
        if case .cloudflareAccess(let decodedCFOpts) = decoded.connection {
            XCTAssertEqual(decodedCFOpts.clientID, clientID)
            XCTAssertEqual(decodedCFOpts.clientSecretKeychainRef, keychainReference)
            XCTAssertEqual(decodedCFOpts.tunnelDomain, "bastion.corp.net")
        } else {
            XCTFail("Expected .cloudflareAccess connection profile, got \(decoded.connection)")
        }
    }

    func testHostWithTailscaleCodableRoundTrip() throws {
        let tsOpts = TailscaleOptions(
            tailscaleHostname: "my-node.tail0123.ts.net",
            checkHostKey: true
        )
        let host = try Host(
            name: "Tailscale Server",
            hostname: "my-node.tail0123.ts.net",
            port: 2222,
            username: "tsuser",
            connection: .tailscale(tsOpts)
        )

        let data = try JSONEncoder().encode(host)
        let decoded = try JSONDecoder().decode(Host.self, from: data)

        XCTAssertEqual(decoded.id, host.id)
        XCTAssertEqual(decoded.name, "Tailscale Server")
        XCTAssertEqual(decoded.hostname, "my-node.tail0123.ts.net")
        XCTAssertEqual(decoded.port, 2222)
        XCTAssertEqual(decoded.username, "tsuser")
        if case .tailscale(let decodedTSOpts) = decoded.connection {
            XCTAssertEqual(decodedTSOpts.tailscaleHostname, "my-node.tail0123.ts.net")
            XCTAssertTrue(decodedTSOpts.checkHostKey)
        } else {
            XCTFail("Expected .tailscale connection profile, got \(decoded.connection)")
        }
    }

    func testBackwardCompatibilityWithLegacyHostWithoutConnectionField() throws {
        let decoded = try decodeLegacyHost(
            name: "Legacy Server",
            hostname: "192.168.1.50",
            username: "admin",
            health: "healthy"
        )
        XCTAssertEqual(decoded.name, "Legacy Server")
        if case .ssh(let opts) = decoded.connection {
            XCTAssertEqual(opts.strictHostKeyChecking, .prompt)
        } else {
            XCTFail(
                "Expected default .ssh connection profile for legacy payload without connection field"
            )
        }
    }

    func testBackwardCompatibilityWithLegacyStandardStringConnectionField() throws {
        let decoded = try decodeLegacyHost(
            name: "Legacy Standard String Host",
            hostname: "legacy.standard.net",
            username: "root",
            health: "healthy",
            connectionFragment: "\"standard\""
        )
        XCTAssertEqual(decoded.name, "Legacy Standard String Host")
        if case .ssh = decoded.connection {
            // Expected
        } else {
            XCTFail("Expected .ssh profile for legacy 'standard' string connection")
        }
    }

    func testBackwardCompatibilityWithLegacyStandardObjectConnectionField() throws {
        let decoded = try decodeLegacyHost(
            name: "Legacy Standard Object Host",
            hostname: "standard.object.net",
            username: "ubuntu",
            connectionFragment: """
                {
                    "standard": {
                        "strictHostKeyChecking": "trustedOnly",
                        "connectTimeoutSeconds": 10
                    }
                }
                """
        )
        XCTAssertEqual(decoded.name, "Legacy Standard Object Host")
        if case .ssh(let opts) = decoded.connection {
            XCTAssertEqual(opts.strictHostKeyChecking, .trustedOnly)
            XCTAssertEqual(opts.connectTimeoutSeconds, 10)
        } else {
            XCTFail("Expected .ssh profile with options for legacy standard object connection")
        }
    }

    func testBackwardCompatibilityWithLegacyProxyJumpAndMosh() throws {
        let jumpHostID = UUID()
        let decodedJump = try decodeLegacyHost(
            name: "Legacy Bastion Target",
            hostname: "internal.lan",
            username: "deploy",
            connectionFragment: """
                {
                    "proxyJump": {
                        "hopHostIDs": ["\(jumpHostID.uuidString)"],
                        "sshOptions": {"strictHostKeyChecking": "prompt"}
                    }
                }
                """
        )
        if case .proxyJump(let jumpOpts) = decodedJump.connection {
            XCTAssertEqual(jumpOpts.hopHostIDs, [jumpHostID])
        } else {
            XCTFail("Expected .proxyJump connection")
        }

        let decodedMosh = try decodeLegacyHost(
            name: "Legacy Mosh Target",
            hostname: "mosh.lan",
            username: "dev",
            connectionFragment: """
                {
                    "mosh": {
                        "serverCommand": "mosh-server",
                        "predictionMode": "adaptive",
                        "sshOptions": {"strictHostKeyChecking": "prompt"}
                    }
                }
                """
        )
        if case .mosh(let moshOpts) = decodedMosh.connection {
            XCTAssertEqual(moshOpts.serverCommand, "mosh-server")
            XCTAssertEqual(moshOpts.predictionMode, .adaptive)
        } else {
            XCTFail("Expected .mosh connection")
        }
    }

    private func decodeLegacyHost(
        name: String,
        hostname: String,
        username: String,
        health: String = "unknown",
        connectionFragment: String? = nil
    ) throws -> ShhCore.Host {
        let connectionLine = connectionFragment.map { "\"connection\": \($0)," } ?? ""
        let legacyJSON = """
            {
                "id": "\(UUID().uuidString)",
                "name": "\(name)",
                "hostname": "\(hostname)",
                "port": 22,
                "username": "\(username)",
                \(connectionLine)
                "tagIDs": [],
                "health": "\(health)",
                "voicePolicy": {"isEnabled": false, "allowedModes": []},
                "forwardingRules": []
            }
            """
        return try JSONDecoder().decode(ShhCore.Host.self, from: Data(legacyJSON.utf8))
    }

    func testHostConnectionTypeAliasAndStandardFactory() {
        let conn: HostConnectionType = .standard(SSHOptions(strictHostKeyChecking: .trustedOnly))
        if case .ssh(let opts) = conn {
            XCTAssertEqual(opts.strictHostKeyChecking, .trustedOnly)
        } else {
            XCTFail("Expected .standard() to produce .ssh")
        }
    }
}
