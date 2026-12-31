public struct AgentModel: Identifiable, Equatable, Sendable {
    public let serverId: String?
    public let provider: String
    public let model: String
    public let efforts: [String]
    public let defaultEffort: String?
    public let isDefault: Bool
    public let isLocal: Bool
    public var id: String { provider + "/" + model }

    init?(_ value: PaseoWireMessages.Value) {
        guard let row = value.object, let provider = row["provider"]?.string, !provider.isEmpty,
              let model = row["model"]?.string, !model.isEmpty else { return nil }
        self.provider = provider
        self.model = model
        serverId = row["serverId"]?.string
        isDefault = row["isDefault"] == .bool(true)
        isLocal = row["local"] == .bool(true)
        let efforts = row["efforts"]?.array?.compactMap(\.string) ?? []
        self.efforts = efforts
        defaultEffort = row["defaultEffort"]?.string.flatMap { efforts.contains($0) ? $0 : nil }
    }
}

public struct WorkspaceSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let serverId: String?
    public let hostLabel: String?
    public var hostID: HostResourceID { .init(serverId: serverId, resourceId: id) }
    public let name: String
    public let project: String
    public let cwd: String
    public let branch: String?

    init?(_ entry: PaseoWireMessages.Object) {
        guard let id = entry["id"]?.string, !id.isEmpty,
              let name = entry["name"]?.string,
              let cwd = entry["workspaceDirectory"]?.string ?? entry["cwd"]?.string ?? entry["projectRootPath"]?.string,
              !cwd.isEmpty else { return nil }
        self.id = id
        serverId = entry["serverId"]?.string
        hostLabel = entry["hostLabel"]?.string
        self.name = name
        project = entry["projectDisplayName"]?.string ?? entry["project"]?.object?["projectName"]?.string ?? name
        self.cwd = cwd
        branch = entry["branch"]?.string
    }
}
