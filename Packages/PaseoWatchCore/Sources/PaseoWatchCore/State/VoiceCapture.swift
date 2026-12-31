import Foundation
import Observation

/// Metered in decibels. Ignore short clicks and allow a pause within a sentence.
public struct SpeechWindow {
    public enum Result { case listening, silent, finished, tooLong }

    private static let endPause: TimeInterval = 3.5
    private var lastSound: TimeInterval?
    private var voicedSamples = 0
    private var noiseFloor: Float?
    private var finishRequested = false
    public var detectedSpeech: Bool { voicedSamples >= 3 }
    public private(set) var pauseProgress: Double?

    public init() {}

    // A wrist drop may finish speech that began while the Watch was awake.
    // It must never start a new recording or turn ambient sound into a task.
    public func canRecord(awake: Bool) -> Bool { awake || detectedSpeech }

    public mutating func finish() {
        if detectedSpeech { finishRequested = true }
    }

    public mutating func observe(power: Float, at time: TimeInterval) -> Result {
        if time >= 45 { return .tooLong }
        if finishRequested { return .finished }
        if time < 0.12 { return .listening }
        // Require a clear onset. Once speaking, let quieter words reset the
        // pause too, especially when the Watch moves away from the mouth.
        let floor = noiseFloor ?? power
        noiseFloor = min(power, floor + 0.4)
        let threshold = detectedSpeech ? max(-53, floor + 6) : max(-46, floor + 9)
        if power > threshold {
            if time - (lastSound ?? time) > 0.45 && !detectedSpeech { voicedSamples = 0 }
            lastSound = time
            voicedSamples += 1
        }
        guard detectedSpeech, let lastSound else {
            // Give speech starting just before the idle timeout time to register.
            let starting = lastSound.map { time - $0 < 0.18 } ?? false
            return time >= 4 && !starting ? .silent : .listening
        }
        let pause = time - lastSound
        pauseProgress = min(1, pause / Self.endPause)
        return pause >= Self.endPause ? .finished : .listening
    }
}

/// Hold the current turn in memory across a wrist drop. There is only one
/// active request per screen. Cancellation also ends the wait without polling.
@MainActor
public final class VoiceDisplay {
    public private(set) var awake = true
    private var revision = 0
    private var wake: AsyncStream<Void>.Continuation?
    private var countdown: Task<Void, Never>?

    public init() {}

    public func setAwake(_ value: Bool) {
        guard awake != value else { return }
        awake = value
        revision += 1
        countdown?.cancel()
        if value { wake?.finish(); wake = nil }
    }

    public func waitUntilAwake() async throws {
        while !awake {
            try Task.checkCancellation()
            let (events, continuation) = AsyncStream<Void>.makeStream()
            wake = continuation
            for await _ in events {}
        }
        try Task.checkCancellation()
    }

    public func sendNow() {
        if awake { countdown?.cancel() }
    }

    // Give the wearer the entire cancel window, even after a very brief dim.
    public func preview(for duration: Duration, show: () -> Void) async throws {
        while true {
            try await waitUntilAwake()
            let start = revision
            let timer = Task<Void, Never> { try? await Task.sleep(for: duration) }
            countdown = timer
            show()
            await withTaskCancellationHandler {
                await timer.value
            } onCancel: { timer.cancel() }
            countdown = nil
            try Task.checkCancellation()
            if revision == start { return }
        }
    }
}

/// A completed recording can outlive the view that started it. Keep only
/// the latest unsent request, in memory, until an explicit resume or discard.
@MainActor @Observable
public final class VoiceHandoff {
    public private(set) var saved: (plan: VoicePlan, trace: VoiceTrace)?
    public private(set) var processing: VoiceTrace?
    @ObservationIgnored private var deadline = ContinuousClock.now
    @ObservationIgnored private var expiry: Task<Void, Never>?

    public init() {}

    public func begin(_ attempt: VoiceTrace) {
        discard()
        processing = attempt
    }

    public func finish(_ attempt: VoiceTrace, saving plan: VoicePlan? = nil) {
        guard processing == attempt else { return }
        processing = nil
        guard let plan else { return }
        attempt.mark(.saved)
        saved = (plan, attempt)
        deadline = .now + .seconds(300)
        expiry = Task { [weak self, deadline] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            self?.discard()
        }
    }

    public func resume() -> (VoicePlan, VoiceTrace)? {
        guard let saved else { return nil }
        guard ContinuousClock.now < deadline else { discard(); return nil }
        saved.trace.mark(.resumed)
        expiry?.cancel()
        self.saved = nil
        return saved
    }

    public func discard() {
        saved?.trace.mark(.discarded)
        expiry?.cancel()
        saved = nil
        processing = nil
    }
}

/// Speak only a completed answer to the voice turn visible in this chat.
public struct SpokenTurn: Equatable, Sendable {
    private let prompt: String
    private let precedingUserID: String?

    public init(prompt: String, messages: [TimelinePreview] = []) {
        self.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        precedingUserID = messages.last(where: { $0.role == .user })?.id
    }

    public func answer(in messages: [TimelinePreview], status: String?) -> String? {
        guard status == "idle" || status == "completed",
              let lastUser = messages.last(where: { $0.role == .user }),
              lastUser.id != precedingUserID, lastUser.text.trimmingCharacters(in: .whitespacesAndNewlines) == prompt,
              let last = messages.last, last.role == .assistant else { return nil }
        return VoiceChat.spokenText(last.text, limit: 240)
    }
}
