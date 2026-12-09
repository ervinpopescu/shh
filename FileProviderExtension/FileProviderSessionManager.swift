#if canImport(FileProvider)
import Foundation
import FileProvider
import ShhCore
import ShhSSH

/// Operation-scoped repository provider contract.
/// Invariant: Never keeps an unrestricted SSH/SFTP session alive indefinitely.
public protocol FileProviderRepositoryProvider: Sendable {
    func withRepository<T: Sendable>(
        hostID: UUID,
        timeoutSeconds: Double,
        operation: @escaping @Sendable (SFTPRepository) async throws -> T
    ) async throws -> T
}

/// Fallback or demo provider for testing and offline environments.
public struct DemoFileProviderRepositoryProvider: FileProviderRepositoryProvider {
    private let repository: DemoSFTPRepository

    public init(repository: DemoSFTPRepository = DemoSFTPRepository()) {
        self.repository = repository
    }

    public func withRepository<T: Sendable>(
        hostID: UUID,
        timeoutSeconds: Double,
        operation: @escaping @Sendable (SFTPRepository) async throws -> T
    ) async throws -> T {
        try await operation(repository)
    }
}

/// Production repository provider establishing short-lived, operation-scoped SFTP connections.
public final class LiveFileProviderRepositoryProvider: FileProviderRepositoryProvider, @unchecked Sendable {
    private let appGroupIdentifier: String
    private let keychainAccessGroup: String
    private let containerURL: URL?
    private let injectedCredentialStore: (any CredentialStore)?

    public init(
        appGroupIdentifier: String = SharedAppGroupConfiguration.identifier,
        keychainAccessGroup: String? = nil
    ) {
        self.appGroupIdentifier = appGroupIdentifier
        self.keychainAccessGroup =
            keychainAccessGroup
            ?? KeychainCredentialStore.defaultSharedAccessGroup
            ?? SharedAppGroupConfiguration.identifier
        self.containerURL = nil
        self.injectedCredentialStore = nil
    }

    init(containerURL: URL, credentialStore: any CredentialStore) {
        self.appGroupIdentifier = SharedAppGroupConfiguration.identifier
        self.keychainAccessGroup = SharedAppGroupConfiguration.identifier
        self.containerURL = containerURL
        self.injectedCredentialStore = credentialStore
    }

    public func withRepository<T: Sendable>(
        hostID: UUID,
        timeoutSeconds: Double,
        operation: @escaping @Sendable (SFTPRepository) async throws -> T
    ) async throws -> T {
        // Load host record from shared App Group catalog
        let host = try loadHost(hostID: hostID)
        let identity = try? loadIdentity(identityID: host.identityID ?? UUID())
        let credentialStore = injectedCredentialStore
            ?? KeychainCredentialStore(accessGroup: keychainAccessGroup)
        let trustRecords = loadSharedTrustRecords()
        let trustEvaluator = InMemoryTrustStore(records: trustRecords)

        guard case .ssh(var sshOptions) = host.connection else {
            throw TransportError.unsupported
        }
        if timeoutSeconds.isFinite, timeoutSeconds > 0 {
            sshOptions.connectTimeoutSeconds = sshOptions.connectTimeoutSeconds.isFinite
                && sshOptions.connectTimeoutSeconds > 0
                ? min(sshOptions.connectTimeoutSeconds, timeoutSeconds)
                : timeoutSeconds
        }
        // Connect with bounded operation timeout without making a primary-only host eligible for fallback.
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                let repo = try await LiveSFTPRepository.connect(
                    host: host,
                    identity: identity,
                    trustEvaluator: trustEvaluator,
                    credentialStore: credentialStore,
                    options: sshOptions
                )
                do {
                    let result = try await operation(repo)
                    await repo.close()
                    return result
                } catch {
                    await repo.close()
                    throw error
                }
            }

            group.addTask {
                let boundedTimeout = timeoutSeconds.isFinite && timeoutSeconds > 0
                    ? min(timeoutSeconds, 9_000_000_000)
                    : 0
                try await Task.sleep(nanoseconds: UInt64(boundedTimeout * 1_000_000_000))
                throw SFTPRepositoryError.connectionClosed
            }

            guard let result = try await group.next() else {
                throw SFTPRepositoryError.connectionClosed
            }
            group.cancelAll()
            return result
        }
    }

    private func loadHost(hostID: UUID) throws -> Host {
        let snapshot = try loadSharedCatalogSnapshot()
        guard let host = snapshot.hosts.first(where: { $0.id == hostID }) else {
            throw SFTPRepositoryError.notFound(path: "Host \(hostID)")
        }
        return host
    }

    private func loadIdentity(identityID: UUID) throws -> IdentityDescriptor? {
        let snapshot = try loadSharedCatalogSnapshot()
        return snapshot.identities.first(where: { $0.id == identityID })
    }

    private var candidateContainerURLs: [URL] {
        guard let containerURL = containerURL ?? SharedContainerResolver(
            groupIdentifier: appGroupIdentifier
        ).containerURL else {
            return []
        }
        return [containerURL]
    }

    private func loadSharedTrustRecords() -> [TrustRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for base in candidateContainerURLs {
            let knownHostsURL = base.appendingPathComponent("catalogs/known_hosts.json")
            if let data = try? Data(contentsOf: knownHostsURL),
               let records = try? decoder.decode([TrustRecord].self, from: data),
               !records.isEmpty {
                return records
            }
        }
        return []
    }

    private func loadSharedCatalogSnapshot() throws -> CatalogSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for base in candidateContainerURLs {
            let catalogURL = base.appendingPathComponent("catalogs/snapshot.json")
            if let data = try? Data(contentsOf: catalogURL),
               let snapshot = try? decoder.decode(CatalogSnapshot.self, from: data),
               !snapshot.hosts.isEmpty {
                return snapshot
            }
        }
        for base in candidateContainerURLs {
            let catalogURL = base.appendingPathComponent("catalogs/snapshot.json")
            if let data = try? Data(contentsOf: catalogURL),
               let snapshot = try? decoder.decode(CatalogSnapshot.self, from: data) {
                return snapshot
            }
        }
        return CatalogSnapshot()
    }
}

/// Helper managing shared App Group storage and temporary staging for File Provider.
public final class FileProviderStorageManager: @unchecked Sendable {
    public static let shared = FileProviderStorageManager()

    public let appGroupIdentifier: String
    private let sharedContainerResolver: SharedContainerResolver
    private let fallbackBaseURL: URL

    public init(appGroupIdentifier: String = SharedAppGroupConfiguration.identifier) {
        self.appGroupIdentifier = appGroupIdentifier
        self.sharedContainerResolver = SharedContainerResolver(groupIdentifier: appGroupIdentifier)
        self.fallbackBaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShhFileProviderStaging", isDirectory: true)
        if sharedContainerResolver.containerURL == nil {
            try? FileManager.default.createDirectory(
                at: fallbackBaseURL,
                withIntermediateDirectories: true
            )
        }
    }

    /// Staging is local when the App Group API is unavailable. Shared catalog
    /// reads deliberately do not use this fallback on physical devices.
    public var containerURL: URL {
        sharedContainerResolver.containerURL ?? fallbackBaseURL
    }

    public var stagingURL: URL {
        let url = containerURL.appendingPathComponent("Staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public func temporaryFileURL(prefix: String = "fp-stage") -> URL {
        stagingURL.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    }

    public func cleanupStagingDirectory() {
        try? FileManager.default.removeItem(at: stagingURL)
    }
}
#endif
