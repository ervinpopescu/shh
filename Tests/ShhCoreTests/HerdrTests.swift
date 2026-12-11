import Darwin
import Foundation
import XCTest
@testable import ShhCore

final class HerdrTests: XCTestCase {

    // MARK: - 1. HerdrAgentState Domain Model Tests

    func testAgentStatePropertiesAndPredicates() {
        let idle = HerdrAgentState.idle
        XCTAssertTrue(idle.isIdle)
        XCTAssertFalse(idle.isWorking)
        XCTAssertFalse(idle.isBlocked)
        XCTAssertFalse(idle.isCompleted)
        XCTAssertEqual(idle.statusName, "idle")
        XCTAssertNil(idle.blockedReason)
        XCTAssertNil(idle.completedSummary)

        let working = HerdrAgentState.working
        XCTAssertFalse(working.isIdle)
        XCTAssertTrue(working.isWorking)
        XCTAssertFalse(working.isBlocked)
        XCTAssertFalse(working.isCompleted)
        XCTAssertEqual(working.statusName, "working")
        XCTAssertNil(working.blockedReason)
        XCTAssertNil(working.completedSummary)

        let blocked = HerdrAgentState.blocked(reason: "Waiting for human approval")
        XCTAssertFalse(blocked.isIdle)
        XCTAssertFalse(blocked.isWorking)
        XCTAssertTrue(blocked.isBlocked)
        XCTAssertFalse(blocked.isCompleted)
        XCTAssertEqual(blocked.statusName, "blocked")
        XCTAssertEqual(blocked.blockedReason, "Waiting for human approval")
        XCTAssertNil(blocked.completedSummary)

        let completed = HerdrAgentState.completed(summary: "All 42 tests passed")
        XCTAssertFalse(completed.isIdle)
        XCTAssertFalse(completed.isWorking)
        XCTAssertFalse(completed.isBlocked)
        XCTAssertTrue(completed.isCompleted)
        XCTAssertEqual(completed.statusName, "completed")
        XCTAssertNil(completed.blockedReason)
        XCTAssertEqual(completed.completedSummary, "All 42 tests passed")
    }

    func testAgentStateCodableRoundTrip() throws {
        let states: [HerdrAgentState] = [
            .idle,
            .working,
            .blocked(reason: "Needs token"),
            .completed(summary: "Build green")
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for state in states {
            let data = try encoder.encode(state)
            let decoded = try decoder.decode(HerdrAgentState.self, from: data)
            XCTAssertEqual(decoded, state)
        }
    }

    func testAgentStateFlexibleDecoding() throws {
        let decoder = JSONDecoder()

        // Single string decoding
        let idleFromString = try decoder.decode(HerdrAgentState.self, from: Data("\"idle\"".utf8))
        XCTAssertEqual(idleFromString, .idle)

        let workingFromString = try decoder.decode(HerdrAgentState.self, from: Data("\"working\"".utf8))
        XCTAssertEqual(workingFromString, .working)

        let blockedFromString = try decoder.decode(HerdrAgentState.self, from: Data("\"blocked: DB locked\"".utf8))
        XCTAssertEqual(blockedFromString, .blocked(reason: "DB locked"))

        let completedFromString = try decoder.decode(HerdrAgentState.self, from: Data("\"completed: done\"".utf8))
        XCTAssertEqual(completedFromString, .completed(summary: "done"))

        // Alternative key decoding (e.g. "state" and "message")
        let altBlockedJSON = "{\"state\": \"blocked\", \"message\": \"Waiting on network\"}"
        let altBlocked = try decoder.decode(HerdrAgentState.self, from: Data(altBlockedJSON.utf8))
        XCTAssertEqual(altBlocked, .blocked(reason: "Waiting on network"))

        let altCompletedJSON = "{\"state\": \"completed\", \"message\": \"Finished in 2s\"}"
        let altCompleted = try decoder.decode(HerdrAgentState.self, from: Data(altCompletedJSON.utf8))
        XCTAssertEqual(altCompleted, .completed(summary: "Finished in 2s"))
    }

    // MARK: - 2. HerdrPane and HerdrWorkspace Models

    func testHerdrPanePropertiesAndCodable() throws {
        let timestamp = Date(timeIntervalSince1970: 1700000000)
        let pane = HerdrPane(
            id: "pane-1",
            label: "editor",
            agentState: .blocked(reason: "Needs write permission"),
            currentCommand: "vim /etc/hosts",
            lastActivity: timestamp
        )

        XCTAssertEqual(pane.id, "pane-1")
        XCTAssertEqual(pane.label, "editor")
        XCTAssertEqual(pane.agentState, .blocked(reason: "Needs write permission"))
        XCTAssertEqual(pane.currentCommand, "vim /etc/hosts")
        XCTAssertEqual(pane.lastActivity, timestamp)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(pane)
        let decoded = try decoder.decode(HerdrPane.self, from: data)

        XCTAssertEqual(decoded.id, pane.id)
        XCTAssertEqual(decoded.label, pane.label)
        XCTAssertEqual(decoded.agentState, pane.agentState)
        XCTAssertEqual(decoded.currentCommand, pane.currentCommand)
    }

    func testHerdrWorkspaceWithFourStates() throws {
        let now = Date(timeIntervalSince1970: 1700000000)
        let p1 = HerdrPane(id: "p1", label: "idle-pane", agentState: .idle, currentCommand: nil, lastActivity: now)
        let p2 = HerdrPane(id: "p2", label: "work-pane", agentState: .working, currentCommand: "cargo build", lastActivity: now)
        let p3 = HerdrPane(id: "p3", label: "block-pane", agentState: .blocked(reason: "OAuth prompt"), currentCommand: "gh auth login", lastActivity: now)
        let p4 = HerdrPane(id: "p4", label: "done-pane", agentState: .completed(summary: "0 failures"), currentCommand: "cargo test", lastActivity: now)

        let workspace = HerdrWorkspace(
            id: "ws-1",
            label: "core-dev",
            cwd: "/home/user/project",
            panes: [p1, p2, p3, p4]
        )

        XCTAssertEqual(workspace.id, "ws-1")
        XCTAssertEqual(workspace.label, "core-dev")
        XCTAssertEqual(workspace.cwd, "/home/user/project")
        XCTAssertEqual(workspace.panes.count, 4)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(workspace)
        let decoded = try decoder.decode(HerdrWorkspace.self, from: data)

        XCTAssertEqual(decoded.id, workspace.id)
        XCTAssertEqual(decoded.label, workspace.label)
        XCTAssertEqual(decoded.cwd, workspace.cwd)
        XCTAssertEqual(decoded.panes.count, 4)
        XCTAssertEqual(decoded.panes[0].agentState, .idle)
        XCTAssertEqual(decoded.panes[1].agentState, .working)
        XCTAssertEqual(decoded.panes[2].agentState, .blocked(reason: "OAuth prompt"))
        XCTAssertEqual(decoded.panes[3].agentState, .completed(summary: "0 failures"))
    }

    // MARK: - 3. HerdrAvailability Model Tests

    func testHerdrAvailability() {
        let avail = HerdrAvailability.available(version: "herdr 0.1.0")
        XCTAssertTrue(avail.isAvailable)
        XCTAssertEqual(avail.version, "herdr 0.1.0")
        XCTAssertNil(avail.unavailableReason)
        XCTAssertEqual(avail.capability, .available)

        let unavail = HerdrAvailability.unavailable(reason: "herdr: command not found")
        XCTAssertFalse(unavail.isAvailable)
        XCTAssertNil(unavail.version)
        XCTAssertEqual(unavail.unavailableReason, "herdr: command not found")
        XCTAssertEqual(unavail.capability, .unavailable(reason: "herdr: command not found"))

        // Parsing from command output and exit code
        let parsedAvail = HerdrAvailability.parse(output: "herdr 0.2.1\n", exitCode: 0)
        XCTAssertEqual(parsedAvail, .available(version: "herdr 0.2.1"))

        let parsedEmpty = HerdrAvailability.parse(output: "   \n", exitCode: 0)
        XCTAssertEqual(parsedEmpty, .unavailable(reason: "Empty probe output"))

        let parsedError = HerdrAvailability.parse(output: "not found\n", exitCode: 127)
        XCTAssertEqual(parsedError, .unavailable(reason: "not found"))

        // Parsing from SSHCommandResult
        let successResult = SSHCommandResult(exitCode: 0, stdout: "herdr 0.3.0\n")
        XCTAssertEqual(HerdrAvailability.parse(result: successResult), .available(version: "herdr 0.3.0"))

        let failResult = SSHCommandResult(exitCode: 1, stdout: "", stderr: "permission denied")
        XCTAssertEqual(HerdrAvailability.parse(result: failResult), .unavailable(reason: "permission denied"))
    }

    // MARK: - 4. HerdrCommand Templates

    func testHerdrCommandTemplates() {
        XCTAssertEqual(HerdrCommand.base.renderedCommand, "herdr")
        XCTAssertEqual(HerdrCommand.probe, "herdr --version")
        XCTAssertEqual(HerdrCommand.remote(host: "server1").renderedCommand, "herdr --remote 'server1'")
        XCTAssertEqual(HerdrCommand.remoteLaunch(workbox: "box").renderedCommand, "herdr --remote 'box'")

        XCTAssertEqual(
            HerdrCommand.workspaceCreate(cwd: "/var/www", label: "staging").renderedCommand,
            "herdr workspace create --cwd '/var/www' --label 'staging'"
        )
        XCTAssertEqual(
            HerdrCommand.tabCreate(label: "logs").renderedCommand,
            "herdr tab create --label 'logs'"
        )
        XCTAssertEqual(
            HerdrCommand.paneSplit(pane: "p1", direction: "right").renderedCommand,
            "herdr pane split 'p1' --direction 'right'"
        )
        XCTAssertEqual(
            HerdrCommand.paneRun(pane: "p1", command: "npm start").renderedCommand,
            "herdr pane run 'p1' 'npm start'"
        )
        XCTAssertEqual(
            HerdrCommand.paneRead(pane: "p1", source: "recent-unwrapped").renderedCommand,
            "herdr pane read 'p1' --source 'recent-unwrapped'"
        )
        XCTAssertEqual(
            HerdrCommand.waitAgentStatus(pane: "p1", status: "done").renderedCommand,
            "herdr wait agent-status 'p1' --status 'done'"
        )
        XCTAssertEqual(
            HerdrCommand.waitAgentStatus.renderedCommand,
            "herdr wait agent-status"
        )
        XCTAssertEqual(
            HerdrCommand.workspaceList().renderedCommand,
            "herdr workspace list"
        )
        XCTAssertEqual(
            HerdrCommand.paneList().renderedCommand,
            "herdr pane list"
        )
        XCTAssertEqual(
            HerdrCommand.paneList(workspace: "ws1").renderedCommand,
            "herdr pane list --workspace 'ws1'"
        )
        XCTAssertEqual(
            HerdrCommand.status().renderedCommand,
            "herdr status --json"
        )
        XCTAssertEqual(
            HerdrCommand.version.renderedCommand,
            "herdr --version"
        )
    }

    func testNamedHerdrSessionCommandsUseRootSelectorAndDefaultOmitsIt() {
        let sshID = UUID()
        let named = HerdrTargetContext(sshSessionID: sshID, herdrSessionName: "build-team")
        XCTAssertEqual(
            HerdrCommand.workspaceList().renderedCommand(for: named),
            "herdr --session 'build-team' workspace list"
        )
        XCTAssertEqual(
            HerdrCommand.paneRun(pane: "w1:p1", command: "echo 'ok'").renderedCommand(for: named),
            "herdr --session 'build-team' pane run 'w1:p1' 'echo '\\''ok'\\'''"
        )
        XCTAssertEqual(
            HerdrCommand.workspaceList().renderedCommand(for: HerdrTargetContext(sshSessionID: sshID)),
            "herdr workspace list"
        )
    }

    func testParseActualHerdrEnvelopeAndOpaqueSnakeCaseIDs() throws {
        let json = """
        {
          "id":"cli:workspace:list",
          "result":{"type":"workspace_list","workspaces":[
            {"workspace_id":"wN","label":"main","number":1,"pane_count":2,
             "tab_count":1,"active_tab_id":"wN:tN","agent_status":"idle"}
          ]}
        }
        """
        let workspaces = try HerdrOutputParser.parseWorkspaces(from: json)
        XCTAssertEqual(
            workspaces,
            [
                HerdrWorkspace(
                    id: "wN", label: "main", cwd: "", paneCount: 2, tabCount: 1,
                    activeTabID: "wN:tN", agentState: .idle
                )
            ]
        )

        let paneJSON = """
        {
          "id":"cli:pane:list",
          "result":{"type":"pane_list","panes":[
            {"pane_id":"wN:pN","workspace_id":"wN","agent_status":"working","tab_id":"wN:tN","terminal_id":"opaque"}
          ]}
        }
        """
        let panes = try HerdrOutputParser.parsePanes(from: paneJSON)
        XCTAssertEqual(panes.first?.id, "wN:pN")
        XCTAssertEqual(panes.first?.agentState, .working)
        XCTAssertEqual(panes.first?.workspaceID, "wN")
    }

    func testParseNamedHerdrSessionsEnvelope() throws {
        let json = """
        {"id":"cli:session:list","result":{"sessions":[{"name":"default","default":true,"running":true},{"name":"review","default":false,"running":false}]}}
        """
        XCTAssertEqual(
            try HerdrOutputParser.parseSessions(from: json),
            [
                HerdrSessionDescriptor(name: "default", isDefault: true, isRunning: true),
                HerdrSessionDescriptor(name: "review")
            ]
        )
    }

    func testParseNamedHerdrSessionsDirectResultUsesDefaultAndRunningFields() throws {
        let json = #"{"sessions":[{"name":"review","default":false,"running":true}]}"#
        XCTAssertEqual(
            try HerdrOutputParser.parseSessions(from: json),
            [HerdrSessionDescriptor(name: "review", isDefault: false, isRunning: true)]
        )
    }

    func testHerdrCommandQuotingSafety() {
        let maliciousLabel = "test'; rm -rf /; echo '"
        let command = HerdrCommand.workspaceCreate(cwd: "/home", label: maliciousLabel)
        XCTAssertTrue(command.renderedCommand.contains(ShellQuoting.quote(maliciousLabel)))
    }

    // MARK: - 5. HerdrOutputParser Tests

    func testParseWorkspacesJSON() throws {
        let json = """
        [
          {
            "id": "ws-1",
            "label": "primary",
            "cwd": "/src/shh",
            "panes": [
              {
                "id": "p-idle",
                "label": "shell",
                "agentState": { "status": "idle" },
                "currentCommand": null,
                "lastActivity": "2026-09-12T19:00:00Z"
              },
              {
                "id": "p-work",
                "label": "compiler",
                "agentState": { "status": "working" },
                "currentCommand": "swift build",
                "lastActivity": "2026-09-12T19:01:00Z"
              },
              {
                "id": "p-block",
                "label": "migration",
                "agentState": { "status": "blocked", "reason": "confirmation required" },
                "currentCommand": "migrate-db",
                "lastActivity": "2026-09-12T19:02:00Z"
              },
              {
                "id": "p-done",
                "label": "test",
                "agentState": { "status": "completed", "summary": "tests green" },
                "currentCommand": "swift test",
                "lastActivity": "2026-09-12T19:03:00Z"
              }
            ]
          }
        ]
        """

        let workspaces = try HerdrOutputParser.parseWorkspaces(from: json)
        XCTAssertEqual(workspaces.count, 1)
        XCTAssertEqual(workspaces[0].id, "ws-1")
        XCTAssertEqual(workspaces[0].label, "primary")
        XCTAssertEqual(workspaces[0].cwd, "/src/shh")
        XCTAssertEqual(workspaces[0].panes.count, 4)

        XCTAssertEqual(workspaces[0].panes[0].agentState, .idle)
        XCTAssertEqual(workspaces[0].panes[1].agentState, .working)
        XCTAssertEqual(workspaces[0].panes[2].agentState, .blocked(reason: "confirmation required"))
        XCTAssertEqual(workspaces[0].panes[3].agentState, .completed(summary: "tests green"))
    }

    func testParseWorkspacesWrappedObject() throws {
        let json = """
        {
          "workspaces": [
            {
              "id": "ws-2",
              "label": "backend",
              "cwd": "/tmp",
              "panes": []
            }
          ]
        }
        """

        let workspaces = try HerdrOutputParser.parseWorkspaces(from: json)
        XCTAssertEqual(workspaces.count, 1)
        XCTAssertEqual(workspaces[0].id, "ws-2")
    }

    func testParsePanesDirectAndWrapped() throws {
        let json = """
        [
          {
            "id": "p1",
            "label": "dev",
            "agentState": "working",
            "currentCommand": "go run main.go"
          }
        ]
        """
        let panes = try HerdrOutputParser.parsePanes(from: json)
        XCTAssertEqual(panes.count, 1)
        XCTAssertEqual(panes[0].id, "p1")
        XCTAssertEqual(panes[0].agentState, .working)
    }

    func testParseAgentStateNeverScrapesColors() throws {
        // Semantic structured string
        let state1 = try HerdrOutputParser.parseAgentState(from: "idle")
        XCTAssertEqual(state1, .idle)

        let state2 = try HerdrOutputParser.parseAgentState(from: "working")
        XCTAssertEqual(state2, .working)

        let state3 = try HerdrOutputParser.parseAgentState(from: "blocked: Need OAuth authorization")
        XCTAssertEqual(state3, .blocked(reason: "Need OAuth authorization"))

        let state4 = try HerdrOutputParser.parseAgentState(from: "completed: 100% build pass")
        XCTAssertEqual(state4, .completed(summary: "100% build pass"))

        // Even with ANSI color codes present, colors are stripped and semantic text is used
        let ansiState = try HerdrOutputParser.parseAgentState(from: "\u{001B}[32mcompleted: all passed\u{001B}[0m")
        XCTAssertEqual(ansiState, .completed(summary: "all passed"))

        // If arbitrary text with green color is passed, it fails to parse as state; NEVER guesses completed from color
        XCTAssertThrowsError(try HerdrOutputParser.parseAgentState(from: "\u{001B}[32munknown_message\u{001B}[0m")) { error in
            guard let parseErr = error as? HerdrParseError else {
                XCTFail("Expected HerdrParseError")
                return
            }
            XCTAssertEqual(parseErr, .invalidState("unknown_message"))
        }
    }

    func testParseRecentUnwrapped() {
        let raw = "Line 1\r\nLine 2\r\nLine 3\r\n"
        let parsed = HerdrOutputParser.parseRecentUnwrapped(from: raw)
        XCTAssertEqual(parsed, "Line 1\nLine 2\nLine 3\n")

        let jsonWrapper = "{\"output\": \"Unwrapped pane content\\r\\nSecond line\\r\\n\"}"
        let parsedJSON = HerdrOutputParser.parseRecentUnwrapped(from: jsonWrapper)
        XCTAssertEqual(parsedJSON, "Unwrapped pane content\nSecond line\n")

        let textWrapper = "{\"text\": \"Line A\\r\\nLine B\\r\\n\"}"
        let parsedText = HerdrOutputParser.parseRecentUnwrapped(from: textWrapper)
        XCTAssertEqual(parsedText, "Line A\nLine B\n")

        let contentWrapper = "{\"content\": \"Alpha\\r\\nBeta\\r\\n\"}"
        let parsedContent = HerdrOutputParser.parseRecentUnwrapped(from: contentWrapper)
        XCTAssertEqual(parsedContent, "Alpha\nBeta\n")

        let linesWrapper = "{\"lines\": [\"First\\r\\nsubline\", \"Second\"]}"
        let parsedLines = HerdrOutputParser.parseRecentUnwrapped(from: linesWrapper)
        XCTAssertEqual(parsedLines, "First\nsubline\nSecond")

        let envelope = "{\"id\":\"cli:pane:read\",\"result\":{\"output\":\"Nested\\r\\nline\\r\\n\"}}"
        XCTAssertEqual(
            HerdrOutputParser.parseRecentUnwrapped(from: envelope),
            "Nested\nline\n"
        )
    }

    func testHerdrParseErrorCases() {
        let empty = HerdrParseError.emptyOutput
        XCTAssertEqual(empty.errorDescription, "Herdr command output was empty.")

        let invalidJSON = HerdrParseError.invalidJSON("corrupt")
        XCTAssertEqual(invalidJSON.errorDescription, "Failed to parse Herdr JSON: corrupt")

        let missing = HerdrParseError.missingRequiredField("id")
        XCTAssertEqual(missing.errorDescription, "Missing required field 'id' in Herdr output.")

        let invalidState = HerdrParseError.invalidState("mysterious")
        XCTAssertEqual(invalidState.errorDescription, "Unknown or invalid Herdr agent state: 'mysterious'")

        let failed = HerdrParseError.executionFailed("pane exited with code 1")
        XCTAssertEqual(failed.errorDescription, "Herdr command failed: pane exited with code 1")
        XCTAssertEqual(failed, HerdrParseError.executionFailed("pane exited with code 1"))
    }

    // MARK: - 6. CommandPolicy Hardening Tests for Herdr

    func testCommandPolicyAllowsSafeHerdrQueries() {
        let policy = CommandPolicy()

        XCTAssertEqual(policy.classify("herdr --version"), .safe)
        XCTAssertEqual(policy.classify("herdr session list --json"), .safe)
        XCTAssertEqual(policy.classify("herdr session list --json > report.txt"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr session list\nrm -rf /"), .blocked)
        XCTAssertEqual(policy.classify("herdr session list\r\nrm -rf /"), .blocked)
        XCTAssertEqual(policy.classify("herdr -v"), .safe)
        XCTAssertEqual(policy.classify("herdr workspace list"), .safe)
        XCTAssertEqual(policy.classify("herdr workspace list"), .safe)
        XCTAssertEqual(policy.classify("herdr tab list"), .safe)
        XCTAssertEqual(policy.classify("herdr pane list"), .safe)
        XCTAssertEqual(policy.classify("herdr pane read p1 --source recent-unwrapped"), .safe)
        XCTAssertEqual(policy.classify("herdr wait agent-status p1 --status done"), .safe)
        XCTAssertEqual(policy.classify("herdr wait agent-status"), .safe)
        XCTAssertEqual(policy.classify("herdr agent list"), .safe)
        XCTAssertEqual(policy.classify("herdr agent status"), .safe)
        XCTAssertEqual(policy.classify("herdr status"), .safe)

        XCTAssertTrue(policy.canSend("herdr --version", approved: false))
        XCTAssertTrue(policy.canSend("herdr workspace list", approved: false))
        XCTAssertTrue(policy.canSend("herdr pane read p1 --source recent-unwrapped", approved: false))
    }

    func testCommandPolicyRequiresReviewForHerdrStateMutations() {
        let policy = CommandPolicy()

        XCTAssertEqual(policy.classify("herdr"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr --remote mybox"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr workspace create --cwd /app --label myapp"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr tab create --label logs"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr pane split p1 --direction right"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr pane run p1 'echo hello'"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr pane run p1 'git status'"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr session stop list"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr session delete list"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr session attach list"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr session ls"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr session list extra"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr --session list session stop"), .reviewRequired)
        XCTAssertEqual(policy.classify("herdr --session review session list"), .reviewRequired)
        XCTAssertFalse(policy.canSend("herdr session stop list", approved: false))
        XCTAssertFalse(policy.canSend("herdr session delete list", approved: false))
        XCTAssertTrue(policy.canSend("herdr session list", approved: false))
        XCTAssertTrue(policy.canSend("herdr session list --json", approved: false))

        // Without approval, reviewRequired commands cannot be sent
        XCTAssertFalse(policy.canSend("herdr workspace create --cwd /app --label myapp", approved: false))
        // With approval, reviewRequired commands can be sent
        XCTAssertTrue(policy.canSend("herdr workspace create --cwd /app --label myapp", approved: true))
        XCTAssertTrue(policy.canSend("herdr pane run p1 'echo hello'", approved: true))
    }

    func testCommandPolicyBlocksDestructiveHerdrPaneRun() {
        let policy = CommandPolicy()

        // rm -rf / inside pane run
        let rmBlock = "herdr pane run p1 'rm -rf /'"
        XCTAssertEqual(policy.classify(rmBlock), .blocked)
        XCTAssertEqual(policy.classify("herdr kill-server > report.txt"), .blocked)
        XCTAssertFalse(policy.canSend(rmBlock, approved: false))
        XCTAssertFalse(policy.canSend(rmBlock, approved: true), "Approval must never override blocked commands")

        // Critical system path deletion
        let rmSystem = "herdr pane run p1 'rm -rf /etc'"
        XCTAssertEqual(policy.classify(rmSystem), .blocked)
        XCTAssertFalse(policy.canSend(rmSystem, approved: true))

        // Disk wiping with dd
        let ddBlock = "herdr pane run p1 'dd if=/dev/zero of=/dev/sda'"
        XCTAssertEqual(policy.classify(ddBlock), .blocked)
        XCTAssertFalse(policy.canSend(ddBlock, approved: true))

        // Disk formatting
        let mkfsBlock = "herdr pane run p1 'mkfs.ext4 /dev/nvme0n1'"
        XCTAssertEqual(policy.classify(mkfsBlock), .blocked)
        XCTAssertFalse(policy.canSend(mkfsBlock, approved: true))

        // Fork bomb
        let forkBomb = "herdr pane run p1 ':(){ :|:& };:'"
        XCTAssertEqual(policy.classify(forkBomb), .blocked)
        XCTAssertFalse(policy.canSend(forkBomb, approved: true))

        // Compound command with destructive part
        let compound = "herdr pane run p1 'echo safe; rm -rf /'"
        XCTAssertEqual(policy.classify(compound), .blocked)
        XCTAssertFalse(policy.canSend(compound, approved: true))

        // Unquoted arguments inside pane run
        let unquoted = "herdr pane run p1 rm -rf /"
        XCTAssertEqual(policy.classify(unquoted), .blocked)
        XCTAssertFalse(policy.canSend(unquoted, approved: true))

        // Pane run with no pane id
        let noPane = "herdr pane run 'rm -rf /'"
        XCTAssertEqual(policy.classify(noPane), .blocked)
        XCTAssertFalse(policy.canSend(noPane, approved: true))

        // Global destruction commands
        XCTAssertEqual(policy.classify("herdr kill-server"), .blocked)
        XCTAssertEqual(policy.classify("herdr destroy-all"), .blocked)
    }

    // MARK: - 7. DemoSSHConnection Simulation Tests

    func testDemoSSHConnectionHerdrWorkflow() async throws {
        let conn = DemoSSHConnection()

        // Probe
        let probeResult = try await conn.executeCommand("herdr --version")
        XCTAssertEqual(probeResult.exitCode, 0)
        let avail = HerdrAvailability.parse(result: probeResult)
        XCTAssertEqual(avail, .available(version: "herdr 0.1.0"))

        // Session list
        let sessionsResult = try await conn.executeCommand(HerdrCommand.sessionList.renderedCommand)
        XCTAssertEqual(sessionsResult.exitCode, 0)
        let sessions = try HerdrOutputParser.parseSessions(from: sessionsResult.stdout)
        XCTAssertEqual(sessions.first?.name, "default")
        XCTAssertEqual(sessions.first?.isDefault, true)

        // Workspaces list
        let listResult = try await conn.executeCommand("herdr workspace list")
        XCTAssertEqual(listResult.exitCode, 0)
        let workspaces = try HerdrOutputParser.parseWorkspaces(from: listResult.stdout)
        XCTAssertFalse(workspaces.isEmpty)

        // Verify all 4 states are present
        let allPanes = workspaces.flatMap(\.panes)
        let states = Set(allPanes.map { $0.agentState.statusName })
        XCTAssertTrue(states.contains("idle"), "Must contain idle state")
        XCTAssertTrue(states.contains("working"), "Must contain working state")
        XCTAssertTrue(states.contains("blocked"), "Must contain blocked state")
        XCTAssertTrue(states.contains("completed"), "Must contain completed state")

        // Output reading
        let readResult = try await conn.executeCommand("herdr pane read pane-working --source recent-unwrapped")
        XCTAssertEqual(readResult.exitCode, 0)
        let unwrapped = HerdrOutputParser.parseRecentUnwrapped(from: readResult.stdout)
        XCTAssertTrue(unwrapped.contains("Compiling"), "Output reading should return pane output")

        // State transition: pane run transitions idle to working
        let runResult = try await conn.executeCommand("herdr pane run pane-idle 'build-task'")
        XCTAssertEqual(runResult.exitCode, 0)

        let workspacesAfterRun = try await conn.executeCommand("herdr workspace list")
        let updatedWorkspaces = try HerdrOutputParser.parseWorkspaces(from: workspacesAfterRun.stdout)
        let transitionedPane = updatedWorkspaces.flatMap(\.panes).first(where: { $0.id == "pane-idle" })
        XCTAssertEqual(transitionedPane?.agentState, .working)

        // State transition: wait agent-status transitions working to completed
        let waitResult = try await conn.executeCommand("herdr wait agent-status pane-idle --status done")
        XCTAssertEqual(waitResult.exitCode, 0)
        let waitState = try HerdrOutputParser.parseAgentState(from: waitResult.stdout)
        XCTAssertTrue(waitState.isCompleted)

        let workspacesAfterWait = try await conn.executeCommand("herdr workspace list")
        let finalWorkspaces = try HerdrOutputParser.parseWorkspaces(from: workspacesAfterWait.stdout)
        let finalPane = finalWorkspaces.flatMap(\.panes).first(where: { $0.id == "pane-idle" })
        XCTAssertEqual(finalPane?.agentState.statusName, "completed")
    }

    func testDemoSSHConnectionInboxRouteSimulation() async throws {
        let connection: DemoSSHConnection = {
            let disappearanceKey = "SHH_DEMO_INBOX_TARGET_DISAPPEARS"
            let delayKey = "SHH_DEMO_INBOX_ROUTE_DELAY"
            let previousDisappearance = getenv(disappearanceKey).map { String(cString: $0) }
            let previousDelay = getenv(delayKey).map { String(cString: $0) }
            func restoreEnvironment(_ key: String, value: String?) {
                if let value {
                    _ = setenv(key, value, 1)
                } else {
                    _ = unsetenv(key)
                }
            }
            defer {
                restoreEnvironment(disappearanceKey, value: previousDisappearance)
                restoreEnvironment(delayKey, value: previousDelay)
            }
            XCTAssertEqual(setenv(disappearanceKey, "1", 1), 0)
            XCTAssertEqual(setenv(delayKey, "1", 1), 0)
            return DemoSSHConnection()
        }()

        let defaultWorkspaces = DemoSSHConnection.makeDefaultHerdrWorkspaces()
        let emptyWorkspaces = defaultWorkspaces.map {
            HerdrWorkspace(id: $0.id, label: $0.label, cwd: $0.cwd)
        }
        let panesBeforePreparation = try await connection.executeCommand("herdr pane list")
        XCTAssertTrue(panesBeforePreparation.isSuccess)
        XCTAssertEqual(
            try HerdrOutputParser.parsePanes(from: panesBeforePreparation.stdout),
            defaultWorkspaces.flatMap(\.panes)
        )
        let clock = ContinuousClock()
        let firstPreparation = clock.now
        await connection.prepareInboxTargetForRoute()
        XCTAssertGreaterThanOrEqual(firstPreparation.duration(to: clock.now), .seconds(3))
        let preparedWorkspaces = try await connection.executeCommand("herdr workspace list")
        XCTAssertTrue(preparedWorkspaces.isSuccess)
        XCTAssertEqual(
            try HerdrOutputParser.parseWorkspaces(from: preparedWorkspaces.stdout),
            defaultWorkspaces
        )
        let disappeared = try await connection.executeCommand("herdr pane list")
        XCTAssertTrue(disappeared.isSuccess)
        XCTAssertTrue(try HerdrOutputParser.parsePanes(from: disappeared.stdout).isEmpty)
        let workspacesAfterDisappearance = try await connection.executeCommand(
            "herdr workspace list")
        XCTAssertTrue(workspacesAfterDisappearance.isSuccess)
        let remainingWorkspaces = try HerdrOutputParser.parseWorkspaces(
            from: workspacesAfterDisappearance.stdout)
        XCTAssertEqual(remainingWorkspaces, emptyWorkspaces)

        await connection.resetHerdrState()
        let repeatedPreparation = clock.now
        await connection.prepareInboxTargetForRoute()
        XCTAssertLessThan(repeatedPreparation.duration(to: clock.now), .seconds(2.5))
        let restored = try await connection.executeCommand("herdr pane list")
        XCTAssertTrue(restored.isSuccess)
        XCTAssertEqual(
            try HerdrOutputParser.parsePanes(from: restored.stdout),
            defaultWorkspaces.flatMap(\.panes)
        )
    }

    // MARK: - 8. Herdr Executable Discovery & Path Policy Tests

    #if os(macOS)  // Foundation.Process is unavailable on iOS test hosts.
    func testLoginPathDiscoveryCommandFindsExecutableFromZshProfile() throws {
        let zsh = "/bin/zsh"
        guard FileManager.default.isExecutableFile(atPath: zsh) else {
            throw XCTSkip("zsh is required to exercise the login-shell discovery script")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("herdr-discovery-\(UUID().uuidString)")
        let bin = root.appendingPathComponent("custom-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = bin.appendingPathComponent("herdr")
        try "#!/bin/sh\nprintf 'herdr 0.1.0\\n'\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let zshConfig = root.appendingPathComponent(".config/zsh")
        try FileManager.default.createDirectory(at: zshConfig, withIntermediateDirectories: true)
        let profile = """
        printf 'Welcome from .zprofile\\n'
        export PATH="\(bin.path):$PATH"
        alias herdr='echo alias'
        trap 'printf "Logout footer from zsh\\n"' EXIT
        """
        try profile.write(to: zshConfig.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        try "printf 'Goodbye from .zlogout\\n'\n".write(
            to: zshConfig.appendingPathComponent(".zlogout"), atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", HerdrExecutableDiscovery.loginPathCommand]
        process.environment = [
            "HOME": root.path, "SHELL": zsh, "ZDOTDIR": zshConfig.path, "PATH": "/usr/bin:/bin"
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stdout = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, stdout)
        XCTAssertEqual(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(exitCode: process.terminationStatus, stdout: stdout)),
            executable.path
        )
    }

    func testLoginPathDiscoveryCommandRejectsIncompleteInnerLoginFrameInZshFixture() throws {
        let zsh = "/bin/zsh"
        guard FileManager.default.isExecutableFile(atPath: zsh) else {
            throw XCTSkip("zsh is required to exercise the login-shell discovery script")
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("herdr-discovery-incomplete-\(UUID().uuidString)")
        let fakeBin = root.appendingPathComponent("fake-bin")
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let unframedExecutable = fakeBin.appendingPathComponent("herdr")
        try "#!/bin/sh\nprintf 'herdr 0.1.0\\n'\n".write(
            to: unframedExecutable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: unframedExecutable.path)
        let zshConfig = root.appendingPathComponent(".config/zsh")
        try FileManager.default.createDirectory(at: zshConfig, withIntermediateDirectories: true)
        // Simulate a shell startup script that prints an unclosed inner begin frame and exits
        // before the matching __SHH_HERDR_LOGIN_END__ marker.
        let profile = """
        printf '__SHH_HERDR_LOGIN_BEGIN__\\n\(unframedExecutable.path)\\n'
        exit 0
        """
        try profile.write(to: zshConfig.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", HerdrExecutableDiscovery.loginPathCommand]
        process.environment = [
            "HOME": root.path, "SHELL": zsh, "ZDOTDIR": zshConfig.path, "PATH": "/usr/bin:/bin"
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stdout = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, stdout)
        XCTAssertNotEqual(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(exitCode: process.terminationStatus, stdout: stdout)),
            unframedExecutable.path
        )
    }

    func testLoginPathDiscoveryCommandSkipsFishHosts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("herdr-discovery-fish-\(UUID().uuidString)")
        let localBin = root.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = localBin.appendingPathComponent("herdr")
        try "#!/bin/sh\nprintf 'herdr 0.1.0\\n'\n".write(
            to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path)

        for fishShell in ["/opt/homebrew/bin/fish", "/usr/bin/fish", "fish"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", HerdrExecutableDiscovery.loginPathCommand]
            process.environment = ["HOME": root.path, "SHELL": fishShell, "PATH": "/usr/bin:/bin"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = Pipe()
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let stdout = String(decoding: data, as: UTF8.self)
            XCTAssertEqual(process.terminationStatus, 0, stdout)
            XCTAssertNil(
                HerdrExecutableDiscovery.parseExecutablePath(
                    result: SSHCommandResult(exitCode: process.terminationStatus, stdout: stdout)),
                "Fish login shell \(fishShell) must not discover herdr"
            )
        }
    }

    #endif

    func testHerdrExecutableDiscoveryAndCommandRendering() {
        XCTAssertTrue(
            HerdrExecutableDiscovery.loginPathCommand.contains("*/fish|fish)"))
        XCTAssertTrue(
            HerdrExecutableDiscovery.loginPathCommand.hasPrefix("/bin/sh -lc "))
        XCTAssertTrue(
            HerdrExecutableDiscovery.loginPathCommand.contains("case \"$p\" in /*)"))
        XCTAssertTrue(
            HerdrExecutableDiscovery.loginPathCommand.contains("[ -x \"$p\" ]"))
        XCTAssertTrue(
            HerdrExecutableDiscovery.loginPathCommand.contains("$HOME/.local/bin"))
        XCTAssertTrue(
            HerdrExecutableDiscovery.loginPathCommand.contains("/opt/homebrew/bin"))
        XCTAssertTrue(
            HerdrExecutableDiscovery.loginPathCommand.contains("/usr/bin"))

        let validOutput =
            "\(HerdrExecutableDiscovery.beginSentinel)\n/Users/demo/.local/bin/herdr\n\(HerdrExecutableDiscovery.endSentinel)\n"
        XCTAssertEqual(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(exitCode: 0, stdout: validOutput)
            ),
            "/Users/demo/.local/bin/herdr"
        )
        // Profile startup noise (MOTD / mesg n / locale warnings) outside sentinels is tolerated
        XCTAssertEqual(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 0,
                    stdout: "motd banner\n\(validOutput)logout noise\n",
                    stderr: "mesg: ttyname failed: Inappropriate ioctl for device\n"
                )
            ),
            "/Users/demo/.local/bin/herdr"
        )
        XCTAssertEqual(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        "\(HerdrExecutableDiscovery.beginSentinel)\n/Users/demo/.local/bin/herdr\n\(HerdrExecutableDiscovery.endSentinel)\nlogin-shell footer\n"
                )
            ),
            "/Users/demo/.local/bin/herdr"
        )
        // Missing sentinels, extra lines inside sentinels, empty candidate, or non-zero exit fail
        XCTAssertNil(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 1,
                    stdout: validOutput
                )
            )
        )
        XCTAssertNil(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 0,
                    stdout: "/Users/demo/.local/bin/herdr\n"
                )
            )
        )
        XCTAssertNil(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        "\(HerdrExecutableDiscovery.beginSentinel)\n\(HerdrExecutableDiscovery.endSentinel)\n"
                )
            )
        )
        XCTAssertNil(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        "\(HerdrExecutableDiscovery.beginSentinel)\nnoise\n/Users/demo/.local/bin/herdr\n\(HerdrExecutableDiscovery.endSentinel)\n"
                )
            )
        )
        XCTAssertNil(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        "\(HerdrExecutableDiscovery.beginSentinel)\n/usr/bin/tmux\n\(HerdrExecutableDiscovery.endSentinel)\n"
                )
            )
        )
        XCTAssertNil(
            HerdrExecutableDiscovery.parseExecutablePath(
                result: SSHCommandResult(
                    exitCode: 0,
                    stdout:
                        "\(HerdrExecutableDiscovery.beginSentinel)\nherdr\n\(HerdrExecutableDiscovery.endSentinel)\n"
                )
            )
        )
        XCTAssertFalse(HerdrExecutableDiscovery.isSafeHerdrExecutablePath("herdr"))
        XCTAssertFalse(HerdrExecutableDiscovery.isSafeHerdrExecutablePath("/usr/bin/tmux"))
        XCTAssertFalse(HerdrExecutableDiscovery.isSafeHerdrExecutablePath("/tmp/herdr path"))
        XCTAssertFalse(HerdrExecutableDiscovery.isSafeHerdrExecutablePath("/tmp/herdr\\name/herdr"))
        XCTAssertFalse(HerdrExecutableDiscovery.isSafeHerdrExecutablePath("/tmp/herdr'name/herdr"))
        XCTAssertTrue(
            HerdrExecutableDiscovery.isSafeHerdrExecutablePath("/opt/homebrew/bin/herdr"))

        let ctx = HerdrTargetContext(sshSessionID: UUID(), herdrSessionName: "review")
        XCTAssertEqual(
            HerdrCommand.workspaceList().renderedCommand(
                for: nil, executable: "/opt/homebrew/bin/herdr"),
            "'/opt/homebrew/bin/herdr' workspace list"
        )
        XCTAssertEqual(
            HerdrCommand.workspaceList().renderedCommand(
                for: ctx, executable: "/opt/homebrew/bin/herdr"),
            "'/opt/homebrew/bin/herdr' --session 'review' workspace list"
        )
        XCTAssertEqual(
            HerdrCommand.version.renderedCommand(
                for: ctx, executable: "/opt/homebrew/bin/herdr"),
            "'/opt/homebrew/bin/herdr' --version"
        )
        XCTAssertEqual(
            HerdrCommand.probe(executable: "/Users/demo/.local/bin/herdr"),
            "'/Users/demo/.local/bin/herdr' --version"
        )

        let policy = CommandPolicy()
        XCTAssertEqual(
            policy.classify("'/opt/homebrew/bin/herdr' --version"), .safe)
        XCTAssertEqual(
            policy.classify("'/opt/homebrew/bin/herdr' --session 'workspace' workspace list"),
            .safe)
        XCTAssertEqual(
            policy.classify("'/opt/homebrew/bin/herdr' session list --json"), .safe)
        XCTAssertEqual(
            policy.classify("'/opt/homebrew/bin/herdr' --session 'review' pane run 'p1' 'cargo test'"),
            .reviewRequired)
        XCTAssertEqual(
            policy.classify("'/opt/homebrew/bin/herdr' --session 'review' pane run 'p1' 'rm -rf /'"),
            .blocked)
    }

    func testCommandPolicyBlocksBackslashCRLFBypassEvenWithApproval() {
        let policy = CommandPolicy()
        let commands = [
            "herdr session list \\\r\nrm -rf /",
            "herdr session list\\\r\nrm -rf /",
            "ls -la \\\r\nrm -rf /",
            "printf ok \\\r\ndd if=/dev/zero of=/dev/sda",
        ]
        for command in commands {
            XCTAssertEqual(policy.classify(command), .blocked, command)
            XCTAssertFalse(
                policy.canSend(command, approved: true),
                "Approval must never allow blocked command after backslash-CRLF: \(command)"
            )
        }
        XCTAssertEqual(policy.classify("herdr session list \\\r\nshutdown now"), .reviewRequired)
        XCTAssertFalse(policy.canSend("herdr session list \\\r\nshutdown now", approved: false))
    }

    func testHerdrTargetValidationRejectsBackslashAndApostrophe() {
        let sshID = UUID()
        let unsafeNames = ["bad\\session", "bad'session", "foo\\'; rm -rf / #"]
        for name in unsafeNames {
            XCTAssertFalse(HerdrTargetContext.isSafeSessionName(name), name)
            XCTAssertFalse(HerdrTargetContext.isSafeIdentifier(name), name)
            let context = HerdrTargetContext(sshSessionID: sshID, herdrSessionName: name, workspaceID: name, paneID: name)
            XCTAssertNil(context.herdrSessionName, name)
            XCTAssertNil(context.workspaceID, name)
            XCTAssertNil(context.paneID, name)
        }

        XCTAssertFalse(HerdrTargetContext.isSafeSessionName("build team"))
        XCTAssertFalse(HerdrTargetContext.isSafeSessionName("w1:p1"))
        XCTAssertFalse(HerdrTargetContext.isSafeSessionName("a@b"))
        XCTAssertFalse(HerdrTargetContext.isSafeSessionName("a+b"))
        XCTAssertFalse(HerdrTargetContext.isSafeSessionName("a/b"))
        XCTAssertFalse(HerdrTargetContext.isSafeSessionName(" review"))
        XCTAssertFalse(HerdrTargetContext.isSafeSessionName("café"))

        XCTAssertTrue(HerdrTargetContext.isSafeSessionName("build-team"))
        XCTAssertTrue(HerdrTargetContext.isSafeSessionName(".hidden"))
        XCTAssertTrue(HerdrTargetContext.isSafeSessionName("-dash"))
        XCTAssertTrue(HerdrTargetContext.isSafeSessionName("a_b.c-1"))
        XCTAssertTrue(HerdrTargetContext.isSafeIdentifier("w1:p1"))

        XCTAssertThrowsError(try HerdrCommand.paneList(workspace: "ws\\1").validatedCommand()) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("ws\\1"))
        }
        XCTAssertThrowsError(try HerdrCommand.paneList(workspace: "ws'1").validatedCommand()) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("ws'1"))
        }
        XCTAssertThrowsError(try HerdrCommand.paneSplit(pane: "p\\1", direction: "right").validatedCommand()) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("p\\1"))
        }
        XCTAssertThrowsError(try HerdrCommand.paneRun(pane: "p'1", command: "ls").validatedCommand()) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("p'1"))
        }
    }

    func testWorkspaceFocusCommandValidationAndRendering() throws {
        let context = HerdrTargetContext(sshSessionID: UUID(), herdrSessionName: "review")
        XCTAssertEqual(
            try HerdrCommand.workspaceFocus(id: "w4").validatedCommand(),
            "herdr workspace focus 'w4'")
        XCTAssertEqual(
            try HerdrCommand.workspaceFocus(id: "w4").validatedCommand(
                for: context, executable: "/opt/homebrew/bin/herdr"),
            "'/opt/homebrew/bin/herdr' --session 'review' workspace focus 'w4'")
        XCTAssertThrowsError(
            try HerdrCommand.workspaceFocus(id: "-flag").validatedCommand()
        ) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("-flag"))
        }
        XCTAssertThrowsError(
            try HerdrCommand.workspaceFocus(id: " -flag").validatedCommand()
        ) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier(" -flag"))
        }
        XCTAssertThrowsError(
            try HerdrCommand.workspaceFocus(id: "w4\n").validatedCommand()
        ) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("w4\n"))
        }
        XCTAssertThrowsError(
            try HerdrCommand.workspaceFocus(id: "ws'1").validatedCommand()
        ) { error in
            XCTAssertEqual(error as? MultiplexerControlError, .invalidIdentifier("ws'1"))
        }
    }
}
