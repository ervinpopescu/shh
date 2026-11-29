import Foundation
import Crypto
#if canImport(FileProvider)
import FileProvider
#endif
#if canImport(UIKit)
import UIKit

/// Coordinates finite background execution tasks during scene transitions.
public protocol BackgroundTaskManaging: AnyObject, Sendable {
    func beginBackgroundTask(withName name: String?, expirationHandler: (@Sendable () -> Void)?) -> UIBackgroundTaskIdentifier
    func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier)
}

/// Default implementation backed by `UIApplication.shared`.
public final class UIKitBackgroundTaskManager: BackgroundTaskManaging, @unchecked Sendable {
    public static let shared = UIKitBackgroundTaskManager()

    public func beginBackgroundTask(withName name: String?, expirationHandler: (@Sendable () -> Void)?) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expirationHandler)
    }

    public func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

private final class BackgroundTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    var value: UIBackgroundTaskIdentifier {
        get {
            lock.lock()
            defer { lock.unlock() }
            return identifier
        }
        set {
            lock.lock()
            identifier = newValue
            lock.unlock()
        }
    }
}
#endif
import ShhCore
import ShhSSH
import ShhTerminal
import ShhVoice
import SwiftUI
import Combine

private final class VoiceInterruptionBridge: @unchecked Sendable {
    var onInterruption: (@Sendable () -> Void)?
    func trigger() {
        onInterruption?()
    }
}

public enum SecondaryPaneMode: Equatable, Sendable {
    case none
    case sftp(Host)
    case terminal(Host)
}

@MainActor
final class AppContainer: ObservableObject {
    let catalog: InMemoryCatalog
    let transport: any SSHTransport
    let trustStore: InMemoryTrustStore
    let credentialStore: any CredentialStore
    let transcriber: any LocalTranscriber
    let voiceModelManager: WhisperModelManager
    let voiceRegistry: VoiceProviderRegistry
    let voiceRecorder: any AudioRecorder
    let voiceRouter: VoiceCommandRouter
    private let customTranscriber: (any LocalTranscriber)?
    let terminalController: ShhTerminalController
    public let secondaryTerminalController: ShhTerminalController
    @Published public var secondaryPaneMode: SecondaryPaneMode = .none
    let restorationStore: any SessionRestorationStore
    #if canImport(UIKit)
    let backgroundTaskManager: any BackgroundTaskManaging
    private var currentBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif
    let reachabilityMonitor: any ReachabilityMonitoring
    let reconnectCoordinator: ReconnectCoordinator
    private let liveActivityManager: SSHSessionLiveActivityManager
    private let didProvideCustomCatalog: Bool
    private var persistenceWriteBlocked = false
    @Published public var persistenceReadinessMessage: String? = nil
    /// Host identity references that do not have a descriptor in the current
    /// catalog. These are reported for UI diagnostics but never repaired by
    /// silently selecting another identity.
    @Published public private(set) var missingHostIdentityIDs: Set<UUID> = []

    private static var isRunningInTestEnvironment: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil ||
            ProcessInfo.processInfo.arguments.contains("-XCTest") ||
            NSClassFromString("XCTestCase") != nil
    }

    private var isRunningInTestEnvironment: Bool {
        Self.isRunningInTestEnvironment
    }

    @Published public var appearance: AppearanceSetting
    @Published public var terminalTheme: TerminalThemePreset
    @Published public var keepScreenAwake: Bool {
        didSet {
            UserDefaults.standard.set(keepScreenAwake, forKey: Self.keepScreenAwakePreferenceKey)
            updateIdleTimerState()
        }
    }
    @Published public var commandDialPreferences: CommandDialPreferences {
        didSet { persistCommandDialPreferences() }
    }
    @Published var activeSession: TerminalSession? {
        didSet {
            updateIdleTimerState()
            syncLiveActivityState()
        }
    }
    @Published var terminalText = ""
    @Published var speechState: SpeechComposerState = .idle
    @Published var pendingTrustChallenge: HostKeyChallenge?
    @Published public var lastConnectionFailure: ConnectionFailure?
    @Published public var catalogUpdateToken: UUID = UUID()
    @Published var reconnectState: ReconnectState = .idle {
        didSet {
            syncLiveActivityState()
        }
    }
    /// True while foreground return is verifying the previous transport. The
    /// session is reported as connecting during this interval instead of
    /// presenting stale connected state while a probe is in flight.
    @Published var isForegroundRecoveryInProgress = false
    @Published var tmuxAvailability: TmuxAvailability = .unavailable(reason: "Not connected")
    @Published var tmuxSessions: [TmuxSessionInfo] = []
    @Published var isProbingTmux: Bool = false
    @Published var isTmuxServerRunning: Bool = false
    @Published var tmuxError: String? = nil
    @Published var activeTmuxSessionID: String? = nil {
        didSet {
            terminalController.copyModeFallbackEnabled = activeTmuxSessionID != nil
            // Primary-screen tmux wheel events remain application input.
            // Copy-mode fallback is only available when a dedicated handler is
            // explicitly registered for an alternate-screen mouse-off gesture.
        }
    }

    // MARK: - Herdr Multiplexer & Agent State
    @Published public var herdrAvailability: HerdrAvailability = .unavailable(reason: "Not connected")
    @Published public var herdrWorkspaces: [HerdrWorkspace] = []
    @Published public var isProbingHerdr: Bool = false
    @Published public var isPollingHerdr: Bool = false
    @Published public var herdrError: String? = nil
    @Published public var activeHerdrWorkspaceID: String? = nil
    private var herdrRefreshGeneration: Int = 0
    private var herdrPollingGeneration: Int = 0
    private var herdrPollingTask: Task<Void, Never>?

    // MARK: - Mosh & Network Roaming State
    public let moshTransport: any MoshTransport
    @Published public var moshState: MoshState? = nil
    @Published public var moshSessionInfo: MoshSessionInfo? = nil
    @Published public var networkRoamingState: NetworkRoamingState? = nil
    private var moshStateTask: Task<Void, Never>?

    public var moshSessionPort: UInt16? {
        moshSessionInfo?.udpPort
    }
    @Published var selectedVoiceProviderID: String
    @Published var defaultVoiceMode: VoiceInputMode = .shellCommand
    @Published var voiceModels: [VoiceModelDescriptor] = []
    @Published var voiceErrorMessage: String? = nil
    @Published var voiceProgressFraction: Double = 0.0
    @Published var voiceRecordingDuration: TimeInterval = 0.0
    @Published var isRecordingVoice: Bool = false
    @Published var isTranscribingVoice: Bool = false
    @Published var activeVoicePreview: VoicePreviewState? = nil
    @Published var isSlideToCancelActive: Bool = false

    // MARK: - File Provider Domain Management
    public let fileProviderHelper: FileProviderManagerHelper
    @Published public var registeredFileProviderDomainIDs: Set<String> = []
    @Published public var fileProviderDomainError: String? = nil

    // MARK: - Port Forwarding & ProxyJump
    public let customPortForwardingManager: (any PortForwardingManaging)?
    @Published public var portForwardingManager: (any PortForwardingManaging)?
    @Published public var forwardingSessions: [ForwardingSessionState] = []
    @Published public var forwardingErrorMessage: String? = nil
    private var forwardingStreamTask: Task<Void, Never>?

    public var activeForwardersCount: Int {
        forwardingSessions.filter { $0.status == .active }.count
    }

    // MARK: - SFTP & File Management
    public let customSFTPRepository: (any SFTPRepository)?
    private let sftpConnector: (@Sendable (Host, IdentityDescriptor?, any HostTrustEvaluator, any CredentialStore, SSHOptions) async throws -> any SFTPRepository)?
    @Published public var sftpRepository: (any SFTPRepository)?
    private(set) var sftpHostID: UUID?
    @Published public var currentPath: RemotePath = RemotePath("/home/dev")
    @Published public var currentDirectoryFiles: [RemoteFile] = []
    @Published public var isLoadingDirectory: Bool = false
    @Published public var directoryErrorMessage: String? = nil
    @Published public var sftpErrorMessage: String? = nil
    @Published public var lastSFTPFailure: ConnectionFailure? = nil
    private var sftpSetupGeneration: Int = 0

    // Sorting & Filtering
    @Published public var sortField: FileSortField = .type
    @Published public var sortAscending: Bool = true
    @Published public var fileSearchQuery: String = ""

    // Transfer Queue & Conflicts
    public let transferCoordinator = TransferQueueCoordinator()
    @Published public var transferQueueState: TransferQueueState = TransferQueueState()
    @Published public var isTransferQueueOpen: Bool = false
    @Published public var pendingConflict: FileTransferConflict? = nil
    private var activeTransferTasks: [UUID: Task<Void, Never>] = [:]
    @Published public var sendImageState: SendImageTransferState = .idle
    @Published public var sendImageErrorMessage: String?
    private var sendImageTask: Task<Void, Never>?
    private var activeSendImageTransferID: UUID?
    private var activeSendImageOperationID: UUID?

    // Previews & Editor
    @Published public var previewFile: RemoteFile? = nil
    @Published public var previewData: Data? = nil
    @Published public var isPreviewLoading: Bool = false
    @Published public var previewErrorMessage: String? = nil

    // MARK: - Local Network Bonjour Discovery
    public let bonjourDiscovery: BonjourSSHDiscovery
    @Published public var discoveredSSHServices: [DiscoveredSSHService] = []
    private var cancellables = Set<AnyCancellable>()

    @Published public var activeEditingFile: RemoteFile? = nil
    @Published public var editingFileContent: String = ""
    @Published public var isSavingFile: Bool = false
    @Published public var editorErrorMessage: String? = nil
    private(set) var activeEditingHostID: Host.ID? = nil
    private var conflictQueue: [FileTransferConflict] = []

    // Server Telemetry
    @Published public var latestTelemetry: [UUID: ServerTelemetry] = [:]
    private var telemetryPollers: [UUID: ServerTelemetryPoller] = [:]

    // Directory Cache
    private var directoryCache: [RemotePath: (files: [RemoteFile], timestamp: Date)] = [:]
    private let directoryCacheTTL: TimeInterval = 60.0

    private(set) var activeHost: Host?
    private(set) var isExplicitDisconnect = false
    // iOS manages background execution with finite grace periods via beginBackgroundTask.
    // While backgrounded, active SSH sessions, NIO channels, and port forwarding remain alive.
    // If iOS suspends the app (e.g. after the grace period expires), the process cannot
    // guarantee indefinite background TCP execution without a dedicated background mode.
    // Upon returning to the foreground (.active), Shh probes the existing connection before
    // deciding whether to reconnect, preserving the session with zero delay if it survived.
    private var isSceneInBackground = false
    private var isNetworkRecoveryInProgress = false
    private var hasObservedTransportError = false
    private var lifecycleGeneration = 0
    private var foregroundRecoveryTask: Task<Void, Never>?
    private var pendingTrustHost: Host?
    private(set) var connection: (any SSHConnection)?
    private var eventTask: Task<Void, Never>?
    private var eventMonitoringGeneration = 0
    /// Invalidates foreground probes when a drop or replacement transport starts.
    private var transportRecoveryEpoch: UInt64 = 0
    private var outboundTask: Task<Void, Never>?
    private var terminalResizeTask: Task<Bool, Never>?
    private var terminalGrid = TerminalGrid()
    private var ansiParser = ANSIParser()
    private(set) var redactor = Redactor()
    private(set) var tmuxRefreshGeneration: Int = 0
    private var voiceTranscriptionGeneration: Int = 0

    var isDemo: Bool {
        transport is DemoSSHTransport
    }

    private static let appearancePreferenceKey = "shh.appearance"
    private static let terminalThemePreferenceKey = UserDefaultsTerminalThemeStore.storageKey
    public static let keepScreenAwakePreferenceKey = "shh.preferences.keepScreenAwake"
    private static let commandDialPreferenceKey = "shh.preferences.commandDial"

    public static let whisperProviderID = VoiceProviderRegistry.whisperProviderID
    public static let appleSpeechProviderID = VoiceProviderRegistry.appleSpeechProviderID

    public var isWhisperSelected: Bool {
        selectedVoiceProviderID == Self.whisperProviderID
    }

    public var selectedProviderDisplayName: String {
        isWhisperSelected ? "WhisperKit" : "Apple Speech"
    }

    func setAppearance(_ value: AppearanceSetting) {
        appearance = value
        UserDefaults.standard.set(value.rawValue, forKey: Self.appearancePreferenceKey)
    }

    private func persistCommandDialPreferences() {
        guard let data = try? JSONEncoder().encode(commandDialPreferences) else { return }
        UserDefaults.standard.set(data, forKey: Self.commandDialPreferenceKey)
    }

    func setCommandDialPreferences(_ value: CommandDialPreferences) {
        commandDialPreferences = value
    }

    func toggleDialCategory(_ category: DialCategory) {
        var value = commandDialPreferences
        if value.pinnedCategories.contains(category) {
            value.pinnedCategories.removeAll { $0 == category }
        } else {
            value.pinnedCategories.append(category)
        }
        commandDialPreferences = value
    }

    func setTerminalTheme(_ value: TerminalThemePreset) {
        terminalTheme = value
        terminalController.setTerminalTheme(value)
        secondaryTerminalController.setTerminalTheme(value)
        UserDefaults.standard.set(value.rawValue, forKey: Self.terminalThemePreferenceKey)
    }

    public func setKeepScreenAwake(_ enabled: Bool) {
        keepScreenAwake = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keepScreenAwakePreferenceKey)
        updateIdleTimerState()
    }

    private func updateIdleTimerState() {
        #if canImport(UIKit)
        let shouldDisable = keepScreenAwake && activeSession?.state == .connected
        UIApplication.shared.isIdleTimerDisabled = shouldDisable
        #endif
    }

    private func syncLiveActivityState() {
        guard let session = activeSession else {
            liveActivityManager.endAll()
            return
        }
        guard activeHost != nil, !isExplicitDisconnect else {
            liveActivityManager.end(sessionID: session.id)
            return
        }

        let mapped = SSHLiveActivityStatusMapper.map(
            sessionState: session.state,
            reconnectState: reconnectState
        )
        if mapped.status == .connected, session.state == .connected {
            liveActivityManager.startOrUpdate(session: session, host: activeHost!)
        } else {
            liveActivityManager.update(
                sessionID: session.id,
                status: mapped.status,
                reconnectAttempt: mapped.reconnectAttempt
            )
        }
    }

    var activeTranscriber: any LocalTranscriber {
        customTranscriber ?? voiceRegistry.activeTranscriber()
    }

    var accessibilityTerminalText: String {
        let transcript = terminalController.currentTranscript(limit: 50)
        if transcript.isEmpty {
            return terminalText.isEmpty ? "No terminal output" : terminalText
        }
        return transcript
    }

    init(
        catalog: InMemoryCatalog? = nil,
        trustStore: InMemoryTrustStore? = nil,
        credentialStore: (any CredentialStore)? = nil,
        transport: (any SSHTransport)? = nil,
        moshTransport: (any MoshTransport)? = nil,
        transcriber: (any LocalTranscriber)? = nil,
        modelManager: WhisperModelManager? = nil,
        voiceRegistry: VoiceProviderRegistry? = nil,
        voiceRecorder: (any AudioRecorder)? = nil,
        voiceRouter: VoiceCommandRouter = VoiceCommandRouter(),
        restorationStore: (any SessionRestorationStore)? = nil,
        reachabilityMonitor: (any ReachabilityMonitoring)? = nil,
        reconnectCoordinator: ReconnectCoordinator? = nil,
        sftpRepository: (any SFTPRepository)? = nil,
        sftpConnector: (@Sendable (Host, IdentityDescriptor?, any HostTrustEvaluator, any CredentialStore, SSHOptions) async throws -> any SFTPRepository)? = nil,
        portForwardingManager: (any PortForwardingManaging)? = nil,
        hostResolver: LiveSSHTransport.HostResolver? = nil,
        fileProviderHelper: FileProviderManagerHelper = .shared,
        bonjourDiscovery: BonjourSSHDiscovery? = nil,
        backgroundTaskManager: (any BackgroundTaskManaging)? = nil
    ) {
        #if canImport(UIKit)
        self.backgroundTaskManager = backgroundTaskManager ?? UIKitBackgroundTaskManager.shared
        #endif
        self.fileProviderHelper = fileProviderHelper
        self.didProvideCustomCatalog = (catalog != nil)
        let resolvedCredentialStore = credentialStore ?? KeychainCredentialStore(accessGroup: KeychainCredentialStore.defaultSharedAccessGroup)

        let resolvedCatalog: InMemoryCatalog
        let persistenceState: CatalogPersistenceReadState
        if let catalog {
            resolvedCatalog = catalog
            persistenceState = .notFound
        } else if !Self.isRunningInTestEnvironment ||
                    fileProviderHelper.customContainerURL != nil ||
                    fileProviderHelper.customLocalContainerURL != nil {
            let result = fileProviderHelper.loadCatalogSnapshot()
            persistenceState = result.state
            if let snapshot = result.snapshot {
                resolvedCatalog = InMemoryCatalog(snapshot: snapshot)
            } else {
                // Production never seeds demo data. A failed read is not an empty
                // persisted catalog and must not be synced back over real data.
                resolvedCatalog = InMemoryCatalog(seedDemoData: false)
            }
        } else {
            // Tests and production use explicit construction paths for demo data.
            resolvedCatalog = InMemoryCatalog(seedDemoData: false)
            persistenceState = .notFound
        }
        self.catalog = resolvedCatalog
        if catalog == nil {
            self.persistenceWriteBlocked = persistenceState == .invalid || persistenceState == .unavailable
        }
        if catalog == nil && !fileProviderHelper.isSharedContainerAvailable {
            self.persistenceReadinessMessage = "Shared App Group unavailable. Saved hosts remain available from local storage until provisioning is restored."
        }

        let resolvedTrustStore: InMemoryTrustStore
        if let trustStore {
            resolvedTrustStore = trustStore
        } else if (!Self.isRunningInTestEnvironment ||
                    fileProviderHelper.customContainerURL != nil ||
                    fileProviderHelper.customLocalContainerURL != nil),
                  let records = fileProviderHelper.loadSharedTrustRecords(),
                  !records.isEmpty {
            resolvedTrustStore = InMemoryTrustStore(records: records)
        } else {
            resolvedTrustStore = InMemoryTrustStore()
        }
        self.trustStore = resolvedTrustStore
        self.credentialStore = resolvedCredentialStore
        let resolvedHostResolver: LiveSSHTransport.HostResolver = hostResolver ?? { [resolvedCatalog] (hostID: UUID) async throws -> (Host, IdentityDescriptor?) in
            let hosts = try await resolvedCatalog.listHosts()
            if let bastion = hosts.first(where: { $0.id == hostID }) {
                var ident: IdentityDescriptor? = nil
                if let identityID = bastion.identityID {
                    let idents = try await resolvedCatalog.identities()
                    ident = idents.first(where: { $0.id == identityID })
                }
                return (bastion, ident)
            }
            let idents = try await resolvedCatalog.identities()
            if let ident = idents.first(where: { $0.id == hostID }) {
                let placeholder = try Host(name: ident.name, hostname: "localhost", username: "unknown")
                return (placeholder, ident)
            }
            throw TransportError.invalidConfiguration
        }
        let resolvedTransport = transport ?? LiveSSHTransport(
            credentialStore: resolvedCredentialStore,
            hostResolver: resolvedHostResolver
        )
        self.transport = resolvedTransport
        self.moshTransport = moshTransport ?? LiveMoshTransport(sshTransport: resolvedTransport)
        self.customTranscriber = transcriber

        let resolvedModelManager = modelManager ?? WhisperModelManager()
        self.voiceModelManager = resolvedModelManager

        let resolvedRegistry: VoiceProviderRegistry
        if let registry = voiceRegistry {
            resolvedRegistry = registry
        } else {
            let whisperTranscriber = WhisperKitTranscriber(modelManager: resolvedModelManager)
            let appleSpeechTranscriber = AppleSpeechTranscriber()
            resolvedRegistry = VoiceProviderRegistry(
                whisperTranscriber: whisperTranscriber,
                appleSpeechTranscriber: appleSpeechTranscriber,
                initialSelectedID: VoiceProviderRegistry.whisperProviderID
            )
        }
        self.voiceRegistry = resolvedRegistry
        self.selectedVoiceProviderID = resolvedRegistry.selectedProviderID

        let bridge = VoiceInterruptionBridge()
        if let recorder = voiceRecorder {
            self.voiceRecorder = recorder
        } else {
            self.voiceRecorder = AudioCaptureRecorder(
                onInterruption: {
                    bridge.trigger()
                }
            )
        }
        self.voiceRouter = voiceRouter
        self.transcriber = transcriber ?? resolvedRegistry.activeTranscriber()
        let storedAppearance = AppearanceSetting(
            rawValue: UserDefaults.standard.string(forKey: Self.appearancePreferenceKey) ?? ""
        ) ?? .default
        let storedTheme = TerminalThemePreset(
            rawValue: UserDefaults.standard.string(forKey: Self.terminalThemePreferenceKey) ?? ""
        ) ?? .default
        let storedKeepScreenAwake = UserDefaults.standard.object(forKey: Self.keepScreenAwakePreferenceKey) as? Bool ?? true
        let storedDialPreferences: CommandDialPreferences = {
            guard let data = UserDefaults.standard.data(forKey: Self.commandDialPreferenceKey),
                let value = try? JSONDecoder().decode(CommandDialPreferences.self, from: data)
            else {
                return CommandDialPreferences()
            }
            return value
        }()
        self.appearance = storedAppearance
        self.terminalTheme = storedTheme
        self.keepScreenAwake = storedKeepScreenAwake
        self.commandDialPreferences = storedDialPreferences
        self.terminalController = ShhTerminalController(
            configuration: ShhTerminalConfiguration(initialTheme: storedTheme)
        )
        self.secondaryTerminalController = ShhTerminalController(
            configuration: ShhTerminalConfiguration(initialTheme: storedTheme)
        )
        self.restorationStore = restorationStore ?? UserDefaultsSessionRestorationStore()
        let monitor = reachabilityMonitor ?? NetworkPathReachabilityMonitor()
        self.reachabilityMonitor = monitor
        let coordinator = reconnectCoordinator ?? ReconnectCoordinator()
        self.reconnectCoordinator = coordinator
        self.liveActivityManager = SSHSessionLiveActivityManager()
        let resolvedBonjour = bonjourDiscovery ?? BonjourSSHDiscovery()
        self.bonjourDiscovery = resolvedBonjour

        self.customSFTPRepository = sftpRepository
        self.sftpConnector = sftpConnector
        if let sftpRepository {
            self.sftpRepository = sftpRepository
        } else if self.transport is DemoSSHTransport {
            self.sftpRepository = DemoSFTPRepository(seedDemoData: true)
        } else {
            self.sftpRepository = nil
        }

        self.customPortForwardingManager = portForwardingManager
        if let portForwardingManager {
            self.portForwardingManager = portForwardingManager
            self.startForwardingMonitoring(manager: portForwardingManager)
        } else if self.transport is DemoSSHTransport {
            let demoPF = DemoPortForwardingManager()
            self.portForwardingManager = demoPF
            self.startForwardingMonitoring(manager: demoPF)
        } else {
            self.portForwardingManager = nil
        }

        bridge.onInterruption = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.cancelVoiceRecording()
            }
        }

        Task { [weak self] in
            await coordinator.setGenerationStateChangeHandler { [weak self] newState, generation in
                Task { @MainActor [weak self] in
                    guard let self,
                          await coordinator.currentGeneration == generation else { return }
                    self.reconnectState = newState
                    switch newState {
                    case .idle, .connected, .cancelled, .exhausted, .failed:
                        if self.activeSession?.state != .connecting {
                            self.isNetworkRecoveryInProgress = false
                        }
                    case .waiting, .connecting:
                        break
                    }
                }
            }
        }

        monitor.onReachabilityChange = { [weak self] reachable in
            Task { @MainActor [weak self] in
                self?.handleReachabilityChange(reachable)
            }
        }
        monitor.onInterfaceChange = { @Sendable [weak self] newInterface, roamingState in
            Task { @MainActor [weak self] in
                await self?.handleNetworkInterfaceChange(newInterface, roamingState: roamingState)
            }
        }
        monitor.start()

        resolvedBonjour.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        resolvedBonjour.$discoveredServices
            .assign(to: &$discoveredSSHServices)

        Task { [weak self] in
            await self?.refreshVoiceModels()
        }

        Task { [weak self] in
            await self?.loadDirectory(at: RemotePath("/home/dev"))
        }

        Task { [weak self] in
            let state = await self?.loadSharedStateIfNeeded()
            await self?.reconcileCatalogIdentities()
            if state == .valid || state == .notFound {
                try? await self?.syncSharedCatalogAndTrust()
            }
            #if canImport(FileProvider)
            await self?.refreshRegisteredDomains()
            #endif
        }

        updateIdleTimerState()
    }

    /// Reconciles host UUID references against catalog descriptors after every
    /// persistence load. This is intentionally metadata-only and preserves all
    /// stale host records for user repair.
    @MainActor
    public func reconcileCatalogIdentities() async {
        let hosts = (try? await catalog.listHosts()) ?? []
        let identities = (try? await catalog.identities()) ?? []
        let reconciliation = IdentityCatalogReconciliation(hosts: hosts, identities: identities)
        missingHostIdentityIDs = reconciliation.missingHostIdentityIDs
    }

    @discardableResult
    func loadSharedStateIfNeeded() async -> CatalogPersistenceReadState {
        guard !didProvideCustomCatalog else { return .notFound }
        guard !isRunningInTestEnvironment ||
                fileProviderHelper.customContainerURL != nil ||
                fileProviderHelper.customLocalContainerURL != nil else { return .unavailable }
        let result = fileProviderHelper.loadCatalogSnapshot()
        if let snapshot = result.snapshot {
            await catalog.replace(with: snapshot)
            catalogUpdateToken = UUID()
        }
        if let records = fileProviderHelper.loadSharedTrustRecords(), !records.isEmpty {
            await trustStore.addRecords(records)
        }
        return result.state
    }

    static func demo(
        catalog: InMemoryCatalog = InMemoryCatalog(),
        trustStore: InMemoryTrustStore = InMemoryTrustStore(),
        credentialStore: any CredentialStore = InMemoryCredentialStore(),
        transport: (any SSHTransport)? = nil,
        moshTransport: (any MoshTransport)? = nil,
        transcriber: (any LocalTranscriber)? = nil,
        modelManager: WhisperModelManager? = nil,
        voiceRegistry: VoiceProviderRegistry? = nil,
        voiceRecorder: (any AudioRecorder)? = nil,
        voiceRouter: VoiceCommandRouter = VoiceCommandRouter(),
        restorationStore: (any SessionRestorationStore)? = nil,
        reachabilityMonitor: (any ReachabilityMonitoring)? = nil,
        reconnectCoordinator: ReconnectCoordinator? = nil,
        sftpRepository: (any SFTPRepository)? = nil,
        portForwardingManager: (any PortForwardingManaging)? = nil,
        fileProviderHelper: FileProviderManagerHelper = .shared,
        bonjourDiscovery: BonjourSSHDiscovery? = nil
    ) -> AppContainer {
        let demoRecorder = voiceRecorder ?? DemoAudioRecorder()
        let demoTranscriber = transcriber ?? DemoTranscriber()
        let demoModelsDir = FileManager.default.temporaryDirectory.appendingPathComponent("ShhDemoModels_\(UUID().uuidString)")
        let demoManager = modelManager ?? WhisperModelManager(
            modelsDirectory: demoModelsDir,
            downloader: DemoWhisperDownloader()
        )
        let demoRegistry = voiceRegistry ?? VoiceProviderRegistry(
            whisperTranscriber: demoTranscriber,
            appleSpeechTranscriber: demoTranscriber,
            initialSelectedID: VoiceProviderRegistry.whisperProviderID
        )
        return AppContainer(
            catalog: catalog,
            trustStore: trustStore,
            credentialStore: credentialStore,
            transport: transport ?? DemoSSHTransport(),
            moshTransport: moshTransport ?? DemoMoshTransport(),
            transcriber: demoTranscriber,
            modelManager: demoManager,
            voiceRegistry: demoRegistry,
            voiceRecorder: demoRecorder,
            voiceRouter: voiceRouter,
            restorationStore: restorationStore ?? InMemorySessionRestorationStore(),
            reachabilityMonitor: reachabilityMonitor ?? MockReachabilityMonitor(isReachable: true),
            reconnectCoordinator: reconnectCoordinator ?? ReconnectCoordinator(
                clock: { _ in },
                jitter: ReconnectCoordinator.zeroJitter
            ),
            sftpRepository: sftpRepository ?? DemoSFTPRepository(seedDemoData: true),
            portForwardingManager: portForwardingManager ?? DemoPortForwardingManager(),
            fileProviderHelper: fileProviderHelper,
            bonjourDiscovery: bonjourDiscovery
        )
    }

    static func statusMessage(for error: Error) -> String {
        guard let transportError = error as? TransportError else {
            return "Connection unavailable."
        }
        switch transportError {
        case .authenticationRequired:
            return "Authentication required."
        case .missingCredential:
            return "Saved credential could not be found in Keychain."
        case .missingIdentity:
            return "The saved host identity is missing. Edit the host and select an available identity."
        case .identityCollision:
            return "The saved host identity is ambiguous. Remove duplicate records or references."
        case .invalidPrivateKey:
            return "Private key format invalid or unreadable."
        case .timeout:
            return "Connection timed out."
        case .networkUnavailable:
            return "Network unavailable."
        case .dnsFailure(let detail):
            return detail.isEmpty ? "DNS resolution failed." : detail
        case .connectionRefused:
            return "Connection refused by remote server."
        case .unsupported, .invalidConfiguration:
            return "Unsupported configuration."
        case .cancelled:
            return "Connection cancelled."
        case .hostKeyChanged:
            return "Connection refused: host key has changed."
        case .hostKeyApprovalRequired:
            return "Host key approval required."
        case .remoteFailure:
            return "Connection failed."
        }
    }

    func connect(
        to host: Host,
        restoringTmuxSessionID: String? = nil,
        sessionID: UUID? = nil
    ) async {
        guard activeSession?.state != .connecting else { return }
        liveActivityManager.endAll()
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = nil
        lifecycleGeneration += 1
        isSceneInBackground = false
        isForegroundRecoveryInProgress = false
        isNetworkRecoveryInProgress = false
        hasObservedTransportError = false
        let connectionGeneration = lifecycleGeneration
        lastConnectionFailure = nil
        await cancelVoiceRecording()
        resetVoiceState()
        tmuxRefreshGeneration += 1
        herdrRefreshGeneration += 1
        stopHerdrPolling()
        herdrWorkspaces = []
        isProbingHerdr = false
        herdrAvailability = .unavailable(reason: "Not connected")
        herdrError = nil
        isExplicitDisconnect = false
        activeHost = host
        activeTmuxSessionID = nil
        tmuxSessions = []
        isTmuxServerRunning = false
        tmuxAvailability = .unavailable(reason: "Not connected")
        tmuxError = nil
        isProbingTmux = false
        moshStateTask?.cancel()
        moshStateTask = nil
        moshState = nil
        moshSessionInfo?.zeroize()
        moshSessionInfo = nil
        networkRoamingState = nil
        activeHerdrWorkspaceID = nil
        await reconnectCoordinator.cancel()
        reconnectState = .idle
        detachCallbacks()
        let previousEventTask = eventTask
        eventMonitoringGeneration &+= 1
        eventTask?.cancel()
        eventTask = nil

        let oldConnection = connection
        connection = nil
        await oldConnection?.close()
        _ = await previousEventTask?.result
        hasObservedTransportError = false
        pendingTrustChallenge = nil
        pendingTrustHost = nil
        terminalController.synchronizeViewportMeasurement()
        terminalGrid = TerminalGrid()
        ansiParser = ANSIParser()
        terminalText = ""
        redactor = Redactor()
        terminalController.reset()

        // Reset previous SFTP session, editor, preview, and transfers on connecting to new host
        cancelSendImageForLifecycle()
        closePreview()
        closeEditor()
        currentDirectoryFiles = []
        currentPath = RemotePath("/home/dev")
        directoryErrorMessage = nil
        sftpErrorMessage = nil
        for (_, task) in activeTransferTasks {
            task.cancel()
        }
        activeTransferTasks.removeAll()
        drainPendingConflicts()
        directoryCache.removeAll()

        // Reset port forwarding state
        forwardingStreamTask?.cancel()
        forwardingStreamTask = nil
        await portForwardingManager?.stopAll()
        if !isDemo {
            portForwardingManager = nil
        }
        forwardingSessions = []
        forwardingErrorMessage = nil

        let session = TerminalSession(
            id: sessionID ?? UUID(),
            hostID: host.id,
            state: .connecting,
            terminalSize: terminalController.size,
            capabilities: ["ansi", "resize"]
        )
        activeSession = session
        do {
            // Resolve descriptor by UUID before invoking transport. Never let a
            // missing descriptor degrade into password auth or an arbitrary
            // similarly-labelled identity. Credentials are queried only after
            // host-key acceptance.
            let selectedIdentity = try await resolveIdentity(for: host)
            // Identity resolution may yield to SwiftUI layout. Capture the
            // latest measured geometry immediately before PTY initialization.
            terminalController.synchronizeViewportMeasurement()
            let initialSize = terminalController.size
            activeSession?.terminalSize = initialSize
            let connection: any SSHConnection
            if case .mosh = host.connection {
                connection = try await moshTransport.connect(
                    host: host,
                    identity: selectedIdentity,
                    trustEvaluator: trustStore,
                    initialSize: initialSize
                )
            } else {
                connection = try await transport.connect(
                    host: host,
                    identity: selectedIdentity,
                    trustEvaluator: trustStore,
                    initialSize: initialSize
                )
            }
            guard activeSession?.id == session.id,
                  activeSession?.state == .connecting,
                  lifecycleGeneration == connectionGeneration,
                  !isSceneInBackground else {
                await connection.close()
                return
            }
            if let moshController = connection as? any MoshSessionControlling {
                let info = await moshController.sessionInfo
                self.moshSessionInfo = info
                let st = await moshController.moshState
                self.moshState = st
                let roaming = await moshController.roamingState
                self.networkRoamingState = roaming
                startMoshMonitoring(for: moshController, session: session)
            }
            // Host key is accepted and connection succeeded; load redaction secret if available
            await loadRedactionSecret(for: host)
            guard activeSession?.id == session.id,
                  activeSession?.state == .connecting,
                  lifecycleGeneration == connectionGeneration,
                  !isSceneInBackground else {
                await connection.close()
                return
            }
            self.connection = connection
            (connection as? LiveSSHConnection)?.setRedactor(redactor)
            activeSession?.state = .connected
            syncLiveActivityState()

            let targetSession = await automaticTmuxTarget(
                for: host,
                explicitTarget: restoringTmuxSessionID,
                allowStoredTarget: restoringTmuxSessionID != nil
            )

            // Wire debounced resize callback to active connection
            terminalController.onResize = { [weak self, sessionID = session.id] newSize in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeSession?.id == sessionID,
                          self.activeSession?.state == .connected,
                          let activeConnection = self.connection else { return }
                    _ = await self.resizePTY(
                        newSize,
                        on: activeConnection,
                        sessionID: sessionID
                    )
                }
            }

            // Wire interactive terminal output to raw outbound path
            terminalController.onOutput = { [weak self, sessionID = session.id] data in
                guard let self,
                      self.activeSession?.id == sessionID,
                      self.activeSession?.state == .connected else { return }
                self.enqueueRawInteractive(data, sessionID: sessionID)
            }

            // Auto-attach tmux session if requested by host preferences or restored.
            // The attachment boundary performs the final viewport reconciliation
            // after any awaited target validation. Without a target, still resize
            // the connected PTY to the latest measured viewport.
            if let target = targetSession {
                await self.handleTmuxTarget(target, on: connection, host: host, session: session)
            } else {
                _ = await synchronizeViewportAndResize(connection, sessionID: session.id)
            }

            let events = await connection.events()
            startEventMonitoring(for: connection, events: events, session: session, host: host)

            // Wire port forwarding manager and auto-start enabled rules
            let pfManager: any PortForwardingManaging
            if let custom = self.customPortForwardingManager {
                pfManager = custom
            } else if self.isDemo {
                pfManager = self.portForwardingManager ?? DemoPortForwardingManager()
            } else if let live = connection as? LiveSSHConnection {
                pfManager = PortForwardingManager(connection: live)
            } else {
                pfManager = UnavailablePortForwardingManager()
            }
            self.portForwardingManager = pfManager
            await self.autoStartForwardingRules(for: host, manager: pfManager)
            self.startForwardingMonitoring(manager: pfManager)

            Task { [weak self] in
                await self?.refreshTmuxState()
            }
            Task { [weak self] in
                await self?.setupSFTPForHost(host)
            }
        } catch let error as TransportError {
            guard activeSession?.id == session.id, activeSession?.state == .connecting else { return }
            detachCallbacks()
            let failure = ConnectionFailure.from(error: error, host: host)
            self.lastConnectionFailure = failure
            let message = Self.statusMessage(for: error)
            terminalText = message
            terminalController.feed("\r\n\u{1b}[31m[" + message + "]\u{1b}[0m\r\n")
            switch error {
            case .hostKeyApprovalRequired(let challenge):
                pendingTrustChallenge = challenge
                pendingTrustHost = host
                activeSession?.state = .disconnected
            case .cancelled:
                activeSession?.state = .disconnected
            default:
                activeSession?.state = .failed
            }
            syncLiveActivityState()
        } catch {
            guard activeSession?.id == session.id, activeSession?.state == .connecting else { return }
            detachCallbacks()
            let failure = ConnectionFailure.from(error: error, host: host)
            self.lastConnectionFailure = failure
            let message = failure.reason
            activeSession?.state = .failed
            syncLiveActivityState()
            terminalText = message
            terminalController.feed("\r\n\u{1b}[31m[" + message + "]\u{1b}[0m\r\n")
        }
    }

    private func startEventMonitoring(
        for connection: any SSHConnection,
        events: AsyncThrowingStream<TerminalEvent, Error>,
        session: TerminalSession,
        host: Host
    ) {
        transportRecoveryEpoch &+= 1
        eventMonitoringGeneration &+= 1
        let monitoringGeneration = eventMonitoringGeneration
        eventTask?.cancel()
        eventTask = Task { @MainActor [weak self] in
            do {
                for try await event in events {
                    guard let self,
                          !Task.isCancelled,
                          self.eventMonitoringGeneration == monitoringGeneration,
                          self.activeSession?.id == session.id,
                          !self.isExplicitDisconnect else { return }
                    switch event {
                    case .bytes(let data):
                        let redactedData = self.redacted(data)
                        self.terminalController.feed(redactedData)
                    case .closed:
                        guard !Task.isCancelled,
                              self.eventMonitoringGeneration == monitoringGeneration,
                              !self.isExplicitDisconnect,
                              self.activeSession?.id == session.id else { return }
                        self.tmuxRefreshGeneration += 1
                        self.herdrRefreshGeneration += 1
                        self.stopHerdrPolling()
                        self.isProbingTmux = false
                        self.isProbingHerdr = false
                        self.transportRecoveryEpoch &+= 1
                        // Closing is the terminal event for a clean drop. If a
                        // transport error was already observed for this session,
                        // retain failed so the actionable error remains visible.
                        if self.activeSession?.state != .failed,
                           !self.hasObservedTransportError {
                            self.activeSession?.state = .disconnected
                        } else {
                            self.activeSession?.state = .failed
                        }
                        self.syncLiveActivityState()
                        self.detachCallbacks()
                        self.terminalController.feed("\r\n\u{1b}[90m[Connection closed]\u{1b}[0m\r\n")
                        self.redactor = Redactor()
                        self.forwardingStreamTask?.cancel()
                        self.forwardingStreamTask = nil
                        await self.portForwardingManager?.stopAll()
                        guard !Task.isCancelled,
                              self.eventMonitoringGeneration == monitoringGeneration,
                              !self.isExplicitDisconnect,
                              self.activeSession?.id == session.id else { return }
                        self.forwardingSessions = []
                        self.handleConnectionDrop(host: host)
                    case .error(let error):
                        guard !Task.isCancelled,
                              self.eventMonitoringGeneration == monitoringGeneration,
                              !self.isExplicitDisconnect,
                              self.activeSession?.id == session.id else { return }
                        self.tmuxRefreshGeneration += 1
                        self.herdrRefreshGeneration += 1
                        self.stopHerdrPolling()
                        self.isProbingTmux = false
                        self.isProbingHerdr = false
                        self.transportRecoveryEpoch &+= 1
                        self.hasObservedTransportError = true
                        if error == .networkUnavailable,
                           !self.reachabilityMonitor.isReachable {
                            // An established session with no network is disconnected,
                            // not failed. Keep the transport error marker so a later
                            // close still preserves the actionable failure state.
                            self.activeSession?.state = .disconnected
                        } else {
                            self.activeSession?.state = .failed
                        }
                        self.syncLiveActivityState()
                        self.detachCallbacks()
                        let message = Self.statusMessage(for: error)
                        self.terminalText += "\n" + message
                        self.terminalController.feed("\r\n\u{1b}[31m[" + message + "]\u{1b}[0m\r\n")
                        self.redactor = Redactor()
                        self.forwardingStreamTask?.cancel()
                        self.forwardingStreamTask = nil
                        await self.portForwardingManager?.stopAll()
                        guard !Task.isCancelled,
                              self.eventMonitoringGeneration == monitoringGeneration,
                              !self.isExplicitDisconnect,
                              self.activeSession?.id == session.id else { return }
                        self.forwardingSessions = []
                        self.handleConnectionDrop(host: host)
                    }
                }
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.eventMonitoringGeneration == monitoringGeneration,
                      !self.isExplicitDisconnect,
                      self.activeSession?.id == session.id else { return }
                self.tmuxRefreshGeneration += 1
                self.herdrRefreshGeneration += 1
                self.stopHerdrPolling()
                self.isProbingTmux = false
                self.isProbingHerdr = false
                self.transportRecoveryEpoch &+= 1
                self.hasObservedTransportError = true
                self.activeSession?.state = .failed
                self.syncLiveActivityState()
                self.detachCallbacks()
                let message = Self.statusMessage(for: error)
                self.terminalText += "\n" + message
                self.terminalController.feed("\r\n\u{1b}[31m[" + message + "]\u{1b}[0m\r\n")
                self.redactor = Redactor()
                self.forwardingStreamTask?.cancel()
                self.forwardingStreamTask = nil
                await self.portForwardingManager?.stopAll()
                guard !Task.isCancelled,
                      !self.isExplicitDisconnect,
                      self.activeSession?.id == session.id else { return }
                self.forwardingSessions = []
                self.handleConnectionDrop(host: host)
            }
        }
    }

    private func handleConnectionDrop(host: Host) {
        cancelSendImageForLifecycle()
        guard !isExplicitDisconnect, !isSceneInBackground,
              !isNetworkRecoveryInProgress,
              activeHost?.id == host.id else { return }
        isForegroundRecoveryInProgress = false
        guard reachabilityMonitor.isReachable else {
            // Preserve an observed transport error while recovery waits for the
            // network. The error path may transiently expose disconnected before
            // the terminal close event promotes the session to failed.
            if activeSession?.state != .failed,
               !hasObservedTransportError {
                activeSession?.state = .disconnected
                syncLiveActivityState()
            }
            reconnectState = .failed(reason: "Network unavailable.")
            return
        }
        guard !reconnectState.isReconnecting else { return }

        isNetworkRecoveryInProgress = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !self.isExplicitDisconnect,
                  !self.isSceneInBackground,
                  self.activeHost?.id == host.id,
                  self.reachabilityMonitor.isReachable else {
                self.isNetworkRecoveryInProgress = false
                self.reconnectState = .failed(reason: "Network unavailable.")
                return
            }
            let recoveryTask = await self.reconnectCoordinator.start { [weak self] attempt in
                guard let self else { return }
                try await self.performReconnect(to: host, attempt: attempt)
            }
            await recoveryTask.value
        }
    }

    func performReconnect(to host: Host, attempt: Int) async throws {
        guard !isExplicitDisconnect,
              !isSceneInBackground,
              activeHost?.id == host.id else {
            throw TransportError.cancelled
        }
        transportRecoveryEpoch &+= 1
        let connectionGeneration = lifecycleGeneration
        // Invalidate the previous stream before replacing the transport. A late
        // event from that stream must not change the new session's Live Activity.
        eventMonitoringGeneration &+= 1
        // Keep the last selected target independent from transient tmux refreshes
        // while the replacement transport is being established.
        let recoveryTmuxTarget = activeTmuxSessionID
        activeTmuxSessionID = nil
        guard reachabilityMonitor.isReachable else {
            throw TransportError.networkUnavailable
        }
        tmuxRefreshGeneration += 1
        herdrRefreshGeneration += 1
        stopHerdrPolling()
        isProbingTmux = false
        isProbingHerdr = false

        // Cleanly reset terminal emulator buffer and parser to avoid stream corruption
        terminalController.synchronizeViewportMeasurement()
        terminalGrid = TerminalGrid()
        ansiParser = ANSIParser()
        terminalText = ""
        redactor = Redactor()
        terminalController.reset()

        hasObservedTransportError = false
        let session = TerminalSession(
            id: activeSession?.id ?? UUID(),
            hostID: host.id,
            state: .connecting,
            terminalSize: terminalController.size,
            capabilities: ["ansi", "resize"]
        )
        activeSession = session
        activeSession = session
        let connection: any SSHConnection
        do {
            let selectedIdentity = try await resolveIdentity(for: host)
            // Identity resolution may yield to SwiftUI layout. Capture the
            // latest measured geometry immediately before PTY initialization.
            terminalController.synchronizeViewportMeasurement()
            let initialSize = terminalController.size
            activeSession?.terminalSize = initialSize
            if case .mosh = host.connection {
                connection = try await moshTransport.connect(
                    host: host,
                    identity: selectedIdentity,
                    trustEvaluator: trustStore,
                    initialSize: initialSize
                )
            } else {
                connection = try await transport.connect(
                    host: host,
                    identity: selectedIdentity,
                    trustEvaluator: trustStore,
                    initialSize: initialSize
                )
            }
        } catch {
            if activeSession?.id == session.id {
                activeSession?.state = .disconnected
            }
            throw error
        }

        guard activeSession?.id == session.id,
              lifecycleGeneration == connectionGeneration,
              !isExplicitDisconnect,
              !isSceneInBackground else {
            await connection.close()
            throw TransportError.cancelled
        }

        if let moshController = connection as? any MoshSessionControlling {
            let info = await moshController.sessionInfo
            self.moshSessionInfo = info
            let st = await moshController.moshState
            self.moshState = st
            let roaming = await moshController.roamingState
            self.networkRoamingState = roaming
            startMoshMonitoring(for: moshController, session: session)
        }

        await loadRedactionSecret(for: host)
        guard activeSession?.id == session.id,
              lifecycleGeneration == connectionGeneration,
              !isExplicitDisconnect,
              !isSceneInBackground else {
            await connection.close()
            throw TransportError.cancelled
        }
        let oldConnection = self.connection
        self.connection = connection
        (connection as? LiveSSHConnection)?.setRedactor(redactor)
        activeSession?.state = .connected
        syncLiveActivityState()
        await oldConnection?.close()

        terminalController.onResize = { [weak self, sessionID = session.id] newSize in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeSession?.id == sessionID,
                      self.activeSession?.state == .connected,
                      let activeConnection = self.connection else { return }
                _ = await self.resizePTY(
                    newSize,
                    on: activeConnection,
                    sessionID: sessionID
                )
            }
        }

        terminalController.onOutput = { [weak self, sessionID = session.id] data in
            guard let self,
                  self.activeSession?.id == sessionID,
                  self.activeSession?.state == .connected else { return }
            self.enqueueRawInteractive(data, sessionID: sessionID)
        }

        let targetSession = await automaticTmuxTarget(
            for: host,
            explicitTarget: recoveryTmuxTarget,
            allowStoredTarget: true
        )
        if let target = targetSession {
            _ = await self.handleTmuxTarget(target, on: connection, host: host, session: session)
        } else {
            _ = await synchronizeViewportAndResize(connection, sessionID: session.id)
        }

        let shouldRestoreHerdr = (try? await restorationStore.load())
            .flatMap { metadata -> LastUsedMultiplexerTarget? in
                guard metadata.hostID == host.id else { return nil }
                return lastUsedTarget(from: metadata)
            }
            .map { if case .herdr = $0 { return true }; return false } ?? false
        if herdrAvailability.isAvailable || activeHerdrWorkspaceID != nil || shouldRestoreHerdr {
            await refreshHerdrState()
            await restoreHerdrTargetIfNeeded(for: host, session: session)
        }

        let events = await connection.events()
        startEventMonitoring(for: connection, events: events, session: session, host: host)

        let pfManager: any PortForwardingManaging
        if let custom = self.customPortForwardingManager {
            pfManager = custom
        } else if self.isDemo {
            pfManager = self.portForwardingManager ?? DemoPortForwardingManager()
        } else if let live = connection as? LiveSSHConnection {
            pfManager = PortForwardingManager(connection: live)
        } else {
            pfManager = UnavailablePortForwardingManager()
        }
        self.portForwardingManager = pfManager
        await self.autoStartForwardingRules(for: host, manager: pfManager)
        self.startForwardingMonitoring(manager: pfManager)
        // Reconnect completion is intentionally published only after the
        // remembered tmux target has been attached successfully.
        isNetworkRecoveryInProgress = false

        Task { [weak self] in
            await self?.refreshTmuxState()
            await self?.setupSFTPForHost(host)
        }
    }

    func cancelReconnect() async {
        isExplicitDisconnect = true
        liveActivityManager.end(sessionID: activeSession?.id ?? UUID())
        isForegroundRecoveryInProgress = false
        isNetworkRecoveryInProgress = false
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = nil
        lifecycleGeneration += 1
        tmuxRefreshGeneration += 1
        herdrRefreshGeneration += 1
        stopHerdrPolling()
        isProbingTmux = false
        isProbingHerdr = false
        await reconnectCoordinator.cancel()
        reconnectState = .cancelled
        moshStateTask?.cancel()
        moshStateTask = nil
        moshState = nil
        moshSessionInfo?.zeroize()
        moshSessionInfo = nil
        networkRoamingState = nil
        detachCallbacks()
        let previousEventTask = eventTask
        eventMonitoringGeneration &+= 1
        eventTask?.cancel()
        eventTask = nil
        let oldConnection = connection
        connection = nil
        await oldConnection?.close()
        _ = await previousEventTask?.result
        activeSession?.state = .disconnected
        updateIdleTimerState()
    }

    func retryReconnect() async {
        guard let host = activeHost else { return }
        guard reachabilityMonitor.isReachable else {
            reconnectState = .failed(reason: "Network unavailable.")
            return
        }
        isExplicitDisconnect = false
        isNetworkRecoveryInProgress = true
        let recoveryTask = await reconnectCoordinator.start { [weak self] attempt in
            guard let self else { return }
            try await self.performReconnect(to: host, attempt: attempt)
        }
        await recoveryTask.value
    }

    func handleReachabilityChange(_ isReachable: Bool) {
        guard !isExplicitDisconnect else { return }
        guard isReachable else {
            isNetworkRecoveryInProgress = false
            if reconnectState.isReconnecting {
                reconnectState = .failed(reason: "Network unavailable.")
                Task { [weak self] in
                    await self?.reconnectCoordinator.cancel()
                }
            } else if activeSession?.state == .connected {
                // Reachability can briefly report an unavailable path while an
                // established transport is still usable. Do not tear down a
                // healthy session or create a second reconnect cycle here; the
                // transport event remains authoritative for an actual drop.
                reconnectState = .failed(reason: "Network unavailable.")
                return
            } else if activeSession != nil {
                // Do not erase an actionable transport failure when the path
                // update arrives after the failure event.
                if activeSession?.state != .failed,
                   !hasObservedTransportError {
                    activeSession?.state = .disconnected
                    syncLiveActivityState()
                }
                reconnectState = .failed(reason: "Network unavailable.")
            }
            return
        }

        guard let host = activeHost else { return }
        if activeSession?.state == .connected {
            if case .mosh = host.connection, !reconnectState.isReconnecting {
                Task { [weak self] in
                    await self?.performFastSessionRecovery()
                }
            } else {
                reconnectState = .idle
            }
            return
        }
        if activeSession?.state == .failed || activeSession?.state == .disconnected {
            handleConnectionDrop(host: host)
        }
    }

    // MARK: - Mosh Network Roaming & Fast Session Recovery

    private func startMoshMonitoring(for controller: any MoshSessionControlling, session: TerminalSession) {
        moshStateTask?.cancel()
        moshStateTask = Task { @MainActor [weak self] in
            let updates = await controller.moshStateUpdates()
            for await state in updates {
                guard let self, self.activeSession?.id == session.id else { break }
                self.moshState = state
                if case .roaming(let roaming) = state {
                    self.networkRoamingState = roaming
                }
            }
        }
    }

    func handleNetworkInterfaceChange(_ newInterface: NetworkInterfaceType, roamingState: NetworkRoamingState) async {
        guard !isExplicitDisconnect else { return }
        cancelSendImageForLifecycle()
        self.networkRoamingState = roamingState

        if let moshController = connection as? any MoshSessionControlling {
            do {
                try await moshController.handleNetworkRoaming(roamingState)
                self.moshState = await moshController.moshState
            } catch {
                await performFastSessionRecovery()
            }
        } else if let host = activeHost,
                  activeSession?.state == .connected,
                  let oldConnection = connection {
            // A path/interface change can leave an established TCP socket
            // half-alive without producing a channel callback. Replace it
            // through the normal reconnect path, but first detach the old
            // stream so its close event cannot start a second coordinator.
            isNetworkRecoveryInProgress = true
            transportRecoveryEpoch &+= 1
            activeSession?.state = .disconnected
            syncLiveActivityState()
            detachCallbacks()
            eventTask?.cancel()
            eventTask = nil
            connection = nil
            await oldConnection.close()
            isNetworkRecoveryInProgress = false
            handleConnectionDrop(host: host)
        }
    }

    func performFastSessionRecovery() async {
        guard let host = activeHost, !isExplicitDisconnect else { return }

        if reachabilityMonitor.isReachable, let moshController = connection as? any MoshSessionControlling {
            let roaming = networkRoamingState ?? NetworkRoamingState(currentInterface: reachabilityMonitor.currentInterfaceType)
            do {
                try await moshController.handleNetworkRoaming(roaming)
                self.moshState = await moshController.moshState
                return
            } catch {
                // In-place recovery probe failed; fall back to reconnect coordinator
            }
        }

        guard !reconnectState.isReconnecting else { return }
        isNetworkRecoveryInProgress = true
        _ = await reconnectCoordinator.start { [weak self] attempt in
            guard let self else { return }
            try await self.performReconnect(to: host, attempt: attempt)
        }
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        if phase == .background {
            Task { [weak self] in
                await self?.cancelVoiceRecording()
            }
        }
        switch phase {
        case .inactive:
            // Inactive is also used for transient interruptions such as
            // system sheets and calls. It is not a suspension boundary.
            break
        case .background:
            enterBackground()
        case .active:
            let wasInBackground = isSceneInBackground
            if wasInBackground {
                lifecycleGeneration += 1
            }
            isSceneInBackground = false
            #if canImport(UIKit)
            endCurrentBackgroundTask()
            #endif
            guard !isExplicitDisconnect else { return }

            if wasInBackground {
                let generation = lifecycleGeneration
                foregroundRecoveryTask?.cancel()
                let recoveryTask = Task { @MainActor [weak self] in
                    guard let self,
                          self.lifecycleGeneration == generation,
                          !self.isExplicitDisconnect else { return }
                    // Ensure a reconnect that was invalidated by backgrounding
                    // cannot cancel the new foreground recovery after it starts.
                    // Healthy sessions do not need a coordinator generation bump;
                    // avoiding that actor hop keeps repeated lifecycle probes
                    // ordered as connected -> connecting -> connected.
                    if self.reconnectState.isReconnecting {
                        await self.reconnectCoordinator.cancel()
                        self.reconnectState = await self.reconnectCoordinator.state
                    }
                    guard self.lifecycleGeneration == generation, !self.isExplicitDisconnect else { return }

                    if let session = self.activeSession, session.state == .connected, let conn = self.connection {
                        let probeConnectionID = ObjectIdentifier(conn as AnyObject)
                        let probeRecoveryEpoch = self.transportRecoveryEpoch
                        // A process may have been suspended after the finite
                        // background grace period. Report the session as
                        // connecting while the bounded transport probe runs so
                        // the UI never claims a dead socket is ready.
                        self.isForegroundRecoveryInProgress = true
                        self.activeSession?.state = .connecting
                        self.syncLiveActivityState()
                        let isResponsive = await conn.testResponsiveness(timeout: 2.5)
                        guard self.lifecycleGeneration == generation,
                              self.transportRecoveryEpoch == probeRecoveryEpoch,
                              !self.isExplicitDisconnect,
                              self.activeSession?.id == session.id,
                              self.activeSession?.state == .connecting,
                              self.connection.map({ ObjectIdentifier($0 as AnyObject) }) == probeConnectionID else {
                            return
                        }

                        if isResponsive {
                            self.isForegroundRecoveryInProgress = false
                            self.activeSession?.state = .connected
                            self.syncLiveActivityState()
                            // Session is instantly ready with 0 delay and NO reconnect cycle.
                            self.updateIdleTimerState()
                            return
                        } else {
                            // Connection was severed by OS during deep sleep / suspension.
                            self.detachCallbacks()
                            self.eventMonitoringGeneration &+= 1
                            self.eventTask?.cancel()
                            self.eventTask = nil
                            let deadConn = self.connection
                            self.connection = nil
                            self.forwardingStreamTask?.cancel()
                            self.forwardingStreamTask = nil
                            await self.portForwardingManager?.stopAll()
                            self.forwardingSessions = []
                            await deadConn?.close()
                            self.isForegroundRecoveryInProgress = false
                            self.activeSession?.state = .disconnected
                            self.syncLiveActivityState()
                            if let host = self.activeHost {
                                self.handleConnectionDrop(host: host)
                            }
                        }
                    } else if let host = self.activeHost, (self.activeSession?.state == .failed || self.activeSession?.state == .disconnected) {
                        self.isForegroundRecoveryInProgress = false
                        // The foreground transition already invalidated any
                        // prior coordinator generation. Preserve its backoff
                        // if a newer coordinator is still active.
                        if !self.reconnectState.isReconnecting {
                            self.handleConnectionDrop(host: host)
                        }
                    }
                }
                foregroundRecoveryTask = recoveryTask
            } else if let host = activeHost, (activeSession?.state == .failed || activeSession?.state == .disconnected) {
                // An already-running coordinator owns its backoff. Do not
                // restart it for repeated .active notifications.
                if !reconnectState.isReconnecting {
                    handleConnectionDrop(host: host)
                }
            }
        default:
            break
        }
    }

    private func enterBackground() {
        guard !isSceneInBackground else { return }
        cancelSendImageForLifecycle()
        isSceneInBackground = true
        isForegroundRecoveryInProgress = false
        isNetworkRecoveryInProgress = false
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = nil
        lifecycleGeneration += 1
        let backgroundGeneration = lifecycleGeneration

        // A reconnect started before backgrounding cannot safely finish while the
        // scene is inactive. Invalidate it now and let foreground recovery start
        // one fresh attempt from the resulting disconnected state.
        if reconnectState.isReconnecting || activeSession?.state == .connecting {
            activeSession?.state = .disconnected
            reconnectState = .cancelled
            Task { [weak self] in
                await self?.reconnectCoordinator.cancel()
            }
        }

        // Persist intent immediately so that if the app is suspended or terminated
        // by the system, the last active target and host are safely preserved.
        if let session = activeSession, let host = activeHost {
            let activeTarget: LastUsedMultiplexerTarget? =
                activeTmuxSessionID.flatMap { LastUsedMultiplexerTarget.tmuxTarget($0) }
                ?? activeHerdrWorkspaceID.flatMap { LastUsedMultiplexerTarget.herdrTarget($0) }
            Task { [weak self] in
                guard let self else { return }
                let previous = try? await self.restorationStore.load()
                let target = activeTarget ?? previous.flatMap { self.lastUsedTarget(from: $0) }
                guard self.lifecycleGeneration == backgroundGeneration,
                      !self.isExplicitDisconnect else { return }
                let metadata = self.restorationMetadata(
                    hostID: host.id,
                    sessionID: session.id,
                    target: target
                )
                try? await self.restorationStore.save(metadata)
            }
        }

        // Only acquire a finite background task if we have an active connected session.
        // During this grace period (~30s to minutes depending on OS policy), the TCP
        // socket, NIO event loop, port forwarding channels, and terminal stream
        // remain completely active.
        #if canImport(UIKit)
        if activeSession?.state == .connected {
            endCurrentBackgroundTask()
            let taskBox = BackgroundTaskBox()
            let taskID = backgroundTaskManager.beginBackgroundTask(withName: "com.ervinpopescu.shh.keepalive") { [weak self, taskBox] in
                let id = taskBox.value
                self?.backgroundTaskManager.endBackgroundTask(id)
                Task { @MainActor [weak self] in
                    self?.handleBackgroundTaskExpiration(taskID: id)
                }
            }
            taskBox.value = taskID
            currentBackgroundTaskID = taskID
        }
        #endif
    }

    #if canImport(UIKit)
    private func handleBackgroundTaskExpiration(taskID: UIBackgroundTaskIdentifier) {
        if currentBackgroundTaskID == taskID {
            currentBackgroundTaskID = .invalid
        }

        // On expiration, save restoration metadata.
        // In accordance with App Store guidelines, iOS may suspend the process
        // and indefinite background TCP execution cannot be guaranteed without
        // an entitled background mode. However, we do NOT proactively close the
        // socket or cancel the session here; if the OS suspends the app while
        // keeping the socket open in the kernel, we will probe the existing
        // connection upon returning to the foreground and avoid reconnecting
        // if it survived.
        if let session = activeSession, let host = activeHost {
            let activeTarget: LastUsedMultiplexerTarget? =
                activeTmuxSessionID.flatMap { LastUsedMultiplexerTarget.tmuxTarget($0) }
                ?? activeHerdrWorkspaceID.flatMap { LastUsedMultiplexerTarget.herdrTarget($0) }
            Task { [weak self] in
                guard let self else { return }
                let previous = try? await self.restorationStore.load()
                let target = activeTarget ?? previous.flatMap { self.lastUsedTarget(from: $0) }
                let metadata = self.restorationMetadata(
                    hostID: host.id,
                    sessionID: session.id,
                    target: target
                )
                try? await self.restorationStore.save(metadata)
            }
        }
    }

    private func endCurrentBackgroundTask() {
        let taskID = currentBackgroundTaskID
        currentBackgroundTaskID = .invalid
        if taskID != .invalid {
            backgroundTaskManager.endBackgroundTask(taskID)
        }
    }
    #endif

    func restoreLastSession() async {
        guard let metadata = try? await restorationStore.load(),
              let hosts = try? await catalog.listHosts(),
              let host = hosts.first(where: { $0.id == metadata.hostID }) else {
            return
        }
        let target: String?
        if case .tmux(let sessionID) = lastUsedTarget(from: metadata) {
            target = sessionID
        } else {
            target = nil
        }
        await connect(to: host, restoringTmuxSessionID: target, sessionID: metadata.sessionID)
    }

    /// Opens a Live Activity deep link only when its opaque session ID matches
    /// the active session or locally persisted restoration metadata.
    @discardableResult
    func openLiveActivitySession(sessionID: UUID) async -> Bool {
        if let activeSession,
           activeSession.id == sessionID,
           activeSession.state != .disconnected {
            return true
        }
        guard let metadata = try? await restorationStore.load(),
              metadata.sessionID == sessionID,
              let hosts = try? await catalog.listHosts(),
              let host = hosts.first(where: { $0.id == metadata.hostID }) else {
            return false
        }
        let target: String?
        if case .tmux(let tmuxSessionID) = lastUsedTarget(from: metadata) {
            target = tmuxSessionID
        } else {
            target = nil
        }
        await connect(to: host, restoringTmuxSessionID: target, sessionID: sessionID)
        return activeSession?.id == sessionID
    }

    func approvePendingHostKey(permanently: Bool) async {
        guard let challenge = pendingTrustChallenge, let host = pendingTrustHost else { return }
        if permanently {
            await trustStore.save(challenge)
            try? await syncSharedCatalogAndTrust()
        } else {
            await trustStore.trustOnce(challenge)
        }
        pendingTrustChallenge = nil
        pendingTrustHost = nil
        lastConnectionFailure = nil
        lastSFTPFailure = nil
        sftpErrorMessage = nil
        await connect(to: host)
    }

    func rejectPendingHostKey() {
        pendingTrustChallenge = nil
        pendingTrustHost = nil
        activeSession?.state = .disconnected
        redactor = Redactor()
    }

    @discardableResult
    func sendRawInteractive(_ data: Data) async -> Bool {
        guard activeSession?.state == .connected,
              let connection else { return false }
        do {
            try await connection.send(data)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func sendPinnedLiteral(_ literal: String, approved: Bool = false) async -> Bool {
        guard CommandDialModel.isInsertOnlyTerminalText(literal) else { return false }
        switch CommandPolicy().classify(literal) {
        case .safe: break
        case .reviewRequired: guard approved else { return false }
        case .blocked: return false
        }
        return await sendRawInteractive(Data(literal.utf8))
    }

    @discardableResult
    func sendValidatedCommand(_ command: String, approved: Bool = false) async -> Bool {
        guard CommandPolicy().canSend(command, approved: approved),
              activeSession?.state == .connected,
              let connection else { return false }
        do {
            try await connection.send(Data(command.utf8))
            return true
        } catch {
            let message = "Send failed: \(error.localizedDescription)"
            terminalText += "\n" + message
            terminalController.feed("\r\n\u{1b}[31m[" + message + "]\u{1b}[0m\r\n")
            return false
        }
    }

    @discardableResult
    func send(_ command: String, approved: Bool = false) async -> Bool {
        await sendValidatedCommand(command, approved: approved)
    }

    func disconnect() async {
        #if canImport(UIKit)
        endCurrentBackgroundTask()
        #endif
        await cancelVoiceRecording()
        cancelSendImageForLifecycle()
        resetVoiceState()
        isExplicitDisconnect = true
        isForegroundRecoveryInProgress = false
        isNetworkRecoveryInProgress = false
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = nil
        lifecycleGeneration += 1
        isSceneInBackground = false
        tmuxRefreshGeneration += 1
        if let host = activeHost,
           let session = activeSession,
           let target = activeTmuxSessionID.flatMap({ LastUsedMultiplexerTarget.tmuxTarget($0) })
                ?? activeHerdrWorkspaceID.flatMap({ LastUsedMultiplexerTarget.herdrTarget($0) }) {
            try? await restorationStore.save(restorationMetadata(
                hostID: host.id,
                sessionID: session.id,
                target: target
            ))
        }
        activeHost = nil
        liveActivityManager.end(sessionID: activeSession?.id ?? UUID())
        await reconnectCoordinator.cancel()
        reconnectState = .idle
        detachCallbacks()
        let previousEventTask = eventTask
        eventMonitoringGeneration &+= 1
        eventTask?.cancel()
        eventTask = nil
        let oldConnection = connection
        connection = nil

        // Reset port forwarding state before closing SSH connection
        forwardingStreamTask?.cancel()
        forwardingStreamTask = nil
        await portForwardingManager?.stopAll()
        if !isDemo {
            portForwardingManager = nil
        }
        forwardingSessions = []
        forwardingErrorMessage = nil

        await oldConnection?.close()
        _ = await previousEventTask?.result
        activeSession?.state = .disconnected
        redactor = Redactor()
        activeTmuxSessionID = nil
        tmuxSessions = []
        isTmuxServerRunning = false
        isProbingTmux = false
        tmuxAvailability = .unavailable(reason: "Not connected")
        tmuxError = nil

        herdrRefreshGeneration += 1
        stopHerdrPolling()
        herdrWorkspaces = []
        isProbingHerdr = false
        herdrAvailability = .unavailable(reason: "Not connected")
        herdrError = nil
        activeHerdrWorkspaceID = nil

        // Server Telemetry
        telemetryPollers.values.forEach { $0.stopPolling() }
        telemetryPollers.removeAll()

        moshStateTask?.cancel()
        moshStateTask = nil
        moshState = nil
        moshSessionInfo?.zeroize()
        moshSessionInfo = nil
        networkRoamingState = nil

        // Reset SFTP session, preview, editor, and transfer state
        closePreview()
        closeEditor()
        currentDirectoryFiles = []
        currentPath = RemotePath("/home/dev")
        directoryErrorMessage = nil
        sftpErrorMessage = nil
        lastSFTPFailure = nil
        sftpSetupGeneration += 1

        for (_, task) in activeTransferTasks {
            task.cancel()
        }
        activeTransferTasks.removeAll()

        drainPendingConflicts()

        if customSFTPRepository == nil {
            let repoToClose = sftpRepository
            if !isDemo {
                sftpRepository = nil
            }
            sftpHostID = nil
            if let closable = repoToClose as? any ClosableSFTPRepository {
                await closable.close()
            } else if let live = repoToClose as? LiveSFTPRepository {
                await live.close()
            }
        } else {
            sftpHostID = nil
        }
        directoryCache.removeAll()
        cleanTemporaryTransfersDirectory(removeAll: true)
        updateIdleTimerState()
    }

    private func detachCallbacks() {
        terminalController.onResize = nil
        terminalController.onOutput = nil
        outboundTask?.cancel()
        outboundTask = nil
    }

    private func enqueueRawInteractive(_ data: Data, sessionID: UUID) {
        let previousTask = outboundTask
        outboundTask = Task { @MainActor [weak self] in
            _ = await previousTask?.value
            guard let self,
                  self.activeSession?.id == sessionID,
                  self.activeSession?.state == .connected else { return }
            _ = await self.sendRawInteractive(data)
        }
    }

    /// Resolves the exact identity selected by a host without exposing secret
    /// material or querying credentials before host-key acceptance. The host
    /// remains unchanged when the descriptor is stale.
    private func resolveIdentity(for host: Host) async throws -> IdentityDescriptor? {
        guard let identityID = host.identityID else { return nil }
        let identities = try await catalog.identities()
        guard let identity = identities.first(where: { $0.id == identityID }) else {
            throw TransportError.missingIdentity(id: identityID)
        }
        let reconciliation = IdentityCatalogReconciliation(hosts: [host], identities: identities)
        guard !reconciliation.duplicateIdentityIDs.contains(identityID) else {
            throw TransportError.identityCollision(id: identityID)
        }
        return identity
    }

    /// Registers sensitive private key secrets for the host and any intermediate
    /// ProxyJump bastions with the terminal redactor. All readable credentials are
    /// protected unconditionally regardless of catalog collision status.
    func loadRedactionSecret(for host: Host) async {
        redactor = Redactor()
        var secrets: [String] = []
        let identities = (try? await catalog.identities()) ?? []
        if let identityID = host.identityID,
           let identity = identities.first(where: { $0.id == identityID }),
           let secret = try? await credentialStore.load(reference: identity.keychainReference),
           let value = String(data: secret, encoding: .utf8), !value.isEmpty {
            secrets.append(value)
        }
        if case .proxyJump(let jumpOpts) = host.connection {
            let hosts = (try? await catalog.listHosts()) ?? []
            for hop in jumpOpts.config.hops {
                let idID: UUID?
                switch hop {
                case .hostID(let hid):
                    idID = hosts.first(where: { $0.id == hid })?.identityID
                case .endpoint(let ep):
                    idID = ep.identityID
                }
                if let idID,
                   let ident = identities.first(where: { $0.id == idID }),
                   let secret = try? await credentialStore.load(reference: ident.keychainReference),
                   let value = String(data: secret, encoding: .utf8), !value.isEmpty {
                    secrets.append(value)
                }
            }
        }
        if let moshController = connection as? any MoshSessionControlling {
            let key = await moshController.sessionInfo.sessionKey.base64String
            if !key.isEmpty {
                secrets.append(key)
            }
        } else if let sessionInfo = self.moshSessionInfo {
            let key = sessionInfo.sessionKey.base64String
            if !key.isEmpty {
                secrets.append(key)
            }
        }
        if !secrets.isEmpty {
            redactor = Redactor(secrets: secrets)
        }
    }

    internal func redacted(_ data: Data) -> Data {
        guard !redactor.secrets.isEmpty else { return data }
        return Data(redactor.redact(String(decoding: data, as: UTF8.self)).utf8)
    }

    // MARK: - Live Tmux Management

    func isTmuxSessionActive(_ session: TmuxSessionInfo) -> Bool {
        guard let activeID = activeTmuxSessionID else { return false }
        return activeID == session.sessionID || activeID == session.name
    }

    func updateActiveHostPreferences(autoAttachTmux: Bool, defaultTmuxSession: String? = nil) async throws {
        guard let host = activeHost else { return }

        // The legacy default target is intentionally ignored. Automatic attachment
        // is resolved only from the last successfully used restoration target.
        let updatedHost = try Host(
            id: host.id,
            name: host.name,
            hostname: host.hostname,
            port: host.port,
            username: host.username,
            groupID: host.groupID,
            tagIDs: host.tagIDs,
            identityID: host.identityID,
            connection: host.connection,
            health: host.health,
            lastUsedAt: host.lastUsedAt,
            tmuxPreferences: HostTmuxPreferences(
                defaultSession: nil,
                autoAttach: autoAttachTmux,
                executablePath: host.tmuxPreferences.executablePath
            )
        )

        activeHost = updatedHost
        try await catalog.save(updatedHost)
    }

    private func automaticTmuxTarget(
        for host: Host,
        explicitTarget: String?,
        allowStoredTarget: Bool
    ) async -> String? {
        if let explicitTarget {
            let trimmed = explicitTarget.trimmingCharacters(in: .whitespacesAndNewlines)
            return LastUsedMultiplexerTarget.tmuxTarget(trimmed) == nil ? nil : trimmed
        }
        guard allowStoredTarget || host.autoAttachTmux,
              let metadata = try? await restorationStore.load(),
              metadata.hostID == host.id,
              let target = lastUsedTarget(from: metadata),
              case .tmux(let sessionID) = target else {
            return nil
        }
        return sessionID
    }

    private func lastUsedTarget(from metadata: SessionRestorationMetadata) -> LastUsedMultiplexerTarget? {
        if let target = metadata.lastUsedMultiplexerTarget {
            return target
        }
        // Decode old records for compatibility. Host defaults are never read
        // here, so this cannot revive a default configured on a Host.
        if let legacy = metadata.tmuxSessionID {
            return LastUsedMultiplexerTarget.tmuxTarget(legacy)
        }
        return nil
    }

    private func restorationMetadata(
        hostID: UUID,
        sessionID: UUID,
        target: LastUsedMultiplexerTarget?,
        timestamp: Date = Date()
    ) -> SessionRestorationMetadata {
        let tmuxID: String?
        if case .tmux(let id) = target {
            tmuxID = id
        } else {
            tmuxID = nil
        }
        return SessionRestorationMetadata(
            hostID: hostID,
            sessionID: sessionID,
            tmuxSessionID: tmuxID,
            lastUsedMultiplexerTarget: target,
            timestamp: timestamp
        )
    }

    private func restoreHerdrTargetIfNeeded(for host: Host, session: TerminalSession) async {
        guard let metadata = try? await restorationStore.load(),
              metadata.hostID == host.id,
              let target = lastUsedTarget(from: metadata),
              case .herdr(let workspaceID) = target else { return }
        guard activeSession?.id == session.id,
              activeSession?.state == .connected,
              !isExplicitDisconnect else { return }
        guard let workspace = herdrWorkspaces.first(where: { $0.id == workspaceID }) else {
            activeHerdrWorkspaceID = nil
            herdrError = "Remembered Herdr workspace is no longer available. Select a workspace to recover it."
            return
        }
        activeHerdrWorkspaceID = workspace.id
    }

    private struct TmuxResolution {
        let availability: TmuxAvailability
        let executable: String?

        var isAvailable: Bool { availability.isAvailable }
    }

    private func tmuxProbeFailure(_ error: Error) -> String {
        if let transportError = error as? TransportError, transportError == .timeout {
            return "Tmux probe timed out after 5 seconds. Check the remote shell startup and try again."
        }
        return "Could not execute the tmux probe over SSH: \(error.localizedDescription)"
    }

    private func resolveTmuxExecutable(
        using executor: any SSHCommandExecuting,
        host: Host,
        connection: AnyObject
    ) async -> TmuxResolution {
        func isCurrentConnection() -> Bool {
            guard let currentConnection = self.connection else { return false }
            return (currentConnection as AnyObject) === connection && activeHost?.id == host.id
        }
        guard isCurrentConnection() else {
            return TmuxResolution(availability: .unavailable(reason: "Session disconnected"), executable: nil)
        }

        // Mosh already has a live command-capable session and historically
        // attached tmux directly without a separate SSH PATH probe. Preserve
        // that path while still validating an explicitly configured binary.
        if connection is any MoshSessionControlling {
            let configured = host.tmuxPreferences.executablePath?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let configured, !configured.isEmpty {
                guard (try? TmuxControl(executable: configured)) != nil else {
                    return TmuxResolution(
                        availability: .unavailable(reason: "Configured tmux executable path is invalid. Use an absolute path without whitespace or shell characters."),
                        executable: nil
                    )
                }
                return TmuxResolution(
                    availability: .available(version: "tmux"),
                    executable: configured
                )
            }
            return TmuxResolution(
                availability: .available(version: "tmux"),
                executable: "tmux"
            )
        }

        if let configured = host.tmuxPreferences.executablePath,
           !configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard (try? TmuxControl(executable: configured)) != nil else {
                return TmuxResolution(
                    availability: .unavailable(reason: "Configured tmux executable path is invalid. Use an absolute path without whitespace or shell characters."),
                    executable: nil
                )
            }
            do {
                let result = try await executor.executeCommand(
                    TmuxCommand.probe(executable: configured), timeout: 5.0
                )
                guard isCurrentConnection() else {
                    return TmuxResolution(availability: .unavailable(reason: "Session disconnected"), executable: nil)
                }
                guard result.isSuccess else {
                    let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let suffix = detail.isEmpty ? "exit code \(result.exitCode)" : detail
                    return TmuxResolution(
                        availability: .unavailable(reason: "Configured tmux executable \(configured) could not be run (\(suffix)). Verify the path and permissions."),
                        executable: nil
                    )
                }
                let availability = TmuxAvailability.parse(result: result)
                guard availability.isAvailable else {
                    return TmuxResolution(availability: availability, executable: nil)
                }
                return TmuxResolution(availability: availability, executable: configured)
            } catch {
                return TmuxResolution(
                    availability: .unavailable(reason: tmuxProbeFailure(error)), executable: nil
                )
            }
        }

        do {
            let direct = try await executor.executeCommand(
                TmuxCommand.probe(), timeout: 5.0
            )
            guard isCurrentConnection() else {
                return TmuxResolution(availability: .unavailable(reason: "Session disconnected"), executable: nil)
            }
            if direct.isSuccess {
                let availability = TmuxAvailability.parse(result: direct)
                if availability.isAvailable {
                    return TmuxResolution(availability: availability, executable: "tmux")
                }
                // A successful but unusable default probe must still try the
                // login-PATH discovery fallback below.
            } else if direct.exitCode != 127 {
                let availability = TmuxAvailability.parse(result: direct)
                if case .unavailable(let reason) = availability {
                    return TmuxResolution(
                        availability: .unavailable(reason: "Tmux probe failed (exit code \(direct.exitCode)): \(reason)"),
                        executable: nil
                    )
                }
                return TmuxResolution(
                    availability: .unavailable(reason: "Tmux probe failed with exit code \(direct.exitCode)."),
                    executable: nil
                )
            }
        } catch {
            return TmuxResolution(
                availability: .unavailable(reason: tmuxProbeFailure(error)), executable: nil
            )
        }

        do {
            let discovery = try await executor.executeCommand(
                TmuxExecutableDiscovery.loginPathCommand, timeout: 5.0
            )
            guard isCurrentConnection() else {
                return TmuxResolution(availability: .unavailable(reason: "Session disconnected"), executable: nil)
            }
            guard let discoveredPath = TmuxExecutableDiscovery.parseExecutablePath(
                result: discovery
            ) else {
                return TmuxResolution(
                    availability: .unavailable(
                        reason: "Tmux was not found in the SSH command PATH or the remote login PATH. Install tmux or configure its absolute executable path in host settings."
                    ),
                    executable: nil
                )
            }
            guard (try? TmuxControl(executable: discoveredPath)) != nil else {
                return TmuxResolution(
                    availability: .unavailable(reason: "The remote login shell reported an unsafe tmux path. Configure a trusted absolute executable path in host settings."),
                    executable: nil
                )
            }
            let result = try await executor.executeCommand(
                TmuxCommand.probe(executable: discoveredPath), timeout: 5.0
            )
            guard isCurrentConnection() else {
                return TmuxResolution(availability: .unavailable(reason: "Session disconnected"), executable: nil)
            }
            guard result.isSuccess else {
                let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let suffix = detail.isEmpty ? "exit code \(result.exitCode)" : detail
                return TmuxResolution(
                    availability: .unavailable(reason: "Tmux was found at \(discoveredPath), but its version probe failed (\(suffix)). Check executable permissions."),
                    executable: nil
                )
            }
            let availability = TmuxAvailability.parse(result: result)
            guard availability.isAvailable else {
                return TmuxResolution(availability: availability, executable: nil)
            }
            return TmuxResolution(availability: availability, executable: discoveredPath)
        } catch {
            return TmuxResolution(
                availability: .unavailable(reason: tmuxProbeFailure(error)), executable: nil
            )
        }
    }

    @discardableResult
    private func handleTmuxTarget(
        _ target: String,
        on connection: any SSHConnection,
        host: Host,
        session: TerminalSession
    ) async -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let executor = connection as? SSHCommandExecuting else { return false }
        let connectionObject = connection as AnyObject
        let resolution = await resolveTmuxExecutable(
            using: executor, host: host, connection: connectionObject
        )
        guard activeSession?.id == session.id,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (self.connection as AnyObject) === connectionObject else {
            return false
        }
        guard resolution.isAvailable else {
            tmuxAvailability = resolution.availability
            if case .unavailable(let reason) = resolution.availability {
                tmuxError = reason
            }
            return false
        }
        guard let executable = resolution.executable else { return false }
        if trimmed.hasPrefix("$") {
            do {
                let check = try await executor.executeCommand(
                    TmuxCommand.hasSession(id: trimmed, executable: executable), timeout: 5.0
                )
                guard activeSession?.id == session.id,
                      activeSession?.state == .connected,
                      !isExplicitDisconnect,
                      (self.connection as AnyObject) === (connection as AnyObject) else {
                    return false
                }
                if !check.isSuccess {
                    self.activeTmuxSessionID = nil
                    self.tmuxError = "Remembered tmux session \(trimmed) no longer exists on remote host. Select a session to recover it."
                    return false
                }
            } catch {
                guard activeSession?.id == session.id,
                      activeSession?.state == .connected,
                      !isExplicitDisconnect,
                      (self.connection as AnyObject) === (connection as AnyObject) else {
                    return false
                }
                self.activeTmuxSessionID = nil
                self.tmuxError = "Failed to verify tmux session \(trimmed): \(error.localizedDescription) Select a session to recover it."
                return false
            }
            guard activeSession?.id == session.id,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (self.connection as AnyObject) === (connection as AnyObject) else {
                return false
            }
            return await attachTmuxSession(id: trimmed, resolvedExecutable: executable)
        } else if !trimmed.isEmpty {
            // A remembered name may be attached only if it already exists. Never
            // create a session during restoration.
            let result = try? await executor.executeCommand(
                TmuxCommand.listSessions(executable: executable), timeout: 5.0
            )
            guard activeSession?.id == session.id,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (self.connection as AnyObject) === (connection as AnyObject),
                  let result,
                  result.isSuccess else {
                return false
            }
            guard let match = try? TmuxListSessionsParser.parse(result.stdout).first(where: { $0.name == trimmed }) else {
                activeTmuxSessionID = nil
                tmuxError = "Remembered tmux session \(trimmed) no longer exists on remote host. Select a session to recover it."
                return false
            }
            return await attachTmuxSession(id: match.sessionID, resolvedExecutable: executable)
        }
        return false
    }

    @discardableResult
    func probeTmux() async -> TmuxAvailability {
        if connection is any MoshSessionControlling {
            return tmuxAvailability
        }
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            let avail = TmuxAvailability.unavailable(reason: "Not connected")
            if activeSession == nil || activeSession?.state != .connected {
                tmuxAvailability = avail
            }
            return avail
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject
        guard let host = activeHost else {
            let avail = TmuxAvailability.unavailable(reason: "No active host")
            tmuxAvailability = avail
            return avail
        }
        let resolution = await resolveTmuxExecutable(
            using: executor, host: host, connection: connObj
        )
        guard activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (connection as AnyObject) === connObj else {
            return .unavailable(reason: "Session disconnected")
        }
        tmuxAvailability = resolution.availability
        return resolution.availability
    }

    @discardableResult
    func listTmuxSessions(
        expectedGeneration: Int? = nil,
        resolvedExecutable: String? = nil
    ) async -> [TmuxSessionInfo] {
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            tmuxSessions = []
            isTmuxServerRunning = false
            return []
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject
        guard let host = activeHost else {
            tmuxSessions = []
            isTmuxServerRunning = false
            tmuxError = "No active host"
            return []
        }
        let executable: String
        if let resolvedExecutable {
            executable = resolvedExecutable
        } else {
            let resolution = await resolveTmuxExecutable(
                using: executor, host: host, connection: connObj
            )
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj,
                  expectedGeneration == nil || expectedGeneration == tmuxRefreshGeneration else {
                return []
            }
            guard resolution.isAvailable else {
                tmuxSessions = []
                isTmuxServerRunning = false
                if case .unavailable(let reason) = resolution.availability {
                    tmuxError = reason
                }
                return []
            }
            guard let resolvedExecutable = resolution.executable else { return [] }
            executable = resolvedExecutable
        }
        do {
            let result = try await executor.executeCommand(
                TmuxCommand.listSessions(executable: executable), timeout: 5.0
            )
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj,
                  expectedGeneration == nil || expectedGeneration == tmuxRefreshGeneration else {
                return []
            }
            if result.isSuccess {
                guard expectedGeneration == nil || expectedGeneration == tmuxRefreshGeneration else {
                    return []
                }
                do {
                    let parsed = try TmuxListSessionsParser.parse(result.stdout)
                    guard expectedGeneration == nil || expectedGeneration == tmuxRefreshGeneration else {
                        return []
                    }
                    tmuxSessions = parsed
                    isTmuxServerRunning = true
                    tmuxError = nil

                    if let active = activeTmuxSessionID {
                        if let matched = parsed.first(where: { $0.sessionID == active || $0.name == active }) {
                            if active != matched.sessionID {
                                activeTmuxSessionID = matched.sessionID
                                if let host = activeHost,
                                   let target = LastUsedMultiplexerTarget.tmuxTarget(matched.sessionID) {
                                    try? await restorationStore.save(restorationMetadata(
                                        hostID: host.id,
                                        sessionID: sessionID,
                                        target: target
                                    ))
                                }
                            }
                        } else {
                            // A remote disappearance is recovery state, not a
                            // failed selection. Keep the last target for an
                            // explicit recovery attempt.
                            activeTmuxSessionID = nil
                            tmuxError = "Remembered tmux session is no longer available. Select a session to recover it."
                        }
                    }

                    return parsed
                } catch {
                    tmuxSessions = []
                    isTmuxServerRunning = true
                    let parseMessage: String
                    if let parseError = error as? TmuxParseError {
                        parseMessage = "Failed to parse tmux sessions due to format incompatibility. Refresh sessions or check remote tmux version. (\(parseError.localizedDescription))"
                    } else {
                        parseMessage = "Failed to parse tmux sessions due to format incompatibility. Refresh sessions or check remote tmux version."
                    }
                    tmuxError = parseMessage
                    return []
                }
            } else {
                let combinedErr = (result.stderr + " " + result.stdout).lowercased()
                if combinedErr.contains("no server running") {
                    tmuxSessions = []
                    isTmuxServerRunning = false
                    tmuxError = nil
                    if activeTmuxSessionID != nil {
                        activeTmuxSessionID = nil
                        tmuxError = "Remembered tmux session is no longer available. Select a session to recover it."
                    }
                } else if combinedErr.contains("no sessions") {
                    tmuxSessions = []
                    isTmuxServerRunning = true
                    tmuxError = nil
                    if activeTmuxSessionID != nil {
                        activeTmuxSessionID = nil
                        tmuxError = "Remembered tmux session is no longer available. Select a session to recover it."
                    }
                } else {
                    tmuxSessions = []
                    isTmuxServerRunning = false
                    let msg = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    tmuxError = msg.isEmpty ? "Failed to list tmux sessions (exit code \(result.exitCode))" : msg
                }
                return []
            }
        } catch {
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return []
            }
            tmuxSessions = []
            isTmuxServerRunning = false
            tmuxError = error.localizedDescription
            return []
        }
    }

    func refreshTmuxState() async {
        if connection is any MoshSessionControlling {
            return
        }
        guard let currentSession = activeSession, currentSession.state == .connected,
              let currentConnection = connection, currentConnection is SSHCommandExecuting else {
            tmuxAvailability = .unavailable(reason: "Not connected")
            tmuxSessions = []
            isTmuxServerRunning = false
            return
        }
        let sessionID = currentSession.id
        let connObj = currentConnection as AnyObject
        tmuxRefreshGeneration += 1
        let generation = tmuxRefreshGeneration
        isProbingTmux = true
        defer {
            if tmuxRefreshGeneration == generation {
                isProbingTmux = false
            }
        }

        let availability = await probeTmux()
        guard tmuxRefreshGeneration == generation,
              activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (connection as AnyObject) === connObj else {
            return
        }

        if availability.isAvailable {
            _ = await listTmuxSessions(expectedGeneration: generation)
            guard tmuxRefreshGeneration == generation,
                  activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return
            }
        } else {
            tmuxSessions = []
            isTmuxServerRunning = false
            if activeTmuxSessionID != nil {
                activeTmuxSessionID = nil
                tmuxError = "Tmux is unavailable. Select a session to recover it."
            }
        }
    }

    private func resizePTY(
        _ size: TerminalSize,
        on conn: any SSHConnection,
        sessionID: UUID
    ) async -> Bool {
        let previousResize = terminalResizeTask
        let resizeTask = Task { @MainActor [weak self] in
            _ = await previousResize?.value
            guard let self,
                  self.activeSession?.id == sessionID,
                  self.activeSession?.state == .connected,
                  !self.isExplicitDisconnect,
                  let currentConnection = self.connection,
                  (currentConnection as AnyObject) === (conn as AnyObject) else {
                return false
            }
            do {
                try await conn.resize(size)
            } catch {
                guard self.activeSession?.id == sessionID,
                      self.activeSession?.state == .connected,
                      !self.isExplicitDisconnect,
                      (self.connection as AnyObject) === (conn as AnyObject) else {
                    return false
                }
                self.tmuxError = "Failed to resize terminal: \(error.localizedDescription)"
                return false
            }
            guard self.activeSession?.id == sessionID,
                  self.activeSession?.state == .connected,
                  !self.isExplicitDisconnect,
                  (self.connection as AnyObject) === (conn as AnyObject) else {
                return false
            }
            self.activeSession?.terminalSize = size
            return true
        }
        terminalResizeTask = resizeTask
        return await resizeTask.value
    }

    private func synchronizeViewportAndResize(
        _ conn: any SSHConnection,
        sessionID: UUID
    ) async -> Bool {
        guard activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              let currentConnection = connection,
              (currentConnection as AnyObject) === (conn as AnyObject) else {
            return false
        }

        // A viewport can change while resize() is suspended, including while a
        // debounced callback is queued. Reconcile until the measured viewport
        // equals the size the remote PTY most recently accepted.
        for _ in 0..<8 {
            terminalController.synchronizeViewportMeasurement()
            guard terminalController.hasMeasuredViewport else {
                return true
            }
            let requestedSize = terminalController.size
            guard await resizePTY(requestedSize, on: conn, sessionID: sessionID) else {
                if tmuxError == nil,
                   activeSession?.id == sessionID,
                   activeSession?.state == .connected,
                   !isExplicitDisconnect,
                   let currentConnection = connection,
                   (currentConnection as AnyObject) === (conn as AnyObject) {
                    tmuxError = "Failed to resize terminal."
                }
                return false
            }
            terminalController.synchronizeViewportMeasurement()
            guard terminalController.hasMeasuredViewport else { return true }
            if terminalController.size == requestedSize {
                return true
            }
        }

        tmuxError = "Terminal viewport changed repeatedly while resizing; tmux attachment cancelled."
        return false
    }

    private func sendTmuxCommandAfterViewportReconciliation(
        _ command: String,
        on conn: any SSHConnection,
        sessionID: UUID
    ) async -> Bool {
        tmuxError = nil
        guard await synchronizeViewportAndResize(conn, sessionID: sessionID) else {
            return false
        }
        return await sendValidatedCommand(command + "\n", approved: true)
    }

    @discardableResult
    func executeMultiplexerControl(_ action: MultiplexerControlAction, approved: Bool = false) async
        -> Bool
    {
        guard activeSession?.state == .connected, let conn = connection,
            let executor = conn as? SSHCommandExecuting
        else { return false }
        guard let sessionID = activeSession?.id else { return false }
        let connObj = conn as AnyObject
        let tmuxExecutable: String?
        if case .tmux = action {
            guard let host = activeHost else { return false }
            let resolution = await resolveTmuxExecutable(
                using: executor, host: host, connection: connObj
            )
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return false
            }
            guard resolution.isAvailable else {
                if case .unavailable(let reason) = resolution.availability { tmuxError = reason }
                return false
            }
            tmuxExecutable = resolution.executable
        } else {
            tmuxExecutable = nil
        }
        let command: String
        do {
            switch action {
            case .tmux:
                guard let tmuxExecutable else { return false }
                command = try TmuxControl(executable: tmuxExecutable).command(for: action)
            case .herdr: command = try HerdrControl().command(for: action)
            }
        } catch { return false }
        switch CommandPolicy().classify(command) {
        case .safe: break
        case .reviewRequired: guard approved else { return false }
        case .blocked: return false
        }
        do {
            let result = try await executor.executeCommand(command, timeout: 10.0)
            guard activeSession?.id == sessionID,
                activeSession?.state == .connected,
                !isExplicitDisconnect,
                (connection as AnyObject) === connObj
            else { return false }
            guard result.isSuccess else { return false }
            if case .herdr = action { await refreshHerdrState() }
            if case .tmux = action { tmuxRefreshGeneration += 1 }
            return true
        } catch { return false }
    }

    @discardableResult
    func attachTmuxSession(id: String, resolvedExecutable: String? = nil) async -> Bool {
        guard activeSession?.state == .connected, let conn = connection else {
            tmuxError = "Not connected."
            return false
        }
        guard let sessionID = activeSession?.id else { return false }
        let connObj = conn as AnyObject
        guard let executor = conn as? SSHCommandExecuting,
              let host = activeHost else {
            tmuxError = "Tmux requires an SSH command-capable connection."
            return false
        }
        let executable: String
        if let resolvedExecutable {
            executable = resolvedExecutable
        } else {
            let resolution = await resolveTmuxExecutable(
                using: executor, host: host, connection: connObj
            )
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return false
            }
            guard resolution.isAvailable else {
                if case .unavailable(let reason) = resolution.availability { tmuxError = reason }
                return false
            }
            guard let resolvedExecutable = resolution.executable else { return false }
            executable = resolvedExecutable
        }
        let validatedID: TmuxSessionID
        do {
            validatedID = try TmuxSessionID(id)
        } catch {
            tmuxError = error.localizedDescription
            return false
        }

        let cmd: String
        do {
            cmd = try TmuxControl(executable: executable).command(for: .tmux(.attachSession(validatedID)))
        } catch {
            tmuxError = error.localizedDescription
            return false
        }
        guard CommandPolicy().canSend(cmd, approved: true) else {
            tmuxError = "Safety policy rejected command."
            return false
        }

        let sent = await sendTmuxCommandAfterViewportReconciliation(
            cmd,
            on: conn,
            sessionID: sessionID
        )
        guard activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (connection as AnyObject) === connObj else {
            return false
        }
        if sent {
            tmuxRefreshGeneration += 1
            activeTmuxSessionID = validatedID.value
            tmuxError = nil
            if let host = activeHost, let session = activeSession {
                guard let target = LastUsedMultiplexerTarget.tmuxTarget(validatedID.value) else {
                    return false
                }
                try? await restorationStore.save(restorationMetadata(
                    hostID: host.id,
                    sessionID: session.id,
                    target: target
                ))
            }
            return true
        } else {
            if tmuxError == nil {
                tmuxError = "Failed to attach to tmux session \(validatedID.value)."
            }
            return false
        }
    }

    @discardableResult
    func createTmuxSession(name: String) async -> Bool {
        guard activeSession?.state == .connected, let conn = connection else {
            tmuxError = "Not connected."
            return false
        }
        guard let sessionID = activeSession?.id else { return false }
        let connObj = conn as AnyObject
        guard let executor = conn as? SSHCommandExecuting,
              let host = activeHost else {
            tmuxError = "Tmux requires an SSH command-capable connection."
            return false
        }
        let resolution = await resolveTmuxExecutable(
            using: executor, host: host, connection: connObj
        )
        guard activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (connection as AnyObject) === connObj else {
            return false
        }
        guard resolution.isAvailable else {
            if case .unavailable(let reason) = resolution.availability { tmuxError = reason }
            return false
        }
        guard let executable = resolution.executable else { return false }
        let validatedName: TmuxSessionName
        do {
            validatedName = try TmuxSessionName(name)
        } catch {
            tmuxError = error.localizedDescription
            return false
        }

        let cmd: String
        do {
            cmd = try TmuxControl(executable: executable).command(for: .tmux(.createSession(validatedName)))
        } catch {
            tmuxError = error.localizedDescription
            return false
        }
        guard CommandPolicy().canSend(cmd, approved: true) else {
            tmuxError = "Safety policy rejected command."
            return false
        }

        let sent = await sendTmuxCommandAfterViewportReconciliation(
            cmd,
            on: conn,
            sessionID: sessionID
        )
        guard activeSession?.id == sessionID,
            activeSession?.state == .connected,
            !isExplicitDisconnect,
            (connection as AnyObject) === connObj
        else {
            return false
        }
        if sent {
            tmuxRefreshGeneration += 1
            _ = await listTmuxSessions(resolvedExecutable: executable)
            activeTmuxSessionID =
                tmuxSessions.first(where: { $0.name == validatedName.value })?.sessionID
                ?? validatedName.value
            tmuxError = nil
            if let host = activeHost, let session = activeSession,
                let targetID = activeTmuxSessionID,
                let target = LastUsedMultiplexerTarget.tmuxTarget(targetID)
            {
                try? await restorationStore.save(
                    restorationMetadata(
                        hostID: host.id,
                        sessionID: session.id,
                        target: target
                    ))
            }
            return true
        } else {
            if tmuxError == nil {
                tmuxError = "Failed to create tmux session \(validatedName.value)."
            }
            return false
        }
    }

    // MARK: - Live Herdr Workspace & Agent Management

    @discardableResult
    func probeHerdr() async -> HerdrAvailability {
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            let avail = HerdrAvailability.unavailable(reason: "Not connected")
            if activeSession == nil || activeSession?.state != .connected {
                herdrAvailability = avail
            }
            return avail
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject
        do {
            let result = try await executor.executeCommand(HerdrCommand.probe, timeout: 5.0)
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return .unavailable(reason: "Session disconnected")
            }
            let avail = HerdrAvailability.parse(result: result)
            herdrAvailability = avail
            return avail
        } catch {
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return .unavailable(reason: "Session disconnected")
            }
            let avail = HerdrAvailability.unavailable(reason: error.localizedDescription)
            herdrAvailability = avail
            return avail
        }
    }

    @discardableResult
    func listHerdrWorkspaces() async -> [HerdrWorkspace] {
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            herdrWorkspaces = []
            return []
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject
        do {
            let cmd = HerdrCommand.workspaceList().renderedCommand
            let result = try await executor.executeCommand(cmd, timeout: 5.0)
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return []
            }
            if result.isSuccess {
                do {
                    let parsed = try HerdrOutputParser.parseWorkspaces(from: result.stdout)
                    herdrWorkspaces = parsed
                    herdrError = nil
                    return parsed
                } catch {
                    herdrWorkspaces = []
                    herdrError = "Failed to parse Herdr workspaces: \(error.localizedDescription)"
                    return []
                }
            } else {
                herdrWorkspaces = []
                let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                herdrError = !err.isEmpty ? err : (!out.isEmpty ? out : "Failed to list Herdr workspaces (exit code \(result.exitCode))")
                return []
            }
        } catch {
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return []
            }
            herdrWorkspaces = []
            herdrError = error.localizedDescription
            return []
        }
    }

    @discardableResult
    func selectHerdrWorkspace(id: String) async -> Bool {
        guard let target = LastUsedMultiplexerTarget.herdrTarget(id),
              activeSession?.state == .connected else {
            herdrError = "Not connected."
            return false
        }
        guard let workspace = herdrWorkspaces.first(where: { $0.id == id }) else {
            herdrError = "Herdr workspace is not available. Refresh and select an existing workspace."
            return false
        }
        guard let host = activeHost, let session = activeSession else { return false }
        activeHerdrWorkspaceID = workspace.id
        herdrError = nil
        try? await restorationStore.save(restorationMetadata(
            hostID: host.id,
            sessionID: session.id,
            target: target
        ))
        return true
    }

    func refreshHerdrState() async {
        if connection is any MoshSessionControlling {
            return
        }
        guard let currentSession = activeSession, currentSession.state == .connected,
              let currentConnection = connection, currentConnection is SSHCommandExecuting else {
            herdrAvailability = .unavailable(reason: "Not connected")
            herdrWorkspaces = []
            return
        }
        let sessionID = currentSession.id
        let connObj = currentConnection as AnyObject
        herdrRefreshGeneration += 1
        let generation = herdrRefreshGeneration
        isProbingHerdr = true
        defer {
            if herdrRefreshGeneration == generation {
                isProbingHerdr = false
            }
        }

        let availability = await probeHerdr()
        guard herdrRefreshGeneration == generation,
              activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (connection as AnyObject) === connObj else {
            return
        }

        if availability.isAvailable {
            _ = await listHerdrWorkspaces()
        } else {
            herdrWorkspaces = []
        }
    }

    func startHerdrPolling(interval: TimeInterval = 3.0) {
        stopHerdrPolling()
        isPollingHerdr = true
        herdrPollingGeneration += 1
        let generation = herdrPollingGeneration
        herdrPollingTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.herdrPollingGeneration == generation {
                    self.isPollingHerdr = false
                }
            }
            while !Task.isCancelled {
                guard let self,
                      self.herdrPollingGeneration == generation,
                      self.activeSession?.state == .connected,
                      !self.isExplicitDisconnect else {
                    break
                }
                await self.refreshHerdrState()
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    break
                }
            }
        }
    }

    func stopHerdrPolling() {
        herdrPollingGeneration += 1
        herdrPollingTask?.cancel()
        herdrPollingTask = nil
        isPollingHerdr = false
    }

    @discardableResult
    func runHerdrPaneCommand(paneID: String, command: String, approved: Bool = false) async -> (success: Bool, error: String?) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let msg = "Command cannot be empty."
            herdrError = msg
            return (false, msg)
        }
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            let msg = "Not connected."
            herdrError = msg
            return (false, msg)
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject

        let rendered = HerdrCommand.paneRun(pane: paneID, command: trimmed).renderedCommand
        let policy = CommandPolicy()
        let risk = policy.classify(rendered)

        guard risk != .blocked else {
            let msg = "Safety policy blocked destructive command: '\(command)'."
            herdrError = msg
            return (false, msg)
        }

        if risk == .reviewRequired && !approved {
            let msg = "Command requires explicit approval: '\(command)'."
            herdrError = msg
            return (false, msg)
        }

        do {
            let result = try await executor.executeCommand(rendered, timeout: 10.0)
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return (false, "Session disconnected")
            }
            if result.isSuccess {
                herdrError = nil
                await refreshHerdrState()
                return (true, nil)
            } else {
                let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = !err.isEmpty ? err : (!out.isEmpty ? out : "Command failed with code \(result.exitCode)")
                herdrError = msg
                return (false, msg)
            }
        } catch {
            herdrError = error.localizedDescription
            return (false, error.localizedDescription)
        }
    }

    @discardableResult
    func splitHerdrPane(paneID: String, direction: String = "right") async -> (success: Bool, error: String?) {
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            let msg = "Not connected."
            herdrError = msg
            return (false, msg)
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject

        let cmd = HerdrCommand.paneSplit(pane: paneID, direction: direction).renderedCommand
        let policy = CommandPolicy()
        let risk = policy.classify(cmd)
        guard risk != .blocked else {
            let msg = "Safety policy blocked pane split."
            herdrError = msg
            return (false, msg)
        }

        do {
            let result = try await executor.executeCommand(cmd, timeout: 5.0)
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return (false, "Session disconnected")
            }
            if result.isSuccess {
                herdrError = nil
                await refreshHerdrState()
                return (true, nil)
            } else {
                let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = !err.isEmpty ? err : "Failed to split pane (exit code \(result.exitCode))"
                herdrError = msg
                return (false, msg)
            }
        } catch {
            herdrError = error.localizedDescription
            return (false, error.localizedDescription)
        }
    }

    func readHerdrPaneOutput(paneID: String, source: String = "recent-unwrapped") async throws -> String {
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            throw HerdrParseError.emptyOutput
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject

        let cmd = HerdrCommand.paneRead(pane: paneID, source: source).renderedCommand
        let result = try await executor.executeCommand(cmd, timeout: 5.0)
        guard activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (connection as AnyObject) === connObj else {
            throw HerdrParseError.emptyOutput
        }
        guard result.isSuccess else {
            let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HerdrParseError.executionFailed(!err.isEmpty ? err : "Read failed with code \(result.exitCode)")
        }
        let unwrapped = HerdrOutputParser.parseRecentUnwrapped(from: result.stdout)
        return redactor.redact(unwrapped)
    }

    func waitHerdrAgentStatus(paneID: String? = nil, status: String? = nil, timeout: TimeInterval = 10.0) async throws -> HerdrAgentState {
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            throw HerdrParseError.emptyOutput
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject

        let cmd = HerdrCommand.waitAgentStatus(pane: paneID, status: status).renderedCommand
        let result = try await executor.executeCommand(cmd, timeout: timeout)
        guard activeSession?.id == sessionID,
              activeSession?.state == .connected,
              !isExplicitDisconnect,
              (connection as AnyObject) === connObj else {
                throw HerdrParseError.emptyOutput
        }
        guard result.isSuccess else {
            let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HerdrParseError.executionFailed(!err.isEmpty ? err : "Wait failed with code \(result.exitCode)")
        }
        let state = try HerdrOutputParser.parseAgentState(from: result.stdout)
        await refreshHerdrState()
        return state
    }

    @discardableResult
    func createHerdrWorkspace(label: String, cwd: String = ".") async -> (success: Bool, error: String?) {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty else {
            let msg = "Workspace label cannot be empty."
            herdrError = msg
            return (false, msg)
        }
        guard let currentSession = activeSession, currentSession.state == .connected,
              let executor = connection as? SSHCommandExecuting else {
            let msg = "Not connected."
            herdrError = msg
            return (false, msg)
        }
        let sessionID = currentSession.id
        let connObj = connection as AnyObject

        let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "." : cwd
        let cmd = HerdrCommand.workspaceCreate(cwd: cleanCwd, label: trimmedLabel).renderedCommand
        let policy = CommandPolicy()
        let risk = policy.classify(cmd)
        guard risk != .blocked else {
            let msg = "Safety policy blocked workspace creation."
            herdrError = msg
            return (false, msg)
        }

        do {
            let result = try await executor.executeCommand(cmd, timeout: 5.0)
            guard activeSession?.id == sessionID,
                  activeSession?.state == .connected,
                  !isExplicitDisconnect,
                  (connection as AnyObject) === connObj else {
                return (false, "Session disconnected")
            }
            if result.isSuccess {
                herdrError = nil
                await refreshHerdrState()
                return (true, nil)
            } else {
                let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = !err.isEmpty ? err : "Failed to create workspace (exit code \(result.exitCode))"
                herdrError = msg
                return (false, msg)
            }
        } catch {
            herdrError = error.localizedDescription
            return (false, error.localizedDescription)
        }
    }

    // MARK: - Live Voice & Local AI Management

    func refreshVoiceModels() async {
        self.voiceModels = await voiceModelManager.listModels()
    }

    func hasInstalledWhisperModel() async -> Bool {
        let models = await voiceModelManager.listModels()
        return models.contains { $0.state.isReady }
    }

    func selectVoiceProvider(id: String) {
        do {
            try voiceRegistry.selectProvider(id: id)
            self.selectedVoiceProviderID = id
            self.voiceErrorMessage = nil
        } catch {
            self.voiceErrorMessage = error.localizedDescription
        }
    }

    func downloadVoiceModel(_ tier: WhisperModelTier) async throws {
        voiceErrorMessage = nil
        await refreshVoiceModels()
        do {
            _ = try await voiceModelManager.downloadModel(tier) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let index = self.voiceModels.firstIndex(where: { $0.id == tier.defaultModelID }) {
                        self.voiceModels[index].state = .downloading(fractionCompleted: fraction)
                    }
                }
            }
            await refreshVoiceModels()
        } catch {
            await refreshVoiceModels()
            voiceErrorMessage = error.localizedDescription
            throw error
        }
    }

    func cancelVoiceModelDownload(_ tier: WhisperModelTier) async {
        await voiceModelManager.cancelDownload(tier)
        await refreshVoiceModels()
    }

    func deleteVoiceModel(_ tier: WhisperModelTier) async throws {
        try await voiceModelManager.deleteModel(tier)
        await refreshVoiceModels()
    }

    func startVoiceRecording(mode: VoiceInputMode? = nil) async throws {
        guard let host = activeHost, activeSession?.state == .connected else {
            let message = "Connect to a host before recording voice commands."
            voiceErrorMessage = message
            speechState = .failed(.recorderError(.deviceUnavailable(reason: message)))
            throw AudioRecorderError.deviceUnavailable(reason: message)
        }
        guard host.isVoiceEnabled else {
            let message = "Voice input is disabled for host '\(host.name)'."
            voiceErrorMessage = message
            let err = TranscriptionError.hostPolicyDisabled(hostID: host.id)
            speechState = .failed(err)
            throw err
        }
        let effectiveMode = mode ?? defaultVoiceMode
        guard host.voicePolicy.allowedModes.contains(effectiveMode) else {
            let message = "Voice mode '\(effectiveMode.displayName)' is not permitted by host policy for '\(host.name)'."
            voiceErrorMessage = message
            let err = TranscriptionError.transcriptionFailed(reason: message)
            speechState = .failed(err)
            throw err
        }
        if selectedVoiceProviderID == VoiceProviderRegistry.whisperProviderID {
            let hasModel = await hasInstalledWhisperModel()
            guard hasModel else {
                let message = "Download required: on-device Whisper model is not installed."
                voiceErrorMessage = message
                let err = TranscriptionError.modelNotInstalled(modelID: WhisperModelTier.tiny.defaultModelID)
                speechState = .failed(err)
                throw err
            }
        }

        voiceErrorMessage = nil
        activeVoicePreview = nil
        isRecordingVoice = true
        isSlideToCancelActive = false
        speechState = .recording
        voiceProgressFraction = 0.0
        voiceRecordingDuration = 0.0

        do {
            try await voiceRecorder.start()
        } catch {
            isRecordingVoice = false
            speechState = .idle
            voiceErrorMessage = error.localizedDescription
            throw error
        }
    }

    @discardableResult
    func stopVoiceRecording(mode: VoiceInputMode? = nil) async throws -> VoicePreviewState {
        guard isRecordingVoice else {
            throw AudioRecorderError.notRecording
        }
        guard let host = activeHost else {
            await cancelVoiceRecording()
            throw AudioRecorderError.deviceUnavailable(reason: "No active host")
        }

        voiceTranscriptionGeneration += 1
        let gen = voiceTranscriptionGeneration
        let effectiveMode = mode ?? defaultVoiceMode
        isRecordingVoice = false
        isSlideToCancelActive = false
        isTranscribingVoice = true
        speechState = .transcribing
        voiceProgressFraction = 0.0

        let handle: AudioRecordingHandle
        do {
            handle = try await voiceRecorder.stop()
        } catch {
            guard voiceTranscriptionGeneration == gen else {
                throw TranscriptionError.cancelled
            }
            isTranscribingVoice = false
            speechState = .idle
            voiceErrorMessage = error.localizedDescription
            throw error
        }

        // Guaranteed audio deletion regardless of outcome
        defer {
            handle.cleanup()
        }

        do {
            guard voiceTranscriptionGeneration == gen && isTranscribingVoice else {
                throw TranscriptionError.cancelled
            }
            try Task.checkCancellation()
            let transcriber = activeTranscriber
            let transcript = try await transcriber.transcribe(recording: handle) { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.voiceTranscriptionGeneration == gen, self.isTranscribingVoice else { return }
                    self.voiceProgressFraction = fraction
                    self.speechState = .transcribingWithProgress(fractionCompleted: fraction)
                }
            }
            guard voiceTranscriptionGeneration == gen && isTranscribingVoice else {
                throw TranscriptionError.cancelled
            }
            try Task.checkCancellation()

            let preview = VoicePreviewState(
                originalTranscript: transcript,
                mode: effectiveMode,
                duration: handle.duration,
                router: voiceRouter,
                hostPolicy: host.voicePolicy
            )

            // Strict invariant: NO transcription callback may auto-send!
            self.activeVoicePreview = preview
            self.speechState = .preview(preview)
            self.isTranscribingVoice = false
            return preview
        } catch is CancellationError {
            guard voiceTranscriptionGeneration == gen else {
                throw TranscriptionError.cancelled
            }
            self.isTranscribingVoice = false
            self.speechState = .cancelled
            throw TranscriptionError.cancelled
        } catch let err as TranscriptionError {
            guard voiceTranscriptionGeneration == gen else {
                throw TranscriptionError.cancelled
            }
            self.isTranscribingVoice = false
            self.speechState = (err == .cancelled) ? .cancelled : .failed(err)
            self.voiceErrorMessage = err.localizedDescription
            throw err
        } catch {
            guard voiceTranscriptionGeneration == gen else {
                throw TranscriptionError.cancelled
            }
            self.isTranscribingVoice = false
            let err = TranscriptionError.transcriptionFailed(reason: error.localizedDescription)
            self.speechState = .failed(err)
            self.voiceErrorMessage = error.localizedDescription
            throw err
        }
    }

    func cancelVoiceRecording() async {
        voiceTranscriptionGeneration += 1
        isRecordingVoice = false
        isSlideToCancelActive = false
        isTranscribingVoice = false
        voiceProgressFraction = 0.0
        await voiceRecorder.cancel()
        speechState = .cancelled
    }

    func resetVoiceState() {
        voiceTranscriptionGeneration += 1
        isRecordingVoice = false
        isSlideToCancelActive = false
        isTranscribingVoice = false
        voiceProgressFraction = 0.0
        voiceErrorMessage = nil
        activeVoicePreview = nil
        speechState = .idle
    }

    @discardableResult
    func sendVoiceCommand(preview: VoicePreviewState) async -> Bool {
        guard preview.mode == .shellCommand else { return false }
        let value = preview.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        switch CommandPolicy().classify(value) {
        case .safe:
            let success = await sendValidatedCommand(value + "\n", approved: true)
            if success { resetVoiceState() }
            return success
        case .reviewRequired, .blocked:
            return false
        }
    }

    @discardableResult
    func sendAgentMessage(preview: VoicePreviewState, confirmedProduction: Bool = false) async -> Bool {
        guard preview.mode == .agentMessage else { return false }
        let value = preview.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        if let host = activeHost, host.isProduction && !confirmedProduction {
            return false
        }
        let payload = Data((value + "\n").utf8)
        let success = await sendRawInteractive(payload)
        if success { resetVoiceState() }
        return success
    }

    @discardableResult
    func insertVoiceText(preview: VoicePreviewState) async -> Bool {
        guard preview.mode == .insertOnly else { return false }
        guard !preview.text.isEmpty else { return false }
        let bracketed = TerminalKeyEncoder.encodePaste(preview.text, bracketed: true)
        let success = await sendRawInteractive(bracketed)
        if success { resetVoiceState() }
        return success
    }

    // MARK: - Secondary Split Pane Management

    public func openSecondarySFTP(for host: Host) {
        secondaryPaneMode = .sftp(host)
        if sftpHostID != host.id || sftpRepository == nil {
            Task {
                await setupSFTPForHost(host)
            }
        }
    }

    public func openSecondaryTerminal(for host: Host) {
        secondaryPaneMode = .terminal(host)
    }

    public func closeSecondaryPane() {
        secondaryPaneMode = .none
    }

    // MARK: - SFTP & File Management Methods

    func setupSFTPForHost(_ host: Host) async {
        guard customSFTPRepository == nil else {
            self.sftpHostID = host.id
            await loadDirectory(at: currentPath)
            return
        }

        sftpSetupGeneration += 1
        let currentGen = sftpSetupGeneration

        if let closable = sftpRepository as? any ClosableSFTPRepository {
            self.sftpRepository = nil
            self.sftpHostID = nil
            await closable.close()
            guard sftpSetupGeneration == currentGen else { return }
        } else if let liveRepository = sftpRepository as? LiveSFTPRepository {
            self.sftpRepository = nil
            self.sftpHostID = nil
            await liveRepository.close()
            guard sftpSetupGeneration == currentGen else { return }
        } else if !isDemo {
            self.sftpRepository = nil
            self.sftpHostID = nil
        } else {
            self.sftpHostID = nil
        }

        if case .mosh = host.connection {
            // Mosh connections operate over UDP and do not establish an SFTP subsystem channel
            self.sftpRepository = nil
            self.sftpHostID = nil
            self.sftpErrorMessage = nil
            self.lastSFTPFailure = nil
            return
        }

        if isDemo {
            if sftpRepository == nil {
                sftpRepository = DemoSFTPRepository(seedDemoData: true)
            }
            guard sftpSetupGeneration == currentGen else { return }
            self.sftpHostID = host.id
            self.sftpErrorMessage = nil
            self.lastSFTPFailure = nil
            await loadDirectory(at: currentPath)
        } else {
            do {
                guard case .ssh(let options) = host.connection else {
                    throw TransportError.unsupported
                }
                let repo: any SFTPRepository
                if let sftpConnector {
                    repo = try await sftpConnector(
                        host,
                        try await resolveIdentity(for: host),
                        trustStore,
                        credentialStore,
                        options
                    )
                } else {
                    repo = try await LiveSFTPRepository.connect(
                        host: host,
                        identity: try await resolveIdentity(for: host),
                        trustEvaluator: trustStore,
                        credentialStore: credentialStore,
                        options: options
                    )
                }
                guard sftpSetupGeneration == currentGen else {
                    if let closable = repo as? any ClosableSFTPRepository {
                        Task { await closable.close() }
                    } else if let live = repo as? LiveSFTPRepository {
                        Task { await live.close() }
                    }
                    return
                }
                self.sftpRepository = repo
                self.sftpHostID = host.id
                self.sftpErrorMessage = nil
                self.lastSFTPFailure = nil
                await loadDirectory(at: currentPath)
            } catch {
                guard sftpSetupGeneration == currentGen else { return }
                self.sftpRepository = nil
                self.sftpHostID = nil
                let failure = ConnectionFailure.from(error: error, host: host)
                self.lastSFTPFailure = failure
                self.sftpErrorMessage = failure.reason
            }
        }
    }

    public func retrySFTP() async {
        guard let host = activeHost else { return }
        self.lastSFTPFailure = nil
        self.sftpErrorMessage = nil
        await setupSFTPForHost(host)
    }

    // MARK: - Command Dial Send Image

    /// Starts an image upload without putting image bytes in the terminal or
    /// sending a line ending. The operation is owned by the transfer queue so
    /// the existing queue UI and explicit disconnect cancellation remain the
    /// source of truth.
    public func beginSendImage(data: Data) {
        cancelSendImage()
        let operationID = UUID()
        activeSendImageOperationID = operationID
        sendImageErrorMessage = nil
        sendImageState = .preparing
        let operation = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSendImage(data: data, operationID: operationID)
        }
        sendImageTask = operation
    }

    public func cancelSendImage() {
        let operationID = activeSendImageOperationID
        sendImageTask?.cancel()
        if let transferID = activeSendImageTransferID {
            activeTransferTasks[transferID]?.cancel()
            Task { [transferCoordinator] in
                await transferCoordinator.cancel(id: transferID)
            }
        }
        if operationID != nil {
            activeSendImageOperationID = nil
            sendImageTask = nil
            activeSendImageTransferID = nil
            if sendImageState.isActive { sendImageState = .cancelled }
        }
    }

    private func performSendImage(data: Data, operationID: UUID) async {
        let stagingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ShhImageUploads", isDirectory: true)
        var stagingURL: URL?
        defer {
            if let stagingURL { try? FileManager.default.removeItem(at: stagingURL) }
            if activeSendImageOperationID == operationID {
                sendImageTask = nil
                activeSendImageOperationID = nil
                activeSendImageTransferID = nil
            }
        }

        // A cancelled operation may remain queued long enough to start after a
        // replacement upload. Never let that stale task mutate the replacement.
        guard activeSendImageOperationID == operationID else { return }
        guard let host = activeHost,
            activeSession?.state == .connected,
            let repo = sftpRepository
        else {
            sendImageErrorMessage = SendImageError.unavailable.localizedDescription
            sendImageState = .failed
            return
        }
        let hostID = host.id
        let sessionID = activeSession?.id
        let generation = lifecycleGeneration
        let connection = self.connection
        let connectionIdentity = connection.map { ObjectIdentifier($0 as AnyObject) }
        var imageRemotePath: RemotePath?
        do {
            let image = try SendImageValidator.validate(data)
            try Task.checkCancellation()
            guard
                isCurrentSendImage(
                    operationID: operationID, hostID: hostID, sessionID: sessionID,
                    generation: generation, connectionIdentity: connectionIdentity, repository: repo
                )
            else {
                throw SendImageError.hostChanged
            }

            try FileManager.default.createDirectory(
                at: stagingDirectory, withIntermediateDirectories: true)
            let filename = SendImageNaming.fileName(extension: image.fileExtension)
            let localURL = stagingDirectory.appendingPathComponent(filename, isDirectory: false)
            try image.data.write(to: localURL, options: [.atomic, .completeFileProtection])
            stagingURL = localURL

            let destination =
                try SendImageDestination.configuredDirectory(host.sendImageDestination)
                ?? SendImageDestination.defaultDirectory(username: host.username)
            try await createSendImageDirectory(destination, using: repo)
            let remotePath = try await uniqueSendImagePath(
                in: destination, extension: image.fileExtension, using: repo)
            imageRemotePath = remotePath
            try Task.checkCancellation()

            let fileSize = Int64(image.data.count)
            let transfer = await transferCoordinator.enqueue(
                direction: .upload,
                remotePath: remotePath,
                localURL: localURL,
                totalBytes: fileSize
            )
            let transferID = transfer.id
            guard activeSendImageOperationID == operationID else { throw SendImageError.cancelled }
            activeSendImageTransferID = transferID
            activeTransferTasks[transferID] = sendImageTask
            await transferCoordinator.registerCancellation(id: transferID) { [weak self] in
                Task { @MainActor [weak self] in
                    guard self?.activeSendImageOperationID == operationID else { return }
                    self?.sendImageTask?.cancel()
                }
            }
            transferQueueState = await transferCoordinator.snapshot()

            do {
                let uploadProgress: @Sendable (TransferProgress) -> Void = { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard self.activeSendImageOperationID == operationID,
                            self.activeSendImageTransferID == transferID,
                            self.sendImageState.isActive,
                            self.isCurrentSendImage(
                                operationID: operationID, hostID: hostID,
                                sessionID: sessionID, generation: generation,
                                connectionIdentity: connectionIdentity, repository: repo)
                        else {
                            return
                        }
                        self.sendImageState = .transferring(progress)
                        await self.transferCoordinator.updateProgress(
                            id: transferID,
                            bytesTransferred: progress.bytesTransferred,
                            totalBytes: progress.totalBytes
                        )
                        self.transferQueueState = await self.transferCoordinator.snapshot()
                    }
                }
                if let restrictedRepo = repo as? any SFTPRestrictedUploader {
                    try await restrictedRepo.upload(
                        from: localURL, to: remotePath, permissions: .secureFile,
                        progress: uploadProgress)
                } else {
                    try await repo.upload(from: localURL, to: remotePath, progress: uploadProgress)
                }
                guard
                    isCurrentSendImage(
                        operationID: operationID, hostID: hostID, sessionID: sessionID,
                        generation: generation, connectionIdentity: connectionIdentity,
                        repository: repo)
                else {
                    throw SendImageError.hostChanged
                }
                try Task.checkCancellation()
                await transferCoordinator.markCompleted(id: transferID)
                guard activeSendImageOperationID == operationID else {
                    throw SendImageError.cancelled
                }
                activeSendImageTransferID = nil
                transferQueueState = await transferCoordinator.snapshot()
                let quotedPath = try SendImageNaming.shellQuote(remotePath.description)
                guard
                    await sendImageInsertion(
                        quotedPath, operationID: operationID, hostID: hostID,
                        sessionID: sessionID, generation: generation,
                        connectionIdentity: connectionIdentity, connection: connection)
                else {
                    throw SendImageError.unavailable
                }
                guard activeSendImageOperationID == operationID else {
                    throw SendImageError.cancelled
                }
                sendImageState = .completed(remotePath)
            } catch {
                if let imageRemotePath { try? await repo.removeFile(at: imageRemotePath) }
                guard activeSendImageOperationID == operationID else { return }
                if Task.isCancelled || error is CancellationError
                    || error as? SendImageError == .cancelled
                {
                    await transferCoordinator.cancel(id: transferID)
                    if activeSendImageOperationID == operationID { sendImageState = .cancelled }
                } else {
                    await transferCoordinator.markFailed(
                        id: transferID, error: "Image upload failed")
                    guard activeSendImageOperationID == operationID else { return }
                    if let imageError = error as? SendImageError, imageError == .hostChanged {
                        sendImageState = .cancelled
                    } else {
                        sendImageErrorMessage = userSafeSendImageError(error)
                        sendImageState = .failed
                    }
                }
                transferQueueState = await transferCoordinator.snapshot()
            }
            activeTransferTasks.removeValue(forKey: transferID)
            if activeSendImageOperationID == operationID {
                activeSendImageTransferID = nil
            }
        } catch {
            guard activeSendImageOperationID == operationID else { return }
            if Task.isCancelled || error is CancellationError
                || error as? SendImageError == .cancelled
            {
                sendImageState = .cancelled
            } else {
                sendImageErrorMessage = userSafeSendImageError(error)
                sendImageState = .failed
            }
        }
    }

    private func userSafeSendImageError(_ error: Error) -> String {
        if let imageError = error as? SendImageError { return imageError.localizedDescription }
        return "Image upload failed. Check the connection and destination."
    }

    private func isCurrentSendImage(
        operationID: UUID, hostID: UUID, sessionID: UUID?, generation: Int,
        connectionIdentity: ObjectIdentifier?, repository: any SFTPRepository
    ) -> Bool {
        activeSendImageOperationID == operationID && activeHost?.id == hostID
            && activeSession?.id == sessionID && lifecycleGeneration == generation
            && activeSession?.state == .connected
            && connection.map { ObjectIdentifier($0 as AnyObject) } == connectionIdentity
            && sftpRepository.map {
                ObjectIdentifier($0 as AnyObject) == ObjectIdentifier(repository as AnyObject)
            } == true
    }

    private func sendImageInsertion(
        _ quotedPath: String, operationID: UUID, hostID: UUID, sessionID: UUID?,
        generation: Int, connectionIdentity: ObjectIdentifier?,
        connection: (any SSHConnection)?
    ) async -> Bool {
        guard activeSendImageOperationID == operationID,
            activeHost?.id == hostID,
            activeSession?.id == sessionID,
            activeSession?.state == .connected,
            lifecycleGeneration == generation,
            self.connection.map({ ObjectIdentifier($0 as AnyObject) }) == connectionIdentity,
            let connection
        else { return false }
        do {
            try await connection.send(Data(quotedPath.utf8))
            return true
        } catch {
            return false
        }
    }

    private func createSendImageDirectory(_ path: RemotePath, using repo: any SFTPRepository)
        async throws
    {
        var current = RemotePath.root
        for component in path.components {
            current = current.appending(component)
            do {
                let attributes = try await repo.fetchAttributes(at: current)
                guard attributes.isDirectory else { throw SendImageError.invalidDestination }
            } catch let error as SFTPRepositoryError {
                guard case .notFound = error else { throw error }
                try await repo.createDirectory(at: current)
            }
        }
    }

    private func uniqueSendImagePath(
        in directory: RemotePath, extension fileExtension: String, using repo: any SFTPRepository
    ) async throws -> RemotePath {
        for _ in 0..<8 {
            let path = directory.appending(SendImageNaming.fileName(extension: fileExtension))
            do {
                _ = try await repo.fetchAttributes(at: path)
            } catch let error as SFTPRepositoryError {
                if case .notFound = error { return path }
                throw error
            }
        }
        throw SFTPRepositoryError.alreadyExists(path: directory.description)
    }

    private func cancelSendImageForLifecycle() {
        guard sendImageTask != nil || activeSendImageTransferID != nil else { return }
        cancelSendImage()
    }

    public var sortedAndFilteredFiles: [RemoteFile] {
        let query = fileSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [RemoteFile]
        if query.isEmpty {
            filtered = currentDirectoryFiles
        } else {
            filtered = currentDirectoryFiles.filter {
                $0.name.localizedCaseInsensitiveContains(query)
            }
        }

        return filtered.sorted { lhs, rhs in
            switch sortField {
            case .type:
                let lhsRank = typeRank(lhs.entryType)
                let rhsRank = typeRank(rhs.entryType)
                if lhsRank != rhsRank {
                    return sortAscending ? (lhsRank < rhsRank) : (lhsRank > rhsRank)
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .name:
                let result = lhs.name.localizedStandardCompare(rhs.name)
                return sortAscending ? (result == .orderedAscending) : (result == .orderedDescending)
            case .date:
                let lDate = lhs.modificationDate ?? Date.distantPast
                let rDate = rhs.modificationDate ?? Date.distantPast
                if lDate != rDate {
                    return sortAscending ? (lDate < rDate) : (lDate > rDate)
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            case .size:
                if lhs.size != rhs.size {
                    return sortAscending ? (lhs.size < rhs.size) : (lhs.size > rhs.size)
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        }
    }

    private func typeRank(_ type: RemoteFileEntryType) -> Int {
        switch type {
        case .directory: return 0
        case .symlink: return 1
        case .file: return 2
        case .other: return 3
        }
    }

    public func loadDirectory(at path: RemotePath, bypassCache: Bool = false) async {
        guard let repo = sftpRepository else {
            directoryErrorMessage = "SFTP repository unavailable."
            return
        }

        if !bypassCache, let cached = directoryCache[path], Date().timeIntervalSince(cached.timestamp) < directoryCacheTTL {
            currentPath = path
            currentDirectoryFiles = cached.files
            directoryErrorMessage = nil
            return
        }

        isLoadingDirectory = true
        directoryErrorMessage = nil

        do {
            let files = try await repo.listDirectory(at: path)
            directoryCache[path] = (files: files, timestamp: Date())
            currentPath = path
            currentDirectoryFiles = files
            isLoadingDirectory = false
        } catch {
            isLoadingDirectory = false
            directoryErrorMessage = error.localizedDescription
            if path != .root && currentDirectoryFiles.isEmpty {
                await loadDirectory(at: .root, bypassCache: true)
            }
        }
    }

    public func navigateTo(_ path: RemotePath) async {
        await loadDirectory(at: path)
    }

    public func navigateUp() async {
        guard !currentPath.isRoot else { return }
        await loadDirectory(at: currentPath.parent)
    }

    public func refreshCurrentDirectory() async {
        await loadDirectory(at: currentPath, bypassCache: true)
    }

    public func invalidateDirectoryCache(at path: RemotePath? = nil) {
        if let path {
            directoryCache.removeValue(forKey: path)
            directoryCache.removeValue(forKey: path.parent)
        } else {
            directoryCache.removeAll()
        }
    }

    // MARK: - Transfers & Conflict Handling

    @discardableResult
    public func enqueueDownload(
        file: RemoteFile,
        destinationURL: URL? = nil,
        overwrite: Bool? = nil
    ) async -> TransferTask? {
        guard let repo = sftpRepository else {
            directoryErrorMessage = "SFTP repository unavailable."
            return nil
        }

        let safeFileName = (file.name as NSString).lastPathComponent
        guard !safeFileName.isEmpty && safeFileName != "." && safeFileName != ".." else {
            directoryErrorMessage = "Invalid file name: '\(file.name)'"
            return nil
        }

        let defaultDir = FileManager.default.temporaryDirectory.appendingPathComponent("ShhDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
        let targetURL = destinationURL ?? defaultDir.appendingPathComponent(safeFileName)

        if destinationURL == nil {
            let standardizedTarget = targetURL.standardizedFileURL.path
            let standardizedDefault = defaultDir.standardizedFileURL.path
            guard standardizedTarget.hasPrefix(standardizedDefault) else {
                directoryErrorMessage = "Invalid destination path."
                return nil
            }
        }

        let fileExists = FileManager.default.fileExists(atPath: targetURL.path)

        let proceed: Bool
        if let overwrite {
            proceed = overwrite
        } else if fileExists {
            proceed = await requestConflictResolution(
                direction: .download,
                remotePath: file.path,
                localURL: targetURL,
                existingItemName: file.name,
                destinationDescription: targetURL.lastPathComponent
            )
        } else {
            proceed = true
        }

        guard proceed else { return nil }

        // Atomic safety: Do NOT remove targetURL up front.
        // The SFTP repository downloads to a temporary file and atomically replaces destination on success.

        let task = await transferCoordinator.enqueue(
            direction: .download,
            remotePath: file.path,
            localURL: targetURL,
            totalBytes: file.size
        )
        self.transferQueueState = await transferCoordinator.snapshot()

        let taskID = task.id
        let executionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                await self.transferCoordinator.registerCancellation(id: taskID) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.activeTransferTasks[taskID]?.cancel()
                    }
                }
                try await repo.download(from: file.path, to: targetURL) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.transferCoordinator.updateProgress(
                            id: taskID,
                            bytesTransferred: progress.bytesTransferred,
                            totalBytes: progress.totalBytes
                        )
                        self.transferQueueState = await self.transferCoordinator.snapshot()
                    }
                }
                await self.transferCoordinator.markCompleted(id: taskID)
                self.transferQueueState = await self.transferCoordinator.snapshot()
            } catch {
                if Task.isCancelled || (error as? SFTPRepositoryError) == .cancelled {
                    await self.transferCoordinator.cancel(id: taskID)
                } else {
                    await self.transferCoordinator.markFailed(id: taskID, error: error.localizedDescription)
                }
                self.transferQueueState = await self.transferCoordinator.snapshot()
            }
            self.activeTransferTasks.removeValue(forKey: taskID)
        }
        activeTransferTasks[taskID] = executionTask
        return task
    }

    @discardableResult
    public func enqueueUpload(
        localURL: URL,
        destinationDirectory: RemotePath? = nil,
        overwrite: Bool? = nil
    ) async -> TransferTask? {
        guard let repo = sftpRepository else {
            directoryErrorMessage = "SFTP repository unavailable."
            return nil
        }

        let dir = destinationDirectory ?? currentPath
        let fileName = localURL.lastPathComponent
        guard !fileName.isEmpty && fileName != "." && fileName != ".." && !fileName.contains("/") else {
            directoryErrorMessage = "Invalid upload file name: '\(fileName)'"
            return nil
        }
        guard let remotePath = try? dir.appendingSafely(fileName) else {
            directoryErrorMessage = "Invalid remote path for upload: '\(fileName)'"
            return nil
        }

        var existsRemote = false
        if currentPath == dir && currentDirectoryFiles.contains(where: { $0.name == fileName }) {
            existsRemote = true
        } else if (try? await repo.fetchAttributes(at: remotePath)) != nil {
            existsRemote = true
        }

        let proceed: Bool
        if let overwrite {
            proceed = overwrite
        } else if existsRemote {
            proceed = await requestConflictResolution(
                direction: .upload,
                remotePath: remotePath,
                localURL: localURL,
                existingItemName: fileName,
                destinationDescription: remotePath.description
            )
        } else {
            proceed = true
        }

        guard proceed else { return nil }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value ?? 0

        let task = await transferCoordinator.enqueue(
            direction: .upload,
            remotePath: remotePath,
            localURL: localURL,
            totalBytes: fileSize
        )
        self.transferQueueState = await transferCoordinator.snapshot()

        let taskID = task.id
        let executionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                await self.transferCoordinator.registerCancellation(id: taskID) { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.activeTransferTasks[taskID]?.cancel()
                    }
                }
                try await repo.upload(from: localURL, to: remotePath) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        await self.transferCoordinator.updateProgress(
                            id: taskID,
                            bytesTransferred: progress.bytesTransferred,
                            totalBytes: progress.totalBytes
                        )
                        self.transferQueueState = await self.transferCoordinator.snapshot()
                    }
                }
                await self.transferCoordinator.markCompleted(id: taskID)
                self.transferQueueState = await self.transferCoordinator.snapshot()
                self.invalidateDirectoryCache(at: dir)
                if self.currentPath == dir {
                    await self.refreshCurrentDirectory()
                }
            } catch {
                if Task.isCancelled || (error as? SFTPRepositoryError) == .cancelled {
                    await self.transferCoordinator.cancel(id: taskID)
                } else {
                    await self.transferCoordinator.markFailed(id: taskID, error: error.localizedDescription)
                }
                self.transferQueueState = await self.transferCoordinator.snapshot()
            }
            self.activeTransferTasks.removeValue(forKey: taskID)
        }
        activeTransferTasks[taskID] = executionTask
        return task
    }

    public func cancelTransfer(id: UUID) async {
        activeTransferTasks[id]?.cancel()
        activeTransferTasks.removeValue(forKey: id)
        await transferCoordinator.cancel(id: id)
        transferQueueState = await transferCoordinator.snapshot()
    }

    public func retryTransfer(id: UUID) async {
        guard let task = transferQueueState.task(withID: id) else { return }
        await transferCoordinator.remove(id: id)
        if task.direction == .download {
            let file = RemoteFile(name: task.remotePath.lastComponent, path: task.remotePath)
            _ = await enqueueDownload(file: file, destinationURL: task.localURL, overwrite: true)
        } else {
            _ = await enqueueUpload(localURL: task.localURL, destinationDirectory: task.remotePath.parent, overwrite: true)
        }
    }

    public func clearCompletedTransfers() async {
        await transferCoordinator.clearTerminal()
        transferQueueState = await transferCoordinator.snapshot()
        cleanTemporaryTransfersDirectory(removeAll: false)
    }

    public func resolvePendingConflict(overwrite: Bool) {
        guard !conflictQueue.isEmpty else {
            pendingConflict = nil
            return
        }
        let current = conflictQueue.removeFirst()
        self.pendingConflict = conflictQueue.first
        current.continuation(overwrite)
    }

    private func requestConflictResolution(
        direction: TransferDirection,
        remotePath: RemotePath,
        localURL: URL,
        existingItemName: String,
        destinationDescription: String
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let conflict = FileTransferConflict(
                direction: direction,
                remotePath: remotePath,
                localURL: localURL,
                existingItemName: existingItemName,
                destinationDescription: destinationDescription,
                continuation: { choice in
                    continuation.resume(returning: choice)
                }
            )
            self.conflictQueue.append(conflict)
            if self.pendingConflict == nil {
                self.pendingConflict = conflict
            }
        }
    }

    private func drainPendingConflicts() {
        let conflicts = conflictQueue
        conflictQueue.removeAll()
        pendingConflict = nil
        for conflict in conflicts {
            conflict.continuation(false)
        }
    }

    private func cleanTemporaryTransfersDirectory(removeAll: Bool = false) {
        let fileManager = FileManager.default
        let downloadDir = fileManager.temporaryDirectory.appendingPathComponent("ShhDownloads", isDirectory: true)
        let uploadDir = fileManager.temporaryDirectory.appendingPathComponent("ShhUploads", isDirectory: true)

        if removeAll {
            try? fileManager.removeItem(at: downloadDir)
            try? fileManager.removeItem(at: uploadDir)
        } else {
            if let contents = try? fileManager.contentsOfDirectory(at: downloadDir, includingPropertiesForKeys: nil) {
                let activeLocalURLs = Set(transferQueueState.activeTasks.map(\.localURL.standardizedFileURL))
                for fileURL in contents {
                    if !activeLocalURLs.contains(fileURL.standardizedFileURL) {
                        try? fileManager.removeItem(at: fileURL)
                    }
                }
            }
            if let stagedDirs = try? fileManager.contentsOfDirectory(at: uploadDir, includingPropertiesForKeys: nil) {
                let activeLocalURLs = Set(transferQueueState.activeTasks.map(\.localURL.standardizedFileURL))
                for stagedDir in stagedDirs {
                    if let files = try? fileManager.contentsOfDirectory(at: stagedDir, includingPropertiesForKeys: nil) {
                        let anyActive = files.contains { activeLocalURLs.contains($0.standardizedFileURL) }
                        if !anyActive {
                            try? fileManager.removeItem(at: stagedDir)
                        }
                    } else {
                        try? fileManager.removeItem(at: stagedDir)
                    }
                }
            }
        }
    }

    // MARK: - File Actions (Delete, Rename, Move, Create)

    public func deleteFile(_ file: RemoteFile) async throws {
        guard let repo = sftpRepository else {
            throw SFTPRepositoryError.connectionClosed
        }
        if file.isDirectory {
            try await repo.removeDirectory(at: file.path)
        } else {
            try await repo.removeFile(at: file.path)
        }
        invalidateDirectoryCache(at: file.path.parent)
        await refreshCurrentDirectory()
    }

    public func renameFile(_ file: RemoteFile, to newName: String) async throws {
        guard let repo = sftpRepository else {
            throw SFTPRepositoryError.connectionClosed
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty && !trimmed.contains("/") && trimmed != ".." && trimmed != "." else {
            throw SFTPRepositoryError.invalidPath("Invalid file name: '\(newName)'")
        }
        let newPath = try file.path.parent.appendingSafely(trimmed)
        try await repo.rename(from: file.path, to: newPath)
        invalidateDirectoryCache(at: file.path.parent)
        await refreshCurrentDirectory()
    }

    public func moveFile(_ file: RemoteFile, to destinationDirectory: RemotePath) async throws {
        guard let repo = sftpRepository else {
            throw SFTPRepositoryError.connectionClosed
        }
        if file.isDirectory && destinationDirectory.isDescendantOrEqual(to: file.path) {
            throw SFTPRepositoryError.invalidPath("Cannot move directory into itself or descendant: '\(destinationDirectory.description)'")
        }
        let targetPath = try destinationDirectory.appendingSafely(file.name)
        try await repo.rename(from: file.path, to: targetPath)
        invalidateDirectoryCache(at: file.path.parent)
        invalidateDirectoryCache(at: destinationDirectory)
        await refreshCurrentDirectory()
    }

    public func createDirectory(named name: String) async throws {
        guard let repo = sftpRepository else {
            throw SFTPRepositoryError.connectionClosed
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty && !trimmed.contains("/") && trimmed != ".." && trimmed != "." else {
            throw SFTPRepositoryError.invalidPath("Invalid directory name: '\(name)'")
        }
        let targetPath = try currentPath.appendingSafely(trimmed)
        try await repo.createDirectory(at: targetPath)
        invalidateDirectoryCache(at: currentPath)
        await refreshCurrentDirectory()
    }

    public func createFile(named name: String, content: Data = Data()) async throws {
        guard let repo = sftpRepository else {
            throw SFTPRepositoryError.connectionClosed
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty && !trimmed.contains("/") && trimmed != ".." && trimmed != "." else {
            throw SFTPRepositoryError.invalidPath("Invalid file name: '\(name)'")
        }
        let targetPath = try currentPath.appendingSafely(trimmed)
        try await repo.writeFile(data: content, at: targetPath, progress: nil)
        invalidateDirectoryCache(at: currentPath)
        await refreshCurrentDirectory()
    }

    // MARK: - Previews & In-App Text Editor

    public func openItem(_ file: RemoteFile) async {
        if file.isDirectory {
            await navigateTo(file.path)
            return
        }
        if file.isSymlink {
            if let attrs = try? await sftpRepository?.fetchAttributes(at: file.path), attrs.isDirectory {
                await navigateTo(file.path)
                return
            }
            if let targetStr = file.symlinkTarget {
                let resolvedPath = targetStr.hasPrefix("/") ? RemotePath(targetStr) : file.path.parent.appending(targetStr)
                if let attrs = try? await sftpRepository?.fetchAttributes(at: resolvedPath), attrs.isDirectory {
                    await navigateTo(file.path)
                    return
                }
            }
        }
        await loadPreview(for: file)
    }

    public func loadPreview(for file: RemoteFile) async {
        guard let repo = sftpRepository else { return }
        previewFile = file
        previewData = nil
        previewErrorMessage = nil

        let maxPreviewSize: Int64 = 5 * 1024 * 1024 // 5 MB
        if file.size > maxPreviewSize {
            previewErrorMessage = "File size (\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))) exceeds 5 MB preview limit. Please download to view."
            isPreviewLoading = false
            return
        }

        isPreviewLoading = true
        do {
            let data = try await repo.readFile(at: file.path)
            previewData = data
            isPreviewLoading = false
        } catch {
            isPreviewLoading = false
            previewErrorMessage = error.localizedDescription
        }
    }

    public func closePreview() {
        previewFile = nil
        previewData = nil
        previewErrorMessage = nil
        isPreviewLoading = false
    }

    public func openEditor(for file: RemoteFile) async throws {
        guard let repo = sftpRepository else {
            throw SFTPRepositoryError.connectionClosed
        }
        isSavingFile = false
        editorErrorMessage = nil

        let maxEditorSize: Int64 = 2 * 1024 * 1024 // 2 MB
        if file.size > maxEditorSize {
            let err = SFTPRepositoryError.remoteFailure("File size (\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))) exceeds 2 MB editor limit. Please download to view.")
            editorErrorMessage = err.localizedDescription
            throw err
        }

        do {
            let data = try await repo.readFile(at: file.path)
            guard let text = String(data: data, encoding: .utf8) else {
                let err = SFTPRepositoryError.remoteFailure("Cannot edit '\(file.name)': File contains non-UTF-8 or binary data.")
                editorErrorMessage = err.localizedDescription
                throw err
            }
            editingFileContent = text
            activeEditingFile = file
            activeEditingHostID = activeHost?.id
        } catch {
            editorErrorMessage = error.localizedDescription
            throw error
        }
    }

    public func closeEditor() {
        activeEditingFile = nil
        editingFileContent = ""
        isSavingFile = false
        editorErrorMessage = nil
        activeEditingHostID = nil
    }

    public func saveEditedFile() async throws {
        guard let repo = sftpRepository, let file = activeEditingFile else {
            throw SFTPRepositoryError.connectionClosed
        }
        guard activeHost?.id == activeEditingHostID else {
            throw SFTPRepositoryError.remoteFailure("Host mismatch: File editor session belongs to a different host.")
        }
        isSavingFile = true
        editorErrorMessage = nil
        do {
            let data = Data(editingFileContent.utf8)
            try await repo.writeFile(data: data, at: file.path, progress: nil)
            invalidateDirectoryCache(at: file.path.parent)
            if currentPath == file.path.parent {
                await refreshCurrentDirectory()
            }
            isSavingFile = false
        } catch {
            isSavingFile = false
            editorErrorMessage = error.localizedDescription
            throw error
        }
    }

    // MARK: - Port Forwarding Management

    private func startForwardingMonitoring(manager: any PortForwardingManaging) {
        forwardingStreamTask?.cancel()
        forwardingStreamTask = Task { @MainActor [weak self] in
            let stream = await manager.sessionStatesStream()
            for await states in stream {
                guard let self, !Task.isCancelled else { return }
                self.forwardingSessions = states
            }
        }
    }

    private func autoStartForwardingRules(for host: Host, manager: any PortForwardingManaging) async {
        var started: [ForwardingSessionState] = []
        for rule in host.forwardingRules where rule.enabled {
            if rule.requiresNonLoopbackApproval {
                let message = "\(rule.name) requires approval to bind to \(rule.localHost)."
                forwardingErrorMessage = message
                terminalController.feed("\r\n\u{1b}[33m[\(message)]\u{1b}[0m\r\n")
                continue
            }
            do {
                let session = try await manager.startForwarding(rule: rule)
                started.append(session)
            } catch {
                let message = "Failed to auto-start \(rule.name): \(error.localizedDescription)"
                forwardingErrorMessage = message
                terminalController.feed("\r\n\u{1b}[33m[\(message)]\u{1b}[0m\r\n")
            }
        }
        if !started.isEmpty {
            for session in started {
                if let idx = forwardingSessions.firstIndex(where: { $0.ruleID == session.ruleID }) {
                    forwardingSessions[idx] = session
                } else {
                    forwardingSessions.append(session)
                }
            }
        }
    }

    @discardableResult
    public func startForwarding(rule: PortForwardingRule) async throws -> ForwardingSessionState {
        guard let manager = portForwardingManager else {
            throw TransportError.unsupported
        }
        forwardingErrorMessage = nil
        do {
            let session = try await manager.startForwarding(rule: rule)
            if let idx = forwardingSessions.firstIndex(where: { $0.ruleID == session.ruleID }) {
                forwardingSessions[idx] = session
            } else {
                forwardingSessions.append(session)
            }
            return session
        } catch {
            forwardingErrorMessage = error.localizedDescription
            throw error
        }
    }

    public func stopForwarding(ruleID: UUID) async {
        guard let manager = portForwardingManager else { return }
        do {
            try await manager.stopForwarding(ruleID: ruleID)
            if let idx = forwardingSessions.firstIndex(where: { $0.ruleID == ruleID }) {
                forwardingSessions[idx].status = .stopped
                forwardingSessions[idx].activeConnectionsCount = 0
            }
        } catch {
            forwardingErrorMessage = error.localizedDescription
        }
    }

    public func stopAllForwarding() async {
        guard let manager = portForwardingManager else { return }
        await manager.stopAll()
        for idx in forwardingSessions.indices {
            forwardingSessions[idx].status = .stopped
            forwardingSessions[idx].activeConnectionsCount = 0
        }
    }

    public func addForwardingRule(_ rule: PortForwardingRule, for host: Host, autoStartIfConnected: Bool = true) async throws {
        var updatedHost = (activeHost?.id == host.id ? activeHost! : host)
        if let idx = updatedHost.forwardingRules.firstIndex(where: { $0.id == rule.id }) {
            updatedHost.forwardingRules[idx] = rule
        } else {
            updatedHost.forwardingRules.append(rule)
        }
        try await saveHost(updatedHost)
        if activeHost?.id == host.id {
            activeHost = updatedHost
            await stopForwarding(ruleID: rule.id)
            if autoStartIfConnected && rule.enabled && !rule.requiresNonLoopbackApproval {
                _ = try? await startForwarding(rule: rule)
            }
        }
    }

    public func removeForwardingRule(ruleID: UUID, for host: Host) async throws {
        await stopForwarding(ruleID: ruleID)
        var updatedHost = (activeHost?.id == host.id ? activeHost! : host)
        updatedHost.forwardingRules.removeAll { $0.id == ruleID }
        try await saveHost(updatedHost)
        if activeHost?.id == host.id {
            activeHost = updatedHost
        }
    }

    // MARK: - ProxyJump Bastion Resolution

    public func resolveBastionHops(for host: Host) async -> [(Host, IdentityDescriptor?)] {
        guard case .proxyJump(let jumpOpts) = host.connection else { return [] }
        var result: [(Host, IdentityDescriptor?)] = []
        let hosts = (try? await catalog.listHosts()) ?? []
        let idents = (try? await catalog.identities()) ?? []
        for hop in jumpOpts.config.hops {
            switch hop {
            case .hostID(let id):
                if let bastion = hosts.first(where: { $0.id == id }) {
                    let ident = bastion.identityID.flatMap { identID in idents.first(where: { $0.id == identID }) }
                    result.append((bastion, ident))
                }
            case .endpoint(let ep):
                if let epHost = try? Host(name: ep.hostname, hostname: ep.hostname, port: ep.port, username: ep.username, identityID: ep.identityID) {
                    let ident = ep.identityID.flatMap { identID in idents.first(where: { $0.id == identID }) }
                    result.append((epHost, ident))
                }
            }
        }
        return result
    }

    public func resolveBastionNames(for host: Host) async -> [String] {
        let hops = await resolveBastionHops(for: host)
        return hops.map { $0.0.name }
    }

    // MARK: - Host Management & Shared Catalog Sync

    public func syncSharedCatalogAndTrust() async throws {
        guard !isRunningInTestEnvironment ||
                fileProviderHelper.customContainerURL != nil ||
                fileProviderHelper.customLocalContainerURL != nil else { return }
        let snapshot = await catalog.snapshot()
        let records = await trustStore.allRecords()
        #if canImport(FileProvider)
        if persistenceWriteBlocked {
            // Preserve an unreadable shared catalog. Explicit edits are retained
            // locally until the original shared state can be read safely again.
            try fileProviderHelper.syncLocalState(snapshot: snapshot, trustRecords: records)
        } else {
            try fileProviderHelper.syncSharedState(snapshot: snapshot, trustRecords: records)
        }
        #else
        try fileProviderHelper.syncLocalState(snapshot: snapshot, trustRecords: records)
        #endif
    }

    public func saveHost(_ host: Host) async throws {
        try await catalog.save(host)
        catalogUpdateToken = UUID()
        await reconcileCatalogIdentities()
        try await syncSharedCatalogAndTrust()
    }

    public func deleteHost(id: UUID) async throws {
        try await catalog.delete(id: id)
        catalogUpdateToken = UUID()
        await reconcileCatalogIdentities()
        try await syncSharedCatalogAndTrust()
    }

    // MARK: - SSH Keys & Credential Management

    public var keychain: any CredentialStore {
        credentialStore
    }

    @discardableResult
    public func createEd25519Identity(
        name: String,
        comment: String? = nil,
        keyPair: (privateKey: Curve25519.Signing.PrivateKey, openSSHPrivateKey: String, openSSHPublicKey: String, fingerprint: String)? = nil
    ) async throws -> IdentityDescriptor {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ShhValidationError.empty(field: "identity name")
        }
        let commentValue = comment?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveComment = (commentValue?.isEmpty == false) ? (commentValue ?? trimmedName) : trimmedName
        let generated = keyPair ?? Ed25519Parser.generateKeyPair(comment: effectiveComment)
        let reference = "id-\(UUID().uuidString)"
        try await credentialStore.save(Data(generated.openSSHPrivateKey.utf8), reference: reference)
        let descriptor = try IdentityDescriptor(
            name: trimmedName,
            kind: .privateKey,
            publicFingerprint: generated.fingerprint,
            keychainReference: reference
        )
        try await catalog.save(descriptor)
        catalogUpdateToken = UUID()
        await reconcileCatalogIdentities()
        try? await syncSharedCatalogAndTrust()
        return descriptor
    }

    @discardableResult
    public func importPrivateKeyIdentity(name: String, privateKeyText: String) async throws -> IdentityDescriptor {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ShhValidationError.empty(field: "identity name")
        }
        let trimmedKey = privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw ShhValidationError.empty(field: "private key")
        }
        let privateKey = try Ed25519Parser.parse(from: trimmedKey)
        let publicKey = privateKey.publicKey
        let fingerprint = Ed25519Parser.fingerprint(from: publicKey)
        let reference = "id-\(UUID().uuidString)"
        let storeData: Data
        if trimmedKey.contains("-----BEGIN") {
            storeData = Data(trimmedKey.utf8)
        } else {
            let openSSH = privateKey.makeSSHRepresentation(comment: trimmedName)
            storeData = Data(openSSH.utf8)
        }
        try await credentialStore.save(storeData, reference: reference)
        let descriptor = try IdentityDescriptor(
            name: trimmedName,
            kind: .privateKey,
            publicFingerprint: fingerprint,
            keychainReference: reference
        )
        try await catalog.save(descriptor)
        catalogUpdateToken = UUID()
        await reconcileCatalogIdentities()
        try? await syncSharedCatalogAndTrust()
        return descriptor
    }

    @discardableResult
    public func createPasswordIdentity(name: String, password: String) async throws -> IdentityDescriptor {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw ShhValidationError.empty(field: "identity name")
        }
        guard !password.isEmpty else {
            throw ShhValidationError.empty(field: "password")
        }
        let reference = "pwd-\(UUID().uuidString)"
        try await credentialStore.save(Data(password.utf8), reference: reference)
        let descriptor = try IdentityDescriptor(
            name: trimmedName,
            kind: .password,
            publicFingerprint: nil,
            keychainReference: reference
        )
        try await catalog.save(descriptor)
        catalogUpdateToken = UUID()
        await reconcileCatalogIdentities()
        try? await syncSharedCatalogAndTrust()
        return descriptor
    }

    /// Deletes an identity descriptor from the catalog, clears references from
    /// associated hosts, and deletes the underlying Keychain credential only if
    /// no other identity descriptor shares the same Keychain reference.
    public func deleteIdentity(id: UUID) async throws {
        let identities = try await catalog.identities()
        if let target = identities.first(where: { $0.id == id }) {
            let hasOtherReferences = identities.contains { $0.id != id && $0.keychainReference == target.keychainReference }
            if !hasOtherReferences {
                try? await credentialStore.delete(reference: target.keychainReference)
            }
        }
        try await catalog.deleteIdentity(id: id)
        let hosts = try await catalog.listHosts()
        for host in hosts where host.identityID == id {
            var updated = host
            updated.identityID = nil
            try await catalog.save(updated)
        }
        catalogUpdateToken = UUID()
        await reconcileCatalogIdentities()
        try? await syncSharedCatalogAndTrust()
    }

    public func openSSHPublicKey(for identity: IdentityDescriptor, comment: String? = nil) async throws -> String? {
        guard identity.kind == .privateKey else { return nil }
        let data = try await credentialStore.load(reference: identity.keychainReference)
        let privateKey = try Ed25519Parser.parse(from: data)
        let effectiveComment = (comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? comment!
            : identity.name
        return Ed25519Parser.openSSHPublicKeyString(from: privateKey.publicKey, comment: effectiveComment)
    }

    // MARK: - File Provider Domains

    public func registerFileProviderDomain(for host: Host) async throws {
        if case .mosh = host.connection {
            let err = FileProviderManagerError.unsupportedMoshHost(host.name)
            self.fileProviderDomainError = err.localizedDescription
            throw err
        }
        guard fileProviderHelper.appGroupContainerURL != nil else {
            let err = FileProviderManagerError.containerUnavailable(fileProviderHelper.appGroupIdentifier)
            self.fileProviderDomainError = err.localizedDescription
            throw err
        }
        do {
            try await syncSharedCatalogAndTrust()
            try await fileProviderHelper.registerDomain(for: host)
            self.fileProviderDomainError = nil
            await refreshRegisteredDomains()
        } catch {
            self.fileProviderDomainError = error.localizedDescription
            throw error
        }
    }

    public func unregisterFileProviderDomain(for host: Host) async throws {
        do {
            try await fileProviderHelper.unregisterDomain(for: host)
            self.fileProviderDomainError = nil
            await refreshRegisteredDomains()
        } catch {
            self.fileProviderDomainError = error.localizedDescription
            throw error
        }
    }

    public func refreshRegisteredDomains() async {
        #if canImport(FileProvider)
        do {
            let domains = try await fileProviderHelper.registeredDomains()
            self.registeredFileProviderDomainIDs = Set(domains.map(\.identifier.rawValue))
        } catch {
            // Silently ignore if query fails in simulator/unentitled environment
        }
        #endif
    }

    // MARK: - Vault Backup & Sync

    public func exportVaultBackup(passphrase: String) async throws -> Data {
        let snapshot = await catalog.snapshot()
        let service = EncryptedVaultService()
        return try service.exportBackupData(
            catalog: snapshot,
            preferences: VaultPreferences(
                defaultTerminalFont: nil,
                defaultTerminalFontSize: terminalController.terminalFontSize,
                voiceProvider: selectedVoiceProviderID,
                voiceAutoPunctuation: true,
                customSettings: [:],
                appearance: appearance,
                terminalTheme: terminalTheme
            ),
            passphrase: passphrase
        )
    }

    public func previewVaultBackup(data: Data, passphrase: String) throws -> VaultPayload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let backup = try? decoder.decode(EncryptedVaultBackup.self, from: data) else {
            throw VaultBackupError.corruptedPayload("Invalid backup file format.")
        }
        let service = EncryptedVaultService()
        return try service.restoreBackup(backup: backup, passphrase: passphrase)
    }

    public func restoreCatalog(
        from snapshot: CatalogSnapshot,
        mode: RestoreMode,
        preferences: VaultPreferences? = nil
    ) async throws {
        switch mode {
        case .merge:
            await catalog.merge(with: snapshot)
        case .replace:
            #if canImport(FileProvider)
            let newHostIDs = Set(snapshot.hosts.map(\.id.uuidString))
            let existingHosts = (try? await catalog.listHosts()) ?? []
            let activeDomainIDs: Set<String>
            if let domains = try? await fileProviderHelper.registeredDomains() {
                activeDomainIDs = Set(domains.map(\.identifier.rawValue))
            } else {
                activeDomainIDs = registeredFileProviderDomainIDs
            }

            for host in existingHosts where !newHostIDs.contains(host.id.uuidString) {
                if activeDomainIDs.contains(host.id.uuidString) {
                    try? await fileProviderHelper.unregisterDomain(for: host)
                }
            }
            #endif
            await catalog.replace(with: snapshot)
        }
        try await syncSharedCatalogAndTrust()
        #if canImport(FileProvider)
        await refreshRegisteredDomains()
        #endif
        if let preferences {
            setAppearance(preferences.appearance)
            setTerminalTheme(preferences.terminalTheme)
            if let fontSize = preferences.defaultTerminalFontSize {
                terminalController.setTerminalFontSize(fontSize)
            }
            if let voiceProvider = preferences.voiceProvider {
                selectVoiceProvider(id: voiceProvider)
            }
        }
    }

    // MARK: - Server Telemetry

    public func fetchTelemetry(for host: Host) async {
        if isDemo {
            let demo = ServerTelemetry(
                cpuUsagePercentage: 18.5,
                memoryUsedBytes: 1_374_389_534,
                memoryTotalBytes: 4_294_967_296,
                loadAverage: (0.21, 0.15, 0.10),
                uptimeSeconds: 388800
            )
            latestTelemetry[host.id] = demo
            return
        }

        guard activeHost?.id == host.id, let executor = connection as? SSHCommandExecuting else { return }
        let poller = telemetryPollers[host.id] ?? ServerTelemetryPoller(executor: executor)
        telemetryPollers[host.id] = poller
        if let telemetry = try? await poller.fetchTelemetry() {
            latestTelemetry[host.id] = telemetry
        }
    }

    public func startTelemetryPolling(for host: Host) {
        if isDemo {
            let demo = ServerTelemetry(
                cpuUsagePercentage: 18.5,
                memoryUsedBytes: 1_374_389_534,
                memoryTotalBytes: 4_294_967_296,
                loadAverage: (0.21, 0.15, 0.10),
                uptimeSeconds: 388800
            )
            latestTelemetry[host.id] = demo
            return
        }

        guard activeHost?.id == host.id, let executor = connection as? SSHCommandExecuting else { return }
        let poller = telemetryPollers[host.id] ?? ServerTelemetryPoller(executor: executor)
        telemetryPollers[host.id] = poller

        poller.startPolling { [weak self] telemetry in
            Task { @MainActor [weak self] in
                self?.latestTelemetry[host.id] = telemetry
            }
        }
    }

    public func stopTelemetryPolling(for host: Host) {
        telemetryPollers[host.id]?.stopPolling()
        telemetryPollers.removeValue(forKey: host.id)
    }
}
