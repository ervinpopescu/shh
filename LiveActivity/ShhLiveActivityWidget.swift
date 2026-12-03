import ActivityKit
import SwiftUI
import WidgetKit

@main
struct ShhLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ShhSSHSessionActivityAttributes.self) { context in
            ShhLiveActivityLockScreenView(context: context)
                .widgetURL(
                    URL(string: "shh://session/\(context.attributes.sessionID.uuidString)")!
                )
                .activityBackgroundTint(Color.black.opacity(0.92))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "terminal")
                        .foregroundStyle(context.state.statusColor(isStale: context.isStale))
                        .accessibilityLabel("SSH session")
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.displayName)
                            .font(.headline)
                            .lineLimit(1)
                        Text(context.state.displayName(isStale: context.isStale))
                            .font(.caption)
                            .foregroundStyle(context.state.statusColor(isStale: context.isStale))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(
                        "SSH session at \(context.attributes.displayName), \(context.state.displayName(isStale: context.isStale))"
                    )
                    .accessibilityHint(
                        "Displays connection status only. Does not extend background socket execution and never exposes commands or credentials."
                    )
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 1) {
                        if context.isStale {
                            Text(context.state.lastConfirmedLabel)
                                .font(.caption2)
                        }
                        Text(context.state.updatedAt, style: .relative)
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(
                        "\(context.isStale ? context.state.lastConfirmedLabel : "Updated") \(context.state.updatedAt.formatted())"
                    )
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        ShhLiveActivityStatusView(context: context)
                        Text(
                            "Connection status only. Does not extend background socket execution or expose commands."
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(
                        "Displays connection status only. Does not extend background socket execution and never exposes commands or credentials."
                    )
                }
            } compactLeading: {
                Image(systemName: "terminal")
                    .foregroundStyle(context.state.statusColor(isStale: context.isStale))
                    .accessibilityLabel("SSH session")
            } compactTrailing: {
                Image(systemName: statusSymbol(context.state.status, isStale: context.isStale))
                    .foregroundStyle(context.state.statusColor(isStale: context.isStale))
                    .accessibilityLabel(context.state.displayName(isStale: context.isStale))
            } minimal: {
                Image(systemName: statusSymbol(context.state.status, isStale: context.isStale))
                    .foregroundStyle(context.state.statusColor(isStale: context.isStale))
                    .accessibilityLabel(
                        "SSH session: \(context.state.displayName(isStale: context.isStale))")
            }
            .widgetURL(
                URL(string: "shh://session/\(context.attributes.sessionID.uuidString)")!
            )
        }
    }
}

private struct ShhLiveActivityLockScreenView: View {
    let context: ActivityViewContext<ShhSSHSessionActivityAttributes>

    var body: some View {
        ShhLiveActivityCardView(
            displayName: context.attributes.displayName,
            hostLabel: context.attributes.hostLabel,
            state: context.state,
            isStale: context.isStale
        )
        .padding(.vertical, 4)
    }
}

private struct ShhLiveActivityStatusView: View {
    let context: ActivityViewContext<ShhSSHSessionActivityAttributes>

    var body: some View {
        if context.state.status == .reconnecting,
            let attempt = context.state.reconnectAttempt
        {
            HStack(spacing: 8) {
                ProgressView(value: Double(attempt), total: 8)
                    .tint(context.state.statusColor(isStale: context.isStale))
                    .accessibilityLabel("Reconnect attempt \(attempt) of 8")
                Spacer(minLength: 0)
            }
        }
    }
}

private func statusSymbol(
    _ status: ShhSSHSessionActivityAttributes.ContentState.Status,
    isStale: Bool
) -> String {
    if isStale { return "questionmark.circle.fill" }
    switch status {
    case .connected: return "checkmark.circle.fill"
    case .reconnecting: return "arrow.clockwise.circle.fill"
    case .disconnected: return "pause.circle.fill"
    case .failed: return "exclamationmark.triangle.fill"
    }
}
