import AppIntents
import PaseoWatchCore
import SwiftUI

struct PaseoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AskPaseo(), phrases: [
            "Talk to \(.applicationName)", "\(.applicationName) voice", "\(.applicationName) assistant",
            "\(.applicationName) command", "Tell \(.applicationName)", "Use \(.applicationName)"
        ], shortTitle: "Talk to Paseo", systemImageName: "waveform.bubble.fill")
        AppShortcut(intent: RunningAgents(), phrases: [
            "\(.applicationName) status", "List agents in \(.applicationName)",
            "What's running in \(.applicationName)", "List my \(.applicationName) agents",
            "Check \(.applicationName) status", "How are my \(.applicationName) agents doing",
            "Which agents are running in \(.applicationName)", "What agents are running in \(.applicationName)",
            "Which of my \(.applicationName) agents are running", "How many agents are running in \(.applicationName)",
            "Show my running agents in \(.applicationName)", "Show me what's running in \(.applicationName)",
            "Tell me which agents are running in \(.applicationName)",
            "\(.applicationName) which agents are running", "\(.applicationName) what's running",
            "Show running agents in \(.applicationName)", "Which agents are running on \(.applicationName)",
            "Use \(.applicationName) and tell me which agents are running",
            "Use \(.applicationName) and tell me what agents are running",
            "Use \(.applicationName) and tell me what's running",
            "Use \(.applicationName) to tell me which agents are running",
            "Use \(.applicationName) to list my agents", "Use \(.applicationName) to show my running agents"
        ], shortTitle: "Running Agents", systemImageName: "waveform")
        AppShortcut(intent: CheckAttention(), phrases: [
            "\(.applicationName) requests",
            "What needs my attention in \(.applicationName)", "Check requests in \(.applicationName)",
            "Which agents need me in \(.applicationName)", "What's waiting for me in \(.applicationName)",
            "Use \(.applicationName) and tell me what needs my attention",
            "Use \(.applicationName) to check my requests"
        ], shortTitle: "Needs Attention", systemImageName: "hand.raised")
        AppShortcut(intent: CheckChat(), phrases: [
            "\(.applicationName) chat",
            "Check a chat in \(.applicationName)", "Check an agent in \(.applicationName)",
            "Switch chats in \(.applicationName)"
        ], shortTitle: "Check a Chat", systemImageName: "text.magnifyingglass")
        AppShortcut(intent: ReadReply(), phrases: [
            "\(.applicationName) latest reply",
            "Read the latest reply in \(.applicationName)", "Read my last \(.applicationName) reply",
            "Read my \(.applicationName) reply", "Read my last reply in \(.applicationName)",
            "Use \(.applicationName) to read my latest reply", "Use \(.applicationName) and read my latest reply"
        ], shortTitle: "Read Latest Reply", systemImageName: "speaker.wave.2")
        AppShortcut(intent: ReplyToAgent(), phrases: [
            "\(.applicationName) reply",
            "Reply in \(.applicationName)", "Tell my last agent in \(.applicationName)",
            "Send a message in \(.applicationName)"
        ], shortTitle: "Reply to Agent", systemImageName: "waveform.bubble")
        AppShortcut(intent: StartTask(), phrases: [
            "\(.applicationName) new task",
            "Start a new task in \(.applicationName)", "New task in \(.applicationName)"
        ], shortTitle: "New Task", systemImageName: "plus.bubble")
    }

    static var shortcutTileColor: ShortcutTileColor { .teal }
}

@MainActor
private func tracedSiriRequest(_ operation: @MainActor () async throws -> String) async throws -> String {
    let trace = VoiceTrace()
    trace.mark(.siri)
    do {
        let result = try await VoiceTrace.$current.withValue(trace) { try await operation() }
        trace.mark(.result)
        return result
    } catch {
        trace.mark(error is CancellationError ? .cancelled : .failed)
        throw error
    }
}

struct AskPaseo: AppIntent {
    static let title: LocalizedStringResource = "Talk to Paseo"
    static let description = IntentDescription("Use Codex to interpret a request. Confirm before starting a task or sending a reply.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Request") var request: String?
    @Parameter(title: "Choice") var choice: String?
    @Parameter(title: "Workspace") var workspace: String?
    @Parameter(title: "Change or Confirm") var review: String?
    @Parameter(title: "Task or Reply") var message: String?

    static var parameterSummary: some ParameterSummary { Summary("Talk to Paseo \(\.$request)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let response = try await tracedSiriRequest {
            async let load = VoiceChats.load()
            let words: String
            if let request { words = request }
            else {
                VoiceTrace.current?.mark(.prompt)
                words = try await $request.requestValue("What would you like to do?")
            }
            let session = await load
            let prompts = SiriPrompts(choice: $choice, workspace: $workspace, review: $review, message: $message)
            return try await session.ask(words, using: prompts)
        }
        return .result(dialog: "\(response)")
    }
}

@MainActor
private struct SiriPrompts: VoicePrompts {
    let choice, workspace, review, message: IntentParameter<String?>

    func input(_ question: String) async throws -> String {
        try await message.requestValue("\(question)")
    }

    func workspaceName(_ question: String) async throws -> String {
        try await workspace.requestValue("\(question)")
    }

    func choose(_ question: String, options: [String]) async throws -> String {
        try await choice.choose(options, prompt: "\(question)") { $0 }
    }

    func taskChoice(_ question: String, options: [String]) async throws -> String {
        let examples = options.prefix(3).joined(separator: ", ")
        return try await choice.requestValue("\(question) \(examples)")
    }

    func confirm(_ action: String, destination: String, message: String) async throws -> VoiceDecision {
        do {
            VoiceTrace.current?.mark(.review)
            let answer = try await review.requestValue("\(action) “\(message)” — \(destination)? Ready, or what should I change?")
            let decision = VoiceDecision(answer)
            if decision == .decline { VoiceTrace.current?.mark(.declined) }
            return decision
        } catch is CancellationError {
            VoiceTrace.current?.mark(.cancelled)
            return .decline
        }
    }
}

struct RunningAgents: AppIntent {
    static let title: LocalizedStringResource = "Running Agents"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let session = await VoiceChats.load()
        let overview = session.overview()
        return .result(dialog: "\(overview.speech)", view: OverviewSnippet(overview: overview))
    }
}

struct CheckAttention: AppIntent {
    static let title: LocalizedStringResource = "Agents Needing Attention"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let session = await VoiceChats.load()
        let overview = session.overview(attentionOnly: true)
        return .result(dialog: "\(overview.speech)", view: OverviewSnippet(overview: overview))
    }
}

private struct OverviewSnippet: View {
    let overview: AgentOverview

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(overview.heading).font(.headline)
            ForEach(overview.chats.prefix(5)) { chat in
                ActivityRow(chat: chat)
            }
            if overview.chats.count > 5 { Text("+\(overview.chats.count - 5) more").font(.caption) }
            if !overview.offline.isEmpty { Text(overview.offline).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
    }
}

// Preserve the exact set shown to the user even if another agent finishes while Siri is asking.
private extension IntentParameter where Value == String? {
    func confirmSend(_ text: String, dialog: IntentDialog) async throws -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw VoiceFailure("I didn’t hear a message.")
        }
        do {
            return try await requestConfirmation(for: text, dialog: dialog)
        } catch is CancellationError {
            return false
        }
    }

    @MainActor
    func choose<Item>(_ items: [Item], prompt: IntentDialog, label: (Item) -> String) async throws -> Item {
        guard let first = items.first else { throw VoiceFailure("No choices available.") }
        if items.count == 1 { return first }
        let names = items.map(label)
        let more = "More options"
        // Keep choices short enough to say aloud. Number identical names across pages.
        for start in stride(from: 0, to: items.count, by: 4) {
            let end = min(start + 4, items.count)
            var choices = (start..<end).map { index in
                let name = names[index]
                let duplicate = names.firstIndex(of: name) != names.lastIndex(of: name)
                return duplicate || name == more ? "Option \(index + 1), \(name)" : name
            }
            if end < items.count { choices.append(more) }
            let answer = try await requestDisambiguation(among: choices, dialog: prompt)
            if answer == more { continue }
            guard let index = choices.firstIndex(of: answer), choices.lastIndex(of: answer) == index else { break }
            return items[start + index]
        }
        throw VoiceFailure("Choose a listed option.")
    }

    @MainActor
    func selectChat(in session: VoiceChats, named name: String?) async throws -> VoiceChat {
        let matches = try session.candidates(named: name)
        return try await choose(matches, prompt: "Which chat?") { chat in
            let branch = chat.agent.branch.map { ", " + $0 } ?? ""
            return "\(chat.label)\(branch), \(chat.state)"
        }
    }
}

struct CheckChat: AppIntent {
    static let title: LocalizedStringResource = "Check a Chat"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Project or Chat") var chat: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        async let load = VoiceChats.load()
        let name: String
        if let chat { name = chat }
        else { name = try await $chat.requestValue("Which project or task?") }
        let session = await load
        let target = try await $chat.selectChat(in: session, named: name)
        let activity = try await session.report(for: target, readReply: false)
        return .result(dialog: "\(target.label). \(activity)")
    }
}

struct ReadReply: AppIntent {
    static let title: LocalizedStringResource = "Read Latest Reply"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Project or Chat") var chat: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let session = await VoiceChats.load(followUp: chat == nil)
        let target = try await $chat.selectChat(in: session, named: chat)
        let reply = try await session.report(for: target, readReply: true)
        return .result(dialog: "\(target.label). \(reply)")
    }
}

struct ReplyToAgent: AppIntent {
    static let title: LocalizedStringResource = "Reply to Agent"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Project or Chat") var chat: String?
    @Parameter(title: "Message") var message: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let response = try await tracedSiriRequest {
            let session = await VoiceChats.load(followUp: chat == nil)
            let target = try await $chat.selectChat(in: session, named: chat)
            let text: String
            if let message { text = message }
            else { text = try await $message.requestValue("What should I tell \(target.label)?") }
            guard try await $message.confirmSend(text, dialog: "Send “\(text)” to \(target.label)?") else {
                return "Cancelled. No message sent."
            }
            try Task.checkCancellation()
            try await session.send(text, to: target)
            return "Sent to \(target.label)."
        }
        return .result(dialog: "\(response)")
    }
}

struct StartTask: AppIntent {
    static let title: LocalizedStringResource = "Start a New Task"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Computer") var computer: String?
    @Parameter(title: "Workspace") var workspace: String?
    @Parameter(title: "Model") var model: String?
    @Parameter(title: "Change or Confirm") var review: String?
    @Parameter(title: "Task") var task: String?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let response = try await tracedSiriRequest {
            let session = await VoiceChats.load()
            let prompts = SiriPrompts(choice: $computer, workspace: $workspace, review: $review, message: $task)
            return try await session.startTask(computer: computer, workspace: workspace,
                                               model: model, task: task, using: prompts)
        }
        return .result(dialog: "\(response)")
    }
}
