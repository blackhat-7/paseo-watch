import Foundation

public enum WatchComputer: String, Sendable {
    case pc = "PC", mac = "Mac"

    var configuration: GatewayConfigStore {
        switch self {
        case .pc: GatewayConfigStore()
        case .mac: GatewayConfigStore(service: "org.paseowatch.gateway.mac", prefix: "PASEO_WATCH_MAC")
        }
    }

    func chatKey(_ id: HostResourceID) -> String { rawValue + ":" + id.storageKey }
}

public struct VoiceChat: Identifiable, Sendable {
    public let id: String
    public let agent: AgentSummary
    public let computer: WatchComputer
    public let waiting: Bool
    public var needsAttention: Bool { waiting || agent.status == "error" }
    public var project: String { agent.projectName ?? agent.workspace ?? agent.provider ?? "Agent" }
    public var title: String {
        let words = agent.title.split(whereSeparator: \.isWhitespace)
        let brief = words.prefix(6).joined(separator: " ")
        return WatchTimeline.summary(brief + (words.count > 6 ? "…" : ""), limit: 44)
    }
    public var label: String {
        let name = title == project ? title : "\(title), \(project)"
        return "\(name) on \(computer.rawValue)"
    }

    public var state: String {
        if waiting { return "Needs input" }
        if agent.status == "error" { return "Failed" }
        return agent.isRunning ? "Running" : "Idle"
    }

    func matches(_ query: String) -> Bool {
        let fields = [agent.title, project, agent.workspace, agent.branch, agent.provider, computer.rawValue]
        let words = Set(Self.words(fields.compactMap { $0 }.joined(separator: " ")))
        let terms = Self.words(query).filter { !["the", "my", "on"].contains($0) }
        if terms.contains("pc") && computer != .pc { return false }
        if terms.contains("mac") && computer != .mac { return false }
        return !terms.isEmpty && terms.allSatisfy(words.contains)
    }

    private static func words(_ text: String) -> [Substring] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }
    }

    static func spokenText(_ reply: String, limit: Int) -> String {
        let prose = WatchMarkdown.blocks(reply).compactMap { block -> String? in
            switch block {
            case .code: return nil
            case .paragraph(let text), .heading(let text, _), .listItem(let text, _):
                return WatchMarkdown.inline(text).map { String($0.characters) } ?? text
            }
        }.joined(separator: " ")
        let text = prose.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? "The reply contains code. Open the chat to read it." : WatchTimeline.summary(text, limit: limit)
    }

    func report(_ messages: [TimelinePreview], readReply: Bool) -> String {
        let recent = messages.suffix(from: messages.lastIndex(where: { $0.role == .user }) ?? messages.startIndex)
        if readReply, let reply = recent.last(where: { $0.role == .assistant }) {
            return Self.spokenText(reply.text, limit: 420)
        }
        if waiting { return "Waiting for your input." }
        if agent.status == "error" { return "This task failed. Open the chat for details." }
        guard agent.isRunning else { return readReply ? "No recent reply." : "This chat is idle." }
        if let activity = recent.last(where: { $0.role == .tool }), activity.status == "running" {
            switch activity.kind {
            case "edit", "write": return "Editing files."
            case "read": return "Reading files."
            case "search": return "Searching."
            case "shell": return "Running a command."
            default: return "Using a tool."
            }
        }
        if recent.last?.role == .thinking { return "Thinking." }
        return readReply ? "Still working. No reply yet." : "Still working."
    }
}

public struct VoiceFailure: LocalizedError, CustomLocalizedStringResourceConvertible {
    private let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var localizedStringResource: LocalizedStringResource { "\(message)" }
}

@MainActor
public struct VoiceChats {
    static let lastSelection = "PaseoWatch.lastSelectedChat"
    public let computers: [PaseoWatchStore]
    public let chats: [VoiceChat]
    private let remembered: String?

    public static func load(followUp: Bool = false) async -> Self {
        let remembered = UserDefaults.standard.string(forKey: lastSelection)
        if followUp, let remembered, let computer = WatchComputer(rawValue: String(remembered.prefix { $0 != ":" })) {
            let store = PaseoWatchStore(computer: computer)
            await store.loadForShortcut()
            return Self(stores: [store], remembered: remembered)
        }
        let pc = PaseoWatchStore()
        let mac = PaseoWatchStore(computer: .mac)
        async let desktop: Void = pc.loadForShortcut()
        async let laptop: Void = mac.loadForShortcut()
        _ = await (desktop, laptop)
        return Self(stores: [pc, mac], remembered: remembered)
    }

    public init(stores: [PaseoWatchStore], useSelection: Bool = false) {
        self.init(stores: stores, remembered: useSelection ? UserDefaults.standard.string(forKey: Self.lastSelection) : nil)
    }

    init(stores: [PaseoWatchStore], remembered: String?) {
        self.remembered = remembered
        computers = stores.filter { $0.state != .unconfigured }
        chats = computers.filter(\.isConnected).flatMap { store in
            let waiting = Set(store.permissions.map(\.id.hostID))
            return store.agents.map { agent in
                VoiceChat(id: store.computer.chatKey(agent.hostID), agent: agent,
                          computer: store.computer, waiting: waiting.contains(agent.hostID))
            }
        }.sorted { ($0.agent.activityAt ?? .distantPast) > ($1.agent.activityAt ?? .distantPast) }
    }

    public var offline: String {
        if computers.isEmpty { return "Open Paseo to connect a computer." }
        return computers.compactMap { store in
            guard case .failed = store.state else { return nil }
            return "\(store.computer.rawValue) is unreachable."
        }.joined(separator: " ")
    }

    public var active: [VoiceChat] { chats.filter { $0.agent.isRunning || $0.waiting } }

    public func overview(attentionOnly: Bool = false, computer: String = "") -> AgentOverview {
        let sources = computers.filter { computer.isEmpty || $0.computer.rawValue == computer }
        let matching = attentionOnly ? chats.filter(\.needsAttention) : active
        let items = matching.filter { computer.isEmpty || $0.computer.rawValue == computer }
        let connecting = sources.contains { $0.state == .connecting }
        let heading: String
        if !sources.contains(where: \.isConnected) {
            heading = connecting ? "Connecting" : "No connection"
        } else if items.isEmpty {
            heading = connecting ? "Checking agents" : attentionOnly ? "Nothing needs attention" : "No agents running"
        } else if attentionOnly {
            heading = items.count == 1 ? "One chat needs attention" : "\(items.count) chats need attention"
        } else {
            let waiting = items.filter(\.waiting).count
            let running = items.count - waiting
            heading = [running > 0 ? "\(running) running" : nil, waiting > 0 ? "\(waiting) waiting" : nil]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return AgentOverview(chats: items, heading: heading, offline: computer.isEmpty ? offline : "")
    }

    // Never silently change the recipient if a computer goes offline or a chat disappears.
    public func candidates(named name: String? = nil) throws -> [VoiceChat] {
        if let name {
            let matches = chats.filter { $0.matches(name) }
            let activeMatches = matches.filter { $0.agent.isRunning || $0.waiting }
            guard !matches.isEmpty else { throw VoiceFailure("No matching chat. \(offline)") }
            return activeMatches + matches.filter { !$0.agent.isRunning && !$0.waiting }
        }
        if let remembered {
            guard let chat = chats.first(where: { $0.id == remembered }) else {
                throw VoiceFailure("Your last chat is unavailable. \(offline) Say “Check a chat in Paseo” to choose another.")
            }
            return [chat]
        }
        guard !chats.isEmpty else { throw VoiceFailure("No chats available. \(offline)") }
        return active.isEmpty ? chats : active
    }

    private func store(for chat: VoiceChat) throws -> PaseoWatchStore {
        guard let store = computers.first(where: { $0.computer == chat.computer && $0.isConnected }),
              store.agents.contains(where: { $0.hostID == chat.agent.hostID }) else {
            throw VoiceFailure("That chat is unavailable.")
        }
        return store
    }

    public func report(for chat: VoiceChat, readReply: Bool) async throws -> String {
        let store = try store(for: chat)
        let messages = try await store.recentMessages(in: chat.agent.hostID)
        store.remember(chat.agent.hostID)
        return chat.report(messages, readReply: readReply)
    }

    public func send(_ message: String, to chat: VoiceChat) async throws {
        let store = try store(for: chat)
        guard await store.sendMessage(agentId: chat.agent.id, serverId: chat.agent.serverId, text: message) else {
            throw VoiceFailure("Couldn’t confirm delivery to \(chat.label). Check the chat before retrying.")
        }
    }
}

public struct AgentOverview: Sendable {
    public let chats: [VoiceChat]
    public let heading: String
    public let offline: String

    public var speech: String {
        var parts = [heading.replacingOccurrences(of: " · ", with: ", ") + "."]
        for chat in chats.prefix(3) {
            let state = chat.needsAttention ? ", " + chat.state.lowercased() : ""
            parts.append("\(chat.label)\(state).")
        }
        if chats.count > 3 { parts.append("And \(chats.count - 3) more.") }
        if !offline.isEmpty { parts.append(offline) }
        return parts.joined(separator: " ")
    }
}

public extension WorkspaceSummary {
    var voiceLabel: String {
        [project, name == project ? nil : name, branch].compactMap { $0 }.joined(separator: ", ")
    }

    func matchesVoiceSearch(_ phrase: String) -> Bool {
        func normalized(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .filter { $0.isLetter || $0.isNumber }
        }
        let query = normalized(phrase)
        return !query.isEmpty && normalized(voiceLabel).contains(query)
    }
}
