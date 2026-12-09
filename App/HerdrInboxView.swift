import ShhCore
import SwiftUI

struct HerdrInboxItem: Identifiable, Equatable {
    let key: HerdrNotificationKey
    let kind: HerdrNotificationKind
    let hostName: String
    let workspaceLabel: String
    let paneLabel: String
    let timestamp: Date
    let isUnread: Bool

    var id: String { key.stableIdentifier }
}

struct HerdrInboxView: View {
    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @State private var routingFailure: String?
    @State private var isRouting = false
    @State private var routingTask: Task<Void, Never>?

    var body: some View {
        let items = container.herdrInboxItems
        let blockedItems = items.filter { $0.kind == .blocked }
        let completedItems = items.filter { $0.kind == .completed }
        NavigationStack {
            Group {
                if items.isEmpty {
                    ContentUnavailableView(
                        "No agent activity",
                        systemImage: "tray",
                        description: Text("Blocked and completed Herdr agents will appear here.")
                    )
                    .accessibilityIdentifier("herdr-inbox-empty-state")
                } else {
                    List {
                        if !blockedItems.isEmpty {
                            Section("Needs attention") {
                                ForEach(blockedItems) { item in row(item) }
                            }
                        }
                        if !completedItems.isEmpty {
                            Section("Finished") {
                                ForEach(completedItems) { item in row(item) }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Herdr Inbox")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        cancelRouting()
                        dismiss()
                    }
                }
            }
            .alert("Unable to open agent", isPresented: failurePresented) {
                Button("OK", role: .cancel) { routingFailure = nil }
            } message: {
                Text(routingFailure ?? "")
            }
        }
        .accessibilityIdentifier("herdr-inbox")
        .interactiveDismissDisabled(isRouting)
        .onDisappear {
            cancelRouting()
        }
    }

    private var failurePresented: Binding<Bool> {
        Binding(
            get: { routingFailure != nil },
            set: { if !$0 { routingFailure = nil } }
        )
    }

    private func row(_ item: HerdrInboxItem) -> some View {
        let runtimeLabel = container.sessionDisplayName(
            for: item.key.sessionID, hostName: item.hostName)
        return Button {
            guard !isRouting else { return }
            isRouting = true
            routingTask = Task {
                defer {
                    isRouting = false
                    routingTask = nil
                }
                switch await container.routeHerdrInboxTarget(item.key) {
                case .opened:
                    dismiss()
                case .missing:
                    routingFailure =
                        "This workspace or pane is no longer available. Refresh the inbox and try again."
                case .failed:
                    routingFailure =
                        "Could not refresh this Herdr target. Check the connection and try again."
                case .cancelled, .superseded:
                    break
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.paneLabel)
                        .font(.body.weight(item.isUnread ? .semibold : .regular))
                    Spacer(minLength: 8)
                    if item.kind == .blocked {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                Text("\(runtimeLabel) · \(item.workspaceLabel)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isRouting)
        .accessibilityLabel(
            "\(item.kind.displayStatus), \(item.paneLabel), \(item.workspaceLabel), host \(runtimeLabel)"
        )
        .accessibilityHint("Opens this exact Herdr pane")
        .accessibilityIdentifier("herdr-inbox-row-\(item.id)")
    }

    private func cancelRouting() {
        routingTask?.cancel()
        routingTask = nil
        isRouting = false
    }
}
