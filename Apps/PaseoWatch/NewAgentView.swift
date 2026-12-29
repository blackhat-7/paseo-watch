import PaseoWatchCore
import SwiftUI

struct NewAgentView: View {
    let store: PaseoWatchStore
    let workspace: AgentWorkspaceGroup?
    let didCreate: (HostResourceID) -> Void

    @State private var workspaceID: HostResourceID?
    @State private var model: AgentModel?
    @State private var effort: String?
    @State private var prompt = ""
    @State private var loadAttempt = 0
    @State private var submission: Submission?

    private struct Submission: Equatable {
        let id = UUID()
        let workspaceID: HostResourceID
        let model: AgentModel
        let effort: String?
        let prompt: String
    }

    init(store: PaseoWatchStore, workspace: AgentWorkspaceGroup? = nil, didCreate: @escaping (HostResourceID) -> Void) {
        self.store = store
        self.workspace = workspace
        if let workspace, let id = workspace.workspaceId {
            _workspaceID = State(initialValue: .init(serverId: workspace.serverId, resourceId: id))
        }
        self.didCreate = didCreate
    }

    private var availableModels: [AgentModel] {
        store.models.filter { $0.serverId == workspaceID?.serverId }
    }

    private var availableWorkspaces: [WorkspaceSummary] {
        guard let workspace else { return store.workspaces }
        return store.workspaces.filter { item in
            guard item.serverId == workspace.serverId else { return false }
            if let id = workspace.workspaceId { return item.id == id }
            return item.cwd == workspace.cwd
        }
    }

    private var canSend: Bool {
        model != nil && store.isConnected && !store.isLoadingWorkspaces && !store.isCreatingAgent &&
            availableWorkspaces.contains { $0.hostID == workspaceID } && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        List {
            Section("Workspace") {
                if store.isLoadingWorkspaces {
                    ProgressView("Loading workspaces…")
                } else {
                    if let error = store.workspaceError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    } else if availableWorkspaces.isEmpty {
                        Text("No workspaces found.").font(.footnote)
                    }
                    if store.workspaceError != nil || availableWorkspaces.isEmpty {
                        Button("Retry", systemImage: "arrow.clockwise") { loadAttempt += 1 }
                            .disabled(!store.isConnected || store.isCreatingAgent)
                    }
                }
                if !availableWorkspaces.isEmpty {
                    Picker("Workspace", selection: $workspaceID) {
                        ForEach(availableWorkspaces, id: \.hostID) { workspace in
                            Text([workspace.project, workspace.project == workspace.name ? nil : workspace.name,
                                  compactHostLabel(workspace.hostLabel, branch: workspace.branch)].compactMap { $0 }.joined(separator: " · "))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .tag(Optional(workspace.hostID))
                        }
                    }
                    .disabled(store.isCreatingAgent)
                }
            }

            if let model {
                NavigationLink {
                    ModelList(models: availableModels, selection: $model)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Model").font(.caption2).foregroundStyle(.secondary)
                        Text(verbatim: model.id).font(.footnote).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .disabled(store.isCreatingAgent)
                if !model.efforts.isEmpty {
                    Picker("Effort", selection: $effort) {
                        if model.defaultEffort == nil { Text("Default").tag(String?.none) }
                        ForEach(model.efforts, id: \.self) { option in
                            Text(option == "xhigh" ? "Extra High" : option.capitalized).tag(Optional(option))
                        }
                    }
                    .disabled(store.isCreatingAgent)
                }
            } else if workspaceID != nil && !store.isLoadingWorkspaces && store.workspaceError == nil {
                Button("Retry loading models") { loadAttempt += 1 }
            }

            Section("First message") {
                TextField("Ask a question", text: $prompt)
                    .disabled(store.isCreatingAgent)
                    .onSubmit(submit)
                if submission != nil, let error = store.agentCreationError, !store.isCreatingAgent {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                if store.isCreatingAgent {
                    ProgressView("Creating agent…")
                } else {
                    Button("Create and send", systemImage: "arrow.up.circle.fill", action: submit)
                        .disabled(!canSend)
                }
            }
        }
        .navigationTitle("New Agent")
        .task(id: loadAttempt) { await store.loadWorkspaces(for: workspace) }
        .onChange(of: availableWorkspaces, initial: true) { _, workspaces in
            if !workspaces.contains(where: { $0.hostID == workspaceID }) {
                workspaceID = workspaces.first?.hostID
            }
        }
        .onChange(of: availableModels, initial: true) { _, choices in
            if let model, choices.contains(model) { return }
            let preferred = store.preferredProvider
            let candidates = choices.filter { $0.provider == preferred }
            model = candidates.first(where: \.isDefault) ?? candidates.first ?? choices.first
        }
        .onChange(of: model) { _, choice in effort = choice?.defaultEffort }
        .task(id: submission) {
            guard let submission else { return }
            if let id = await store.createAgent(
                workspaceID: submission.workspaceID, model: submission.model,
                effort: submission.effort, prompt: submission.prompt
            ), !Task.isCancelled {
                didCreate(.init(serverId: submission.workspaceID.serverId, resourceId: id))
            }
        }
    }

    private func submit() {
        guard canSend, let workspaceID, let model else { return }
        submission = Submission(workspaceID: workspaceID, model: model, effort: effort, prompt: prompt)
    }
}

private struct ModelList: View {
    let models: [AgentModel]
    @Binding var selection: AgentModel?
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let results = search.isEmpty ? models : models.filter { $0.id.localizedCaseInsensitiveContains(search) }
        List(results) { choice in
            Button {
                selection = choice
                dismiss()
            } label: {
                HStack {
                    Text(verbatim: choice.id).font(.footnote).fixedSize(horizontal: false, vertical: true)
                    if choice == selection { Image(systemName: "checkmark").foregroundStyle(.green) }
                }
            }
        }
        .searchable(text: $search, prompt: "Find a model")
        .navigationTitle("Model")
    }
}
