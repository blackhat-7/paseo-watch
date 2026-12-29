import Foundation

enum WatchTimeline {
    static func project(_ payload: PaseoWireMessages.Object) -> [TimelinePreview] {
        let entries = payload["entries"]?.array ?? []
        return Array(entries.enumerated().compactMap { index, entry -> TimelinePreview? in
            guard let entry = entry.object, let item = entry["item"]?.object else { return nil }
            let role: TimelinePreview.Role
            let text: String?
            var detail: String?
            let kind = item["kind"]?.string
            let status = item["status"]?.string
            switch item["type"]?.string {
            case "user_message": role = .user; text = item["text"]?.string
            case "assistant_message": role = .assistant; text = item["text"]?.string
            case "error": role = .error; text = summary(item["message"]?.string ?? "Agent error")
            case "thinking": role = .thinking; text = "Thinking"
            case "tool_call":
                role = .tool
                let name = item["name"]?.string ?? "Tool"
                let value = item["text"]?.string
                switch kind {
                case "shell":
                    text = value ?? name
                    detail = item["exitCode"]?.integer.map { "Exit code \($0)" }
                case "edit", "write", "read":
                    let file = value?.split(separator: "/").last.map(String.init) ?? name
                    text = "\(kind?.capitalized ?? name) \(file)"
                    detail = [value, item["diff"]?.string].compactMap { $0 }.joined(separator: "\n\n")
                case "search": text = "Search " + (value ?? name)
                default: text = value ?? (status == "running" ? "Running " + name : name)
                }
            default: return nil
            }
            guard let text, !text.isEmpty else { return nil }
            // The end advances while a command runs or a reply streams.
            let sequence = entry["seqStart"]?.integer ?? entry["seqEnd"]?.integer
            let id = sequence.map { "history-\($0)" } ?? "page-\(index)"
            let prefix = String(text.prefix(12_000))
            return TimelinePreview(id: id, role: role, text: prefix == text ? text : prefix + "\n…",
                                   sequence: sequence, status: status, detail: detail, kind: kind)
        })
    }

    static func summary(_ source: String, limit: Int = 700) -> String {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }
}

extension PaseoWireMessages.Value {
    var array: [Self]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var integer: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }
}
