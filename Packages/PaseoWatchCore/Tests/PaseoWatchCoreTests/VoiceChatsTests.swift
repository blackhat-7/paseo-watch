import Foundation
import XCTest
@testable import PaseoWatchCore

final class VoiceChatsTests: XCTestCase {
    @MainActor
    func testSiriAndHomeShowSameRunningAndWaitingChatsWithNoInterpreterRoundTrip() async throws {
        let desktop = VoiceGateway(), laptop = VoiceGateway()
        let pc = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in desktop })
        let mac = PaseoWatchStore(computer: .mac, gatewayStorage: VoiceConfig(), gatewayFactory: { _ in laptop })
        let stores = [pc, mac]
        XCTAssertEqual(VoiceChats(stores: stores).overview().heading, "Connecting")
        await laptop.setWaiting(true)
        await pc.loadForShortcut()
        await mac.loadForShortcut()
        let snapshot = VoiceChats(stores: stores)
        let home = snapshot.overview()
        XCTAssertEqual(home.heading, "1 running · 1 waiting")
        XCTAssertEqual(Set(home.chats.map(\.id)).count, 2)
        XCTAssertEqual(snapshot.overview(attentionOnly: true).chats.map(\.computer), [.mac])
        XCTAssertEqual(snapshot.overview(computer: "PC").heading, "1 running")
        for phrase in ["Use Paseo and tell me which agents are running", "Which agents are running?"] {
            let answer = try await snapshot.ask(phrase, using: PromptFixture())
            XCTAssertEqual(answer, home.speech)
            XCTAssertTrue(answer.contains("API migration, Backend on PC"))
            XCTAssertTrue(answer.contains("Mac, needs input"))
        }
        let requests = await desktop.requests
        XCTAssertTrue(requests.isEmpty)

        await desktop.setStatus(nil)
        await pc.loadForShortcut()
        let partial = VoiceChats(stores: stores).overview()
        XCTAssertEqual(partial.chats.map(\.computer), [.mac])
        XCTAssertTrue(partial.speech.contains("PC is unreachable"))
        await laptop.setWaiting(false)
        await laptop.setStatus("idle")
        await mac.loadForShortcut()
        XCTAssertEqual(VoiceChats(stores: stores).overview().heading, "No agents running")
        await laptop.setStatus(nil)
        await mac.loadForShortcut()
        XCTAssertEqual(VoiceChats(stores: stores).overview().heading, "No connection")
    }

    @MainActor
    func testRememberedChatSurvivesReorderingAndNeverMovesToAnotherComputer() async throws {
        let suite = "VoiceChatsTests." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let desktop = VoiceGateway(), laptop = VoiceGateway()
        let config = VoiceConfig()
        let pc = PaseoWatchStore(gatewayStorage: config, gatewayFactory: { _ in desktop }, preferences: preferences)
        let mac = PaseoWatchStore(computer: .mac, gatewayStorage: config, gatewayFactory: { _ in laptop }, preferences: preferences)
        await pc.loadForShortcut()
        await mac.loadForShortcut()
        func selection() -> VoiceChats {
            VoiceChats(stores: [pc, mac], remembered: preferences.string(forKey: VoiceChats.lastSelection))
        }
        let first = selection()
        XCTAssertEqual(first.active.count, 2)
        XCTAssertEqual(Set(first.active.map(\.id)).count, 2)
        XCTAssertEqual(try first.candidates().count, 2)
        XCTAssertEqual(try first.candidates(named: "MIGRATION").count, 2)
        XCTAssertThrowsError(try first.candidates(named: "unrelated"))
        let target = try XCTUnwrap(first.candidates(named: "Mac API migration").first)
        XCTAssertEqual(target.computer, .mac)
        let reply = try await first.report(for: target, readReply: true)
        XCTAssertEqual(reply, "Tests passed.")
        await laptop.setStatus("idle")
        await mac.loadForShortcut()
        XCTAssertEqual(selection().active.map(\.computer), [.pc])
        let next = selection()
        XCTAssertEqual(try next.candidates().map(\.computer), [.mac])
        try await next.send("Commit the changes", to: XCTUnwrap(next.candidates().first))
        let sent = await laptop.messages
        XCTAssertEqual(sent, ["server/chat/Commit the changes"])

        await laptop.setStatus(nil)
        await mac.loadForShortcut()
        XCTAssertEqual(selection().offline, "Mac is unreachable.")
        XCTAssertThrowsError(try selection().candidates())
        do {
            try await selection().send("Keep going", to: target)
            XCTFail("Sent a message to an unavailable computer")
        } catch is VoiceFailure {}
        let other = await desktop.messages
        XCTAssertTrue(other.isEmpty)

        pc.openTimeline(agentId: "chat", serverId: "server")
        pc.closeTimeline(agentId: "chat", serverId: "server")
        XCTAssertEqual(try selection().candidates().map(\.computer), [.pc])
    }

    @MainActor
    func testArchivedSelectionDoesNotFallBackToTheOnlyRunningAgent() async throws {
        let gateway = VoiceGateway()
        let pc = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in gateway })
        await pc.loadForShortcut()
        XCTAssertEqual(try VoiceChats(stores: [pc]).candidates().count, 1)
        let missing = WatchComputer.pc.chatKey(.init(serverId: "server", resourceId: "other"))
        let chats = VoiceChats(stores: [pc], remembered: missing)
        XCTAssertThrowsError(try chats.candidates())
        XCTAssertEqual(try chats.candidates(named: "backend").first?.agent.id, "chat")
    }

    @MainActor
    func testNewTaskUsesChosenWorkspaceAndRemembersReturnedAgent() async throws {
        let suite = "VoiceChatsTests." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let gateway = VoiceGateway()
        let store = PaseoWatchStore(computer: .mac, gatewayStorage: VoiceConfig(),
                                    gatewayFactory: { _ in gateway }, preferences: preferences)
        await store.loadForShortcut()
        await store.loadWorkspaces()
        let workspace = try XCTUnwrap(store.workspaces.first { $0.matchesVoiceSearch("api client") })
        let model = try XCTUnwrap(store.preferredModel(for: workspace.serverId))
        XCTAssertEqual(model.id, "codex/default")
        XCTAssertEqual(model.defaultEffort, "low")
        let created = await store.createAgent(workspaceID: workspace.hostID, model: model,
                                              effort: model.defaultEffort, prompt: "Run tests")
        XCTAssertEqual(created, "created")
        let session = VoiceChats(stores: [store], remembered: preferences.string(forKey: VoiceChats.lastSelection))
        XCTAssertEqual(try session.candidates().map(\.agent.id), ["created"])
    }

    func testOnlyCompleteSetupRequestsSkipInterpretation() {
        XCTAssertEqual(VoiceRequest.taskSetup("start a task")?.action, .start)
        XCTAssertEqual(VoiceRequest.taskSetup("create a task on my pc")?.computer, "PC")
        XCTAssertNil(VoiceRequest.taskSetup("start a task in downloads with local glimmer"))
        XCTAssertNil(VoiceRequest.taskSetup("start a task on my mac to sort the folder"))
        XCTAssertNil(VoiceRequest.taskSetup("start a task in downloads and do not move files"))
    }

    @MainActor
    func testInterpreterTimeoutGivesSiriAnActionableErrorWithoutCreatingAnything() async throws {
        let gateway = VoiceGateway()
        let pc = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in gateway })
        await pc.loadForShortcut()
        let session = VoiceChats(stores: [pc])
        await gateway.setTimeout()
        do {
            _ = try await session.ask("Start a task to run the tests", using: PromptFixture())
            XCTFail("Continued after timeout")
        } catch let failure as VoiceFailure {
            let message = String(localized: failure.localizedStringResource)
            XCTAssertTrue(message.contains("PC took too long"))
            XCTAssertTrue(message.contains("Nothing was sent"))
        }
        let calls = await gateway.requests
        let created = await gateway.created
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(created.isEmpty)
    }

    @MainActor
    func testPlainTaskSetupOnlyInterpretsTheTaskDetails() async throws {
        let gateway = VoiceGateway()
        let mac = PaseoWatchStore(computer: .mac, gatewayStorage: VoiceConfig(), gatewayFactory: { _ in gateway })
        await mac.loadForShortcut()
        let session = VoiceChats(stores: [mac])
        let prompts = PromptFixture()
        prompts.decline = true
        for words in ["Create a new task in the Downloads folder of Mac.", "Start a task in Downloads on my Mac"] {
            do {
                _ = try await session.ask(words, using: prompts)
                XCTFail("Skipped confirmation")
            } catch is CancellationError {}
        }
        XCTAssertEqual(prompts.questions.map { $0.lowercased() }, Array(repeating: "what should i do in downloads?", count: 2))
        XCTAssertTrue(prompts.destinations.allSatisfy { $0.contains("Downloads on Mac") })
        let interpreted = await gateway.requests
        let created = await gateway.created
        XCTAssertEqual(interpreted, ["Run tests", "Run tests"])
        XCTAssertTrue(created.isEmpty)
    }

    func testReviewAcceptsOnlyAffirmationWithoutCorrections() {
        XCTAssertEqual(VoiceDecision("Yes."), .accept)
        XCTAssertEqual(VoiceDecision("Yes, go ahead."), .accept)
        XCTAssertEqual(VoiceDecision("Ready."), .accept)
        XCTAssertEqual(VoiceDecision("Yes, please!"), .accept)
        XCTAssertEqual(VoiceDecision("No, thanks."), .decline)
        XCTAssertEqual(VoiceDecision("Yes, go ahead but change the model"), .revise("Yes, go ahead but change the model"))
        XCTAssertEqual(VoiceDecision("No."), .decline)
        XCTAssertEqual(VoiceDecision("Cancel"), .decline)
        for words in ["No, use another model", "Yes, but switch to high effort", "What would that do?"] {
            XCTAssertEqual(VoiceDecision(words), .revise(words))
        }
    }

    @MainActor
    func testUnclearChangePreservesDraftAndNeedsAnotherReview() async throws {
        let pc = VoiceGateway()
        let store = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc })
        await store.loadForShortcut()
        let prompts = PromptFixture()
        prompts.decisions = [.revise("Change the model."), .revise("What?"), .decline]
        prompts.answers = ["Example", "No"]
        let response = try await VoiceChats(stores: [store]).startTask(
            computer: "PC", workspace: "Downloads", model: "codex", task: "Run tests", using: prompts)
        XCTAssertEqual(response, "Cancelled. No task started.")
        XCTAssertEqual(prompts.questions.first, "Which model would you like?")
        XCTAssertEqual(prompts.destinations.prefix(2).map { $0 }, [
            "Downloads on PC, codex/default, low effort", "Downloads on PC, test/local/example-model-15"
        ])
        let sent = await pc.submissions
        XCTAssertEqual(sent, 0)
    }

    @MainActor
    func testModelBeforeTaskIsNotUsedAsTheTaskBody() async throws {
        let pc = VoiceGateway()
        await pc.setLocal(true)
        let store = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc })
        await store.loadForShortcut()
        let prompts = PromptFixture()
        prompts.answers = ["Local Example.", "Run tests"]
        prompts.decisions = [.decline]
        _ = try await VoiceChats(stores: [store]).ask("Start a task in Downloads", using: prompts)
        XCTAssertEqual(prompts.destinations, ["Downloads on PC, local test/local/example-model-15"])
        XCTAssertEqual(prompts.questions.count, 2)
        let sent = await pc.submissions
        XCTAssertEqual(sent, 0)
    }

    @MainActor
    func testShortTaskDefaultsToPCAndOrdinalOnlySelectsAModel() async throws {
        let pc = VoiceGateway(), mac = VoiceGateway()
        let desktop = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc })
        let laptop = PaseoWatchStore(computer: .mac, gatewayStorage: VoiceConfig(), gatewayFactory: { _ in mac })
        await desktop.loadForShortcut()
        await laptop.loadForShortcut()
        let prompts = PromptFixture()
        prompts.answers = ["Hello"]
        prompts.expectedMessage = "Hello"
        prompts.decisions = [.decline]
        let result = try await VoiceChats(stores: [desktop, laptop]).ask("Start a task in Downloads", using: prompts)
        XCTAssertEqual(result, "Cancelled. No task started.")
        XCTAssertEqual(prompts.destinations, ["Downloads on PC, codex/default, low effort"])
        prompts.choices = ["Use the second one."]
        prompts.decisions = [.decline]
        _ = try await VoiceChats(stores: [desktop, laptop]).startTask(
            computer: "Mac", workspace: "Downloads", model: "e", task: "Hello", using: prompts)
        XCTAssertTrue(prompts.choices.isEmpty)
        XCTAssertEqual(prompts.destinations.last, "Downloads on Mac, codex/default, low effort")
        let sent = await pc.submissions + mac.submissions
        let interpreted = await pc.requests
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(interpreted, ["Hello"])
    }

    @MainActor
    func testBareModelAndEffortCorrectionsUseTheLiveCatalog() async throws {
        let pc = VoiceGateway()
        await pc.setLocal(true)
        let store = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc })
        await store.loadForShortcut()
        let prompts = PromptFixture()
        prompts.decisions = [.revise("Local Example."), .revise("High"), .decline]
        let response = try await VoiceChats(stores: [store]).startTask(
            computer: "PC", workspace: "Downloads", model: "codex", task: "Run tests", using: prompts)
        XCTAssertEqual(response, "Cancelled. No task started.")
        XCTAssertEqual(prompts.destinations, [
            "Downloads on PC, codex/default, low effort", "Downloads on PC, local test/local/example-model-15",
            "Downloads on PC, local test/local/example-model-15, high effort"
        ])
        let calls = await pc.requests
        let sent = await pc.submissions
        XCTAssertTrue(calls.isEmpty)
        XCTAssertEqual(sent, 0)
    }

    @MainActor
    func testRevisionKeepsTheDraftAndRequiresNewApprovalAfterEachChange() async throws {
        let pc = VoiceGateway()
        await pc.setLocal(true)
        let store = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc })
        await store.loadForShortcut()
        let session = VoiceChats(stores: [store])
        let prompts = PromptFixture()
        let change = "No, use the local example model with low effort instead"
        let effort = "Actually make the effort high"
        prompts.decisions = [VoiceDecision(change), VoiceDecision(effort), VoiceDecision("No")]
        let response = try await session.startTask(computer: "PC", workspace: "Downloads",
                                                    model: nil, task: "Run tests", using: prompts)
        XCTAssertEqual(response, "Cancelled. No task started.")
        XCTAssertEqual(prompts.destinations, [
            "Downloads on PC, codex/default, low effort",
            "Downloads on PC, local test/local/example-model-15, low effort",
            "Downloads on PC, local test/local/example-model-15, high effort"
        ])
        let spoken = await pc.requests
        let submitted = await pc.submissions
        XCTAssertEqual(spoken, [change, effort])
        XCTAssertEqual(submitted, 0)
    }

    @MainActor
    func testSpokenModelAndEffortWorkForBothShortcutsAndDeclineStopsBeforeSubmission() async throws {
        let pc = VoiceGateway()
        await pc.setLocal(true)
        let store = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc })
        await store.loadForShortcut()
        let session = VoiceChats(stores: [store])
        let prompts = PromptFixture()
        prompts.answers = ["Run tests using the local Example Model, high effort."]
        prompts.approve = false
        let response = try await session.ask("Start a task in Downloads", using: prompts)
        XCTAssertEqual(response, "Cancelled. No task started.")
        prompts.answers = ["Run tests using the local Example Model with high effort"]
        let direct = try await session.startTask(computer: "PC", workspace: "Downloads", model: nil,
                                                 task: nil, using: prompts)
        XCTAssertEqual(direct, response)
        XCTAssertEqual(prompts.destinations, Array(repeating: "Downloads on PC, local test/local/example-model-15, high effort", count: 2))
        XCTAssertEqual(prompts.questions.count, 2)
        let rejected = try await session.ask("Reply Run tests", using: prompts)
        XCTAssertEqual(rejected, "Cancelled. No message sent.")
        let submitted = await pc.submissions
        XCTAssertEqual(submitted, 0)
    }

    @MainActor
    func testModelAnswerNeverFallsBackAndTaskRequiresYes() async throws {
        let suite = "VoiceChatsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pc = VoiceGateway()
        await pc.setLocal(true)
        let store = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc }, preferences: defaults)
        await store.loadForShortcut()
        let session = VoiceChats(stores: [store])
        let prompts = PromptFixture()
        for model in ["unknown", "local codex", "unavailable model"] {
            do {
                _ = try await session.startTask(computer: nil, workspace: "Downloads", model: model, task: "Run tests", using: prompts)
                XCTFail("Silently substituted an unsupported model or effort")
            } catch is VoiceFailure {}
        }
        prompts.answers = ["No."]
        let stopped = try await session.ask("Start a task in Downloads", using: prompts)
        XCTAssertEqual(stopped, "Cancelled. No task started.")
        XCTAssertTrue(prompts.destinations.isEmpty)
        let before = await pc.submissions
        XCTAssertEqual(before, 0)
        prompts.answers = ["Run tests with the local example model and low effort"]
        let response = try await session.ask("Start a task in Downloads", using: prompts)
        XCTAssertEqual(response, "Started in Downloads on PC.")
        let after = await pc.submissions
        XCTAssertEqual(after, 1)
    }

    @MainActor
    func testAskResolvesLocalModelAndFolderAcrossBothComputers() async throws {
        let suite = "VoiceChatsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pc = VoiceGateway(), mac = VoiceGateway()
        await pc.setLocal(true)
        let desktop = PaseoWatchStore(gatewayStorage: VoiceConfig(), gatewayFactory: { _ in pc }, preferences: defaults)
        let laptop = PaseoWatchStore(computer: .mac, gatewayStorage: VoiceConfig(), gatewayFactory: { _ in mac }, preferences: defaults)
        await desktop.loadForShortcut()
        await laptop.loadForShortcut()
        let session = VoiceChats(stores: [desktop, laptop])
        let prompts = PromptFixture()
        let phrase = "In Downloads use local Example Model with low effort to Run tests"
        let response = try await session.ask(phrase, using: prompts)
        XCTAssertEqual(response, "Started in Downloads on PC.")
        XCTAssertEqual(prompts.destinations, ["Downloads on PC, local test/local/example-model-15, low effort"])
        XCTAssertTrue(prompts.questions.isEmpty)
        let requests = await pc.requests
        let macRequests = await mac.requests
        let created = await pc.created
        let other = await mac.created
        XCTAssertEqual(requests, [phrase])
        XCTAssertTrue(macRequests.isEmpty)
        XCTAssertEqual(created, ["Run tests"])
        XCTAssertTrue(other.isEmpty)

        prompts.decline = true
        do {
            _ = try await session.ask("Use local Example Model in Downloads", using: prompts)
            XCTFail("Started after cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(prompts.questions, ["What should I do in Downloads?"])
        let afterCancel = await pc.created
        XCTAssertEqual(afterCancel, ["Run tests"])
    }

    @MainActor
    func testAskNeverSubstitutesHostedModelOrSendsAnUnconfirmedReply() async throws {
        let gateway = VoiceGateway()
        let mac = PaseoWatchStore(computer: .mac, gatewayStorage: VoiceConfig(), gatewayFactory: { _ in gateway })
        await mac.loadForShortcut()
        let session = VoiceChats(stores: [mac])
        let prompts = PromptFixture()
        do {
            _ = try await session.ask("Use local Example Model in Downloads", using: prompts)
            XCTFail("Selected a hosted model")
        } catch is VoiceFailure {}
        XCTAssertTrue(prompts.destinations.isEmpty)
        prompts.decline = true
        do {
            _ = try await session.ask("Reply Run tests", using: prompts)
            XCTFail("Ignored cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(prompts.destinations, ["API migration, Backend on Mac"])
        let messages = await gateway.messages
        XCTAssertTrue(messages.isEmpty)
    }

    func testProjectAndHostAreDistinctAndCodeIsSkipped() {
        let agent = AgentSummary(id: "chat", title: "Set up Mac builds", status: "idle", projectName: "CI")
        let chat = VoiceChat(id: "id", agent: agent, computer: .pc, waiting: false)
        XCTAssertFalse(chat.matches("CI on Mac"))
        XCTAssertTrue(chat.matches("the builds on my PC"))
        let reply = TimelinePreview(id: "1", role: .assistant, text: "**Done**.\n```sh\nprivate command\n```")
        XCTAssertEqual(chat.report([reply], readReply: true), "Done.")
    }

    func testReportsOnlyTheCurrentTurnWithoutReadingCommandsOrToolOutput() {
        let agent = AgentSummary(id: "chat", title: "API migration", status: "running")
        let chat = VoiceChat(id: "id", agent: agent, computer: .pc, waiting: false)
        let messages = [
            TimelinePreview(id: "1", role: .assistant, text: "Old answer"),
            TimelinePreview(id: "2", role: .user, text: "Test it"),
            TimelinePreview(id: "3", role: .tool, text: "private command", status: "running", kind: "shell")
        ]
        XCTAssertEqual(chat.report(messages, readReply: true), "Running a command.")
        let response = TimelinePreview(id: "4", role: .assistant, text: "Latest\nanswer")
        XCTAssertEqual(chat.report(messages + [response], readReply: true), "Latest answer")
        let waiting = VoiceChat(id: "id", agent: agent, computer: .mac, waiting: true)
        XCTAssertTrue(waiting.needsAttention)
        XCTAssertEqual(waiting.report(messages, readReply: false), "Waiting for your input.")
    }
}

@MainActor
private final class PromptFixture: VoicePrompts {
    var questions: [String] = []
    var destinations: [String] = []
    var decline = false
    var approve = true
    var answers: [String] = []
    var decisions: [VoiceDecision] = []
    var choices: [String] = []
    var expectedMessage = "Run tests"

    func input(_ question: String) async throws -> String {
        questions.append(question)
        return answers.isEmpty ? "Run tests" : answers.removeFirst()
    }
    func choose(_ question: String, options: [String]) async throws -> String {
        if !choices.isEmpty { return choices.removeFirst() }
        XCTFail("Redundant question: " + question)
        throw CancellationError()
    }
    func confirm(_ action: String, destination: String, message: String) async throws -> VoiceDecision {
        XCTAssertEqual(message, expectedMessage)
        destinations.append(destination)
        if decline { throw CancellationError() }
        return decisions.isEmpty ? (approve ? .accept : .decline) : decisions.removeFirst()
    }
}

private struct VoiceConfig: GatewayConfigurationStorage {
    func load() throws -> GatewayConfig? {
        try GatewayConfig(baseURL: URL(string: "https://example.org")!, token: "example-voice-token")
    }
}

private actor VoiceGateway: GatewayClient {
    var messages: [String] = []
    var requests: [String] = []
    private var timeout = false
    func setTimeout() { timeout = true }
    var created: [String] = []
    var submissions = 0
    var waiting = false
    func setWaiting(_ value: Bool) { waiting = value }
    var isLocal = false
    func setLocal(_ value: Bool) { isLocal = value }
    var status: String? = "running"
    func setStatus(_ status: String?) { self.status = status }

    func request(_ operation: GatewayRequest) async throws -> PaseoWireMessages.Object {
        if case .create = operation { submissions += 1 }
        if case .message = operation { submissions += 1 }
        guard let status else { throw GatewayHTTPClient.ClientError.network(-1009) }
        switch operation {
        case .interpret(let text, let context):
            requests.append(text)
            if let context {
                let local = text.lowercased().contains("local")
                let unclear = ["Hello", "Change the model.", "What?", "Example", "Local Example.", "High"].contains(text)
                return ["action": .string(unclear ? "clarify" : "start"), "computer": .string(""), "chat": .string(""), "workspace": .string(""),
                        "model": .string(local ? "example model" : ""), "effort": .string(text.contains("high") ? "high" : text.contains("low") ? "low" : ""),
                        "message": .string(context == "task" && text.contains("Run tests") ? "Run tests" : ""), "localOnly": .bool(local)]
            }
            if timeout { throw GatewayHTTPClient.ClientError.network(NSURLErrorTimedOut) }
            return ["action": .string(text.hasPrefix("Reply") ? "reply" : "start"),
                    "computer": .string(""), "chat": .string(""), "workspace": .string("Downloads"),
                    "model": .string("Example Model"), "effort": .string("low"),
                    "message": .string(text.hasSuffix("Run tests") ? "Run tests" : ""),
                    "localOnly": .bool(true)]
        case .snapshot:
            let permission: PaseoWireMessages.Value = .object([
                "serverId": .string("server"), "agentId": .string("chat"),
                "request": .object(["id": .string("pending"), "name": .string("Shell")])
            ])
            return ["canInterpret": .bool(true), "connected": .bool(true), "serverId": .string("server"),
                    "permissions": .array(waiting ? [permission] : []),
                    "agents": .array([.object(["serverId": .string("server"),
                        "project": .object(["projectName": .string("Backend")]),
                        "agent": .object(["id": .string("chat"), "status": .string(status), "provider": .string("codex"),
                                          "title": .string("API migration")])])])]
        case .timeline(let id, _, _, _):
            return ["agentId": .string(id), "entries": .array([.object(["item": .object([
                "type": .string("assistant_message"), "text": .string("Tests passed.")
            ])])])]
        case .workspaces:
            return ["workspaces": .array([.object([
                "id": .string("workspace"), "serverId": .string("server"),
                "name": .string("api-client"), "cwd": .string("/tmp/workspace")
            ]), .object(["id": .string("saved"), "serverId": .string("server"), "name": .string("Earlier"),
                          "projectDisplayName": .string("Downloads"), "cwd": .string("/tmp/Downloads")]),
                .object(["id": .string("main"), "serverId": .string("server"), "name": .string("Downloads"),
                         "cwd": .string("/tmp/Downloads")])]), "models": .array([.object([
                "serverId": .string("server"), "provider": .string("test"), "model": .string("local/example-model-15"),
                "local": .bool(isLocal), "efforts": .array([.string("low"), .string("high")])
            ]), .object([
                "serverId": .string("server"), "provider": .string("codex"), "model": .string("default"),
                "isDefault": .bool(true), "efforts": .array([.string("low")]), "defaultEffort": .string("low")
            ])])]
        case .create("main", "/tmp/Downloads", let model, "low", let prompt) where model.isLocal:
            created.append(prompt)
            return ["agentId": .string("started")]
        case .create("workspace", "/tmp/workspace", let model, "low", "Run tests") where model.serverId == "server":
            return ["agentId": .string("created")]
        case .message(let id, let text, _, let server):
            messages.append([server ?? "", id, text].joined(separator: "/"))
            return ["accepted": .bool(true)]
        default:
            throw GatewayHTTPClient.ClientError.invalidResource
        }
    }
}
