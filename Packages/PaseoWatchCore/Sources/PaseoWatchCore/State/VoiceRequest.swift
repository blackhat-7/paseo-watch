import Foundation

// The interpreter supplies search terms only. Every ID, path and model comes from Paseo.
struct VoiceRequest: Decodable, Sendable {
    enum Action: String, Decodable { case running, attention, check, read, reply, start, quick, clarify, blocked, cancel, append }
    let action: Action
    var computer, chat, workspace, message, model, effort: String
    var localOnly: Bool

    // Split only a leading launch instruction. A phrase inside the work
    // ("write a guide to starting a chat") must remain exactly as spoken.
    private static var launchPrefix: Regex<(Substring, Substring?)> {
        #/
        (?:(?:hey\s+)?(?:siri|paseo)[,\s]+)?
        (?:(?:please|(?:can|could|would|will)\s+you|i\s+(?:want|need)\s+you\s+to|(?:ask|tell)\s+paseo\s+to)[,\s]+)*
        (?:on\s+(?:my\s+)?(pc|mac|macbook|desktop|laptop)[,\s]+)?
        (?:(?:start|create|open|begin|launch|make|spawn|set\s+up)\s+(?:(?:a|an|the|another|me\s+a)\s+)?(?:new\s+)?|new\s+)
        (?:task|agent|chat|conversation|session)\b
        /#.ignoresCase()
    }

    static func taskSetup(_ text: String) -> Self? {
        guard let prefix = text.prefixMatch(of: launchPrefix) else { return nil }
        let settings = #/
            (?:\s+in\s+(?:(?:my|the)\s+)?([\w-]+)(?:\s+(?:folder|workspace|project))?)?
            (?:\s+(?:on|of)\s+(?:(?:my|the)\s+)?(pc|mac|macbook|desktop|laptop))?
            /#
        guard let match = text[prefix.range.upperBound...].lowercased().wholeMatch(of: settings) else { return nil }
        let host = match.2 ?? prefix.1
        let computer = host.map { ["pc", "desktop"].contains($0.lowercased()) ? "PC" : "Mac" } ?? ""
        return VoiceRequest(action: .start, computer: computer, chat: "",
                            workspace: match.1.map(String.init) ?? "", message: "",
                            model: "", effort: "", localOnly: false)
    }

    static func launch(_ spoken: String) -> Self? {
        guard let prefix = spoken.prefixMatch(of: launchPrefix) else { return nil }
        let boundary = #/
            (?:[,.;:!?]?\s+(?:and(?:\s+then)?|to|then|that\s+will)\s+|[,.;:!?]\s+)
            (?:(?:ask|tell)\s+it\s+to\s+)?
            /#.ignoresCase()
        for separator in spoken[prefix.range.upperBound...].matches(of: boundary) {
            guard var setup = taskSetup(String(spoken[..<separator.range.lowerBound])) else { continue }
            let body = spoken[separator.range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            // A comma can also separate two settings.
            if body.prefixMatch(of: #/(?i)(?:in|on|using|with)\s+/#) != nil { continue }
            setup.message = body
            return setup
        }
        return nil
    }

    static func isLaunch(_ words: String) -> Bool { words.prefixMatch(of: launchPrefix) != nil }

    // Use the model's extraction for more complex routing only if it actually
    // occurs in the transcript. Never let the setup become the agent prompt.
    func work(in spoken: String) -> String {
        if let launch = Self.launch(spoken) { return launch.message }
        guard Self.isLaunch(spoken) else { return spoken }
        if !message.isEmpty, spoken.contains(message), !Self.isLaunch(message) { return message }
        return ""
    }
}

public enum VoiceTask {
    public static func missingDetail(_ text: String) -> String? {
        let verb = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if verb.isEmpty { return "What should this chat work on?" }
        guard ["check", "find", "summarize", "search", "read", "list", "explain", "compare", "review"].contains(verb) else { return nil }
        return "What should I \(verb)?"
    }

    public static func canSend(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return missingDetail(words) == nil && !VoiceRequest.isLaunch(words)
    }

    public static func completing(_ text: String, with detail: String) -> String {
        let prefix = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let addition = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let restarts = addition.lowercased().hasPrefix(prefix.lowercased() + " ")
            || addition.caseInsensitiveCompare(prefix) == .orderedSame
        if prefix.isEmpty || VoiceRequest.isLaunch(prefix) || restarts { return addition }
        return prefix + " " + addition
    }
}

// A reply to a review must explicitly accept. Model output cannot confirm it.
public enum VoiceDecision: Equatable, Sendable {
    case accept, decline, revise(String)

    public init(_ answer: String) {
        let words = answer.lowercased().split { $0.isWhitespace || $0.isPunctuation }.joined(separator: " ")
        switch words {
        case "yes", "yes please", "yes go ahead", "yes do it", "yes start it", "yes send it",
             "yep", "yeah", "okay go ahead", "ok go ahead",
             "ready", "go ahead", "do it", "confirm", "send", "send it", "start", "start it":
            self = .accept
        case "", "no", "no thanks", "no thank you", "nope", "cancel", "cancel it", "stop", "never mind", "nevermind":
            self = .decline
        default: self = .revise(answer)
        }
    }
}

@MainActor
public protocol VoicePrompts {
    func input(_ question: String) async throws -> String
    func workspaceName(_ question: String) async throws -> String
    func choose(_ question: String, options: [String]) async throws -> String
    func taskChoice(_ question: String, options: [String]) async throws -> String
    func confirm(_ action: String, destination: String, message: String) async throws -> VoiceDecision
    func reviewDraft(_ text: String, destination: String) async throws -> String?
    func preparing(_ computer: WatchComputer)
    func submitting(_ computer: WatchComputer)
}

@MainActor
public protocol QuickAskPrompts: VoicePrompts {
    func preview(_ destination: String, on computer: WatchComputer, task: String) async throws
    func openChat(on computer: WatchComputer, id: HostResourceID, prompt: String)
}

public extension VoicePrompts {
    func preparing(_ computer: WatchComputer) {}
    func submitting(_ computer: WatchComputer) {}

    func reviewDraft(_ text: String, destination: String) async throws -> String? {
        var draft = text
        if let question = VoiceTask.missingDetail(draft) {
            let detail = try await input(question)
            guard VoiceDecision(detail) != .decline else { return nil }
            draft = VoiceTask.completing(draft, with: detail)
        }
        while !draft.isEmpty {
            try Task.checkCancellation()
            switch try await confirm("Start", destination: destination, message: draft) {
            case .accept: return draft
            case .decline: return nil
            case .revise(let replacement): draft = replacement
            }
        }
        return nil
    }

    func taskChoice(_ question: String, options: [String]) async throws -> String { try await choose(question, options: options) }
    func workspaceName(_ question: String) async throws -> String { try await input(question) }
}

private extension VoicePrompts {
    // Resolve positions against the choices just offered. The interpreter never sees them.
    func taskAnswer(_ question: String, options: [String]) async throws -> String {
        let answer = try await taskChoice(question, options: options)
        if options.contains(answer) { return answer }
        let words = answer.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let ordinal = #/(?:(?:use|choose|pick) )?(?:the )?(first|1st|one|1|second|2nd|two|2|third|3rd|three|3)(?: one| option)?/#
        guard let match = words.wholeMatch(of: ordinal) else { return answer }
        let index: Int
        switch match.1 {
        case "first", "1st", "one", "1": index = 0
        case "second", "2nd", "two", "2": index = 1
        default: index = 2
        }
        return options.indices.contains(index) ? options[index] : answer
    }

    func select<T>(_ items: [T], question: String, label: (T) -> String) async throws -> T {
        guard let first = items.first else { throw VoiceFailure("No matching options.") }
        if items.count == 1 { return first }
        let labels = items.map(label)
        let names = labels.enumerated().map { index, value in
            labels.firstIndex(of: value) == labels.lastIndex(of: value) ? value : "Option \(index + 1), \(value)"
        }
        let answer = try await choose(question, options: names)
        guard let index = names.firstIndex(of: answer), names.lastIndex(of: answer) == index else {
            throw VoiceFailure("I couldn’t distinguish those choices. Try a more specific name.")
        }
        return items[index]
    }
}

private extension String {
    var spokenKey: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
    }
}

extension VoiceRequest {
    var wantsSol: Bool {
        !localOnly && ["sol", "62sol", "gpt62sol", "codexgpt62sol"].contains(model.spokenKey)
    }

    func models(in store: [AgentModel]) -> [AgentModel] {
        let eligible = localOnly ? store.filter(\.isLocal) : store
        guard !model.isEmpty else { return eligible }
        let key = model.spokenKey
        guard !key.isEmpty else { return [] }
        let exact = eligible.filter { item in
            let name = item.model.split(separator: "/").last.map(String.init) ?? item.model
            return [item.id, item.model, name].contains { $0.spokenKey == key }
        }
        if !exact.isEmpty { return exact }
        let provider = eligible.filter { $0.provider.spokenKey == key }
        if !provider.isEmpty {
            let defaults = provider.filter(\.isDefault)
            return defaults.isEmpty ? provider : defaults
        }
        return eligible.filter { $0.id.spokenKey.contains(key) }
    }

    func places(in workspaces: [WorkspaceSummary], named name: String) -> [WorkspaceSummary] {
        guard !name.isEmpty else { return workspaces }
        let key = name.spokenKey
        guard !key.isEmpty else { return [] }
        let exact = workspaces.filter { $0.name.spokenKey == key }
        if !exact.isEmpty { return exact }
        return workspaces.filter {
            $0.matchesVoiceSearch(name) || URL(fileURLWithPath: $0.cwd).lastPathComponent.spokenKey == key
        }
    }
}

// Read-only work can finish while the wrist is down. Only the visible
// dialogue can consume the result and reach the existing submission gates.
public struct VoicePlan: Sendable {
    enum Route: Sendable {
        case answer(String), setup(VoiceRequest), interpreted(VoiceRequest), retry
    }

    public let text: String
    let quick: Bool
    let route: Route

    public var needsRetry: Bool {
        if case .retry = route { return true }
        return false
    }
}

extension VoiceChats {
    public func startTask(computer: String?, workspace: String?, model: String?, task: String?,
                          using prompts: any VoicePrompts) async throws -> String {
        let setup = VoiceRequest(action: .start, computer: computer ?? "", chat: "", workspace: workspace ?? "",
                                 message: task ?? "", model: model ?? "", effort: "", localOnly: false)
        return try await start(setup, using: prompts)
    }

    private var interpreter: PaseoWatchStore? {
        let available = computers.filter { $0.isConnected && $0.canInterpret }
        return available.first(where: { $0.computer == .pc }) ?? available.first
    }

    public func ask(_ text: String, using prompts: any VoicePrompts, quick: Bool = false) async throws -> String {
        let plan = try await prepare(text, quick: quick)
        return try await perform(plan, using: prompts)
    }

    // The Watch may suspend between network calls. Ask the host to interpret
    // the recording in the same round trip, without ever starting agent work.
    public func prepareRecording(_ audio: Data, on host: PaseoWatchStore) async throws -> VoicePlan? {
        let (text, intent) = try await host.recording(audio, format: .aac, quick: true)
        try Task.checkCancellation()
        guard !text.isEmpty, VoiceDecision(text) != .decline else {
            VoiceTrace.current?.mark(text.isEmpty ? .emptyTranscript : .declined)
            return nil
        }
        if let builtIn = localPlan(text, quick: true) { return builtIn }
        guard let intent else {
            VoiceTrace.current?.mark(.retryNeeded)
            return VoicePlan(text: text, quick: true, route: .retry)
        }
        return routedPlan(text, quick: true, request: intent)
    }

    public func prepare(_ text: String, quick: Bool) async throws -> VoicePlan {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { throw VoiceFailure("I didn’t hear a request.") }
        if let builtIn = localPlan(spoken, quick: quick) { return builtIn }
        guard let interpreter else { throw VoiceFailure("Voice requests are unavailable. \(offline)") }
        let request = try await interpreter.interpret(spoken, context: quick ? "quick" : nil)
        try Task.checkCancellation()
        return routedPlan(spoken, quick: quick, request: request)
    }

    private func localPlan(_ spoken: String, quick: Bool) -> VoicePlan? {
        func plan(_ route: VoicePlan.Route) -> VoicePlan {
            VoicePlan(text: spoken, quick: quick, route: route)
        }
        if VoiceDecision(spoken) == .decline { return plan(.answer("Cancelled.")) }
        if quick, VoiceDecision(spoken) == .accept { return plan(.answer("Nothing to confirm.")) }
        // Repeat status checks are common during a turn. They only need the live snapshot.
        let question = spoken.lowercased().trimmingCharacters(in: .punctuationCharacters)
        switch question {
        case "which agents are running", "what agents are running", "what's running", "what’s running",
             "what is running", "list my agents", "use paseo and tell me which agents are running":
            return plan(.answer(overview().speech))
        case "what needs my attention", "which agents need me":
            return plan(.answer(overview(attentionOnly: true).speech))
        default: break
        }
        if let setup = VoiceRequest.taskSetup(question) {
            return plan(.setup(setup))
        }
        // A dangling verb has no object for a second model to recover.
        let launch = VoiceRequest.launch(spoken)
        if let launch, VoiceTask.missingDetail(launch.message) != nil {
            return plan(.interpreted(launch))
        }
        return nil
    }

    private func routedPlan(_ spoken: String, quick: Bool, request: VoiceRequest) -> VoicePlan {
        var request = request
        if let launch = VoiceRequest.launch(spoken), [.quick, .start, .clarify].contains(request.action) {
            if request.computer.isEmpty { request.computer = launch.computer }
            if request.workspace.isEmpty { request.workspace = launch.workspace }
        }
        return VoicePlan(text: spoken, quick: quick, route: .interpreted(request))
    }

    public func perform(_ plan: VoicePlan, using prompts: any VoicePrompts) async throws -> String {
        try Task.checkCancellation()
        let spoken = plan.text
        let quick = plan.quick
        let request: VoiceRequest
        switch plan.route {
        case .retry: throw VoiceFailure("Couldn’t interpret this request. Nothing was sent.")
        case .answer(let text): return text
        case .setup(let setup): return try await start(setup, using: prompts)
        case .interpreted(let route): request = route
        }
        guard computers.contains(where: { $0.isConnected && (request.computer.isEmpty || request.computer == $0.computer.rawValue) })
            else { throw VoiceFailure("That computer is unavailable. \(offline)") }
        switch request.action {
        case .running, .attention:
            return overview(attentionOnly: request.action == .attention, computer: request.computer).speech
        case .check, .read, .reply:
            let matches: [VoiceChat]
            if !request.chat.isEmpty {
                matches = try candidates(named: request.chat).filter { request.computer.isEmpty || $0.computer.rawValue == request.computer }
            } else if !request.computer.isEmpty {
                let scoped = chats.filter { $0.computer.rawValue == request.computer }
                let active = scoped.filter { $0.agent.isRunning || $0.waiting }
                matches = active.isEmpty ? scoped : active
            } else {
                matches = try candidates()
            }
            guard !matches.isEmpty else { throw VoiceFailure("I couldn’t find that chat on this computer.") }
            let target = try await prompts.select(matches, question: "Which chat?") { $0.label + ", " + $0.state }
            if request.action != .reply {
                let response = try await report(for: target, readReply: request.action == .read)
                return "\(target.label). \(response)"
            }
            var message = request.message
            if message.isEmpty {
                message = try await prompts.input("What should I tell \(target.label)?")
                if VoiceDecision(message) == .decline { return "Cancelled. No message sent." }
            }
            while !message.isEmpty {
                switch try await prompts.confirm("Send", destination: target.label, message: message) {
                case .decline: return "Cancelled. No message sent."
                case .accept:
                    try Task.checkCancellation()
                    prompts.submitting(target.computer)
                    try await send(message, to: target)
                    return "Sent to \(target.label)."
                case .revise(let words):
                    guard let interpreter else { throw VoiceFailure("Voice editing is unavailable.") }
                    let edit = try await interpreter.interpret(words, context: "reply")
                    if edit.action == .cancel { return "Cancelled. No message sent." }
                    guard [.reply, .append].contains(edit.action), !edit.message.isEmpty, edit.chat.isEmpty,
                          edit.computer.isEmpty, edit.model.isEmpty, edit.effort.isEmpty else {
                        throw VoiceFailure("No message sent. Choose the chat again to change the recipient.")
                    }
                    message = edit.action == .append ? message + "\n" + edit.message : edit.message
                }
            }
            return "Cancelled. No message sent."
        case .quick, .clarify, .start:
            let standard = request.chat.isEmpty && ["", "downloads"].contains(request.workspace.spokenKey)
                && (request.model.isEmpty || request.wantsSol || (request.localOnly && request.model.spokenKey == "lct"))
            if request.action == .quick && (!quick || !(prompts is any QuickAskPrompts)) {
                throw VoiceFailure("This shortcut needs a confirmed task.")
            }
            let work = request.work(in: spoken)
            if standard && (quick || request.action == .clarify || !request.message.isEmpty) {
                let clear = request.action == .quick || (request.action == .start && !request.message.isEmpty)
                let review = !quick || !clear || !VoiceTask.canSend(work)
                return try await quickAsk(work, request: request, review: review, using: prompts)
            }
            guard request.chat.isEmpty else {
                throw VoiceFailure("Open the intended chat to reply. Nothing was sent.")
            }
            var draft = request
            if VoiceRequest.isLaunch(spoken) || request.action != .start || (quick && draft.message.isEmpty) {
                draft.message = work
            }
            return try await start(draft, using: prompts)
        case .cancel: return "Cancelled."
        case .blocked:
            VoiceTrace.current?.mark(.blocked)
            return "Use the controls in the chat for that action. Nothing was sent."
        case .append:
            throw VoiceFailure("There’s no draft to add to.")
        }
    }
}

// Keep the draft on the Watch. The interpreter receives just the new words and
// the kind of question, never the draft, catalog or previous conversation.
private extension VoiceRequest {
    // An isolated name like “Glimmer” makes sense alongside the list on the
    // Watch, but the remote interpreter deliberately never sees that list.
    mutating func applyCatalogAnswer(_ words: String, available: [AgentModel]) -> Bool {
        let key = words.spokenKey
        if !model.isEmpty, let level = models(in: available).first?.efforts.first(where: {
            key == $0.spokenKey || key == $0.spokenKey + "effort"
        }) {
            effort = level
            return true
        }
        let name = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let local = name.hasPrefix("local ")
        var candidate = self
        candidate.model = local ? String(name.dropFirst(6)) : name
        candidate.localOnly = localOnly || local
        guard candidate.model.spokenKey.count >= 3, !candidate.models(in: available).isEmpty else { return false }
        self = candidate
        return true
    }

    var hasChanges: Bool {
        localOnly || ![computer, workspace, model, effort, message].allSatisfy(\.isEmpty)
    }

    mutating func merge(_ edit: VoiceRequest) {
        if !edit.computer.isEmpty { computer = edit.computer }
        if !edit.workspace.isEmpty { workspace = edit.workspace }
        if !edit.model.isEmpty { model = edit.model == "default" ? "" : edit.model }
        if !edit.effort.isEmpty { effort = edit.effort == "default" ? "" : edit.effort }
        localOnly = localOnly || edit.localOnly
        if !edit.message.isEmpty {
            message = edit.action == .append && !message.isEmpty ? message + "\n" + edit.message : edit.message
        }
    }
}

private extension VoiceChats {
    // Pin a single computer before loading the catalog. Only an omitted
    // destination may fall back, and never after a submission.
    func taskHost(_ name: String) throws -> PaseoWatchStore {
        let online = computers.filter(\.isConnected)
        if !name.isEmpty {
            guard let match = online.first(where: { $0.computer.rawValue.spokenKey == name.spokenKey }) else {
                VoiceTrace.current?.mark(.offline)
                throw VoiceFailure("That computer is unavailable. \(offline)")
            }
            return match
        }
        guard let host = online.first(where: { $0.computer == .pc }) ?? online.first else {
            VoiceTrace.current?.mark(.offline)
            throw VoiceFailure("No computer is online. Nothing started.")
        }
        return host
    }

    func quickAsk(_ text: String, request: VoiceRequest, review: Bool, using prompts: any VoicePrompts) async throws -> String {
        let host = try taskHost(request.computer)
        guard case .connected(let server) = host.state else { throw VoiceFailure(offline) }
        let name = host.computer.rawValue
        let localOnly = request.localOnly
        guard !host.isLoadingWorkspaces else { throw VoiceFailure("\(name) is refreshing workspaces. Try again.") }
        prompts.preparing(host.computer)
        await host.loadWorkspaces(downloads: true)
        try Task.checkCancellation()
        guard host.workspaceError == nil, host.workspaces.count == 1, let downloads = host.workspaces.first,
              downloads.serverId == server, URL(fileURLWithPath: downloads.cwd).lastPathComponent == "Downloads" else {
            VoiceTrace.current?.mark(.noWorkspace, computer: host.computer)
            throw VoiceFailure("Couldn’t find Downloads on \(name). Nothing started.")
        }
        let catalog = host.models.filter { $0.serverId == server }
        let local = catalog.filter {
            host.computer == .pc && !request.wantsSol && $0.isLocal && $0.id.hasPrefix("omp/lct/") && $0.efforts.contains("high")
        }
        guard local.count <= 1 else {
            VoiceTrace.current?.mark(.ambiguousModel, computer: host.computer)
            throw VoiceFailure("Several local models are running. Specify one by name.")
        }
        let sol = catalog.first { $0.id == "codex/gpt-6.2-sol" && $0.efforts.contains("medium") }
        guard let model = local.first ?? (localOnly ? nil : sol) else {
            VoiceTrace.current?.mark(.noModel, computer: host.computer)
            throw VoiceFailure(localOnly ? "No local model is ready on \(name)." : "Neither local nor Sol is ready on \(name).")
        }
        let effort = request.effort.isEmpty ? (local.isEmpty ? "medium" : "high") : request.effort
        guard model.efforts.contains(effort) else {
            throw VoiceFailure("That model doesn’t support \(effort) effort. Nothing started.")
        }
        let label = (local.isEmpty ? "Sol 6.2" : "Local") + " · " + effort.capitalized
        let prompt: String
        if !review, let watch = prompts as? any QuickAskPrompts {
            try await watch.preview(label, on: host.computer, task: text)
            prompt = text
        } else {
            VoiceTrace.current?.mark(.draft)
            guard let approved = try await prompts.reviewDraft(text, destination: "\(name) · Downloads · \(label)"),
                  !approved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "Cancelled." }
            prompt = approved.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard VoiceTask.canSend(prompt) else { throw VoiceFailure("The task is incomplete. Nothing started.") }
        try Task.checkCancellation()
        prompts.submitting(host.computer)
        guard let id = await host.createAgent(workspaceID: downloads.hostID, model: model, effort: effort, prompt: prompt) else {
            throw VoiceFailure("Couldn’t confirm the task. Check \(name) chats before retrying.")
        }
        (prompts as? any QuickAskPrompts)?.openChat(on: host.computer, id: .init(serverId: server, resourceId: id), prompt: prompt)
        return "Started in Downloads on \(name)."
    }

    func start(_ initial: VoiceRequest, using prompts: any VoicePrompts) async throws -> String {
        _ = try taskHost(initial.computer)
        var draft = initial
        var picked: HostResourceID?
        let cancelled = "Cancelled. No task started."

        var loaded: [WatchComputer: Bool] = [:]
        func loadCatalog() async throws -> PaseoWatchStore {
            let host = try taskHost(draft.computer)
            let downloads = draft.workspace.isEmpty || draft.workspace.spokenKey == "downloads"
            if loaded[host.computer] != downloads {
                prompts.preparing(host.computer)
                await host.loadWorkspaces(downloads: downloads)
                try Task.checkCancellation()
                if let error = host.workspaceError { throw VoiceFailure(error) }
                loaded[host.computer] = downloads
            }
            return host
        }

        // Any answer may fill several fields or change an earlier choice.
        func update(_ answer: String, context: String) async throws -> Bool {
            var words = answer
            var field = context
            while true {
                try Task.checkCancellation()
                if VoiceDecision(words) == .decline { return false }
                if field == "review" || field == "model" {
                    let catalog = try taskHost(draft.computer).models.filter { $0.serverId == picked?.serverId }
                    if draft.applyCatalogAnswer(words, available: catalog) { return true }
                }
                guard let interpreter else {
                    if field == "task" { draft.message = words }
                    else if field == "workspace" { draft.workspace = words }
                    else { throw VoiceFailure("Voice editing is unavailable. Nothing started.") }
                    return true
                }
                let edit = try await interpreter.interpret(words, context: field)
                if edit.action == .cancel { return false }
                if (edit.action == .start || edit.action == .append) && edit.hasChanges {
                    if !edit.workspace.isEmpty || !edit.computer.isEmpty { picked = nil }
                    draft.merge(edit)
                    return true
                }

                if field == "task" || field == "workspace" {
                    let host = try await loadCatalog()
                    if draft.applyCatalogAnswer(words, available: host.models) { return true }
                }

                // Ambiguity must never erase the draft or count as approval.
                let terms = words.lowercased().split { !$0.isLetter }
                if terms.contains("model") || field == "model" {
                    field = "model"
                    words = try await prompts.input("Which model would you like?")
                } else if terms.contains("effort") {
                    words = try await prompts.input("What effort level would you like?")
                } else if field == "task" {
                    // The answer can itself be the whole task (for example, “Hello”).
                    // Show its exact text in the draft. Only a later review can send it.
                    draft.message = words
                    draft.localOnly = draft.localOnly || edit.localOnly
                    return true
                } else if field == "review" {
                    words = try await prompts.input("I kept your draft. What would you like to change?")
                } else {
                    // Show the same choices again, including the original labels.
                    return true
                }
                if VoiceDecision(words) == .accept { return true }
            }
        }

        while true {
            try Task.checkCancellation()
            if !draft.message.isEmpty, !VoiceTask.canSend(draft.message) {
                let stripped = VoiceRequest.launch(draft.message)?.message ?? draft.message
                if VoiceTask.canSend(stripped) {
                    draft.message = stripped
                } else {
                    let question = VoiceTask.missingDetail(stripped) ?? "What should this chat work on?"
                    let more = try await prompts.input(question)
                    if VoiceDecision(more) == .decline { return cancelled }
                    draft.message = VoiceTask.completing(stripped, with: more)
                    continue
                }
            }
            if draft.message.isEmpty {
                let question = draft.workspace.isEmpty ? "What would you like to work on?" : "What should I do in \(draft.workspace)?"
                let words = try await prompts.input(question)
                guard try await update(words, context: "task") else { return cancelled }
                continue
            }

            let store = try await loadCatalog()
            let host = store.computer.rawValue
            let available = draft.models(in: store.models)
            let servers = Set(available.map(\.serverId))
            let workspace = draft.workspace.isEmpty ? "Downloads" : draft.workspace
            let places = draft.places(in: store.workspaces.filter { servers.contains($0.serverId) }, named: workspace)
            guard !places.isEmpty else {
                let kind = draft.localOnly ? "local model" : "model"
                throw VoiceFailure("No matching \(kind) and workspace on \(host). Nothing started.")
            }
            let place: WorkspaceSummary
            if let picked, let choice = places.first(where: { $0.hostID == picked }) {
                place = choice
            } else if places.count == 1 {
                place = places[0]
            } else {
                let question = "Which workspace on \(host)?"
                let labels = places.map(\.voiceLabel)
                let answer = labels.count > 4 ? try await prompts.workspaceName(question)
                    : try await prompts.taskAnswer(question, options: labels)
                let matches = places.filter { $0.voiceLabel.spokenKey == answer.spokenKey || $0.name.spokenKey == answer.spokenKey }
                if matches.count == 1 {
                    place = matches[0]
                } else {
                    guard try await update(answer, context: "workspace") else { return cancelled }
                    continue
                }
            }
            draft.computer = host
            draft.workspace = place.name
            picked = place.hostID
            let models = available.filter { $0.serverId == place.serverId }
            let selected: AgentModel
            if draft.model.isEmpty && !draft.localOnly, let preferred = store.preferredModel(for: place.serverId) {
                selected = preferred
            } else if models.count == 1 {
                selected = models[0]
            } else {
                let names = models.map { $0.isLocal ? "local " + $0.id : $0.id }
                let answer = try await prompts.taskAnswer("Which model?", options: names)
                if let index = names.firstIndex(of: answer) {
                    selected = models[index]
                } else if ["local", "thelocalone", "localone"].contains(answer.spokenKey),
                          models.filter(\.isLocal).count == 1, let local = models.first(where: \.isLocal) {
                    selected = local
                } else {
                    guard try await update(answer, context: "model") else { return cancelled }
                    continue
                }
            }
            let level = draft.effort.isEmpty ? selected.defaultEffort : draft.effort
            if let level, !selected.efforts.contains(level) {
                throw VoiceFailure("That model doesn’t support \(level) effort. Nothing started.")
            }
            let modelLabel = selected.isLocal ? "local " + selected.id : selected.id
            let details = [place.voiceLabel + " on " + host, modelLabel, level.map { $0 + " effort" }]
                .compactMap { $0 }.joined(separator: ", ")
            switch try await prompts.confirm("Start", destination: details, message: draft.message) {
            case .decline: return cancelled
            case .revise(let words):
                draft.model = selected.id
                guard try await update(words, context: "review") else { return cancelled }
            case .accept:
                try Task.checkCancellation()
                prompts.submitting(store.computer)
                guard let id = await store.createAgent(workspaceID: place.hostID, model: selected,
                                                       effort: level, prompt: draft.message) else {
                    throw VoiceFailure(store.agentCreationError ?? "Couldn’t confirm the new task.")
                }
                (prompts as? any QuickAskPrompts)?.openChat(on: store.computer,
                    id: .init(serverId: place.serverId, resourceId: id), prompt: draft.message)
                return "Started in \(place.name) on \(host)."
            }
        }
    }
}
