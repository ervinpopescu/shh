import Foundation

// MARK: - Herdr Agent State

public enum HerdrAgentState: Equatable, Hashable, Sendable {
    case idle
    case working
    case blocked(reason: String)
    case completed(summary: String)

    public var statusName: String {
        switch self {
        case .idle: return "idle"
        case .working: return "working"
        case .blocked: return "blocked"
        case .completed: return "completed"
        }
    }

    public var isIdle: Bool { self == .idle }
    public var isWorking: Bool { self == .working }

    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }

    public var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    public var blockedReason: String? {
        if case .blocked(let reason) = self { return reason }
        return nil
    }

    public var completedSummary: String? {
        if case .completed(let summary) = self { return summary }
        return nil
    }
}

extension HerdrAgentState: Codable {
    private enum CodingKeys: String, CodingKey {
        case status
        case state
        case reason
        case summary
        case message
    }

    public init(from decoder: Decoder) throws {
        // Try decoding single string primitive: "idle", "working", "blocked: ...", etc.
        if let singleValue = try? decoder.singleValueContainer(),
           let string = try? singleValue.decode(String.self) {
            let lower = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch lower {
            case "idle":
                self = .idle
                return
            case "working", "running", "active":
                self = .working
                return
            case "completed", "done", "success", "finished":
                self = .completed(summary: "")
                return
            case "blocked", "waiting":
                self = .blocked(reason: "")
                return
            default:
                if lower.hasPrefix("blocked:") || lower.hasPrefix("blocked -") {
                    let prefixLen = lower.hasPrefix("blocked:") ? 8 : 9
                    let reason = string.dropFirst(prefixLen).trimmingCharacters(in: .whitespacesAndNewlines)
                    self = .blocked(reason: reason)
                    return
                }
                if lower.hasPrefix("completed:") || lower.hasPrefix("completed -") || lower.hasPrefix("done:") || lower.hasPrefix("done -") {
                    let prefixLen: Int
                    if lower.hasPrefix("done:") { prefixLen = 5 }
                    else if lower.hasPrefix("done -") { prefixLen = 6 }
                    else if lower.hasPrefix("completed:") { prefixLen = 10 }
                    else { prefixLen = 11 }
                    let summary = string.dropFirst(prefixLen).trimmingCharacters(in: .whitespacesAndNewlines)
                    self = .completed(summary: summary)
                    return
                }
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown agent state string: '\(string)'")
                )
            }
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        let statusString = (try? container.decodeIfPresent(String.self, forKey: .status)) ??
                           (try? container.decodeIfPresent(String.self, forKey: .state))
        guard let status = statusString?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing status or state key for HerdrAgentState")
            )
        }

        switch status {
        case "idle":
            self = .idle
        case "working", "running", "active":
            self = .working
        case "blocked", "waiting":
            let reason = (try? container.decodeIfPresent(String.self, forKey: .reason)) ??
                         (try? container.decodeIfPresent(String.self, forKey: .message)) ?? ""
            self = .blocked(reason: reason)
        case "completed", "done", "success", "finished":
            let summary = (try? container.decodeIfPresent(String.self, forKey: .summary)) ??
                          (try? container.decodeIfPresent(String.self, forKey: .message)) ?? ""
            self = .completed(summary: summary)
        default:
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown agent state: '\(status)'")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .idle:
            try container.encode("idle", forKey: .status)
        case .working:
            try container.encode("working", forKey: .status)
        case .blocked(let reason):
            try container.encode("blocked", forKey: .status)
            try container.encode(reason, forKey: .reason)
        case .completed(let summary):
            try container.encode("completed", forKey: .status)
            try container.encode(summary, forKey: .summary)
        }
    }
}

// MARK: - Herdr Pane

public struct HerdrPane: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let agentState: HerdrAgentState
    public let currentCommand: String?
    public let lastActivity: Date?
    public let workspaceID: String?
    public let tabID: String?
    public let terminalID: String?
    public let revision: Int?

    public init(
        id: String,
        label: String,
        agentState: HerdrAgentState,
        currentCommand: String? = nil,
        lastActivity: Date? = nil,
        workspaceID: String? = nil,
        tabID: String? = nil,
        terminalID: String? = nil,
        revision: Int? = nil
    ) {
        self.id = id
        self.label = label
        self.agentState = agentState
        self.currentCommand = currentCommand
        self.lastActivity = lastActivity
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.terminalID = terminalID
        self.revision = revision
    }
}

extension HerdrPane: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case paneID = "pane_id"
        case label
        case title
        case name
        case agentState
        case agent_state
        case agentStatus = "agent_status"
        case state
        case status
        case currentCommand
        case current_command
        case command
        case lastActivity
        case last_activity
        case activity
        case workspaceID = "workspace_id"
        case tabID = "tab_id"
        case terminalID = "terminal_id"
        case revision
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = (try? container.decodeIfPresent(String.self, forKey: .id))
            ?? (try? container.decodeIfPresent(String.self, forKey: .paneID))
        else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing pane ID")
            )
        }
        self.id = id

        self.label = (try? container.decodeIfPresent(String.self, forKey: .label)) ??
                     (try? container.decodeIfPresent(String.self, forKey: .title)) ??
                     (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""

        if let state = try? container.decodeIfPresent(HerdrAgentState.self, forKey: .agentState) {
            self.agentState = state
        } else if let state = try? container.decodeIfPresent(HerdrAgentState.self, forKey: .agent_state) {
            self.agentState = state
        } else if let state = try? container.decodeIfPresent(HerdrAgentState.self, forKey: .agentStatus) {
            self.agentState = state
        } else if let state = try? container.decodeIfPresent(HerdrAgentState.self, forKey: .state) {
            self.agentState = state
        } else if let state = try? container.decodeIfPresent(HerdrAgentState.self, forKey: .status) {
            self.agentState = state
        } else {
            self.agentState = (try? HerdrAgentState(from: decoder)) ?? .idle
        }

        self.currentCommand = (try? container.decodeIfPresent(String.self, forKey: .currentCommand)) ??
                              (try? container.decodeIfPresent(String.self, forKey: .current_command)) ??
                              (try? container.decodeIfPresent(String.self, forKey: .command))

        if let date = try? container.decodeIfPresent(Date.self, forKey: .lastActivity) {
            self.lastActivity = date
        } else if let date = try? container.decodeIfPresent(Date.self, forKey: .last_activity) {
            self.lastActivity = date
        } else if let date = try? container.decodeIfPresent(Date.self, forKey: .activity) {
            self.lastActivity = date
        } else if let isoString = (try? container.decodeIfPresent(String.self, forKey: .lastActivity)) ??
                                  (try? container.decodeIfPresent(String.self, forKey: .last_activity)) ??
                                  (try? container.decodeIfPresent(String.self, forKey: .activity)),
                  let parsed = ISO8601DateFormatter().date(from: isoString) {
            self.lastActivity = parsed
        } else if let epoch = (try? container.decodeIfPresent(Double.self, forKey: .lastActivity)) ??
                              (try? container.decodeIfPresent(Double.self, forKey: .last_activity)) ??
                              (try? container.decodeIfPresent(Double.self, forKey: .activity)) {
            self.lastActivity = Date(timeIntervalSince1970: epoch)
        } else {
            self.lastActivity = nil
        }
        self.workspaceID = try? container.decodeIfPresent(String.self, forKey: .workspaceID)
        self.tabID = try? container.decodeIfPresent(String.self, forKey: .tabID)
        self.terminalID = try? container.decodeIfPresent(String.self, forKey: .terminalID)
        self.revision = try? container.decodeIfPresent(Int.self, forKey: .revision)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(label, forKey: .label)
        try container.encode(agentState, forKey: .agentState)
        try container.encodeIfPresent(currentCommand, forKey: .currentCommand)
        if let lastActivity {
            let iso = ISO8601DateFormatter().string(from: lastActivity)
            try container.encode(iso, forKey: .lastActivity)
        }
        try container.encodeIfPresent(workspaceID, forKey: .workspaceID)
        try container.encodeIfPresent(tabID, forKey: .tabID)
        try container.encodeIfPresent(terminalID, forKey: .terminalID)
        try container.encodeIfPresent(revision, forKey: .revision)
    }
}

// MARK: - Herdr Workspace

public struct HerdrWorkspace: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public var label: String
    public var cwd: String
    public var panes: [HerdrPane]
    public var paneCount: Int
    public var tabCount: Int
    public var activeTabID: String?
    public var agentState: HerdrAgentState?

    public init(
        id: String,
        label: String,
        cwd: String,
        panes: [HerdrPane] = [],
        paneCount: Int = 0,
        tabCount: Int = 0,
        activeTabID: String? = nil,
        agentState: HerdrAgentState? = nil
    ) {
        self.id = id
        self.label = label
        self.cwd = cwd
        self.panes = panes
        self.paneCount = paneCount == 0 ? panes.count : paneCount
        self.tabCount = tabCount
        self.activeTabID = activeTabID
        self.agentState = agentState
    }
}

extension HerdrWorkspace: Codable {
    private enum CodingKeys: String, CodingKey {
        case id
        case workspaceID = "workspace_id"
        case label
        case name
        case title
        case cwd
        case workingDirectory = "working_directory"
        case path
        case panes
        case paneCount = "pane_count"
        case tabCount = "tab_count"
        case activeTabID = "active_tab_id"
        case agentStatus = "agent_status"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = (try? container.decodeIfPresent(String.self, forKey: .id))
            ?? (try? container.decodeIfPresent(String.self, forKey: .workspaceID))
        else {
            throw DecodingError.keyNotFound(
                CodingKeys.id,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing workspace ID")
            )
        }
        self.id = id
        self.label = (try? container.decodeIfPresent(String.self, forKey: .label)) ??
                     (try? container.decodeIfPresent(String.self, forKey: .name)) ??
                     (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        self.cwd = (try? container.decodeIfPresent(String.self, forKey: .cwd)) ??
                   (try? container.decodeIfPresent(String.self, forKey: .workingDirectory)) ??
                   (try? container.decodeIfPresent(String.self, forKey: .path)) ?? ""
        self.panes = (try? container.decodeIfPresent([HerdrPane].self, forKey: .panes)) ?? []
        self.paneCount = (try? container.decodeIfPresent(Int.self, forKey: .paneCount)) ?? self.panes.count
        self.tabCount = (try? container.decodeIfPresent(Int.self, forKey: .tabCount)) ?? 0
        self.activeTabID = try? container.decodeIfPresent(String.self, forKey: .activeTabID)
        self.agentState = try? container.decodeIfPresent(HerdrAgentState.self, forKey: .agentStatus)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(label, forKey: .label)
        try container.encode(cwd, forKey: .cwd)
        try container.encode(panes, forKey: .panes)
        try container.encode(paneCount, forKey: .paneCount)
        try container.encode(tabCount, forKey: .tabCount)
        try container.encodeIfPresent(activeTabID, forKey: .activeTabID)
        try container.encodeIfPresent(agentState, forKey: .agentStatus)
    }
}

// MARK: - Herdr Availability

public enum HerdrAvailability: Equatable, Hashable, Sendable, Codable {
    case available(version: String)
    case unavailable(reason: String)

    public var isAvailable: Bool {
        switch self {
        case .available: return true
        case .unavailable: return false
        }
    }

    public var version: String? {
        switch self {
        case .available(let v): return v
        case .unavailable: return nil
        }
    }

    public var unavailableReason: String? {
        switch self {
        case .available: return nil
        case .unavailable(let reason): return reason
        }
    }

    public var capability: CapabilityAvailability {
        switch self {
        case .available:
            return .available
        case .unavailable(let reason):
            return .unavailable(reason: reason)
        }
    }

    public static func parse(output: String, exitCode: Int32 = 0) -> HerdrAvailability {
        guard exitCode == 0 else {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .unavailable(reason: trimmed.isEmpty ? "herdr process exited with code \(exitCode)" : trimmed)
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .unavailable(reason: "Empty probe output")
        }
        return .available(version: trimmed)
    }

    public static func parse(result: SSHCommandResult) -> HerdrAvailability {
        if result.isSuccess {
            return parse(output: result.stdout, exitCode: result.exitCode)
        } else {
            let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let out = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = !err.isEmpty ? err : (!out.isEmpty ? out : "herdr probe failed with code \(result.exitCode)")
            return .unavailable(reason: reason)
        }
    }
}

// MARK: - Herdr Session Target

/// Identifies one Herdr context without conflating it with Shh's SSH runtime.
/// Herdr resource IDs remain opaque strings and are scoped to this context.
public struct HerdrTargetContext: Codable, Equatable, Hashable, Sendable {
    private static let safeSessionNameScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
    )
    private static let safeIdentifierScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:@+/"
    )

    public let sshSessionID: UUID
    public let herdrSessionName: String?
    public let workspaceID: String?
    public let paneID: String?

    public init(
        sshSessionID: UUID,
        herdrSessionName: String? = nil,
        workspaceID: String? = nil,
        paneID: String? = nil
    ) {
        self.sshSessionID = sshSessionID
        self.herdrSessionName = Self.validatedName(herdrSessionName)
        self.workspaceID = Self.validatedID(workspaceID)
        self.paneID = Self.validatedID(paneID)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let sshSessionID = try container.decode(UUID.self, forKey: .sshSessionID)
        let rawSessionName = try container.decodeIfPresent(String.self, forKey: .herdrSessionName)
        let rawWorkspaceID = try container.decodeIfPresent(String.self, forKey: .workspaceID)
        let rawPaneID = try container.decodeIfPresent(String.self, forKey: .paneID)
        self.init(
            sshSessionID: sshSessionID,
            herdrSessionName: rawSessionName,
            workspaceID: rawWorkspaceID,
            paneID: rawPaneID
        )
    }

    /// Herdr 0.9.5 session names allow only ASCII letters, digits, '.', '_', and '-' (including leading '.' or '-').
    public static func isSafeSessionName(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 256 else { return false }
        return value.unicodeScalars.allSatisfy { safeSessionNameScalars.contains($0) }
    }

    /// Escape-free allowlist for remote-provided Herdr identifiers across POSIX shells and fish.
    public static func isSafeIdentifier(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 256 else { return false }
        return trimmed.unicodeScalars.allSatisfy { safeIdentifierScalars.contains($0) }
    }

    private static func validatedName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeSessionName(trimmed) else { return nil }
        return trimmed
    }

    private static func validatedID(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeIdentifier(trimmed) else { return nil }
        return trimmed
    }
}

public struct HerdrSessionDescriptor: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let name: String
    public let isDefault: Bool
    public let isRunning: Bool

    public var id: String { name }

    public init(name: String, isDefault: Bool = false, isRunning: Bool = false) {
        self.name = name
        self.isDefault = isDefault
        self.isRunning = isRunning
    }
}

// MARK: - Herdr Executable Discovery

public enum HerdrExecutableDiscovery {
    public static let beginSentinel = "__SHH_HERDR_DISCOVERY_BEGIN_4C9E2A__"
    public static let endSentinel = "__SHH_HERDR_DISCOVERY_END_4C9E2A__"
    public static let loginPathCommand = #"/bin/sh -lc 'echo "\#(beginSentinel)"; case "$SHELL" in */fish|fish) echo "\#(endSentinel)"; exit 0;; */zsh) lookup="whence -p herdr";; */bash) lookup="type -P herdr";; *) lookup="command -v herdr";; esac; login_output=$("$SHELL" -lc "echo __SHH_HERDR_LOGIN_BEGIN__; $lookup; echo __SHH_HERDR_LOGIN_END__" 2>/dev/null || true); p=$(printf "%s\n" "$login_output" | { state=0; candidate=""; lines=0; count=0; bad=0; while IFS= read -r line; do if [ "$line" = "__SHH_HERDR_LOGIN_BEGIN__" ]; then if [ "$state" -ne 0 ] || [ "$count" -ne 0 ]; then bad=1; fi; state=1; elif [ "$line" = "__SHH_HERDR_LOGIN_END__" ]; then if [ "$state" -ne 1 ]; then bad=1; fi; state=0; count=$((count + 1)); elif [ "$state" -eq 1 ]; then lines=$((lines + 1)); if [ "$lines" -eq 1 ]; then candidate="$line"; else bad=1; fi; fi; done; if [ "$bad" -eq 0 ] && [ "$state" -eq 0 ] && [ "$count" -eq 1 ] && [ "$lines" -eq 1 ] && [ -n "$candidate" ]; then printf "%s\n" "$candidate"; fi; }); case "$p" in /*) [ -f "$p" ] && [ -x "$p" ] || p="" ;; *) p="" ;; esac; if [ -z "$p" ]; then for d in "$HOME/.local/bin" "$HOME/bin" "$HOME/.cargo/bin" "/opt/homebrew/bin" "/usr/local/bin" "/usr/bin"; do if [ -f "$d/herdr" ] && [ -x "$d/herdr" ]; then p="$d/herdr"; break; fi; done; fi; if [ -n "$p" ]; then echo "$p"; fi; echo "\#(endSentinel)"'"#

    public static func parseExecutablePath(result: SSHCommandResult) -> String? {
        guard result.exitCode == 0 else {
            return nil
        }
        let lines = result.stdout
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
        let beginIndices = lines.indices.filter { lines[$0] == beginSentinel }
        let endIndices = lines.indices.filter { lines[$0] == endSentinel }
        guard beginIndices.count == 1,
              endIndices.count == 1,
              let beginIndex = beginIndices.first,
              let endIndex = endIndices.first,
              endIndex == beginIndex + 2 else {
            return nil
        }
        let candidate = lines[beginIndex + 1]
        return isSafeHerdrExecutablePath(candidate) ? candidate : nil
    }

    public static func isSafeHerdrExecutablePath(_ path: String) -> Bool {
        guard TmuxExecutableDiscovery.isSafeAbsolutePath(path),
              path.unicodeScalars.allSatisfy({
                  (CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-")
                      .contains($0))
              }) else { return false }
        return path.split(separator: "/").last.map(String.init) == "herdr"
    }
}

// MARK: - Herdr Command Templates

public enum HerdrCommand: Hashable, Sendable {
    case base
    case remoteLaunch(workbox: String)
    case workspaceCreate(cwd: String, label: String)
    case workspaceFocus(id: String)
    case tabCreate(label: String)
    case paneSplit(pane: String, direction: String = "right")
    case paneRun(pane: String, command: String)
    case paneRead(pane: String, source: String = "recent-unwrapped")
    case waitAgentStatus(pane: String? = nil, status: String? = nil)
    case workspaceList(format: String = "json")
    case paneList(workspace: String? = nil, format: String = "json")
    case status(format: String = "json")
    case sessionList
    case version

    public static let defaultBinary: String = "herdr"
    public static let probe: String = "herdr --version"

    public static func probe(executable: String = defaultBinary) -> String {
        HerdrCommand.version.renderedCommand(executable: executable)
    }

    public func renderedCommand(
        for context: HerdrTargetContext? = nil,
        executable: String = defaultBinary
    ) -> String {
        let command = renderedCommand
        let binary: String
        if executable == Self.defaultBinary {
            binary = Self.defaultBinary
        } else if HerdrExecutableDiscovery.isSafeHerdrExecutablePath(executable) {
            binary = ShellQuoting.quote(executable)
        } else {
            binary = Self.defaultBinary
        }
        let sessionFlag = (self == .version ? nil : context?.herdrSessionName)
            .flatMap { HerdrTargetContext.isSafeSessionName($0) ? $0 : nil }
            .map { " --session \(ShellQuoting.quote($0))" } ?? ""
        guard binary != Self.defaultBinary || !sessionFlag.isEmpty else { return command }
        return binary + sessionFlag + command.dropFirst(Self.defaultBinary.count)
    }

    public func validatedCommand(
        for context: HerdrTargetContext? = nil,
        executable: String = defaultBinary
    ) throws -> String {
        if executable != Self.defaultBinary,
            !HerdrExecutableDiscovery.isSafeHerdrExecutablePath(executable)
        {
            throw MultiplexerControlError.invalidIdentifier(executable)
        }
        if self != .version, let sessionName = context?.herdrSessionName,
            !HerdrTargetContext.isSafeSessionName(sessionName)
        {
            throw MultiplexerControlError.invalidIdentifier(sessionName)
        }
        switch self {
        case .workspaceFocus(let id):
            guard id == id.trimmingCharacters(in: .whitespacesAndNewlines),
                !id.hasPrefix("-"), HerdrTargetContext.isSafeIdentifier(id)
            else {
                throw MultiplexerControlError.invalidIdentifier(id)
            }
        case .paneSplit(let pane, let direction):
            if !pane.isEmpty, !HerdrTargetContext.isSafeIdentifier(pane) {
                throw MultiplexerControlError.invalidIdentifier(pane)
            }
            guard HerdrTargetContext.isSafeIdentifier(direction) else {
                throw MultiplexerControlError.invalidIdentifier(direction)
            }
        case .paneRun(let pane, _):
            if !pane.isEmpty, !HerdrTargetContext.isSafeIdentifier(pane) {
                throw MultiplexerControlError.invalidIdentifier(pane)
            }
        case .paneRead(let pane, let source):
            if !pane.isEmpty, !HerdrTargetContext.isSafeIdentifier(pane) {
                throw MultiplexerControlError.invalidIdentifier(pane)
            }
            guard HerdrTargetContext.isSafeIdentifier(source) else {
                throw MultiplexerControlError.invalidIdentifier(source)
            }
        case .waitAgentStatus(let pane, let status):
            if let pane, !pane.isEmpty, !HerdrTargetContext.isSafeIdentifier(pane) {
                throw MultiplexerControlError.invalidIdentifier(pane)
            }
            if let status, !status.isEmpty, !HerdrTargetContext.isSafeIdentifier(status) {
                throw MultiplexerControlError.invalidIdentifier(status)
            }
        case .paneList(let workspace, _):
            if let workspace, !workspace.isEmpty, !HerdrTargetContext.isSafeIdentifier(workspace) {
                throw MultiplexerControlError.invalidIdentifier(workspace)
            }
        default:
            break
        }
        return renderedCommand(for: context, executable: executable)
    }
    public static var waitAgentStatus: HerdrCommand { .waitAgentStatus() }

    public static func remote(host: String) -> HerdrCommand {
        .remoteLaunch(workbox: host)
    }

    public static func workspaceCreate(name: String) -> HerdrCommand {
        .workspaceCreate(cwd: ".", label: name)
    }

    public static func tabCreate(name: String) -> HerdrCommand {
        .tabCreate(label: name)
    }

    public static func paneSplit(direction: String) -> HerdrCommand {
        .paneSplit(pane: "", direction: direction)
    }

    public static func paneRun(command: String) -> HerdrCommand {
        .paneRun(pane: "", command: command)
    }

    public static var paneRead: HerdrCommand {
        .paneRead(pane: "")
    }

    public var renderedCommand: String {
        switch self {
        case .base:
            return "herdr"
        case .remoteLaunch(let workbox):
            return "herdr --remote \(ShellQuoting.quote(workbox))"
        case .workspaceCreate(let cwd, let label):
            return "herdr workspace create --cwd \(ShellQuoting.quote(cwd)) --label \(ShellQuoting.quote(label))"
        case .workspaceFocus(let id):
            return "herdr workspace focus \(ShellQuoting.quote(id))"
        case .tabCreate(let label):
            return "herdr tab create --label \(ShellQuoting.quote(label))"
        case .paneSplit(let pane, let direction):
            if pane.isEmpty {
                return "herdr pane split \(ShellQuoting.quote(direction))"
            }
            return "herdr pane split \(ShellQuoting.quote(pane)) --direction \(ShellQuoting.quote(direction))"
        case .paneRun(let pane, let command):
            if pane.isEmpty {
                return "herdr pane run \(ShellQuoting.quote(command))"
            }
            return "herdr pane run \(ShellQuoting.quote(pane)) \(ShellQuoting.quote(command))"
        case .paneRead(let pane, let source):
            if pane.isEmpty {
                return "herdr pane read"
            }
            return "herdr pane read \(ShellQuoting.quote(pane)) --source \(ShellQuoting.quote(source))"
        case .waitAgentStatus(let pane, let status):
            if let pane = pane, !pane.isEmpty {
                if let status = status, !status.isEmpty {
                    return "herdr wait agent-status \(ShellQuoting.quote(pane)) --status \(ShellQuoting.quote(status))"
                } else {
                    return "herdr wait agent-status \(ShellQuoting.quote(pane))"
                }
            } else if let status = status, !status.isEmpty {
                return "herdr wait agent-status --status \(ShellQuoting.quote(status))"
            } else {
                return "herdr wait agent-status"
            }
        case .workspaceList:
            return "herdr workspace list"
        case .paneList(let workspace, _):
            if let workspace = workspace, !workspace.isEmpty {
                return "herdr pane list --workspace \(ShellQuoting.quote(workspace))"
            }
            return "herdr pane list"
        case .status:
            return "herdr status --json"
        case .sessionList:
            return "herdr session list --json"
        case .version:
            return "herdr --version"
        }
    }
}

// MARK: - Herdr Parser Errors

public enum HerdrParseError: Error, Equatable, Sendable, LocalizedError {
    case emptyOutput
    case invalidJSON(String)
    case missingRequiredField(String)
    case invalidState(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyOutput:
            return "Herdr command output was empty."
        case .invalidJSON(let message):
            return "Failed to parse Herdr JSON: \(message)"
        case .missingRequiredField(let field):
            return "Missing required field '\(field)' in Herdr output."
        case .invalidState(let state):
            return "Unknown or invalid Herdr agent state: '\(state)'"
        case .executionFailed(let message):
            return "Herdr command failed: \(message)"
        }
    }
}

// MARK: - Herdr Output Parser

public enum HerdrOutputParser: Sendable {
    private static var jsonDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) {
                if let date = ISO8601DateFormatter().date(from: string) {
                    return date
                }
                let isoFractional = ISO8601DateFormatter()
                isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = isoFractional.date(from: string) {
                    return date
                }
            } else if let timestamp = try? container.decode(Double.self) {
                return Date(timeIntervalSince1970: timestamp)
            }
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid date format")
            )
        }
        return decoder
    }

    private struct WorkspacesWrapper: Decodable {
        let workspaces: [HerdrWorkspace]
    }

    private struct PanesWrapper: Decodable {
        let panes: [HerdrPane]
    }

    private struct CommandEnvelope<Result: Decodable>: Decodable {
        let result: Result
    }

    private struct WorkspaceListResult: Decodable {
        let workspaces: [HerdrWorkspace]
    }

    private struct PaneListResult: Decodable {
        let panes: [HerdrPane]
    }

    private struct SessionListResult: Decodable {
        let sessions: [SessionListRecord]
    }

    private struct SessionListRecord: Decodable {
        let name: String
        let `default`: Bool?
        let running: Bool?

        enum CodingKeys: String, CodingKey {
            case name
            case id
            case `default`
            case running
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            guard let decodedName = (try? container.decodeIfPresent(String.self, forKey: .name))
                ?? (try? container.decodeIfPresent(String.self, forKey: .id))
            else {
                throw DecodingError.keyNotFound(
                    CodingKeys.name,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Missing session name")
                )
            }
            name = decodedName
            `default` = try container.decodeIfPresent(Bool.self, forKey: .default)
            running = try container.decodeIfPresent(Bool.self, forKey: .running)
        }
    }

    private struct SessionListEnvelope: Decodable {
        let result: SessionListResultEnvelope
    }

    private struct SessionListResultEnvelope: Decodable {
        let sessions: [SessionListRecord]
    }

    private struct RecentUnwrappedWrapper: Decodable {
        let output: String?
        let text: String?
        let content: String?
        let lines: [String]?
    }

    private struct RecentUnwrappedEnvelope: Decodable {
        let result: RecentUnwrappedWrapper
    }

    /// Strips ANSI escape sequences from text.
    /// Never scrape terminal colors to infer state. State is determined strictly from
    /// structured output tokens or JSON fields.
    public static func stripANSIEscapes(_ text: String) -> String {
        text.replacingOccurrences(
            of: "\\x1B\\[[0-?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )
    }

    public static func parseWorkspaces(from output: String) throws -> [HerdrWorkspace] {
        let clean = stripANSIEscapes(output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw HerdrParseError.emptyOutput }
        let data = Data(clean.utf8)

        if let list = try? jsonDecoder.decode([HerdrWorkspace].self, from: data) {
            return list
        }
        if let envelope = try? jsonDecoder.decode(CommandEnvelope<WorkspaceListResult>.self, from: data) {
            return envelope.result.workspaces
        }
        if let wrapped = try? jsonDecoder.decode(WorkspacesWrapper.self, from: data) {
            return wrapped.workspaces
        }
        if let single = try? jsonDecoder.decode(HerdrWorkspace.self, from: data) {
            return [single]
        }

        throw HerdrParseError.invalidJSON("Could not decode workspaces from output")
    }

    public static func parseWorkspace(from output: String) throws -> HerdrWorkspace {
        let clean = stripANSIEscapes(output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw HerdrParseError.emptyOutput }
        let data = Data(clean.utf8)

        if let single = try? jsonDecoder.decode(HerdrWorkspace.self, from: data) {
            return single
        }
        if let list = try? jsonDecoder.decode([HerdrWorkspace].self, from: data), let first = list.first {
            return first
        }
        if let wrapped = try? jsonDecoder.decode(WorkspacesWrapper.self, from: data), let first = wrapped.workspaces.first {
            return first
        }

        throw HerdrParseError.invalidJSON("Could not decode workspace from output")
    }

    public static func parsePanes(from output: String) throws -> [HerdrPane] {
        let clean = stripANSIEscapes(output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw HerdrParseError.emptyOutput }
        let data = Data(clean.utf8)

        if let list = try? jsonDecoder.decode([HerdrPane].self, from: data) {
            return list
        }
        if let envelope = try? jsonDecoder.decode(CommandEnvelope<PaneListResult>.self, from: data) {
            return envelope.result.panes
        }
        if let wrapped = try? jsonDecoder.decode(PanesWrapper.self, from: data) {
            return wrapped.panes
        }
        if let single = try? jsonDecoder.decode(HerdrPane.self, from: data) {
            return [single]
        }

        throw HerdrParseError.invalidJSON("Could not decode panes from output")
    }

    public static func parsePane(from output: String) throws -> HerdrPane {
        let clean = stripANSIEscapes(output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw HerdrParseError.emptyOutput }
        let data = Data(clean.utf8)

        if let single = try? jsonDecoder.decode(HerdrPane.self, from: data) {
            return single
        }
        if let list = try? jsonDecoder.decode([HerdrPane].self, from: data), let first = list.first {
            return first
        }
        if let wrapped = try? jsonDecoder.decode(PanesWrapper.self, from: data), let first = wrapped.panes.first {
            return first
        }

        throw HerdrParseError.invalidJSON("Could not decode pane from output")
    }

    public static func parseSessions(from output: String) throws -> [HerdrSessionDescriptor] {
        let clean = stripANSIEscapes(output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw HerdrParseError.emptyOutput }
        let data = Data(clean.utf8)
        if let records = try? jsonDecoder.decode([SessionListRecord].self, from: data) {
            return records.map { HerdrSessionDescriptor(name: $0.name, isDefault: $0.default ?? false, isRunning: $0.running ?? false) }
        }
        if let wrapped = try? jsonDecoder.decode(SessionListResult.self, from: data) {
            return wrapped.sessions.map {
                HerdrSessionDescriptor(
                    name: $0.name, isDefault: $0.default ?? false, isRunning: $0.running ?? false)
            }
        }
        if let envelope = try? jsonDecoder.decode(SessionListEnvelope.self, from: data) {
            return envelope.result.sessions.map { HerdrSessionDescriptor(name: $0.name, isDefault: $0.default ?? false, isRunning: $0.running ?? false) }
        }
        throw HerdrParseError.invalidJSON("Could not decode Herdr sessions from output")
    }

    public static func parseAgentState(from output: String) throws -> HerdrAgentState {
        let clean = stripANSIEscapes(output).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw HerdrParseError.emptyOutput }
        let data = Data(clean.utf8)

        if let state = try? jsonDecoder.decode(HerdrAgentState.self, from: data) {
            return state
        }
        if let pane = try? jsonDecoder.decode(HerdrPane.self, from: data) {
            return pane.agentState
        }

        let lower = clean.lowercased()
        if lower == "idle" {
            return .idle
        }
        if lower == "working" || lower == "running" || lower == "active" {
            return .working
        }
        if lower == "completed" || lower == "done" || lower == "success" || lower == "finished" {
            return .completed(summary: "")
        }
        if lower.hasPrefix("completed:") || lower.hasPrefix("completed -") || lower.hasPrefix("done:") || lower.hasPrefix("done -") {
            let prefixLen: Int
            if lower.hasPrefix("done:") { prefixLen = 5 }
            else if lower.hasPrefix("done -") { prefixLen = 6 }
            else if lower.hasPrefix("completed:") { prefixLen = 10 }
            else { prefixLen = 11 }
            let summary = clean.dropFirst(prefixLen).trimmingCharacters(in: .whitespacesAndNewlines)
            return .completed(summary: summary)
        }
        if lower == "blocked" || lower == "waiting" {
            return .blocked(reason: "")
        }
        if lower.hasPrefix("blocked:") || lower.hasPrefix("blocked -") || lower.hasPrefix("waiting:") || lower.hasPrefix("waiting -") {
            let prefixLen: Int
            if lower.hasPrefix("blocked:") { prefixLen = 8 }
            else if lower.hasPrefix("blocked -") { prefixLen = 9 }
            else if lower.hasPrefix("waiting:") { prefixLen = 8 }
            else { prefixLen = 9 }
            let reason = clean.dropFirst(prefixLen).trimmingCharacters(in: .whitespacesAndNewlines)
            return .blocked(reason: reason)
        }

        throw HerdrParseError.invalidState(clean)
    }

    public static func parseRecentUnwrapped(from output: String) -> String {
        let clean = stripANSIEscapes(output)
        let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }

        if trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
           let data = trimmed.data(using: .utf8),
           let wrapper = try? JSONDecoder().decode(RecentUnwrappedWrapper.self, from: data) {
            if let out = wrapper.output { return out.replacingOccurrences(of: "\r\n", with: "\n") }
            if let text = wrapper.text { return text.replacingOccurrences(of: "\r\n", with: "\n") }
            if let content = wrapper.content { return content.replacingOccurrences(of: "\r\n", with: "\n") }
            if let lines = wrapper.lines { return lines.map { $0.replacingOccurrences(of: "\r\n", with: "\n") }.joined(separator: "\n") }
        }
        if trimmed.hasPrefix("{") ,
           let data = trimmed.data(using: .utf8),
           let envelope = try? JSONDecoder().decode(RecentUnwrappedEnvelope.self, from: data) {
            let wrapper = envelope.result
            if let out = wrapper.output { return out.replacingOccurrences(of: "\r\n", with: "\n") }
            if let text = wrapper.text { return text.replacingOccurrences(of: "\r\n", with: "\n") }
            if let content = wrapper.content { return content.replacingOccurrences(of: "\r\n", with: "\n") }
            if let lines = wrapper.lines { return lines.joined(separator: "\n") }
        }

        return clean.replacingOccurrences(of: "\r\n", with: "\n")
    }
}
