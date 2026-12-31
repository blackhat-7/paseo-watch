import Foundation
import XCTest
@testable import PaseoWatchCore

final class QuickAskTests: XCTestCase {
    func testSteadyNoiseOrClickEndsWithoutUpload() {
        for noise: Float in [-80, -40, -30] {
            var window = SpeechWindow()
            for frame in 1...66 {
                XCTAssertEqual(window.observe(power: frame == 21 ? -12 : noise, at: Double(frame) * 0.06), .listening)
            }
            XCTAssertEqual(window.observe(power: noise, at: 4.02), .silent)
        }
    }

    func testPauseWithinSpeechContinuesThenFinishes() {
        var window = SpeechWindow()
        for frame in 1...50 {
            let speaking = (10...17).contains(frame) || (30...35).contains(frame)
            XCTAssertEqual(window.observe(power: speaking ? -20 : -40, at: Double(frame) * 0.06), .listening)
        }
        XCTAssertEqual(window.observe(power: -40, at: 3.5), .listening)
        XCTAssertEqual(window.observe(power: -40, at: 5.61), .finished)
        XCTAssertEqual(window.observe(power: -20, at: 45), .tooLong)
    }

    func testThreeSecondPauseAndSoftContinuationResetTheWholeWindow() throws {
        var window = SpeechWindow()
        for frame in 1...120 {
            let time = Double(frame) * 0.06
            let speaking = (10...20).contains(frame) || (71...79).contains(frame) || frame == 120
            let volume: Float = frame < 60 ? -20 : -50
            XCTAssertEqual(window.observe(power: speaking ? volume : -65, at: time), .listening)
            if frame == 70 { XCTAssertGreaterThan(try XCTUnwrap(window.pauseProgress), 0.8) }
            if speaking && frame >= 12 { XCTAssertEqual(window.pauseProgress, 0) }
        }
        XCTAssertEqual(window.observe(power: -65, at: 10.65), .listening)
        XCTAssertEqual(window.observe(power: -65, at: 10.71), .finished)
    }

    func testFinishOnlyWorksAfterSpeechAndRespectsTheTimeLimit() {
        var window = SpeechWindow()
        window.finish()
        XCTAssertEqual(window.observe(power: -65, at: 0.2), .listening)
        XCTAssertNil(window.pauseProgress)
        for t in [0.5, 0.56, 0.62] {
            XCTAssertEqual(window.observe(power: -20, at: t), .listening)
        }
        window.finish()
        window.finish()
        XCTAssertEqual(window.observe(power: -20, at: 0.68), .finished)
        XCTAssertEqual(window.observe(power: -20, at: 45), .tooLong)
    }

    func testSpeakingAtTheIdleBoundaryDoesNotLoseTheFirstWord() {
        var window = SpeechWindow()
        XCTAssertEqual(window.observe(power: -62, at: 3.9), .listening)
        for time in [3.98, 4.04, 4.10] {
            XCTAssertEqual(window.observe(power: -30, at: time), .listening)
        }
        XCTAssertTrue(window.detectedSpeech)
        XCTAssertEqual(window.observe(power: -62, at: 7.61), .finished)
    }

    func testWristDropBeforeAndAfterSpeech() {
        var window = SpeechWindow()
        XCTAssertFalse(window.canRecord(awake: false))
        // Same ordering as the lost Watch request: speech, dim, trailing pause.
        for frame in 1...55 {
            let time = Double(frame) * 0.06
            let awake = time < 2.8
            XCTAssertTrue(window.canRecord(awake: awake))
            let speaking = (1.8...3.1).contains(time)
            XCTAssertEqual(window.observe(power: speaking ? -20 : -65, at: time), .listening)
        }
        XCTAssertEqual(window.observe(power: -65, at: 4.5), .listening)
        XCTAssertEqual(window.observe(power: -65, at: 6.6), .finished)
        XCTAssertEqual(window.observe(power: -20, at: 45), .tooLong)
    }

    @MainActor
    func testDimmedTranscriptWaitsForWakeAndRestartsTheEntirePreview() async throws {
        let screen = VoiceDisplay()
        screen.setAwake(false)
        var previews = 0
        var sends = 0
        let request = Task {
            try await screen.waitUntilAwake()
            try await screen.preview(for: .milliseconds(10)) {
                previews += 1
                if previews == 1 {
                    screen.setAwake(false)
                    screen.setAwake(true)
                }
            }
            sends += 1
        }
        await Task.yield()
        XCTAssertEqual(previews, 0)
        XCTAssertEqual(sends, 0)
        screen.setAwake(true)
        try await request.value
        XCTAssertEqual(previews, 2)
        XCTAssertEqual(sends, 1)
    }

    @MainActor
    func testSendNowFinishesOnePreviewAndCannotOverrideCancellation() async throws {
        let display = VoiceDisplay()
        let start = ContinuousClock.now
        var sends = 0
        try await display.preview(for: .seconds(5)) {
            display.sendNow()
            display.sendNow()
        }
        sends += 1
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        let task = Task {
            try await display.preview(for: .seconds(5)) {
                display.sendNow()
                withUnsafeCurrentTask { $0?.cancel() }
            }
            sends += 1
        }
        do {
            try await task.value
            XCTFail("Cancellation must win over a tap")
        } catch is CancellationError {}
        XCTAssertEqual(sends, 1)
    }

    @MainActor
    func testDimmedRequestInterpretsOnceAndDefersAllWritesToVisiblePreview() async throws {
        let gateway = QuickGateway(local: true)
        let pc = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
        await pc.loadForShortcut()
        let session = VoiceChats(stores: [pc])
        let screen = VoiceDisplay()
        screen.setAwake(false)
        let prompts = QuickPrompts()
        let plan = try await session.prepare("What time is it?", quick: true)
        let before = await gateway.inputs
        let sentWhileDimmed = await gateway.sends
        XCTAssertEqual(before, ["What time is it?"])
        XCTAssertTrue(sentWhileDimmed.isEmpty)
        screen.setAwake(true)
        try await screen.waitUntilAwake()
        _ = try await session.perform(plan, using: prompts)
        let after = await gateway.inputs
        let sends = await gateway.sends
        XCTAssertEqual(after, before)
        XCTAssertEqual(prompts.stages, ["prepare PC", "preview PC", "submit PC", "open PC"])
        XCTAssertEqual(sends, ["omp/lct/dynamic high What time is it?"])
    }

    @MainActor
    func testBackgroundRecordingResumesOnceWithoutASecondNetworkInterpretation() async throws {
        for computer in [WatchComputer.pc, .mac] {
            let gateway = QuickGateway(local: computer == .pc)
            let host = PaseoWatchStore(computer: computer, gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await host.loadForShortcut()
            let session = VoiceChats(stores: [host])
            let trace = VoiceTrace()
            let handoff = VoiceHandoff()
            handoff.begin(trace)
            let response = try await session.prepareRecording(Data([1]), on: host)
            let plan = try XCTUnwrap(response)
            handoff.finish(trace, saving: plan)
            let before = await gateway.sends
            XCTAssertEqual(handoff.saved?.plan.text, "Find my latest PDF")
            XCTAssertTrue(before.isEmpty)
            let (resumed, attempt) = try XCTUnwrap(handoff.resume())
            XCTAssertEqual(attempt, trace)
            XCTAssertNil(handoff.resume())
            let prompts = QuickPrompts()
            _ = try await session.perform(resumed, using: prompts)
            let sends = await gateway.sends
            let calls = await gateway.inputs
            let recordings = await gateway.recordings
            XCTAssertEqual(recordings, [true])
            XCTAssertTrue(calls.isEmpty)
            XCTAssertEqual(prompts.previewText, "Find my latest PDF")
            XCTAssertEqual(prompts.openedHost, computer)
            XCTAssertEqual(sends, [(computer == .pc ? "omp/lct/dynamic high " : "codex/gpt-6.2-sol medium ") + plan.text])
        }
    }

    @MainActor
    func testRecordingKeepsFailedInterpretationForExplicitRetryAndIgnoresStaleResponses() async throws {
        let gateway = QuickGateway(local: true, scenario: "unavailable")
        let host = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
        await host.loadForShortcut()
        let session = VoiceChats(stores: [host])
        let response = try await session.prepareRecording(Data([1]), on: host)
        let plan = try XCTUnwrap(response)
        XCTAssertTrue(plan.needsRetry)
        XCTAssertEqual(plan.text, "Find my latest PDF")
        do {
            _ = try await session.perform(plan, using: QuickPrompts())
            XCTFail("A missing interpretation must not send or retry automatically")
        } catch is VoiceFailure {}
        let handoff = VoiceHandoff()
        let first = VoiceTrace(), next = VoiceTrace()
        handoff.begin(first)
        handoff.begin(next)
        handoff.finish(first, saving: plan)
        XCTAssertNil(handoff.resume())
        handoff.finish(next, saving: plan)
        XCTAssertNotNil(handoff.saved)
        handoff.discard()
        XCTAssertNil(handoff.resume())
        let inputs = await gateway.inputs
        let sends = await gateway.sends
        XCTAssertTrue(inputs.isEmpty && sends.isEmpty)
    }

    @MainActor
    func testBundledIntentCannotOverrideCancellationStatusOrIncompleteTask() async throws {
        for words in ["No thanks.", "Which agents are running?", "Start a new chat in Downloads and check."] {
            let gateway = QuickGateway(local: true, scenario: words)
            let host = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await host.loadForShortcut()
            let plan = try await VoiceChats(stores: [host]).prepareRecording(Data([1]), on: host)
            switch plan?.route {
            case nil: XCTAssertEqual(words, "No thanks.")
            case .answer: XCTAssertEqual(words, "Which agents are running?")
            case .interpreted(let request):
                XCTAssertEqual(request.action, .start)
                XCTAssertNotNil(VoiceTask.missingDetail(request.message))
            default: XCTFail("Unexpected plan for " + words)
            }
            let text = try await host.transcribe(Data([1]), format: .aac)
            XCTAssertEqual(text, words)
            let recordings = await gateway.recordings
            XCTAssertEqual(recordings, [true, false])
        }
    }

    @MainActor
    func testLeavingWhileDimmedCannotSubmitOnWake() async {
        let screen = VoiceDisplay()
        screen.setAwake(false)
        let pending = Task {
            try await screen.preview(for: .zero) { XCTFail("Unexpected preview") }
            XCTFail("Cancelled request was submitted")
        }
        await Task.yield()
        pending.cancel()
        do {
            try await pending.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        screen.setAwake(true)
    }

    func testSpeakOnlyMatchingCompletedTurn() {
        let first = TimelinePreview(id: "1", role: .user, text: "Summarize")
        let old = [first, TimelinePreview(id: "2", role: .assistant, text: "Old")]
        let turn = SpokenTurn(prompt: "Summarize", messages: old)
        XCTAssertNil(turn.answer(in: old, status: "idle"))
        let messages = old + [TimelinePreview(id: "3", role: .user, text: "Summarize"),
                              TimelinePreview(id: "4", role: .tool, text: "Shell command"),
                              TimelinePreview(id: "5", role: .assistant, text: "**Finished.**\n```\nsecret\n```")]
        XCTAssertNil(turn.answer(in: messages, status: "running"))
        XCTAssertNil(turn.answer(in: Array(messages.dropLast()), status: "idle"))
        XCTAssertEqual(turn.answer(in: messages, status: "idle"), "Finished.")
        XCTAssertNil(turn.answer(in: messages + [TimelinePreview(id: "6", role: .user, text: "Other")], status: "idle"))
    }

    func testAudioIsPostedAsBinaryAndOnlyQuickCatalogIsScoped() throws {
        let config = try GatewayConfig(baseURL: XCTUnwrap(URL(string: "https://desktop.example")), token: "test-desktop-credential")
        let client = GatewayHTTPClient(config: config)
        let wav = Data([1, 2, 3])
        let audio = try client.makeRequest(.transcribe(wav))
        XCTAssertEqual(audio.httpMethod, "POST")
        XCTAssertEqual(audio.url?.path, "/v1/transcribe")
        XCTAssertEqual(audio.value(forHTTPHeaderField: "Content-Type"), "audio/wav")
        XCTAssertEqual(audio.httpBody, wav)
        let aac = try client.makeRequest(.transcribe(wav, format: .aac))
        XCTAssertEqual(aac.url?.path, "/v1/transcribe")
        XCTAssertEqual(aac.httpMethod, "POST")
        XCTAssertEqual(aac.value(forHTTPHeaderField: "Content-Type"), "audio/aac")
        XCTAssertEqual(aac.httpBody, wav)
        XCTAssertNil(aac.url?.query)
        let trace = VoiceTrace()
        let quick = try VoiceTrace.$current.withValue(trace) {
            try client.makeRequest(.transcribe(wav, format: .aac, quick: true))
        }
        XCTAssertEqual(quick.url?.query, "quick=1")
        XCTAssertEqual(quick.value(forHTTPHeaderField: "X-Paseo-Trace"), trace.id.uuidString)
        XCTAssertEqual(quick.value(forHTTPHeaderField: "Content-Type"), "audio/aac")
        XCTAssertEqual(quick.httpBody, wav)
        let prepare = try client.makeRequest(.prepareTranscription)
        XCTAssertEqual(prepare.url?.path, "/v1/transcribe/prepare")
        XCTAssertEqual(prepare.httpMethod, "POST")
        XCTAssertEqual(prepare.httpBody, Data("{}".utf8))
        XCTAssertNil(try client.makeRequest(.workspaces()).url?.query)
        XCTAssertEqual(try client.makeRequest(.workspaces(downloads: true)).url?.query, "downloads=1")
    }

    @MainActor
    func testDynamicLocalFirstFallbackAndFollowUpTarget() async throws {
        for local in [true, false] {
            let gateway = QuickGateway(local: local)
            let store = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await store.loadForShortcut()
            let prompts = QuickPrompts()
            let result = try await VoiceChats(stores: [store]).ask("Find my latest PDF", using: prompts, quick: true)
            XCTAssertEqual(result, "Started in Downloads on PC.")
            XCTAssertEqual(prompts.openedHost, .pc)
            XCTAssertEqual(prompts.openedPrompt, "Find my latest PDF")
            XCTAssertEqual(prompts.opened, HostResourceID(serverId: "desktop", resourceId: "new"))
            XCTAssertEqual(prompts.destination, local ? "Local · High" : "Sol 6.2 · Medium")
            let sends = await gateway.sends
            XCTAssertEqual(sends, [(local ? "omp/lct/dynamic high" : "codex/gpt-6.2-sol medium") + " Find my latest PDF"])
        }
    }

    @MainActor
    func testUnspecifiedChoosesPCUnlessOfflineAndExplicitMacWins() async throws {
        for (scenario, expected) in [("", WatchComputer.pc), ("offline", .mac), ("Mac", .mac), ("start complete", .pc)] {
            let pc = QuickGateway(local: true, scenario: scenario)
            let mac = QuickGateway(local: false, scenario: scenario == "Mac" ? "Mac" : "")
            let desktop = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in pc })
            let laptop = PaseoWatchStore(computer: .mac, gatewayStorage: QuickConfig(), gatewayFactory: { _ in mac })
            await desktop.loadForShortcut()
            await laptop.loadForShortcut()
            let prompts = QuickPrompts()
            let words = scenario == "Mac" ? "On my laptop list the downloads" : "Count the files"
            let session = VoiceChats(stores: [laptop, desktop])
            let result = try await session.ask(words, using: prompts, quick: true)
            XCTAssertEqual(result, "Started in Downloads on \(expected.rawValue).")
            XCTAssertEqual(prompts.previewHost, expected)
            XCTAssertEqual(prompts.openedHost, expected)
            XCTAssertEqual(prompts.openedPrompt, words)
            XCTAssertEqual(prompts.reviews, 0)
            let inputs = await [pc.inputs, mac.inputs]
            XCTAssertEqual(inputs, scenario == "offline" ? [[], [words]] : [[words], []])
            let catalogs = await [pc.catalogs, mac.catalogs]
            let sends = await [pc.sends, mac.sends]
            XCTAssertEqual(catalogs, expected == .pc ? [1, 0] : [0, 1])
            XCTAssertEqual(sends, expected == .pc ? [["omp/lct/dynamic high " + words], []] :
                [[], ["codex/gpt-6.2-sol medium " + words]])
        }
    }

    @MainActor
    func testNamedComputerAndModelAreHonoredWithoutAnotherQuestion() async throws {
        for scenario in ["Mac Sol", "PC Sol"] {
            let pc = QuickGateway(local: true, scenario: scenario)
            let mac = QuickGateway(local: false)
            let desktop = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in pc })
            let laptop = PaseoWatchStore(computer: .mac, gatewayStorage: QuickConfig(), gatewayFactory: { _ in mac })
            await desktop.loadForShortcut()
            await laptop.loadForShortcut()
            let expected: WatchComputer = scenario == "Mac Sol" ? .mac : .pc
            let prompts = QuickPrompts()
            let spoken = "On my " + expected.rawValue + " use Sol medium to list the files."
            _ = try await VoiceChats(stores: [desktop, laptop]).ask(spoken, using: prompts, quick: true)
            let sends = await [pc.sends, mac.sends]
            let request = ["codex/gpt-6.2-sol medium " + spoken]
            XCTAssertEqual(sends, expected == .pc ? [request, []] : [[], request])
            XCTAssertEqual(prompts.previewHost, expected)
            XCTAssertEqual(prompts.openedHost, expected)
            XCTAssertEqual(prompts.destination, "Sol 6.2 · Medium")
            XCTAssertEqual(prompts.reviews, 0)
        }
    }

    @MainActor
    func testMissingExtractionKeepsAllWorkAndNeverAsksForAHost() async throws {
        let pc = QuickGateway(local: true, scenario: "start missing")
        let mac = QuickGateway(local: false)
        let desktop = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in pc })
        let laptop = PaseoWatchStore(computer: .mac, gatewayStorage: QuickConfig(), gatewayFactory: { _ in mac })
        await desktop.loadForShortcut()
        await laptop.loadForShortcut()
        let prompts = QuickPrompts()
        let spoken = "Create a new task and count the files"
        prompts.review = { text, destination in
            XCTAssertEqual(text, "count the files")
            XCTAssertEqual(destination, "PC · Downloads · Local · High")
            return text
        }
        _ = try await VoiceChats(stores: [desktop, laptop]).ask(spoken, using: prompts, quick: true)
        let inputs = await pc.inputs
        let macRequests = await mac.catalogs
        let sends = await pc.sends
        XCTAssertEqual(inputs, [spoken])
        XCTAssertEqual(macRequests, 0)
        XCTAssertEqual(sends, ["omp/lct/dynamic high count the files"])
    }

    @MainActor
    func testPreviewCreationAndSpokenTurnShareOnlyTheWork() async throws {
        let work = "check the three newest files without changing anything."
        for text in ["Start a new chat in the Downloads folder and " + work,
                     "Hey Paseo, please open a chat on my PC, then " + work,
                     "Create an agent in Downloads to " + work,
                     "On my desktop, start a task. " + work,
                     "Open a chat and ask it to " + work,
                     "New chat, " + work,
                     "Explain how to start a new chat and " + work] {
            let gateway = QuickGateway(local: true)
            let pc = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await pc.loadForShortcut()
            let screen = QuickPrompts()
            let expected = text.hasPrefix("Explain") ? text : work
            _ = try await VoiceChats(stores: [pc]).ask(text, using: screen, quick: true)
            let sends = await gateway.sends
            XCTAssertEqual(screen.previewText, expected, text)
            XCTAssertEqual(screen.openedPrompt, expected, text)
            XCTAssertEqual(sends, ["omp/lct/dynamic high " + expected], text)
            XCTAssertEqual(screen.stages, ["prepare PC", "preview PC", "submit PC", "open PC"])
            XCTAssertEqual(screen.reviews, 0)
        }
    }

    @MainActor
    func testCutOffLaunchCannotStartAChatUntilSpecificDetailIsProvided() async throws {
        for detail in [nil, "check", "the three most recent files", "Check the three most recent files"] as [String?] {
            let gateway = QuickGateway(local: true)
            let pc = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await pc.loadForShortcut()
            let screen = QuickPrompts()
            screen.review = { text, destination in
                XCTAssertEqual(VoiceTask.missingDetail(text), "What should I check?")
                XCTAssertEqual(destination, "PC · Downloads · Local · High")
                return detail.map { VoiceTask.completing(text, with: $0) }
            }
            do {
                _ = try await VoiceChats(stores: [pc]).ask(
                    "Start a new chat in the Downloads folder and check.", using: screen, quick: true)
                XCTAssertNotEqual(detail, "check")
            } catch is VoiceFailure { XCTAssertEqual(detail, "check") }
            let inputs = await gateway.inputs
            let sends = await gateway.sends
            XCTAssertEqual(inputs, [], "No network interpretation can infer an omitted object.")
            XCTAssertEqual(screen.reviews, 1)
            XCTAssertNil(screen.previewText)
            if detail == nil || detail == "check" {
                XCTAssertTrue(sends.isEmpty)
                XCTAssertNil(screen.opened)
            } else {
                XCTAssertEqual(sends.map { $0.lowercased() }, ["omp/lct/dynamic high check the three most recent files"])
            }
        }
    }

    @MainActor
    func testLaunchOnNamedMacAndManualReviewNeverDelegateSetup() async throws {
        let pc = QuickGateway(local: true, scenario: "clarify")
        let mac = QuickGateway(local: false)
        let desktop = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in pc })
        let laptop = PaseoWatchStore(computer: .mac, gatewayStorage: QuickConfig(), gatewayFactory: { _ in mac })
        await desktop.loadForShortcut()
        await laptop.loadForShortcut()
        let screen = QuickPrompts()
        screen.review = { text, destination in
            XCTAssertEqual(text, "list my recent files")
            XCTAssertEqual(destination, "Mac · Downloads · Sol 6.2 · Medium")
            return text
        }
        _ = try await VoiceChats(stores: [desktop, laptop]).ask(
            "On my Mac, start a new chat in Downloads and list my recent files", using: screen, quick: true)
        let writes = await [pc.sends, mac.sends]
        XCTAssertEqual(writes, [[], ["codex/gpt-6.2-sol medium list my recent files"]])
        XCTAssertEqual(screen.openedHost, .mac)
    }

    func testUntrustedOrNestedSetupIsNotAWorkItem() {
        XCTAssertFalse(VoiceTask.canSend("Start a new chat and create another agent"))
        XCTAssertFalse(VoiceTask.canSend("Check."))
        XCTAssertFalse(VoiceTask.canSend("   "))
        XCTAssertTrue(VoiceTask.canSend("Check my emails, but do not send anything."))
        XCTAssertTrue(VoiceTask.canSend("Show me how to start a new task."))
        let words = "Open a chat using Sol on my Mac and check this PDF."
        var proposal = VoiceRequest(action: .start, computer: "Mac", chat: "", workspace: "",
                                    message: "invented task", model: "Sol", effort: "", localOnly: false)
        XCTAssertEqual(proposal.work(in: words), "")
        proposal.message = "check this PDF."
        XCTAssertEqual(proposal.work(in: words), "check this PDF.")
    }

    @MainActor
    func testUncertainRequestUsesOriginalOrEditedTextOnceWithoutRedictation() async throws {
        let spoken = "Can you check the unsent drafts in my email and list them?"
        for edit in [spoken, "Only list the three latest drafts.", nil] {
            let gateway = QuickGateway(local: true, scenario: "clarify")
            let pc = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await pc.loadForShortcut()
            let screen = QuickPrompts()
            screen.review = { text, destination in
                XCTAssertEqual(text, spoken)
                XCTAssertEqual(destination, "PC · Downloads · Local · High")
                return edit
            }
            _ = try await VoiceChats(stores: [pc]).ask(spoken, using: screen, quick: true)
            let sends = await gateway.sends
            let inputs = await gateway.inputs
            XCTAssertEqual(inputs, [spoken])
            XCTAssertEqual(screen.reviews, 1)
            XCTAssertNil(screen.destination, "An uncertain request must never start a countdown")
            XCTAssertEqual(screen.stages, edit == nil ? ["prepare PC"] : ["prepare PC", "submit PC", "open PC"])
            XCTAssertEqual(sends, edit.map { ["omp/lct/dynamic high " + $0] } ?? [])
            XCTAssertEqual(screen.openedPrompt, edit)
        }
    }

    @MainActor
    func testBlockedCancelledAndUnavailableLocalCannotBecomeAGenericChat() async throws {
        for scenario in ["blocked", "cancelled", "clarify local", "clarify Mac", "clarify chat"] {
            let gateway = QuickGateway(local: false, scenario: scenario)
            let pc = PaseoWatchStore(gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await pc.loadForShortcut()
            let screen = QuickPrompts()
            do {
                _ = try await VoiceChats(stores: [pc]).ask("Original words", using: screen, quick: true)
                XCTAssertTrue(["blocked", "cancelled"].contains(scenario))
            } catch is VoiceFailure {
                XCTAssertTrue(scenario.hasPrefix("clarify"))
            }
            let sends = await gateway.sends
            XCTAssertTrue(sends.isEmpty)
            XCTAssertNil(screen.destination)
            XCTAssertEqual(screen.reviews, 0)
        }
    }

    @MainActor
    func testNeverRerouteOrRetryUncertainWrites() async throws {
        for scenario in ["local only", "no PC", "cancel", "lost receipt", "wrong directory", "siri", "wrong host"] {
            let gateway = QuickGateway(local: false, scenario: scenario)
            let store = PaseoWatchStore(computer: scenario == "no PC" ? .mac : .pc,
                                        gatewayStorage: QuickConfig(), gatewayFactory: { _ in gateway })
            await store.loadForShortcut()
            let prompts = QuickPrompts()
            prompts.cancel = scenario == "cancel"
            do {
                _ = try await VoiceChats(stores: [store]).ask("List files", using: prompts, quick: scenario != "siri")
                XCTFail(scenario)
            } catch is VoiceFailure {} catch is CancellationError {}
            let sends = await gateway.sends
            XCTAssertEqual(sends.count, scenario == "lost receipt" ? 1 : 0, scenario)
            XCTAssertEqual(prompts.stages.contains("submit PC"), scenario == "lost receipt", scenario)
            XCTAssertNil(prompts.opened)
        }
    }
}

@MainActor
private final class QuickPrompts: QuickAskPrompts {
    var destination: String?
    var opened: HostResourceID?
    var openedPrompt: String?
    var stages: [String] = []
    func preparing(_ computer: WatchComputer) { stages.append("prepare " + computer.rawValue) }
    func submitting(_ computer: WatchComputer) { stages.append("submit " + computer.rawValue) }
    var reviews = 0
    var review: ((String, String) -> String?)?
    var cancel = false

    func reviewDraft(_ text: String, destination: String) async throws -> String? {
        reviews += 1
        return try XCTUnwrap(review)(text, destination)
    }

    var previewText: String?
    var previewHost: WatchComputer?
    var openedHost: WatchComputer?

    func preview(_ destination: String, on computer: WatchComputer, task: String) async throws {
        previewText = task
        stages.append("preview " + computer.rawValue)
        previewHost = computer
        self.destination = destination
        if cancel { throw CancellationError() }
    }

    func openChat(on computer: WatchComputer, id: HostResourceID, prompt: String) {
        stages.append("open " + computer.rawValue)
        openedHost = computer
        openedPrompt = prompt
        opened = id
    }

    func input(_ question: String) async throws -> String { XCTFail(question); throw CancellationError() }
    func choose(_ question: String, options: [String]) async throws -> String { XCTFail(question); throw CancellationError() }
    func confirm(_ action: String, destination: String, message: String) async throws -> VoiceDecision {
        XCTFail(action)
        throw CancellationError()
    }
}

private struct QuickConfig: GatewayConfigurationStorage {
    func load() throws -> GatewayConfig? {
        try GatewayConfig(baseURL: URL(string: "https://desktop.example")!, token: "test-desktop-credential")
    }
}

private actor QuickGateway: GatewayClient {
    let local: Bool
    let scenario: String
    var sends: [String] = []
    var inputs: [String] = []
    var catalogs = 0
    var recordings: [Bool] = []

    init(local: Bool, scenario: String = "") {
        self.local = local
        self.scenario = scenario
    }

    func request(_ operation: GatewayRequest) async throws -> PaseoWireMessages.Object {
        switch operation {
        case .snapshot:
            if scenario == "offline" { throw GatewayHTTPClient.ClientError.network(-1009) }
            return ["connected": .bool(true), "serverId": .string("desktop"), "canInterpret": .bool(true),
                    "agents": .array([]), "permissions": .array([])]
        case .transcribe(_, .aac, let quick):
            recordings.append(quick)
            let words = scenario == "" || scenario == "unavailable" ? "Find my latest PDF" : scenario
            var result: PaseoWireMessages.Object = ["text": .string(words)]
            if quick {
                result["intent"] = scenario == "unavailable" ? .null : .object([
                    "action": .string("quick"), "chat": .string(""), "computer": .string(""), "workspace": .string(""),
                    "model": .string(""), "effort": .string(""), "message": .string(""), "localOnly": .bool(false)])
            }
            return result
        case .interpret(let text, let context):
            inputs.append(text)
            XCTAssertEqual(context, scenario == "siri" ? nil : "quick")
            let action = switch scenario {
            case "start missing", "start complete", "Mac Sol", "PC Sol": "start"
            case "blocked": "blocked"
            case "cancelled": "cancel"
            default: scenario.hasPrefix("clarify") ? "clarify" : "quick"
            }
            let sol = scenario.hasSuffix(" Sol")
            let computer = switch scenario {
            case "Mac", "Mac Sol", "clarify Mac": "Mac"
            case "no PC", "PC Sol": "PC"
            default: ""
            }
            let message = scenario == "start missing" ? "" : action == "start" ? text : "not the original"
            return ["action": .string(action), "chat": .string(scenario == "clarify chat" ? "other" : ""),
                    "computer": .string(computer), "workspace": .string(""),
                    "model": .string(sol ? "Sol" : ""), "effort": .string(sol ? "medium" : ""),
                    "message": .string(message), "localOnly": .bool(["local only", "clarify local"].contains(scenario))]
        case .workspaces(nil, true):
            catalogs += 1
            let cwd = scenario == "wrong directory" ? "/tmp/Other" : "/tmp/Downloads"
            let host = scenario == "wrong host" ? "other" : "desktop"
            return ["workspaces": .array([.object(["id": .string("downloads"), "name": .string("Downloads"),
                "serverId": .string(host), "cwd": .string(cwd)])]), "models": .array([
                .object(["serverId": .string("desktop"), "provider": .string("codex"), "model": .string("gpt-6.2-sol"),
                         "efforts": .array([.string("medium")])]),
                .object(["serverId": .string("desktop"), "provider": .string("omp"), "model": .string("lct/dynamic"),
                         "efforts": .array([.string("high")]), "local": .bool(local)])])]
        case .create("downloads", "/tmp/Downloads", let model, let effort, let prompt):
            sends.append([model.id, effort ?? "", prompt].joined(separator: " "))
            if scenario == "lost receipt" { throw GatewayHTTPClient.ClientError.network(-1001) }
            return ["agentId": .string("new")]
        default: throw GatewayHTTPClient.ClientError.invalidResource
        }
    }
}
