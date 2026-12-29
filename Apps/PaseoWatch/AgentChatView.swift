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
    @State private var unsent = ""
    @State private var isSending = false

    private var isRunning: Bool {
        store.agents.first(where: { $0.hostID == .init(serverId: serverId, resourceId: agentID) })?.isRunning == true
    }

    private var chatMessages: [TimelinePreview] {
        store.messages.filter { $0.role != .tool }
    }

    private var replyStatus: String? {
        if isSending { return "Sending…" }
        guard isRunning else { return nil }
        if let tool = store.messages.last(where: { $0.role == .tool }) {
            let prefix = "Running "
            let name = tool.text.hasPrefix(prefix) ? String(tool.text.dropFirst(prefix.count)) : tool.text
            return "Running " + name + "…"
        }
        return "Replying…"
    }

    var body: some View {
        ScrollViewReader { scroll in
            transcript
                .safeAreaInset(edge: .bottom, spacing: 3) {
                    controls(scroll)
                }
                .onChange(of: chatMessages) { previous, messages in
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
                        following = geometry.contentSize.height - geometry.visibleRect.maxY <= 12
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
                ForEach(chatMessages) { message in
                    bubble(message)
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
                } else if chatMessages.isEmpty {
                    Text("No recent messages.").font(.footnote).foregroundStyle(.secondary)
                }
                Color.clear.frame(height: 1).id("latest").accessibilityHidden(true)
            }
            .padding(.horizontal, 3)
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

    private func controls(_ scroll: ScrollViewProxy) -> some View {
        HStack(spacing: 6) {
            if !following {
                Button {
                    following = true
                    withAnimation(reduceMotion ? nil : .snappy) {
                        scroll.scrollTo("latest", anchor: .bottom)
                    }
                } label: {
                    Image(systemName: "arrow.down").frame(width: 40, height: 40)
                }
                .accessibilityLabel("Jump to latest")
                .chatButton(.secondary)
            }
            if unsent.isEmpty {
                TextFieldLink(prompt: Text("Reply")) {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                        if following || !isRunning { Text("Reply").lineLimit(1) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 40)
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
                    Image(systemName: "stop.fill").frame(width: 40, height: 40)
                }
                .accessibilityLabel("Stop agent")
                .chatButton(.red)
                .disabled(!store.isConnected)
            }
        }
        .font(.footnote.weight(.semibold))
        .padding(.horizontal, 6)
        .animation(reduceMotion ? nil : .snappy, value: isRunning)
        .animation(reduceMotion ? nil : .snappy, value: following)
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
