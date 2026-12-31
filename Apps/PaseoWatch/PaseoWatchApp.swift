import AppIntents
import PaseoWatchCore
import SwiftUI
import WatchKit

@main
struct PaseoWatchApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @State private var launch = UUID()
    @State private var handoff = VoiceHandoff()
    @State private var pc = PaseoWatchStore()
    @State private var mac = PaseoWatchStore(computer: .mac)

    init() {
        PaseoShortcuts.updateAppShortcutParameters()
    }

    private var displayPhase: ScenePhase {
        scenePhase == .active && isLuminanceReduced ? .inactive : scenePhase
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                if mac.state == .unconfigured {
                    GatewayView(store: pc, name: "Agents")
                } else {
                    Home(pc: pc, mac: mac, handoff: handoff)
                }
            }
            .id(launch)
            .onOpenURL { url in
                if url.absoluteString == "paseowatch://listen", handoff.processing == nil { launch = UUID() }
            }
            .onChange(of: displayPhase, initial: true) { _, phase in
                for store in [pc, mac] {
                    if phase == .active { store.becameActive() }
                    else { store.becameInactive(dimmed: phase == .inactive) }
                }
            }
        }
    }
}

// Keep the destination stable when a selected agent finishes and leaves the live list.
private struct SelectedChat: Hashable {
    let computer: WatchComputer
    let id: HostResourceID
    let title: String
    var spokenPrompt: String? = nil
    var trace: VoiceTrace? = nil
}

private struct Home: View {
    let pc: PaseoWatchStore
    let mac: PaseoWatchStore
    @State private var selected: SelectedChat?
    @Environment(\.scenePhase) private var phase
    @Environment(\.isLuminanceReduced) private var dimmed
    let handoff: VoiceHandoff
    @State private var voice = WatchVoice()
    @State private var listenOnOpen = true
    @State private var visible = false
    @State private var opening: Task<Void, Never>?
    @State private var question: AskSheet.Request?
    @State private var expanded = false

    var body: some View {
        let overview = VoiceChats(stores: [pc, mac]).overview()
        List {
            if let saved = handoff.saved {
                HStack(spacing: 4) {
                    Button {
                        if phase == .active, !dimmed, !voice.busy, let (plan, trace) = handoff.resume() {
                            question = AskSheet.Request(text: plan.text, trace: trace, plan: plan)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label("Resume request", systemImage: "arrow.forward.circle.fill")
                                .font(.footnote.bold()).foregroundStyle(.mint)
                            Text(verbatim: saved.plan.text).font(.caption2).lineLimit(2)
                                .foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button { handoff.discard() } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 35, height: 42)
                    }
                    .accessibilityLabel("Discard unsent request")
                }
                .buttonStyle(.plain)
                .privacySensitive()
            }
            VoiceButton(voice: voice, title: "Ask anything", prominent: true) { listen(.tapped) }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 2, trailing: 0))
            Text(overview.heading)
                .font(.system(.footnote, design: .rounded, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 2, trailing: 6))
                .environment(\.defaultMinListRowHeight, 0)
            ForEach(overview.chats.prefix(expanded ? overview.chats.count : 3)) { chat in
                Button {
                    voice.cancel(.navigation)
                    selected = SelectedChat(computer: chat.computer, id: chat.agent.hostID, title: chat.agent.title)
                } label: {
                    ActivityRow(chat: chat)
                        .padding(.vertical, 4)
                }
                .listRowBackground(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill((chat.waiting ? Color.orange : .mint).opacity(0.12)))
            }
            if overview.chats.count > 3 {
                Button(expanded ? "Show fewer" : "Show all \(overview.chats.count)") {
                    voice.cancel(.navigation)
                    expanded.toggle()
                }
                .font(.footnote)
            }
            HostLink(store: pc, icon: "desktopcomputer", tint: .cyan)
            HostLink(store: mac, icon: "laptopcomputer", tint: .indigo)
        }
        .voiceLifecycle(voice)
        .cancelVoiceOnScroll(voice)
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            opening?.cancel()
        }
        // Only a new foreground session can arm the mic. A wrist raise, sheet
        // dismissal or return from a chat merely makes this view active again.
        .onChange(of: phase, initial: true) { _, next in
            if next == .background {
                listenOnOpen = true
                opening?.cancel()
            } else if next == .active, listenOnOpen {
                listenOnOpen = false
                let trace = VoiceTrace()
                trace.mark(.opening)
                opening = Task {
                    // Let navigation, the app icon and a simultaneous widget URL settle.
                    do { try await Task.sleep(for: .milliseconds(180)) } catch {
                        trace.mark(.cancelled)
                        return
                    }
                    if visible && !dimmed && selected == nil && question == nil
                        && handoff.saved == nil && handoff.processing == nil && !voice.busy {
                        listen(.opened, trace: trace)
                    } else {
                        trace.mark(dimmed ? .dimmed : .skipped)
                    }
                }
            } else if next == .inactive {
                opening?.cancel()
            }
        }
        .onChange(of: dimmed) { _, reduced in
            if reduced { opening?.cancel() }
        }
        .navigationTitle("Paseo")
        .navigationDestination(item: $selected) { chat in
            GatewayView(store: chat.computer == .pc ? pc : mac, name: chat.computer.rawValue, chat: chat)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                TextFieldLink(prompt: Text("Talk to Paseo")) {
                    Label("Type or dictate", systemImage: "keyboard").labelStyle(.iconOnly)
                } onSubmit: { text in
                    if !text.isEmpty {
                        handoff.discard()
                        question = AskSheet.Request(text: text)
                    }
                }
                .simultaneousGesture(TapGesture().onEnded { opening?.cancel(); voice.cancel(.navigation) })
                .accessibilityHint("Dictate a task, ask for an update or reply to a chat")
            }
        }
        .sheet(item: $question) { request in
            AskSheet(request: request, stores: [pc, mac], handoff: handoff)
        }
        .refreshable {
            voice.cancel(.scroll)
            async let desktop: Void = pc.refreshAgents()
            async let laptop: Void = mac.refreshAgents()
            _ = await (desktop, laptop)
        }
    }

    private func listen(_ source: VoiceTrace.Event, trace: VoiceTrace = VoiceTrace()) {
        voice.listen(on: [pc, mac], source: source, trace: trace, handoff: handoff) { text, trace, plan in
            question = AskSheet.Request(text: text, trace: trace, plan: plan)
        }
    }
}

struct ActivityRow: View {
    let chat: VoiceChat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: chat.waiting ? "hand.raised.fill" : chat.needsAttention ? "exclamationmark.circle.fill" : "waveform")
                .font(.caption.weight(.medium))
                .foregroundStyle(chat.needsAttention ? Color.orange : .mint)
                .accessibilityLabel(chat.state)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: chat.title)
                    .font(.footnote.weight(.medium)).foregroundStyle(.primary)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Text("\(chat.computer.rawValue) · \(chat.project)")
                    .foregroundStyle(.secondary).font(.caption2).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .privacySensitive()
        .accessibilityElement(children: .combine)
    }
}

private struct HostLink: View {
    let store: PaseoWatchStore
    let icon: String
    let tint: Color

    var body: some View {
        let name = store.computer.rawValue
        NavigationLink {
            GatewayView(store: store, name: name)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon).foregroundStyle(tint).frame(width: 22)
                Text(name).font(.system(.body, design: .rounded, weight: .semibold))
                Spacer(minLength: 2)
                status.font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.vertical, 5)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var status: some View {
        switch store.state {
        case .connecting:
            ProgressView().controlSize(.mini).accessibilityLabel("Connecting")
        case .connected:
            if store.permissions.isEmpty {
                Text("\(store.agents.count) chats").monospacedDigit()
                Circle().fill(.mint).frame(width: 6, height: 6).accessibilityLabel("Online")
            } else {
                Label("\(store.permissions.count)", systemImage: "hand.raised.fill").foregroundStyle(.orange)
                    .accessibilityLabel("\(store.permissions.count) pending approvals")
            }
        case .failed: Text("Offline")
        case .unconfigured: Text("Setup needed")
        }
    }
}

private struct GatewayView: View {
    let store: PaseoWatchStore
    let name: String
    var chat: SelectedChat? = nil
    @State private var sheet: PresentedSheet?
    @State private var newAgentWorkspace: AgentWorkspaceGroup?
    @State private var deferredPermission = false
    @State private var createdAgentID: HostResourceID?
    @State private var chatDestination: HostResourceID?

    private enum PresentedSheet: String, Identifiable {
        case permission, newAgent
        var id: Self { self }
    }

    private var pending: PermissionRequest? {
        guard let chat else { return store.permissions.first }
        return store.permissions.first { $0.id.hostID == chat.id }
    }

    var body: some View {
        Group {
            if let chat {
                AgentChatView(store: store, agentID: chat.id.resourceId, serverId: chat.id.serverId,
                              title: chat.title, spokenPrompt: chat.spokenPrompt, initialTrace: chat.trace)
            } else {
                AgentListView(
                    store: store,
                    showPermission: { if pending != nil { sheet = .permission } },
                    showNewAgent: { workspace in
                        newAgentWorkspace = workspace
                        sheet = .newAgent
                    },
                    chatDestination: $chatDestination
                )
                .navigationTitle(name)
            }
        }
        .onChange(of: pending?.id, initial: true) { _, id in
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
                if let request = pending {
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

private struct AskSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        let text: String
        var trace: VoiceTrace? = nil
        var plan: VoicePlan? = nil
    }

    let request: Request
    let stores: [PaseoWatchStore]
    let handoff: VoiceHandoff
    @State private var dialog = WatchPrompts()
    @State private var work: Task<Void, Never>?
    @State private var handled: UUID?
    private var voice: WatchVoice { dialog.voice }
    @State private var followUp: Request?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let chat = dialog.started, let store = stores.first(where: { $0.computer == chat.computer }) {
                GatewayView(store: store, name: chat.computer.rawValue, chat: chat)
            } else {
                conversation
            }
        }
        .interactiveDismissDisabled(dialog.isSubmitting)
        .voiceLifecycle(voice) { reason in
            // Once submitted, let the one in-flight request receive its receipt.
            guard !dialog.isSubmitting, dialog.started == nil else { return }
            work?.cancel()
            dialog.cancel(reason)
            if reason == .background { dismiss() }
        }
        .onChange(of: followUp?.id, initial: true) { _, _ in
            let current = followUp ?? request
            guard handled != current.id else { return }
            handled = current.id
            work = Task {
                await dialog.run(current, stores: stores)
                guard dialog.started == nil, case .result(let text) = dialog.step, let trace = current.trace else { return }
                do { try await voice.display.waitUntilAwake() } catch { return }
                voice.speak(text, trace: trace)
            }
        }
    }

    private var conversation: some View {
        ScrollView {
            VStack(spacing: 9) {
                switch dialog.step {
                case .working:
                    VoiceOrb(mode: .thinking)
                        .frame(width: 72, height: 72)
                    Text(dialog.activity).font(.footnote.weight(.semibold)).foregroundStyle(.mint)
                    Text(verbatim: dialog.sendingText ?? followUp?.text ?? request.text)
                        .font(.system(.footnote, design: .rounded)).multilineTextAlignment(.center)
                        .foregroundStyle(.secondary).lineLimit(3)
                case .retry(let text):
                    Text("Couldn’t interpret this yet.").font(.headline)
                    Text(verbatim: text).font(.footnote).foregroundStyle(.secondary)
                    Button("Try again") { dialog.respond("retry") }
                        .buttonStyle(.borderedProminent)
                    Button("Cancel", role: .cancel) { dismiss() }
                case .draft(let destination):
                    if let question = VoiceTask.missingDetail(dialog.draft) {
                        Text(question).font(.headline).multilineTextAlignment(.center)
                    }
                    Text(destination)
                        .font(.caption2.weight(.medium)).foregroundStyle(.mint)
                        .multilineTextAlignment(.center)
                    @Bindable var edit = dialog
                    TextField("Your request", text: $edit.draft, axis: .vertical)
                        .lineLimit(1...4)
                        .font(.footnote)
                        .accessibilityLabel("Edit request")
                case .preview(let destination, let computer, let task, let interval):
                    ProgressView(timerInterval: interval, countsDown: true)
                        .labelsHidden()
                        .tint(.mint)
                        .accessibilityLabel("Time to cancel")
                    Label(destination, systemImage: "sparkles")
                        .foregroundStyle(.mint).font(.footnote.weight(.semibold))
                    Text("\(computer.rawValue) · Downloads").font(.caption2).foregroundStyle(.secondary)
                    Text(verbatim: task).font(.footnote).lineLimit(3)
                case .question(let title, let options):
                    Text(title).font(.headline).multilineTextAlignment(.center)
                    if options.isEmpty {
                        VoiceButton(voice: voice, title: "Answer") {
                            voice.listen(on: stores, source: .detail) { words, _, _ in dialog.respond(words) }
                        }
                        if !voice.busy {
                            TextFieldLink(prompt: Text(title)) {
                                Label("Type", systemImage: "keyboard")
                            } onSubmit: { dialog.respond($0) }
                        }
                    } else {
                        TextFieldLink(prompt: Text("What would you like to change?")) {
                            Label("Speak", systemImage: "waveform")
                        } onSubmit: { dialog.respond($0) }
                        ForEach(options, id: \.self) { option in
                            Button(option) { dialog.respond(option) }
                        }
                    }
                case .confirm(_, let destination, let text):
                    Text(destination).font(.caption).foregroundStyle(.cyan)
                    Text(verbatim: text).font(.body)
                    TextFieldLink(prompt: Text("What would you like to change?")) {
                        Label("Change", systemImage: "waveform")
                    } onSubmit: { dialog.respond($0) }
                    Button("Cancel", role: .cancel) { dismiss() }
                case .result(let text):
                    Text(verbatim: text).font(.body)
                    VoiceButton(voice: voice, title: "Ask again", prominent: true) {
                        voice.listen(on: stores, handoff: handoff) { followUp = Request(text: $0, trace: $1, plan: $2) }
                    }
                    if !voice.busy {
                        TextFieldLink(prompt: Text("Follow up")) {
                            Label("Type", systemImage: "keyboard")
                        } onSubmit: { text in
                            if !text.isEmpty { followUp = Request(text: text) }
                        }
                    }
                    Button("Done") { dismiss() }
                }
            }
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .privacySensitive()
        }
        .safeAreaInset(edge: .bottom, spacing: 3) {
            switch dialog.step {
            case .draft:
                if VoiceTask.canSend(dialog.draft) {
                    Button {
                        dialog.respond(dialog.draft)
                    } label: {
                        Label("Send", systemImage: "arrow.up.circle.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.mint)
                    .disabled(voice.busy)
                } else {
                    VoiceButton(voice: voice, title: "Add detail") {
                        voice.listen(on: stores, source: .detail) { detail, _, _ in
                            dialog.draft = VoiceTask.completing(dialog.draft, with: detail)
                        }
                    }
                }
            case .confirm(let action, _, _):
                Button(action) { dialog.respond("yes") }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
            case .preview:
                Button("Send now") { dialog.sendNow() }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
            default: EmptyView()
            }
        }
        .navigationTitle(dialog.title)
        .toolbar {
            if dialog.canAutoSend || dialog.needsReview {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        dialog.cancel()
                        dismiss()
                    } label: {
                        Label("Cancel", systemImage: "xmark").labelStyle(.iconOnly)
                    }
                }
            }
        }
    }
}

@MainActor @Observable
private final class WatchPrompts: QuickAskPrompts {
    enum Step {
        case working, retry(String), draft(String), preview(String, WatchComputer, String, ClosedRange<Date>), question(String, [String])
        case confirm(String, String, String), result(String)
    }

    private(set) var step = Step.working
    var draft = ""
    private var pending: CheckedContinuation<String, Error>?

    private(set) var started: SelectedChat?
    private(set) var canAutoSend = false
    private(set) var isSubmitting = false
    private(set) var activity = "Understanding…"
    private(set) var sendingText: String?
    private var cancelled = false
    private var trace: VoiceTrace?
    let voice = WatchVoice()

    var needsReview: Bool {
        if case .draft = step { return true }
        return false
    }

    var title: String {
        switch step {
        case .preview: "Starting soon"
        case .draft: "Review"
        default: "Paseo"
        }
    }

    func preparing(_ computer: WatchComputer) {
        activity = "Preparing \(computer.rawValue)…"
    }

    func submitting(_ computer: WatchComputer) {
        isSubmitting = true
        canAutoSend = false
        activity = "Sending to \(computer.rawValue)…"
        step = .working
    }

    func sendNow() {
        guard case .preview = step, voice.display.awake, !cancelled else { return }
        trace?.mark(.sendNow)
        voice.display.sendNow()
    }

    func preview(_ destination: String, on computer: WatchComputer, task: String) async throws {
        guard !cancelled else { throw CancellationError() }
        sendingText = task
        try await voice.display.preview(for: .milliseconds(1800)) {
            trace?.mark(.preview)
            let now = Date()
            step = .preview(destination, computer, task, now...now.addingTimeInterval(1.8))
        }
        guard !cancelled, WKApplication.shared().applicationState == .active else { throw CancellationError() }
        canAutoSend = false
        step = .working
    }

    func openChat(on computer: WatchComputer, id: HostResourceID, prompt: String) {
        started = SelectedChat(computer: computer, id: id, title: computer.rawValue,
                               spokenPrompt: trace == nil ? nil : prompt, trace: trace)
    }

    func run(_ request: AskSheet.Request, stores: [PaseoWatchStore]) async {
        step = .working
        activity = "Understanding…"
        sendingText = nil
        cancelled = false
        trace = request.trace
        canAutoSend = request.trace != nil
        defer { isSubmitting = false; canAutoSend = false; trace = nil }
        do {
            let session = VoiceChats(stores: stores, useSelection: true)
            let message = try await VoiceTrace.$current.withValue(trace) {
                if let plan = request.plan {
                    if !plan.needsRetry { return try await session.perform(plan, using: self) }
                    _ = try await wait(.retry(plan.text))
                    trace?.mark(.retry)
                    canAutoSend = true
                }
                return try await session.ask(request.text, using: self, quick: request.trace != nil)
            }
            trace?.mark(.result)
            step = .result(message)
        } catch is CancellationError {
            if !cancelled {
                trace?.mark(.cancelled)
                step = .result("Cancelled.")
            }
        } catch {
            trace?.mark(.failed)
            step = .result(error.localizedDescription)
        }
    }

    private func wait(_ next: Step) async throws -> String {
        try Task.checkCancellation()
        guard !cancelled else { throw CancellationError() }
        canAutoSend = false
        switch next {
        case .confirm: trace?.mark(.review)
        case .question(_, let choices): trace?.mark(choices.isEmpty ? .prompt : .choice)
        default: break
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            step = next
            if case .draft = next, voice.display.awake { WKInterfaceDevice.current().play(.notification) }
        }
    }

    func respond(_ text: String) {
        guard let active = pending else { return }
        pending = nil
        activity = "Checking…"
        step = .working
        active.resume(returning: text)
    }

    func cancel(_ reason: VoiceTrace.Event = .cancelled) {
        if !cancelled { trace?.mark(reason) }
        cancelled = true
        pending?.resume(throwing: CancellationError())
        pending = nil
    }

    func reviewDraft(_ text: String, destination: String) async throws -> String? {
        try await voice.display.waitUntilAwake()
        draft = text
        if let question = VoiceTask.missingDetail(text), trace != nil {
            voice.speak(question, trace: trace)
        }
        defer { draft = "" }
        let submitted = try await wait(.draft(destination))
        sendingText = submitted
        return submitted
    }

    func input(_ question: String) async throws -> String {
        try await wait(.question(question, []))
    }

    func choose(_ question: String, options: [String]) async throws -> String {
        try await wait(.question(question, options))
    }

    func confirm(_ action: String, destination: String, message: String) async throws -> VoiceDecision {
        sendingText = message
        return VoiceDecision(try await wait(.confirm(action, destination, message)))
    }
}
