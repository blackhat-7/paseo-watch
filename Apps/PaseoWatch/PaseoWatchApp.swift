import PaseoWatchCore
import SwiftUI

@main
struct PaseoWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var pc = PaseoWatchStore()
    @State private var mac = PaseoWatchStore(gatewayStorage: GatewayConfigStore(
        service: "org.paseowatch.gateway.mac", prefix: "PASEO_WATCH_MAC"
    ))

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if mac.state == .unconfigured {
                    GatewayView(store: pc, name: "Agents")
                } else {
                    List {
                        HostLink(name: "PC", icon: "desktopcomputer", tint: .cyan, store: pc)
                        HostLink(name: "Mac", icon: "laptopcomputer", tint: .indigo, store: mac)
                    }
                    .navigationTitle("Computers")
                    .refreshable {
                        async let desktop: Void = pc.refreshAgents()
                        async let laptop: Void = mac.refreshAgents()
                        _ = await (desktop, laptop)
                    }
                }
            }
            .onChange(of: scenePhase == .active && !isLuminanceReduced, initial: true) { _, active in
                for store in [pc, mac] {
                    if active { store.becameActive() }
                    else { store.becameInactive() }
                }
            }
        }
    }
}

private struct HostLink: View {
    let name: String
    let icon: String
    let tint: Color
    let store: PaseoWatchStore

    var body: some View {
        NavigationLink {
            GatewayView(store: store, name: name)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(tint.gradient, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.system(.headline, design: .rounded))
                    status.font(.caption2).foregroundStyle(.secondary)
                    if store.isConnected && !store.permissions.isEmpty {
                        Label("Approvals (\(store.permissions.count))", systemImage: "hand.raised.fill")
                            .font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
            .padding(.vertical, 5)
            .accessibilityElement(children: .combine)
        }
        .listRowBackground(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(LinearGradient(colors: [tint.opacity(0.22), Color(white: 0.105)],
                                     startPoint: .leading, endPoint: .trailing))
        )
    }

    @ViewBuilder
    private var status: some View {
        switch store.state {
        case .connecting:
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Connecting")
            }
        case .connected:
            HStack(spacing: 5) {
                Circle().fill(.mint).frame(width: 6, height: 6)
                Text("\(store.agents.count) agents").monospacedDigit()
            }
            .accessibilityLabel("Online, \(store.agents.count) agents")
        case .failed: Text("Offline")
        case .unconfigured: Text("Setup needed")
        }
    }
}

private struct GatewayView: View {
    let store: PaseoWatchStore
    let name: String
    @State private var sheet: PresentedSheet?
    @State private var newAgentWorkspace: AgentWorkspaceGroup?
    @State private var deferredPermission = false
    @State private var createdAgentID: HostResourceID?
    @State private var chatDestination: HostResourceID?

    private enum PresentedSheet: String, Identifiable {
        case permission, newAgent
        var id: Self { self }
    }

    var body: some View {
        AgentListView(
            store: store,
            showPermission: { if !store.permissions.isEmpty { sheet = .permission } },
            showNewAgent: { workspace in
                newAgentWorkspace = workspace
                sheet = .newAgent
            },
            chatDestination: $chatDestination
        )
        .navigationTitle(name)
        .onChange(of: store.permissions.first?.id, initial: true) { _, id in
            if id == nil {
                deferredPermission = false
                if sheet == .permission { sheet = nil }
            } else if sheet == .newAgent {
                deferredPermission = true
            } else if sheet == nil {
                sheet = .permission
            }
        }
        .sheet(item: $sheet, onDismiss: sheetDidDismiss) { presented in
            switch presented {
            case .permission:
                if let request = store.permissions.first {
                    PermissionSheetView(store: store, request: request, gatewayName: name)
                        .id(request.id)
                }
            case .newAgent:
                NavigationStack {
                    NewAgentView(store: store, workspace: newAgentWorkspace) { agentID in
                        createdAgentID = agentID
                        sheet = nil
                    }
                }
            }
        }
        .alert("Paseo", isPresented: Binding(
            get: { store.actionError != nil },
            set: { if !$0 { store.actionError = nil } }
        )) {
            Button("OK") { store.actionError = nil }
        } message: {
            Text(store.actionError ?? "")
        }
    }

    private func sheetDidDismiss() {
        if let id = createdAgentID {
            chatDestination = id
            createdAgentID = nil
        }
        if deferredPermission {
            deferredPermission = false
            if !store.permissions.isEmpty { sheet = .permission }
        }
    }
}
