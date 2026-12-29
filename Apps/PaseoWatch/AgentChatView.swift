import PaseoWatchCore
import SwiftUI

struct AgentChatView: View {
    let store: PaseoWatchStore
    let agentID: String
    let serverId: String?
    let title: String

    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true
    @State private var scrolling = false
    @State private var expandedActivity: String?
    @State private var unsent = ""
    @State private var isSending = false
    private let controlHeight: CGFloat = 40

    private var isRunning: Bool {
        store.agents.first(where: { $0.hostID == .init(serverId: serverId, resourceId: agentID) })?.isRunning == true
    }

    private var replyStatus: String? {
        if isSending { return "Sending…" }
        guard isRunning else { return nil }
        let last = store.messages.last
        if last?.role == .thinking || last?.status == "running" { return nil }
        return last?.role == .tool ? "Working…" : "Replying…"
    }

    var body: some View {
        ScrollViewReader { scroll in
            transcript
                .toolbar {
                    if !following {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                following = true
                                withAnimation(reduceMotion ? nil : .snappy) {
                                    scroll.scrollTo("latest", anchor: .bottom)
                                }
                            } label: {
                                Label("Jump to latest", systemImage: "arrow.down").labelStyle(.iconOnly)
                            }
                        }
                    }
                }
                .onChange(of: store.messages) { previous, messages in
                    guard !scrolling else { return }
                    if let first = previous.first, first.id != messages.first?.id,
                       messages.contains(where: { $0.id == first.id }) {
                        scroll.scrollTo(first.id, anchor: .top)
                    } else if following, messages.last != previous.last {
                        let animate = !reduceMotion && !previous.isEmpty && previous.last?.id != messages.last?.id
                        withAnimation(animate ? .easeOut(duration: 0.2) : nil) {
                            scroll.scrollTo("latest", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: replyStatus) { _, _ in
                    if following && !scrolling { scroll.scrollTo("latest", anchor: .bottom) }
                }
        }
        .navigationTitle(title)
        .task { store.openTimeline(agentId: agentID, serverId: serverId) }
        .onDisappear { store.closeTimeline(agentId: agentID, serverId: serverId) }
    }

    @ViewBuilder
    private var transcript: some View {
        if #available(watchOS 11, *) {
            messages
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onScrollPhaseChange { _, phase, context in
                    switch phase {
                    case .tracking, .interacting, .decelerating:
                        scrolling = true
                    case .idle where scrolling:
                        scrolling = false
                        let geometry = context.geometry
                        // The last message is just above the action row.
                        following = geometry.contentSize.height - geometry.visibleRect.maxY <= controlHeight + 12
                    default: break
                    }
                }
        } else {
            messages.defaultScrollAnchor(.bottom)
        }
    }

    private var messages: some View {
        ScrollView {
            LazyVStack(spacing: 7) {
                if store.hasOlderMessages {
                    Button {
                        following = false
                        Task { await store.loadOlderMessages(agentId: agentID, serverId: serverId) }
                    } label: {
                        Label(store.isLoadingOlderMessages ? "Loading…" : "Older messages", systemImage: "arrow.up")
                            .font(.caption2)
                    }
                    .disabled(store.isLoadingOlderMessages)
                }
                ForEach(store.messages) { message in
                    switch message.role {
                    case .tool, .thinking: activity(message)
                    case .assistant, .user, .error: bubble(message)
                    }
                }
                if let replyStatus {
                    HStack(spacing: 6) {
                        if !isLuminanceReduced {
                            ProgressView().controlSize(.mini).accessibilityHidden(true)
                        }
                        Text(verbatim: replyStatus).lineLimit(1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                } else if store.messages.isEmpty {
                    Text("No recent messages.").font(.footnote).foregroundStyle(.secondary)
                }
                Color.clear.frame(height: 1).id("latest").accessibilityHidden(true)
                controls
            }
            .padding(.horizontal, 3)
        }
    }

    private func activity(_ item: TimelinePreview) -> some View {
        let expanded = expandedActivity == item.id
        let thinking = item.role == .thinking
        let active = isRunning && (item.status == "running" || (thinking && item.id == store.messages.last?.id))
        return Button {
            if !expanded { following = false }
            withAnimation(reduceMotion ? nil : .snappy) {
                expandedActivity = expanded ? nil : item.id
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: activityIcon(item))
                        .foregroundStyle(thinking ? Color.purple : .cyan)
                    Text(verbatim: thinking && !active ? "Thought" : item.text)
                        .fontDesign(item.kind == "shell" ? .monospaced : .default)
                        .lineLimit(expanded ? nil : 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if active {
                        ProgressView().controlSize(.mini)
                    } else if item.status == "failed" {
                        Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                    } else if item.status == "canceled" {
                        Image(systemName: "xmark.circle")
                    } else if item.status == "completed" {
                        Image(systemName: "checkmark").foregroundStyle(.green)
                    }
                }
                if expanded {
                    if let status = item.status { Text(status.capitalized).foregroundStyle(.secondary) }
                    if let detail = item.detail { Text(verbatim: detail).fontDesign(.monospaced) }
                }
            }
            .font(.caption2)
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(thinking)
        .accessibilityValue(item.status ?? "")
    }

    private func activityIcon(_ item: TimelinePreview) -> String {
        if item.role == .thinking { return "sparkles" }
        switch item.kind {
        case "shell": return "terminal"
        case "edit", "write": return "pencil"
        case "read": return "doc"
        case "search": return "magnifyingglass"
        case "sub_agent": return "person.2"
        default: return "wrench"
        }
    }

    private func bubble(_ message: TimelinePreview) -> some View {
        let mine = message.role == .user
        return Group {
            if message.role == .error {
                Text(verbatim: message.text).font(.footnote).foregroundStyle(.red)
            } else {
                MarkdownMessage(text: message.text)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(mine ? Color.blue.gradient : Color(white: 0.16).gradient,
                    in: RoundedRectangle(cornerRadius: 15, style: .continuous))
        .padding(mine ? .leading : .trailing, 9)
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel((mine ? "You. " : "Agent. ") + message.text)
    }

    private var controls: some View {
        HStack(spacing: 6) {
            if unsent.isEmpty {
                TextFieldLink(prompt: Text("Reply")) {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                        Text("Reply").lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: controlHeight)
                } onSubmit: { send($0) }
                .accessibilityLabel("Reply")
                .accessibilityHint("Type or dictate a message")
                .chatButton(.blue)
                .disabled(isSending || !store.isConnected)
            } else {
                TextField("Reply", text: $unsent)
                    .onSubmit { send(unsent) }
                    .disabled(isSending || !store.isConnected)
            }
            if isRunning {
                Button(role: .destructive) {
                    Task { await store.stopAgent(agentId: agentID, serverId: serverId) }
                } label: {
                    Image(systemName: "stop.fill").frame(width: controlHeight, height: controlHeight)
                }
                .accessibilityLabel("Stop agent")
                .chatButton(.red)
                .disabled(!store.isConnected)
            }
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, 6)
        .animation(reduceMotion ? nil : .snappy, value: isRunning)
    }

    private func send(_ text: String) {
        guard !isSending, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        isSending = true
        Task {
            let sent = await store.sendMessage(agentId: agentID, serverId: serverId, text: text)
            unsent = sent ? "" : text
            isSending = false
        }
    }
}

private extension View {
    @ViewBuilder
    func chatButton(_ tint: Color) -> some View {
        if #available(watchOS 26, *) {
            buttonStyle(.plain).foregroundStyle(.white).contentShape(Capsule())
                .glassEffect(.regular.tint(tint.opacity(0.75)).interactive(), in: .capsule)
        } else {
            buttonStyle(.plain).foregroundStyle(.white).contentShape(Capsule()).background(tint, in: Capsule())
        }
    }
}

private struct MarkdownMessage: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(WatchMarkdown.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let line):
                    inline(line)
                case .heading(let line, let level):
                    inline(line).font(level <= 2 ? .headline : .footnote).bold()
                case .listItem(let line, let marker):
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(verbatim: marker).foregroundStyle(.secondary)
                        inline(line)
                    }
                case .code(let line):
                    Text(verbatim: line)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
        .font(.footnote)
        .environment(\.openURL, OpenURLAction { url in
            ["https", "http"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
        })
    }

    private func inline(_ line: String) -> Text {
        if let rendered = WatchMarkdown.inline(line) { return Text(rendered) }
        return Text(verbatim: line)
    }
}
