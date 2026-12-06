import Foundation

/// Canonical `userInfo` keys carried on Herdr local notification requests.
public enum HerdrNotificationUserInfoKeys: Sendable {
    public static let sessionID = "sessionID"
    public static let herdrSessionName = "herdrSessionName"
    public static let workspaceID = "workspaceID"
    public static let paneID = "paneID"
}

/// Identifies one tracked Herdr pane within one SSH session and Herdr context.
public struct HerdrNotificationKey: Equatable, Hashable, Sendable, Codable {
    public let sessionID: UUID
    public let herdrSessionName: String?
    public let workspaceID: String
    public let paneID: String

    public init(
        sessionID: UUID,
        herdrSessionName: String? = nil,
        workspaceID: String,
        paneID: String
    ) {
        self.sessionID = sessionID
        let trimmedSession = herdrSessionName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.herdrSessionName = trimmedSession?.isEmpty == true ? nil : trimmedSession
        self.workspaceID = workspaceID
        self.paneID = paneID
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard let rawSessionID = userInfo[HerdrNotificationUserInfoKeys.sessionID] as? String,
            let sessionID = UUID(uuidString: rawSessionID),
            let rawWorkspaceID = userInfo[HerdrNotificationUserInfoKeys.workspaceID] as? String,
            let rawPaneID = userInfo[HerdrNotificationUserInfoKeys.paneID] as? String
        else {
            return nil
        }
        let workspaceID = rawWorkspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let paneID = rawPaneID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workspaceID.isEmpty, !paneID.isEmpty else { return nil }
        let rawHerdrSession = userInfo[HerdrNotificationUserInfoKeys.herdrSessionName] as? String
        self.init(
            sessionID: sessionID,
            herdrSessionName: rawHerdrSession,
            workspaceID: workspaceID,
            paneID: paneID
        )
    }

    public var userInfo: [String: String] {
        var payload: [String: String] = [
            HerdrNotificationUserInfoKeys.sessionID: sessionID.uuidString,
            HerdrNotificationUserInfoKeys.workspaceID: workspaceID,
            HerdrNotificationUserInfoKeys.paneID: paneID,
        ]
        if let herdrSessionName {
            payload[HerdrNotificationUserInfoKeys.herdrSessionName] = herdrSessionName
        }
        return payload
    }

    /// Deterministic, collision-free notification request identifier for this pane target.
    public var stableIdentifier: String {
        let sessionToken = Self.base64URL(herdrSessionName ?? "")
        let workspaceToken = Self.base64URL(workspaceID)
        let paneToken = Self.base64URL(paneID)
        return "herdr.\(sessionID.uuidString).\(sessionToken).\(workspaceToken).\(paneToken)"
    }

    private static func base64URL(_ value: String) -> String {
        Data(value.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Actionable Herdr agent states that warrant a user notification on transition.
public enum HerdrNotificationKind: String, Equatable, Hashable, Sendable, Codable {
    case blocked
    case completed

    public init?(agentState: HerdrAgentState) {
        switch agentState {
        case .blocked:
            self = .blocked
        case .completed:
            self = .completed
        case .idle, .working:
            return nil
        }
    }

    public var displayStatus: String {
        switch self {
        case .blocked:
            return "Needs attention"
        case .completed:
            return "Completed"
        }
    }
}

/// Privacy-safe notification payload emitted when a Herdr pane enters an actionable state.
public struct HerdrNotificationEvent: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let key: HerdrNotificationKey
    public let kind: HerdrNotificationKind
    public let title: String
    public let body: String
    public let hostName: String
    public let workspaceLabel: String
    public let paneLabel: String
    public let timestamp: Date

    public init(
        id: String,
        key: HerdrNotificationKey,
        kind: HerdrNotificationKind,
        title: String,
        body: String,
        hostName: String,
        workspaceLabel: String,
        paneLabel: String,
        timestamp: Date
    ) {
        self.id = id
        self.key = key
        self.kind = kind
        self.title = title
        self.body = body
        self.hostName = hostName
        self.workspaceLabel = workspaceLabel
        self.paneLabel = paneLabel
        self.timestamp = timestamp
    }
}

public enum HerdrNotificationAuthorizationStatus: String, Equatable, Hashable, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional

    public var isAuthorized: Bool {
        self == .authorized || self == .provisional
    }
}

/// Abstraction over local notification authorization, delivery, and tap routing.
public protocol HerdrNotificationDelivering: AnyObject, Sendable {
    func authorizationStatus() async -> HerdrNotificationAuthorizationStatus
    @discardableResult
    func requestAuthorizationIfNeeded() async -> HerdrNotificationAuthorizationStatus
    func deliver(_ event: HerdrNotificationEvent) async
    func removeDeliveredNotifications(forSessionID sessionID: UUID) async
    func setTapHandler(_ handler: @escaping @MainActor @Sendable (HerdrNotificationKey) -> Void)
}

/// No-op deliverer used in test environments and demo mode so system permission alerts never appear.
public final class NoopHerdrNotificationDeliverer: HerdrNotificationDelivering, @unchecked Sendable
{
    private let initialStatus: HerdrNotificationAuthorizationStatus

    public init(status: HerdrNotificationAuthorizationStatus = .authorized) {
        self.initialStatus = status
    }

    public func authorizationStatus() async -> HerdrNotificationAuthorizationStatus {
        initialStatus
    }

    public func requestAuthorizationIfNeeded() async -> HerdrNotificationAuthorizationStatus {
        initialStatus
    }

    public func deliver(_ event: HerdrNotificationEvent) async {}

    public func removeDeliveredNotifications(forSessionID sessionID: UUID) async {}

    public func setTapHandler(
        _ handler: @escaping @MainActor @Sendable (HerdrNotificationKey) -> Void
    ) {}
}

/// Pure, deterministic state-transition detector for Herdr pane agent states.
///
/// Tracks prior `HerdrAgentState` per `(sessionID, herdrSessionName, workspaceID, paneID)` and
/// emits privacy-safe `HerdrNotificationEvent` values only when a known pane transitions into a
/// new actionable state (`.blocked` or `.completed`). Initial loads and repeated polls of the same
/// actionable state never emit duplicate notifications.
public struct HerdrNotificationDetector: Sendable {
    private var statesByKey: [HerdrNotificationKey: HerdrAgentState] = [:]

    public init() {}

    public var trackedCount: Int {
        statesByKey.count
    }

    public func trackedState(for key: HerdrNotificationKey) -> HerdrAgentState? {
        statesByKey[key]
    }

    public mutating func ingest(
        sessionID: UUID,
        hostName: String,
        herdrSessionName: String? = nil,
        workspaces: [HerdrWorkspace],
        redactor: Redactor = Redactor(),
        timestamp: Date = Date()
    ) -> [HerdrNotificationEvent] {
        var events: [HerdrNotificationEvent] = []
        for workspace in workspaces {
            for pane in workspace.panes {
                if let event = ingestPane(
                    sessionID: sessionID,
                    hostName: hostName,
                    herdrSessionName: herdrSessionName,
                    workspaceID: workspace.id,
                    workspaceLabel: workspace.label,
                    pane: pane,
                    redactor: redactor,
                    timestamp: timestamp
                ) {
                    events.append(event)
                }
            }
        }
        return events
    }

    @discardableResult
    public mutating func ingestPane(
        sessionID: UUID,
        hostName: String,
        herdrSessionName: String? = nil,
        workspaceID: String,
        workspaceLabel: String,
        pane: HerdrPane,
        redactor: Redactor = Redactor(),
        timestamp: Date = Date()
    ) -> HerdrNotificationEvent? {
        let trimmedWorkspaceID = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPaneID = pane.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedWorkspaceID.isEmpty, !trimmedPaneID.isEmpty else { return nil }

        let key = HerdrNotificationKey(
            sessionID: sessionID,
            herdrSessionName: herdrSessionName,
            workspaceID: trimmedWorkspaceID,
            paneID: trimmedPaneID
        )
        let previousState = statesByKey[key]
        statesByKey[key] = pane.agentState

        // Suppress initial load so pre-existing blocked/completed panes do not alert on connect.
        guard let previousState else { return nil }
        guard let newKind = HerdrNotificationKind(agentState: pane.agentState) else { return nil }
        if let previousKind = HerdrNotificationKind(agentState: previousState),
            previousKind == newKind
        {
            return nil
        }

        let safeHost = Self.sanitize(hostName, redactor: redactor, fallback: "SSH Host")
        let safeWorkspace = Self.sanitize(
            workspaceLabel, redactor: redactor, fallback: "Workspace"
        )
        let safePane = Self.sanitize(pane.label, redactor: redactor, fallback: "Agent")
        let safeSession = key.herdrSessionName.map {
            Self.sanitize($0, redactor: redactor, fallback: "session")
        }

        let title: String
        let statusPhrase: String
        switch newKind {
        case .blocked:
            title = "\(safeHost) - Agent needs attention"
            statusPhrase = "needs attention"
        case .completed:
            title = "\(safeHost) - Agent completed"
            statusPhrase = "completed"
        }

        let targetPrefix = safeSession.map { "[\($0)] " } ?? ""
        let body = "\(targetPrefix)\(safeWorkspace) / \(safePane) \(statusPhrase)."

        return HerdrNotificationEvent(
            id: key.stableIdentifier,
            key: key,
            kind: newKind,
            title: title,
            body: body,
            hostName: safeHost,
            workspaceLabel: safeWorkspace,
            paneLabel: safePane,
            timestamp: timestamp
        )
    }

    public mutating func reset(sessionID: UUID) {
        statesByKey = statesByKey.filter { $0.key.sessionID != sessionID }
    }

    public mutating func reset(sessionID: UUID, herdrSessionName: String?) {
        let trimmed = herdrSessionName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed?.isEmpty == true ? nil : trimmed
        statesByKey = statesByKey.filter {
            !($0.key.sessionID == sessionID && $0.key.herdrSessionName == normalized)
        }
    }

    public mutating func resetAll() {
        statesByKey.removeAll()
    }

    /// Strips ANSI escapes, control characters, newlines, and active secrets from notification text.
    /// Untrusted remote command strings, reason/summary fields, and terminal output are never
    /// included in notification payloads.
    static func sanitize(
        _ raw: String,
        redactor: Redactor,
        fallback: String,
        maxLength: Int = 64
    ) -> String {
        let ansiStripped = HerdrOutputParser.stripANSIEscapes(raw)
        let controlCleaned = String(
            ansiStripped.unicodeScalars.map { scalar in
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    return " "
                }
                return Character(scalar)
            }
        )
        let collapsed =
            controlCleaned
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return fallback }
        let redacted = redactor.redact(collapsed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !redacted.isEmpty else { return fallback }
        if redacted.count <= maxLength {
            return redacted
        }
        let prefixLength = max(1, maxLength - 3)
        return String(redacted.prefix(prefixLength)) + "..."
    }
}
