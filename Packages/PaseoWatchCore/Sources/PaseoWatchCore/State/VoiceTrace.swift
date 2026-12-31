import Foundation

/// Only fixed events and numeric codes can enter the log. One ID follows an
/// attempt across the Watch UI, async calls and authenticated gateway requests.
public struct VoiceTrace: Hashable, Sendable {
    public enum Event: String, Codable, Sendable {
        case opening, skipped, opened, tapped, reply, detail, siri, permissionPrompt, permissionDenied
        case audioSession, recorder, listening, speechDetected, finishTapped, silence, tooLong, captured
        case interrupted, inactive, dimmed, background, navigation, scroll, cancelled, captureFailed
        case saved, resumed, discarded, retryNeeded, retry, waitingForWake
        case wristDown, wristUp, prepared, sendNow, prepare, offline, transcribe, emptyTranscript, declined, interpret, workspaces, create, message
        case received, httpError, networkError, invalidResponse, preview, prompt, choice, review, draft, blocked
        case noWorkspace, noModel, ambiguousModel, result, failed, chatOpened, answer, speechQueued, speechSkipped
    }

    private struct Entry: Encodable, Sendable {
        let time: Date
        let trace: UUID
        let stage: Event
        let elapsedMs: Int
        let computer: String?
        let code: Int?
    }

    @TaskLocal public static var current: VoiceTrace?
    let id = UUID()
    private let started = ContinuousClock.now
    private let file: URL
    static let writer = DispatchQueue(label: "paseo.voice.log", qos: .utility)

    public init() {
        self.init(file: URL.cachesDirectory.appendingPathComponent("voice-events.jsonl"))
    }

    init(file: URL) { self.file = file }

    public func mark(_ event: Event, computer: WatchComputer? = nil, code: Int? = nil) {
        let duration = started.duration(to: .now).components
        let entry = Entry(time: Date(), trace: id, stage: event,
                          elapsedMs: Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000),
                          computer: computer?.rawValue, code: code)
        Self.writer.async {
            // No main-thread file access. A full disk or a locked device must
            // never interrupt a request or cause a retry.
            try? append(entry)
        }
    }

    private func append(_ entry: Entry) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var line = try encoder.encode(entry)
        line.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            if try handle.seekToEnd() + UInt64(line.count) <= 32 * 1024 {
                try handle.write(contentsOf: line)
                return
            }
            // Only compact when full. Drop any partial first line.
            let tail = try Data(contentsOf: file).suffix(16 * 1024)
            line = Data(tail.drop(while: { $0 != 0x0A }).dropFirst()) + line
        }
        try line.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func failed(_ error: Error, computer: WatchComputer) {
        switch error {
        case is CancellationError: mark(.cancelled, computer: computer)
        case GatewayHTTPClient.ClientError.http(let code): mark(.httpError, computer: computer, code: code)
        case GatewayHTTPClient.ClientError.network(let code): mark(.networkError, computer: computer, code: code)
        default: mark(.invalidResponse, computer: computer)
        }
    }
}

extension GatewayRequest {
    var voiceStage: VoiceTrace.Event? {
        switch self {
        case .prepareTranscription: .prepare
        case .transcribe: .transcribe
        case .interpret: .interpret
        case .workspaces: .workspaces
        case .create: .create
        case .message: .message
        default: nil
        }
    }
}
