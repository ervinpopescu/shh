import ShhCore
import ShhTerminal
import SwiftUI

/// Horizontal multi-session switcher bar presenting active sessions as tabs.
struct SessionSwitcherBar: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var container: AppContainer
    @State private var showingHostPicker = false
    @State private var showingHerdrInbox = false

    private var isCompact: Bool { AppControlSizing.isCompact(horizontalSizeClass) }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(container.openSessions) { session in
                    SessionTabItem(
                        session: session,
                        isSelected: container.selectedSessionID == session.id,
                        onSelect: {
                            Task {
                                await container.selectSessionAndBindAuxiliary(id: session.id)
                            }
                        },
                        onClose: {
                            Task {
                                await container.closeSession(id: session.id)
                            }
                        }
                    )
                }

                Button {
                    showingHerdrInbox = true
                } label: {
                    Image(systemName: "tray.full")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Herdr agent inbox")
                .accessibilityIdentifier("herdr-inbox-switcher-button")
                .sheet(isPresented: $showingHerdrInbox) {
                    HerdrInboxView().environmentObject(container)
                }

                Button(action: {
                    showingHostPicker = true
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                        Text("New")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 28)
                    .background(
                        Color(.tertiarySystemFill),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open new session")
                .accessibilityIdentifier("session-switcher-add-button")
                .disabled(container.openSessions.count >= AppContainer.maximumConcurrentSessions)
            }
            .padding(.horizontal, 10)
        }
        .background(Color(.secondarySystemBackground))
        .overlay(alignment: .bottom) { Divider() }
        .sheet(isPresented: $showingHostPicker) {
            NewSessionHostPickerSheet()
                .environmentObject(container)
                .presentationDetents([.medium, .large])
        }
    }
}

/// A single interactive session tab pill in the switcher bar.
struct SessionTabItem: View {
    @EnvironmentObject private var container: AppContainer
    let session: TerminalSession
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    private var displayName: String {
        container.sessionDisplayName(for: session.id)
    }

    private var statusColor: Color {
        switch session.state {
        case .connected: return .green
        case .connecting: return .yellow
        case .failed, .disconnected: return .red
        }
    }

    private var statusText: String {
        switch session.state {
        case .connected: return "Connected"
        case .connecting: return "Connecting"
        case .failed: return "Failed"
        case .disconnected: return "Disconnected"
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onSelect) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)

                    Text(displayName)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                }
                .padding(.leading, 9)
                .padding(.trailing, 4)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "Session \(displayName), \(statusText)"
            )
            .accessibilityHint("Double tap to switch to this session")
            .accessibilityIdentifier("session-tab-\(session.id)")
            .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : [.isButton])
            .accessibilityAction(named: "Close session \(displayName)") {
                onClose()
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(0.85))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close session \(displayName)")
            .accessibilityHint("Closes this session")
            .accessibilityIdentifier("session-close-\(session.id)")
            .accessibilityAddTraits(.isButton)
        }
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(.tertiarySystemFill))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isSelected
                                ? Color.accentColor.opacity(0.55)
                                : Color(.separator).opacity(0.35),
                            lineWidth: isSelected ? 1 : 0.5
                        )
                )
                .frame(minHeight: 28)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Sheet presenting catalog hosts to open a new direct SSH terminal session.
struct NewSessionHostPickerSheet: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @State private var availableHosts: [Host] = []

    private var isCompact: Bool { AppControlSizing.isCompact(horizontalSizeClass) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(availableHosts) { host in
                        Button {
                            dismiss()
                            Task {
                                await container.connect(to: host)
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.name)
                                        .font(
                                            isCompact
                                                ? .subheadline.weight(.medium)
                                                : .body.weight(.medium)
                                        )
                                        .foregroundStyle(.primary)
                                    Text("\(host.username)@\(host.hostname):\(host.port)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("new-session-host-\(host.id)")
                    }
                } header: {
                    Text("Available Hosts")
                } footer: {
                    Text(
                        "Multi-session terminals run independently in memory. Auxiliary features (SFTP, port forwarding, multiplexer) operate on a single session at a time."
                    )
                }
            }
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task {
                availableHosts = (try? await container.catalog.listHosts()) ?? []
            }
        }
        .accessibilityIdentifier("new-session-host-picker")
    }
}
