import PaseoWatchCore
import SwiftUI

struct AgentListView: View {
    let store: PaseoWatchStore
    let showPermission: () -> Void
    let showNewAgent: (AgentWorkspaceGroup?) -> Void
    @Binding var chatDestination: HostResourceID?

    var body: some View {
        List {
            if !store.permissions.isEmpty {
                Button(action: showPermission) {
                    Label("Approvals (\(store.permissions.count))", systemImage: "hand.raised.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
                }
                .listRowBackground(Color.orange.opacity(0.19))
                .accessibilityHint("Review the next request")
            }

            switch store.state {
            case .unconfigured:
                VStack(spacing: 6) {
                    Image(systemName: "applewatch")
                        .font(.title)
                        .foregroundStyle(.cyan.gradient)
                    Text("Connect Paseo").font(.headline)
                    Text("Finish setup on your Mac to see your agents.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            case .failed(let message):
                Text(message).font(.footnote)
            case .connecting:
                ProgressView("Connecting…")
            case .connected:
                if store.agents.isEmpty {
                    Text("No agents yet.").foregroundStyle(.secondary)
                }
            }

            let attention = store.attentionAgents
            if !attention.isEmpty {
                Section("Needs attention") {
                    ForEach(attention, id: \.hostID) { agent in
                        WatchAgentRow(store: store, agent: agent,
                                      subtitle: [agent.projectName, compactHostLabel(agent.hostLabel, branch: agent.branch)].compactMap { $0 }.joined(separator: " · "))
                    }
                }
            }

            ForEach(store.workspaceProjectGroups) { project in
                Section(header: Text(project.title)) {
                    ForEach(project.workspaces) { group in
                        workspaceRow(group)
                    }
                }
            }
        }
        .refreshable { await store.refreshAgents() }
        .toolbar {
            if store.isConnected {
                ToolbarItem(placement: .primaryAction) {
                    Button { showNewAgent(nil) } label: {
                        Label("New Agent", systemImage: "plus")
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .navigationDestination(item: $chatDestination) { id in
            AgentChatView(store: store, agentID: id.resourceId, serverId: id.serverId,
                          title: store.agents.first { $0.hostID == id }?.title ?? "Agent")
        }
    }

    private func workspaceRow(_ group: AgentWorkspaceGroup) -> some View {
        NavigationLink {
            WorkspaceAgentsView(store: store, groupID: group.id, title: group.title,
                                showNewAgent: showNewAgent)
        } label: {
            HStack(spacing: 7) {
                AgentStatusDot(attention: store.highestAttention(in: group))
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.workspaceTitle).lineLimit(1)
                    if let host = compactHostLabel(group.hostLabel, branch: group.branch) {
                        Text(host).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                }
                Spacer(minLength: 2)
                Text(group.agents.count, format: .number)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(group.agents.count) Agents")
            }
        }
    }
}
