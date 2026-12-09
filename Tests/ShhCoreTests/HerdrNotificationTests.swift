import Foundation
import XCTest

@testable import ShhCore

final class HerdrNotificationTests: XCTestCase {
    func testSanitizerRedactsSecretsBeforeCollapsingWhitespace() {
        let secret = "token  with   spaces"
        let sanitized = HerdrNotificationDetector.sanitize(
            "Agent: \(secret)", redactor: Redactor(secrets: [secret]), fallback: "Agent")
        XCTAssertEqual(sanitized, "Agent: [REDACTED]")
        XCTAssertFalse(sanitized.contains("token"))
    }

    func testInitialLoadSuppressesPreExistingActionableStates() {
        var detector = HerdrNotificationDetector()
        let sessionID = UUID()
        let workspaces = [
            HerdrWorkspace(
                id: "ws-1",
                label: "Main",
                cwd: "/app",
                panes: [
                    HerdrPane(id: "p-idle", label: "idle", agentState: .idle),
                    HerdrPane(id: "p-work", label: "work", agentState: .working),
                    HerdrPane(
                        id: "p-block",
                        label: "block",
                        agentState: .blocked(reason: "Needs confirmation")
                    ),
                    HerdrPane(
                        id: "p-done",
                        label: "done",
                        agentState: .completed(summary: "All tests passed")
                    ),
                ]
            )
        ]

        let initialEvents = detector.ingest(
            sessionID: sessionID,
            hostName: "prod-box",
            workspaces: workspaces
        )
        XCTAssertTrue(initialEvents.isEmpty, "Initial load must never emit notifications")
        XCTAssertEqual(detector.trackedCount, 4)
    }

    func testTransitionsIntoActionableStatesAndDeduplicatesRepeatedPolls() {
        var detector = HerdrNotificationDetector()
        let sessionID = UUID()

        func workspace(state: HerdrAgentState) -> [HerdrWorkspace] {
            [
                HerdrWorkspace(
                    id: "ws-1",
                    label: "Backend",
                    cwd: "/srv/app",
                    panes: [
                        HerdrPane(
                            id: "pane-1",
                            label: "Migrator",
                            agentState: state,
                            currentCommand: "prisma migrate"
                        )
                    ]
                )
            ]
        }

        // Baseline: working -> no notification
        XCTAssertTrue(
            detector.ingest(
                sessionID: sessionID,
                hostName: "Deploy Host",
                workspaces: workspace(state: .working)
            ).isEmpty
        )

        // Working -> blocked -> emits 1 notification
        let blockedEvents = detector.ingest(
            sessionID: sessionID,
            hostName: "Deploy Host",
            workspaces: workspace(state: .blocked(reason: "Confirm schema drop"))
        )
        XCTAssertEqual(blockedEvents.count, 1)
        XCTAssertEqual(blockedEvents[0].kind, .blocked)
        XCTAssertEqual(blockedEvents[0].key.workspaceID, "ws-1")
        XCTAssertEqual(blockedEvents[0].key.paneID, "pane-1")

        // Repeated blocked polls (even with changed reason) -> no duplicate notifications
        XCTAssertTrue(
            detector.ingest(
                sessionID: sessionID,
                hostName: "Deploy Host",
                workspaces: workspace(state: .blocked(reason: "Confirm schema drop"))
            ).isEmpty
        )
        XCTAssertTrue(
            detector.ingest(
                sessionID: sessionID,
                hostName: "Deploy Host",
                workspaces: workspace(state: .blocked(reason: "Still waiting"))
            ).isEmpty
        )

        // Blocked -> completed -> emits completed notification
        let completedEvents = detector.ingest(
            sessionID: sessionID,
            hostName: "Deploy Host",
            workspaces: workspace(state: .completed(summary: "Migration applied"))
        )
        XCTAssertEqual(completedEvents.count, 1)
        XCTAssertEqual(completedEvents[0].kind, .completed)

        // Repeated completed poll -> no duplicate notification
        XCTAssertTrue(
            detector.ingest(
                sessionID: sessionID,
                hostName: "Deploy Host",
                workspaces: workspace(state: .completed(summary: ""))
            ).isEmpty
        )

        // Completed -> working -> blocked -> emits new blocked notification
        XCTAssertTrue(
            detector.ingest(
                sessionID: sessionID,
                hostName: "Deploy Host",
                workspaces: workspace(state: .working)
            ).isEmpty
        )
        let secondBlocked = detector.ingest(
            sessionID: sessionID,
            hostName: "Deploy Host",
            workspaces: workspace(state: .blocked(reason: "Second gate"))
        )
        XCTAssertEqual(secondBlocked.count, 1)
        XCTAssertEqual(secondBlocked[0].kind, .blocked)
    }

    func testScopedBySessionAndHerdrSessionNameAndSupportsReset() {
        var detector = HerdrNotificationDetector()
        let sessionA = UUID()
        let sessionB = UUID()

        let working = [
            HerdrWorkspace(
                id: "ws-shared",
                label: "Main",
                cwd: ".",
                panes: [HerdrPane(id: "pane-shared", label: "Worker", agentState: .working)]
            )
        ]
        let completed = [
            HerdrWorkspace(
                id: "ws-shared",
                label: "Main",
                cwd: ".",
                panes: [
                    HerdrPane(
                        id: "pane-shared",
                        label: "Worker",
                        agentState: .completed(summary: "Done")
                    )
                ]
            )
        ]

        // Baseline for sessionA default, sessionA "review", and sessionB default
        XCTAssertTrue(
            detector.ingest(sessionID: sessionA, hostName: "Host A", workspaces: working).isEmpty
        )
        XCTAssertTrue(
            detector.ingest(
                sessionID: sessionA,
                hostName: "Host A",
                herdrSessionName: "review",
                workspaces: working
            ).isEmpty
        )
        XCTAssertTrue(
            detector.ingest(sessionID: sessionB, hostName: "Host B", workspaces: working).isEmpty
        )

        // Transition only sessionA "review"
        let reviewEvents = detector.ingest(
            sessionID: sessionA,
            hostName: "Host A",
            herdrSessionName: "review",
            workspaces: completed
        )
        XCTAssertEqual(reviewEvents.count, 1)
        XCTAssertEqual(reviewEvents[0].key.sessionID, sessionA)
        XCTAssertEqual(reviewEvents[0].key.herdrSessionName, "review")
        XCTAssertNotEqual(
            reviewEvents[0].id,
            HerdrNotificationKey(
                sessionID: sessionA,
                herdrSessionName: nil,
                workspaceID: "ws-shared",
                paneID: "pane-shared"
            ).stableIdentifier
        )

        // Resetting sessionA "review" only clears that context; next poll suppresses initial load
        detector.reset(sessionID: sessionA, herdrSessionName: "review")
        XCTAssertNil(
            detector.trackedState(
                for: HerdrNotificationKey(
                    sessionID: sessionA,
                    herdrSessionName: "review",
                    workspaceID: "ws-shared",
                    paneID: "pane-shared"
                )
            )
        )
        XCTAssertEqual(
            detector.trackedState(
                for: HerdrNotificationKey(
                    sessionID: sessionA,
                    herdrSessionName: nil,
                    workspaceID: "ws-shared",
                    paneID: "pane-shared"
                )
            ),
            .working
        )
        XCTAssertTrue(
            detector.ingest(
                sessionID: sessionA,
                hostName: "Host A",
                herdrSessionName: "review",
                workspaces: completed
            ).isEmpty
        )

        // Resetting sessionA clears all contexts for sessionA without touching sessionB
        detector.reset(sessionID: sessionA)
        XCTAssertEqual(detector.trackedCount, 1)
        let sessionBEvents = detector.ingest(
            sessionID: sessionB,
            hostName: "Host B",
            workspaces: completed
        )
        XCTAssertEqual(sessionBEvents.count, 1)
    }

    func testPayloadRedactsSecretsAndExcludesUntrustedCommandsAndOutput() {
        var detector = HerdrNotificationDetector()
        let sessionID = UUID()
        let secretToken = "ghp_superSecretTokenValue12345"
        let untrustedCommand = "curl -H 'Authorization: Bearer \(secretToken)' https://api.test"
        let untrustedReason = "Terminal leaked \(secretToken) and sudo prompt"
        let redactor = Redactor(secrets: [secretToken])

        let initial = [
            HerdrWorkspace(
                id: "ws-sec",
                label: "Workspace \(secretToken)",
                cwd: "/root",
                panes: [
                    HerdrPane(
                        id: "pane-sec",
                        label: "\u{001B}[31mAgent\n\(secretToken)\u{001B}[0m",
                        agentState: .working,
                        currentCommand: untrustedCommand
                    )
                ]
            )
        ]
        _ = detector.ingest(
            sessionID: sessionID,
            hostName: "Host \(secretToken)",
            herdrSessionName: "sess-\(secretToken)",
            workspaces: initial,
            redactor: redactor
        )

        let blocked = [
            HerdrWorkspace(
                id: "ws-sec",
                label: "Workspace \(secretToken)",
                cwd: "/root",
                panes: [
                    HerdrPane(
                        id: "pane-sec",
                        label: "\u{001B}[31mAgent\n\(secretToken)\u{001B}[0m",
                        agentState: .blocked(reason: untrustedReason),
                        currentCommand: untrustedCommand
                    )
                ]
            )
        ]
        let events = detector.ingest(
            sessionID: sessionID,
            hostName: "Host \(secretToken)",
            herdrSessionName: "sess-\(secretToken)",
            workspaces: blocked,
            redactor: redactor
        )
        XCTAssertEqual(events.count, 1)
        let event = events[0]

        XCTAssertFalse(event.title.contains(secretToken))
        XCTAssertFalse(event.body.contains(secretToken))
        XCTAssertFalse(event.title.contains("curl"))
        XCTAssertFalse(event.body.contains("curl"))
        XCTAssertFalse(event.body.contains("sudo prompt"))
        XCTAssertFalse(event.body.contains("\u{001B}["))
        XCTAssertFalse(event.body.contains("\n"))
        XCTAssertTrue(event.title.contains("[REDACTED]"))
        XCTAssertTrue(event.body.contains("[REDACTED]"))
    }

    func testUserInfoRoundTripAndValidation() {
        let sessionID = UUID()
        let key = HerdrNotificationKey(
            sessionID: sessionID,
            herdrSessionName: "review",
            workspaceID: "ws-1",
            paneID: "pane-2"
        )
        let parsed = HerdrNotificationKey(userInfo: key.userInfo)
        XCTAssertEqual(parsed, key)

        let defaultKey = HerdrNotificationKey(
            sessionID: sessionID,
            herdrSessionName: "   ",
            workspaceID: "ws-1",
            paneID: "pane-2"
        )
        XCTAssertNil(defaultKey.herdrSessionName)
        XCTAssertEqual(HerdrNotificationKey(userInfo: defaultKey.userInfo), defaultKey)

        // Missing or malformed fields must fail cleanly
        XCTAssertNil(HerdrNotificationKey(userInfo: [:]))
        XCTAssertNil(
            HerdrNotificationKey(userInfo: [
                HerdrNotificationUserInfoKeys.sessionID: "not-a-uuid",
                HerdrNotificationUserInfoKeys.workspaceID: "ws-1",
                HerdrNotificationUserInfoKeys.paneID: "pane-1",
            ])
        )
        XCTAssertNil(
            HerdrNotificationKey(userInfo: [
                HerdrNotificationUserInfoKeys.sessionID: sessionID.uuidString,
                HerdrNotificationUserInfoKeys.workspaceID: "",
                HerdrNotificationUserInfoKeys.paneID: "pane-1",
            ])
        )
    }
}
