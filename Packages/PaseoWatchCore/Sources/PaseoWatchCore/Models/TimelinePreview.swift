public struct TimelinePreview: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable {
        case user, assistant, tool, thinking, error
    }

    public let id: String
    public let role: Role
    public let text: String
    public let status: String?
    public let detail: String?
    public let kind: String?
    let sequence: Int64?

    init(id: String, role: Role, text: String, sequence: Int64? = nil,
         status: String? = nil, detail: String? = nil, kind: String? = nil) {
        self.id = id
        self.role = role
        self.text = text
        self.sequence = sequence
        self.status = status
        self.detail = detail
        self.kind = kind
    }
}
